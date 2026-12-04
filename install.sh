#!/usr/bin/env bash
# AurionMail one-shot installer.
# Orchestra (webmail, CryptPad, SSO, Hydra, core API) + PostgreSQL + LLDAP + Stalwart + nginx/TLS.
# Run as root on a fresh Debian 12/13 or Ubuntu 22.04/24.04 amd64 VPS:
#   bash install.sh --domain example.com --email you@example.com
# Optional Cloudflare (creates the records, DNS-only):
#   bash install.sh --domain example.com --email you@example.com --cloudflare-token TOKEN
#
# The domain must already be registered. This script does not buy a domain.
# Docs: https://aurionmail.github.io/docs/

set -eEuo pipefail

SECRETS_FILE=/root/aurionmail-secrets.env
DNS_FILE=/root/aurionmail-dns.txt
LOG_FILE=/var/log/aurion-install.log
STAMP=/var/lib/aurion/.install-stamp
ORCHESTRA_DIR=/opt/aurion
DATA_DIR=/var/lib/aurion
DH_BITS=2048
DNS_WAIT=900
NO_FIREWALL=false
SKIP_DNS_WAIT=false
SKIP_STALWART=false
SKIP_LDAP=false
DOMAIN="${DOMAIN:-}"
EMAIL="${ACME_EMAIL:-${EMAIL:-}}"
CF_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
PUBLIC_IP="${PUBLIC_IP:-}"
PUBLIC_IP6=""

SUBS=(web oauth sso pad sand api openpgpkey mail ldap)

trap 'rc=$?; echo "[fail] stopped at line ${LINENO} (exit ${rc}). Full log: ${LOG_FILE}" >&2; exit "$rc"' ERR

say() { printf '[aurion] %s\n' "$*"; }
die() { printf '[fail] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: bash install.sh --domain example.com --email you@example.com [options]

Required:
  --domain DOMAIN          Apex domain (web.DOMAIN, mail.DOMAIN, ...)
  --email EMAIL            Let's Encrypt account email

Options:
  --cloudflare-token TOK   Publish DNS at Cloudflare (zone must already exist)
  --public-ip ADDR         IPv4 to put in DNS (default: this machine's public IPv4)
  --skip-dns-wait          Do not wait until public DNS matches
  --no-firewall            Do not enable ufw
  --skip-stalwart          Do not install the mail server
  --skip-ldap              Do not install LLDAP
  --dh-bits N              nginx DH parameter size (default 2048)
  --secrets-file PATH      Where generated passwords are stored
  -h, --help

Re-running the script keeps the passwords in the secrets file.
Do not delete that file: the OPAQUE secret cannot be rotated without losing accounts.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain) DOMAIN="$2"; shift 2 ;;
      --email) EMAIL="$2"; shift 2 ;;
      --cloudflare-token) CF_TOKEN="$2"; shift 2 ;;
      --public-ip) PUBLIC_IP="$2"; shift 2 ;;
      --skip-dns-wait) SKIP_DNS_WAIT=true; shift ;;
      --no-firewall) NO_FIREWALL=true; shift ;;
      --skip-stalwart) SKIP_STALWART=true; shift ;;
      --skip-ldap) SKIP_LDAP=true; shift ;;
      --dh-bits) DH_BITS="$2"; shift 2 ;;
      --secrets-file) SECRETS_FILE="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown argument: $1 (try --help)" ;;
    esac
  done
  if [[ -z "$DOMAIN" && -t 0 ]]; then
    read -rp "Primary domain (example.com): " DOMAIN
  fi
  if [[ -z "$EMAIL" && -t 0 ]]; then
    read -rp "Let's Encrypt email: " EMAIL
  fi
  DOMAIN="${DOMAIN%.}"
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
  [[ -n "$DOMAIN" ]] || die "Missing --domain"
  [[ -n "$EMAIL" ]] || die "Missing --email"
  [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "Domain looks invalid: $DOMAIN"
  [[ "$EMAIL" == *@*.* ]] || die "Email looks invalid: $EMAIL"
  [[ "$DH_BITS" =~ ^[0-9]+$ ]] || die "--dh-bits must be a number"
}

preflight() {
  [[ "$(id -u)" -eq 0 ]] || die "Run this script as root."
  [[ -r /etc/os-release ]] || die "Cannot detect the operating system."
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) ;;
    *) die "This installer supports Debian and Ubuntu. Detected: ${ID:-unknown}" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) ;;
    *) die "The Orchestra release binary is linux/amd64. This machine is $(uname -m)." ;;
  esac
  local avail_kb mem_kb
  avail_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
  if [[ "${avail_kb:-0}" -lt 3000000 ]]; then
    die "Need at least 3 GB free on /. Found $((avail_kb / 1024)) MB."
  fi
  mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
  if [[ "${mem_kb:-0}" -lt 1500000 ]]; then
    say "Warning: under 1.5 GB RAM. Aurion's own guide asks for 2 GB for a small install."
  fi
  if [[ -f "$STAMP" ]]; then
    local stamped
    stamped="$(cat "$STAMP")"
    [[ "$stamped" == "$DOMAIN" ]] || die "This server was already installed for ${stamped}, not ${DOMAIN}."
  fi
}

rand_secret() {
  # 32 hex characters. No pipeline, so pipefail cannot turn SIGPIPE into a failed install.
  openssl rand -hex 16
}

load_or_create_secrets() {
  if [[ -f "$SECRETS_FILE" ]]; then
    say "Reusing passwords from ${SECRETS_FILE}"
    # shellcheck disable=SC1090
    set -a
    # shellcheck disable=SC1090
    source "$SECRETS_FILE"
    set +a
  fi
  : "${LDAP_JWT:=$(rand_secret)}"
  : "${HYDRA_POSTGRES_PASSWORD:=$(rand_secret)}"
  : "${HYDRA_PAIRWISE_SALT:=$(rand_secret)}"
  : "${HYDRA_SYSTEM_SECRET:=$(rand_secret)}"
  : "${SESSION_SECRET:=$(rand_secret)}"
  : "${STALWART_ADMIN_PASSWORD:=$(rand_secret)}"
  : "${WEBMAIL_OAUTH_CLIENT_SECRET:=$(rand_secret)}"
  : "${CRYPTPAD_OAUTH_CLIENT_SECRET:=$(rand_secret)}"
  : "${AURION_API_INTERNAL_SECRET:=$(rand_secret)}"
  : "${AURION_JWT_SECRET:=$(rand_secret)}"
  : "${AURION_POSTGRES_PASSWORD:=$(rand_secret)}"
  : "${LDAP_ADMIN_PASSWORD:=$(rand_secret)}"
  write_secrets_file
}

write_secrets_file() {
  local old_umask
  old_umask="$(umask)"
  install -d -m 700 "$(dirname "$SECRETS_FILE")"
  umask 077
  cat >"$SECRETS_FILE" <<EOF
# Generated by install.sh. Keep this file. Mode 600.
# Changing OPAQUE_SECRET after users exist makes existing accounts unusable.
DOMAIN='${DOMAIN}'
EMAIL='${EMAIL}'
LDAP_JWT='${LDAP_JWT}'
LDAP_ADMIN_PASSWORD='${LDAP_ADMIN_PASSWORD}'
HYDRA_POSTGRES_PASSWORD='${HYDRA_POSTGRES_PASSWORD}'
HYDRA_PAIRWISE_SALT='${HYDRA_PAIRWISE_SALT}'
HYDRA_SYSTEM_SECRET='${HYDRA_SYSTEM_SECRET}'
SESSION_SECRET='${SESSION_SECRET}'
STALWART_ADMIN_PASSWORD='${STALWART_ADMIN_PASSWORD}'
WEBMAIL_OAUTH_CLIENT_SECRET='${WEBMAIL_OAUTH_CLIENT_SECRET}'
CRYPTPAD_OAUTH_CLIENT_SECRET='${CRYPTPAD_OAUTH_CLIENT_SECRET}'
AURION_API_INTERNAL_SECRET='${AURION_API_INTERNAL_SECRET}'
AURION_JWT_SECRET='${AURION_JWT_SECRET}'
AURION_POSTGRES_PASSWORD='${AURION_POSTGRES_PASSWORD}'
OPAQUE_SECRET='${OPAQUE_SECRET:-}'
STALWART_BOOTSTRAP_USER='${STALWART_BOOTSTRAP_USER:-}'
STALWART_BOOTSTRAP_PASSWORD='${STALWART_BOOTSTRAP_PASSWORD:-}'
EOF
  chmod 600 "$SECRETS_FILE"
  umask "$old_umask"
}

save_secrets() { write_secrets_file; }

ldap_base_dn() {
  local part dn=""
  IFS='.' read -ra parts <<<"$DOMAIN"
  for part in "${parts[@]}"; do
    [[ -n "$dn" ]] && dn+=","
    dn+="dc=${part}"
  done
  printf '%s' "$dn"
}

detect_ip() {
  if [[ -z "$PUBLIC_IP" ]]; then
    PUBLIC_IP="$(curl -4fsS --max-time 20 https://api.ipify.org || curl -4fsS --max-time 20 https://ifconfig.me/ip || true)"
  fi
  [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Could not detect a public IPv4 address. Pass --public-ip."
  PUBLIC_IP6="$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/ && $2 !~ /^fe80/ {print $2}' | cut -d/ -f1 | head -n 1 || true)"
}

write_dns_file() {
  local dn_name line
  {
    echo "# AurionMail DNS for ${DOMAIN}"
    echo "# Point every name below at this server. Turn OFF any CDN/proxy (Cloudflare orange cloud breaks mail and WebSockets)."
    echo "# Also set reverse DNS (PTR) at the VPS provider: ${PUBLIC_IP} -> mail.${DOMAIN}"
    [[ -n "$PUBLIC_IP6" ]] && echo "# And IPv6 PTR: ${PUBLIC_IP6} -> mail.${DOMAIN}"
    echo
    printf '%-40s %-6s %s\n' "mail.${DOMAIN}." "A" "$PUBLIC_IP"
    printf '%-40s %-6s %s\n' "${DOMAIN}." "MX" "10 mail.${DOMAIN}."
    printf '%-40s %-6s %s\n' "${DOMAIN}." "TXT" "\"v=spf1 mx ~all\""
    printf '%-40s %-6s %s\n' "_dmarc.${DOMAIN}." "TXT" "\"v=DMARC1; p=none; rua=mailto:${EMAIL}\""
    printf '%-40s %-6s %s\n' "_smtp._tls.${DOMAIN}." "TXT" "\"v=TLSRPTv1; rua=mailto:${EMAIL}\""
    for dn_name in "${SUBS[@]}"; do
      [[ "$dn_name" == "mail" ]] && continue
      printf '%-40s %-6s %s\n' "${dn_name}.${DOMAIN}." "A" "$PUBLIC_IP"
    done
    if [[ -n "$PUBLIC_IP6" ]]; then
      for dn_name in "${SUBS[@]}"; do
        printf '%-40s %-6s %s\n' "${dn_name}.${DOMAIN}." "AAAA" "$PUBLIC_IP6"
      done
    fi
    if [[ -f /root/aurionmail-dkim.txt ]]; then
      echo
      echo "# DKIM (published by Stalwart)"
      cat /root/aurionmail-dkim.txt
    else
      echo
      echo "# DKIM is created when Stalwart finishes setup."
      echo "# Copy the zone records from https://mail.${DOMAIN}/admin if they are not appended here."
    fi
  } >"$DNS_FILE"
  chmod 600 "$DNS_FILE"
}

cloudflare_sync() {
  [[ -n "$CF_TOKEN" ]] || return 0
  say "Publishing DNS at Cloudflare for ${DOMAIN}"
  CF_TOKEN="$CF_TOKEN" DOMAIN="$DOMAIN" PUBLIC_IP="$PUBLIC_IP" PUBLIC_IP6="$PUBLIC_IP6" EMAIL="$EMAIL" \
    python3 - <<'PY'
import json, os, urllib.parse, urllib.request
token = os.environ["CF_TOKEN"]
domain = os.environ["DOMAIN"]
ip = os.environ["PUBLIC_IP"]
ip6 = os.environ.get("PUBLIC_IP6") or ""
email = os.environ["EMAIL"]
subs = ["web", "oauth", "sso", "pad", "sand", "api", "openpgpkey", "mail", "ldap"]

def api(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request("https://api.cloudflare.com/client/v4" + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token)
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=60) as resp:
        payload = json.load(resp)
    if not payload.get("success"):
        raise SystemExit("Cloudflare API error: " + json.dumps(payload.get("errors")))
    return payload

zones = api("GET", "/zones?name=" + urllib.parse.quote(domain))["result"]
if not zones:
    raise SystemExit(f"No Cloudflare zone named {domain}. Create the zone first, then re-run.")
zid = zones[0]["id"]
records = []
page = 1
while True:
    batch = api("GET", f"/zones/{zid}/dns_records?per_page=100&page={page}")
    records.extend(batch["result"])
    info = batch.get("result_info") or {}
    if page >= info.get("total_pages", 1):
        break
    page += 1
existing = {(r["type"], r["name"].rstrip(".")): r for r in records}

wanted = []
for sub in subs:
    wanted.append(("A", f"{sub}.{domain}", ip, None))
    if ip6:
        wanted.append(("AAAA", f"{sub}.{domain}", ip6, None))
wanted.append(("MX", domain, f"mail.{domain}", 10))
wanted.append(("TXT", domain, "v=spf1 mx ~all", None))
wanted.append(("TXT", f"_dmarc.{domain}", f"v=DMARC1; p=none; rua=mailto:{email}", None))
wanted.append(("TXT", f"_smtp._tls.{domain}", f"v=TLSRPTv1; rua=mailto:{email}", None))
dkim_path = "/root/aurionmail-dkim.txt"
if os.path.exists(dkim_path):
    for line in open(dkim_path, encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, value = line.split(None, 1)
        name = name.rstrip(".")
        if not name.endswith(domain):
            name = f"{name}.{domain}"
        wanted.append(("TXT", name, value.strip().strip('"'), None))

for typ, name, content, priority in wanted:
    body = {"type": typ, "name": name, "content": content, "ttl": 300, "proxied": False}
    if priority is not None:
        body["priority"] = priority
    cur = existing.get((typ, name))
    if cur is None:
        api("POST", f"/zones/{zid}/dns_records", body)
        print(f"created {typ} {name}")
        continue
    same = cur.get("content") == content and not cur.get("proxied")
    if priority is not None:
        same = same and cur.get("priority") == priority
    if not same:
        api("PATCH", f"/zones/{zid}/dns_records/{cur['id']}", body)
        print(f"updated {typ} {name}")
print("cloudflare-ok")
PY
}

wait_for_dns() {
  write_dns_file
  say "DNS records were written to ${DNS_FILE}"
  sed 's/^/[dns] /' "$DNS_FILE"
  if [[ -n "$CF_TOKEN" ]]; then
    cloudflare_sync
  else
    say "Create those records at your DNS host, with proxying disabled."
  fi
  if [[ "$SKIP_DNS_WAIT" == true ]]; then
    say "Skipping the public DNS check (--skip-dns-wait)."
    return 0
  fi
  say "Waiting up to ${DNS_WAIT}s for public DNS (1.1.1.1) to show ${PUBLIC_IP}"
  PUBLIC_IP="$PUBLIC_IP" DOMAIN="$DOMAIN" DNS_WAIT="$DNS_WAIT" python3 - <<'PY'
import json, os, time, urllib.parse, urllib.request
ip = os.environ["PUBLIC_IP"]
domain = os.environ["DOMAIN"]
timeout = int(os.environ["DNS_WAIT"])
names = [f"{s}.{domain}" for s in ["web", "oauth", "sso", "pad", "sand", "api", "openpgpkey", "mail", "ldap"]]

def resolve(name):
    url = "https://cloudflare-dns.com/dns-query?name=" + urllib.parse.quote(name) + "&type=A"
    req = urllib.request.Request(url, headers={"accept": "application/dns-json", "User-Agent": "aurion-install"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        data = json.load(resp)
    return [a.get("data") for a in data.get("Answer", []) if a.get("type") == 1]

deadline = time.time() + timeout
while True:
    missing = []
    for name in names:
        try:
            addrs = resolve(name)
        except Exception as exc:
            addrs = []
            print(f"[dns] {name}: lookup failed ({exc})")
        if ip not in addrs:
            missing.append(f"{name} -> {addrs or 'none'}")
    if not missing:
        print("[dns] all names resolve")
        break
    if time.time() > deadline:
        print("[dns] still missing:")
        print("\n".join(missing))
        raise SystemExit(1)
    print(f"[dns] {len(missing)} name(s) not ready yet, retrying in 20s")
    time.sleep(20)
PY
}

install_packages() {
  export DEBIAN_FRONTEND=noninteractive
  say "Installing packages"
  apt-get update -qq
  apt-get install -y -qq \
    ca-certificates curl gnupg openssl unzip zip python3 \
    nginx certbot postgresql \
    dnsutils ufw iproute2
  if systemctl is-active --quiet apache2 2>/dev/null; then
    say "Stopping apache2 so nginx can use ports 80 and 443"
    systemctl disable --now apache2
  fi
  for svc in postfix exim4 dovecot; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
      say "Stopping ${svc} so Stalwart can use the mail ports"
      systemctl disable --now "$svc" || true
    fi
  done
}

configure_firewall() {
  [[ "$NO_FIREWALL" == true ]] && return 0
  say "Configuring ufw"
  ufw allow 22/tcp >/dev/null || true
  if [[ -x /usr/sbin/sshd ]]; then
    local port
    while read -r port; do
      [[ -n "$port" ]] && ufw allow "${port}/tcp" >/dev/null || true
    done < <(/usr/sbin/sshd -T 2>/dev/null | awk '/^port / {print $2}' || true)
  fi
  ufw allow 80/tcp >/dev/null
  ufw allow 25/tcp >/dev/null
  ufw allow 465/tcp >/dev/null
  ufw allow 993/tcp >/dev/null
  # 443 is opened after nginx owns it. 8080 stays closed (Stalwart admin is proxied).
  ufw --force enable >/dev/null
}

pg_exists() {
  local sql="$1"
  local found
  found="$(runuser -u postgres -- psql -tAc "$sql" | tr -d '[:space:]')"
  [[ "$found" == "1" ]]
}

ensure_pg_role() {
  local role="$1" pass="$2"
  # :'var' is psql syntax. It is expanded only when psql reads the script
  # itself. A -c string is sent to the server unchanged, which makes
  # "PASSWORD :'p'" a syntax error.
  if pg_exists "SELECT 1 FROM pg_roles WHERE rolname='${role}'"; then
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -v "role=${role}" -v "p=${pass}" <<'SQL'
ALTER USER :"role" WITH PASSWORD :'p';
SQL
  else
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -v "role=${role}" -v "p=${pass}" <<'SQL'
CREATE USER :"role" WITH PASSWORD :'p';
SQL
  fi
}

ensure_pg_database() {
  local db="$1" owner="$2"
  if ! pg_exists "SELECT 1 FROM pg_database WHERE datname='${db}'"; then
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -c "CREATE DATABASE ${db} OWNER ${owner}"
  fi
}

setup_postgres() {
  say "Creating PostgreSQL roles"
  local pg_hba
  ensure_pg_role hydra "$HYDRA_POSTGRES_PASSWORD"
  ensure_pg_database hydra hydra
  ensure_pg_role aurionuser "$AURION_POSTGRES_PASSWORD"
  ensure_pg_database auriondb aurionuser
  runuser -u postgres -- psql -d hydra -v ON_ERROR_STOP=1 <<'SQL'
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
GRANT ALL ON SCHEMA public TO hydra;
GRANT USAGE ON SCHEMA public TO hydra;
GRANT EXECUTE ON FUNCTION uuid_generate_v4() TO hydra;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO hydra;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO hydra;
SQL
  runuser -u postgres -- psql -d auriondb -v ON_ERROR_STOP=1 <<'SQL'
GRANT ALL ON SCHEMA public TO aurionuser;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO aurionuser;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO aurionuser;
SQL
  pg_hba="$(runuser -u postgres -- psql -tAc 'SHOW hba_file')"
  if ! grep -qE '^[[:space:]]*host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1/32[[:space:]]+scram-sha-256' "$pg_hba"; then
    printf '\nhost all all 127.0.0.1/32 scram-sha-256\n' >>"$pg_hba"
    systemctl reload postgresql
  fi
  runuser -u postgres -- psql -d hydra -c "SELECT 1" >/dev/null
}

install_lldap() {
  [[ "$SKIP_LDAP" == true ]] && { say "Skipping LLDAP"; return 0; }
  say "Installing LLDAP"
  # shellcheck disable=SC1091
  . /etc/os-release
  local repo
  if [[ "$ID" == "debian" ]]; then
    repo="Debian_${VERSION_ID}"
  else
    repo="xUbuntu_${VERSION_ID}"
  fi
  # apt reads keys as the unprivileged _apt user. A root-only keyring is ignored,
  # which then shows up as NO_PUBKEY for the Open Build Service repository.
  local keyring=/usr/share/keyrings/home_Masgalor_LLDAP.gpg
  local keytmp
  install -d -m 755 /usr/share/keyrings
  rm -f /etc/apt/trusted.gpg.d/home_Masgalor_LLDAP.gpg "$keyring"
  keytmp="$(mktemp)"
  curl -fsSL "https://download.opensuse.org/repositories/home:Masgalor:LLDAP/${repo}/Release.key" \
    | gpg --batch --yes --dearmor -o "$keytmp"
  install -m 644 "$keytmp" "$keyring"
  rm -f "$keytmp"
  echo "deb [signed-by=${keyring}] http://download.opensuse.org/repositories/home:/Masgalor:/LLDAP/${repo}/ /" \
    >/etc/apt/sources.list.d/home:Masgalor:LLDAP.list
  chmod 644 /etc/apt/sources.list.d/home:Masgalor:LLDAP.list
  if ! apt-get update -qq; then
    rm -f /etc/apt/sources.list.d/home:Masgalor:LLDAP.list
    die "The LLDAP repository for ${repo} is not available. Re-run with --skip-ldap if this host already has a directory."
  fi
  apt-get install -y -qq lldap
  systemctl stop lldap || true
  if [[ ! -f /var/lib/aurion/.lldap-init ]]; then
    say "Resetting the fresh LLDAP database so the generated admin password is the one that sticks"
    find /var/lib/lldap -mindepth 1 -delete 2>/dev/null || true
  fi
  [[ -f /etc/lldap/lldap_config.toml ]] || die "LLDAP did not install /etc/lldap/lldap_config.toml"
  local base http_url
  base="$(ldap_base_dn)"
  http_url="https://ldap.${DOMAIN}"
  python3 - "$base" "$http_url" <<'PY'
import pathlib, re, os
base, http_url = __import__("sys").argv[1:]
# passwords come from the environment so they are not on the python argv list
updates = {
    "ldap_host": '"127.0.0.1"',
    "ldap_port": "3890",
    "http_host": '"127.0.0.1"',
    "http_port": "17170",
    "http_url": '"' + http_url + '"',
    "ldap_base_dn": '"' + base + '"',
    "ldap_user_dn": '"admin"',
    "ldap_user_pass": '"' + os.environ["LDAP_ADMIN_PASSWORD"] + '"',
    "ldap_user_email": '"admin@' + os.environ["DOMAIN"] + '"',
    "jwt_secret": '"' + os.environ["LDAP_JWT"] + '"',
}
path = pathlib.Path("/etc/lldap/lldap_config.toml")
text = path.read_text(encoding="utf-8")
for key, val in updates.items():
    line = f"{key} = {val}"
    pat = re.compile(rf"^{re.escape(key)}\s*=.*$", re.M)
    if pat.search(text):
        text = pat.sub(line, text, count=1)
    else:
        text += "\n" + line + "\n"
path.write_text(text, encoding="utf-8")
PY
  systemctl enable --now lldap
  wait_http_code "http://127.0.0.1:17170" 60 || die "LLDAP did not open port 17170. Check: journalctl -u lldap -n 80"
  install -d -m 755 /var/lib/aurion
  touch /var/lib/aurion/.lldap-init
}

wait_http_code() {
  local url="$1" tries="${2:-30}" i code
  for ((i = 1; i <= tries; i++)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" || true)"
    [[ "$code" =~ ^(200|204|301|302|303|401|403)$ ]] && return 0
    sleep 1
  done
  return 1
}

ensure_node() {
  if [[ -x /opt/node/bin/npx ]]; then
    return 0
  fi
  say "Downloading Node.js 24 to generate the OPAQUE secret"
  local ver
  ver="$(python3 - <<'PY'
import json, urllib.request
req = urllib.request.Request("https://nodejs.org/dist/index.json", headers={"User-Agent": "aurion-install"})
data = json.load(urllib.request.urlopen(req, timeout=60))
for rel in data:
    if rel["version"].startswith("v24.") and rel.get("lts"):
        print(rel["version"]); raise SystemExit
for rel in data:
    if rel["version"].startswith("v24."):
        print(rel["version"]); break
PY
)"
  [[ -n "$ver" ]] || die "Could not find a Node.js 24 release"
  curl -fL --retry 3 -o /tmp/node.tar.gz "https://nodejs.org/dist/${ver}/node-${ver}-linux-x64.tar.gz"
  rm -rf /opt/node
  mkdir -p /opt/node
  tar -xzf /tmp/node.tar.gz -C /opt/node --strip-components=1
  rm -f /tmp/node.tar.gz
}

generate_opaque() {
  if [[ -n "${OPAQUE_SECRET:-}" ]]; then
    say "Reusing the existing OPAQUE secret"
    return 0
  fi
  ensure_node
  say "Generating the OPAQUE server setup (this downloads a small npm package)"
  local raw
  # npx is a script whose shebang is "#!/usr/bin/env node". Node lives in
  # /opt/node/bin and is not on the default PATH.
  raw="$(cd /tmp && PATH="/opt/node/bin:${PATH}" CI=1 NPM_CONFIG_UPDATE_NOTIFIER=false /opt/node/bin/npx --yes @serenity-kit/opaque@latest create-server-setup)"
  OPAQUE_SECRET="$(printf '%s\n' "$raw" | awk 'NF && $0 !~ / / && length($0) > 40 { line = $0 } END { print line }')"
  [[ -n "$OPAQUE_SECRET" ]] || die "OPAQUE setup generator returned nothing. Output was: ${raw}"
  [[ "$OPAQUE_SECRET" != *"'"* ]] || die "OPAQUE secret contains a quote; refusing to write it."
  save_secrets
}

github_asset() {
  local repo="$1" needle="$2"
  python3 - "$repo" "$needle" <<'PY'
import json, sys, urllib.request
repo, needle = sys.argv[1], sys.argv[2]
req = urllib.request.Request(
    f"https://api.github.com/repos/{repo}/releases/latest",
    headers={"User-Agent": "aurion-install", "Accept": "application/vnd.github+json"},
)
rel = json.load(urllib.request.urlopen(req, timeout=60))
for asset in rel.get("assets", []):
    if needle in asset["name"]:
        digest = asset.get("digest") or ""
        print(asset["browser_download_url"])
        print(digest)
        raise SystemExit
raise SystemExit(f"no asset matching {needle} in {repo}")
PY
}

setup_orchestra() {
  say "Installing Aurion Orchestra"
  install -d -o root -g root -m 755 /opt
  if ! id aurion >/dev/null 2>&1; then
    useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin aurion
  fi
  install -d -o aurion -g aurion -m 750 "$DATA_DIR" "$ORCHESTRA_DIR"
  local url digest zip tmp bin
  local -a asset=()
  mapfile -t asset < <(github_asset AurionMail/orchestra linux-amd64.zip)
  url="${asset[0]:-}"
  digest="${asset[1]:-}"
  [[ -n "$url" ]] || die "Could not find the Orchestra release asset"
  zip=/tmp/aurion-orchestrator.zip
  say "Downloading ${url}"
  curl -fL --retry 3 -o "$zip" "$url"
  if [[ "$digest" == sha256:* ]]; then
    echo "${digest#sha256:}  ${zip}" | sha256sum -c -
  fi
  tmp="$(mktemp -d)"
  unzip -q -o "$zip" -d "$tmp"
  bin="$(find "$tmp" -type f \( -name 'aurion-orchestrator' -o -name 'aurion-orchestrator-linux-amd64' \) | head -n 1 || true)"
  if [[ -z "$bin" ]]; then
    bin="$(find "$tmp" -type f -printf '%s %p\n' | sort -nr | awk 'NR==1 {print $2}')"
  fi
  [[ -n "$bin" ]] || die "Could not find the orchestrator binary inside the zip"
  install -o aurion -g aurion -m 755 "$bin" "$ORCHESTRA_DIR/aurion-orchestrator"
  rm -rf "$tmp" "$zip"
  local base
  base="$(ldap_base_dn)"
  local old_umask
  old_umask="$(umask)"
  umask 077
  cat >"$ORCHESTRA_DIR/.env" <<EOF
DOMAIN=${DOMAIN}
DATA_DIR=${DATA_DIR}
ORCHESTRATOR_HOST=127.0.0.1
ORCHESTRATOR_PORT=8090
AURION_JWT_SECRET=${AURION_JWT_SECRET}
AURION_API_INTERNAL_SECRET=${AURION_API_INTERNAL_SECRET}
HYDRA_SYSTEM_SECRET=${HYDRA_SYSTEM_SECRET}
HYDRA_PAIRWISE_SALT=${HYDRA_PAIRWISE_SALT}
SESSION_SECRET=${SESSION_SECRET}
CRYPTPAD_OAUTH_CLIENT_SECRET=${CRYPTPAD_OAUTH_CLIENT_SECRET}
WEBMAIL_OAUTH_CLIENT_SECRET=${WEBMAIL_OAUTH_CLIENT_SECRET}
AURION_POSTGRES_PASSWORD=${AURION_POSTGRES_PASSWORD}
HYDRA_POSTGRES_PASSWORD=${HYDRA_POSTGRES_PASSWORD}
OPAQUE_SECRET='${OPAQUE_SECRET}'
AURION_POSTGRES_HOST=127.0.0.1
AURION_POSTGRES_PORT=5432
AURION_POSTGRES_USER=aurionuser
AURION_POSTGRES_DB=auriondb
AURION_POSTGRES_SSLMODE=disable
HYDRA_POSTGRES_HOST=127.0.0.1
HYDRA_POSTGRES_PORT=5432
HYDRA_POSTGRES_USER=hydra
HYDRA_POSTGRES_DB=hydra
HYDRA_POSTGRES_SSLMODE=disable
LDAP_URL=ldap://127.0.0.1:3890
LDAP_BASE_DN=ou=people,${base}
LDAP_USER_DN_PATTERN=uid={username},ou=people,${base}
LDAP_USER_ATTR=uid
CRYPTPAD_OAUTH_CLIENT_ID=cryptpad
WEBMAIL_OAUTH_CLIENT_ID=stalwart
WEBMAIL_OAUTH_ISSUER_URL=https://oauth.${DOMAIN}
EOF
  chown aurion:aurion "$ORCHESTRA_DIR/.env"
  chmod 600 "$ORCHESTRA_DIR/.env"
  umask "$old_umask"
  cat >/etc/systemd/system/aurion-orchestra.service <<EOF
[Unit]
Description=Aurion Orchestra
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
Type=simple
User=aurion
Group=aurion
WorkingDirectory=${ORCHESTRA_DIR}
ExecStart=${ORCHESTRA_DIR}/aurion-orchestrator -env ${ORCHESTRA_DIR}/.env
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
NoNewPrivileges=true
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now aurion-orchestra
  local deadline logs
  deadline=$((SECONDS + 300))
  while (( SECONDS < deadline )); do
    logs="$(journalctl -u aurion-orchestra --no-pager -o cat 2>/dev/null || true)"
    if [[ "$logs" == *"Reverse Proxy listening"* ]]; then
      say "Orchestra is listening on 127.0.0.1:8090"
      return 0
    fi
    if ! systemctl is-active --quiet aurion-orchestra; then
      journalctl -u aurion-orchestra -n 60 --no-pager || true
      die "aurion-orchestra failed to start"
    fi
    sleep 2
  done
  journalctl -u aurion-orchestra -n 60 --no-pager || true
  die "Orchestra did not report ready within 5 minutes"
}

nginx_map() {
  if ! grep -Rqs 'connection_upgrade' /etc/nginx/nginx.conf /etc/nginx/conf.d /etc/nginx/sites-enabled 2>/dev/null; then
    cat >/etc/nginx/conf.d/aurion-websocket-map.conf <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF
  fi
  if ! grep -Rqs 'server_names_hash_bucket_size' /etc/nginx/nginx.conf /etc/nginx/conf.d 2>/dev/null; then
    echo 'server_names_hash_bucket_size 128;' >/etc/nginx/conf.d/aurion-server-names.conf
  fi
}

nginx_http2_listen() {
  local ver major minor patch
  ver="$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')"
  IFS=. read -r major minor patch <<<"${ver}.0.0"
  if (( major > 1 || (major == 1 && (minor > 25 || (minor == 25 && patch >= 1))) )); then
    printf '    listen 443 ssl;\n    listen [::]:443 ssl;\n    http2 on;\n'
  else
    printf '    listen 443 ssl http2;\n    listen [::]:443 ssl http2;\n'
  fi
}

write_nginx_http() {
  nginx_map
  local names="" sub
  for sub in "${SUBS[@]}"; do
    names+=" ${sub}.${DOMAIN}"
  done
  cat >/etc/nginx/sites-available/aurion.conf <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name${names};

    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
  ln -sfn /etc/nginx/sites-available/aurion.conf /etc/nginx/sites-enabled/aurion.conf
  rm -f /etc/nginx/sites-enabled/default
  install -d -m 755 /var/www/html
  nginx_test_and_reload
}

nginx_test_and_reload() {
  if ! nginx -t; then
    say "nginx rejected the IPv6 listeners; retrying without them"
    sed -i '/\[::\]/d' /etc/nginx/sites-available/aurion.conf
    nginx -t
  fi
  systemctl enable nginx
  systemctl reload nginx || systemctl restart nginx
}

obtain_certs() {
  say "Requesting a Let's Encrypt certificate"
  local args=() sub
  for sub in "${SUBS[@]}"; do
    args+=(-d "${sub}.${DOMAIN}")
  done
  certbot certonly --webroot -w /var/www/html \
    --cert-name aurion \
    --keep-until-expiring \
    --expand \
    --non-interactive --agree-tos -m "$EMAIL" \
    "${args[@]}"
  [[ -s /etc/letsencrypt/live/aurion/fullchain.pem ]] || die "Certificate was not issued"
  if [[ ! -s /etc/nginx/dhparam.pem ]]; then
    say "Generating ${DH_BITS}-bit DH parameters for CryptPad"
    openssl dhparam -out /etc/nginx/dhparam.pem "$DH_BITS"
  fi
}

write_nginx_https() {
  local listen names="" redirect="" sub include_mail=false include_ldap=false
  listen="$(nginx_http2_listen)"
  for sub in "${SUBS[@]}"; do
    redirect+=" ${sub}.${DOMAIN}"
    case "$sub" in
      mail) include_mail=true ;;
      ldap) include_ldap=true ;;
      *) names+=" ${sub}.${DOMAIN}" ;;
    esac
  done
  cat >/etc/nginx/sites-available/aurion.conf <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name${redirect};
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
${listen}
    server_name${names};

    ssl_certificate /etc/letsencrypt/live/aurion/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/aurion/privkey.pem;
    ssl_dhparam /etc/nginx/dhparam.pem;
    ssl_session_timeout 1d;
    ssl_session_cache shared:MozSSL:10m;
    ssl_session_tickets off;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    add_header Strict-Transport-Security "max-age=63072000" always;
    client_max_body_size 150m;

    location / {
        proxy_pass http://127.0.0.1:8090;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
EOF
  if [[ "$include_mail" == true ]]; then
    cat >>/etc/nginx/sites-available/aurion.conf <<EOF

server {
${listen}
    server_name mail.${DOMAIN};
    ssl_certificate /etc/letsencrypt/live/aurion/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/aurion/privkey.pem;
    ssl_dhparam /etc/nginx/dhparam.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 150m;
    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
EOF
  fi
  if [[ "$include_ldap" == true ]]; then
    cat >>/etc/nginx/sites-available/aurion.conf <<EOF

server {
${listen}
    server_name ldap.${DOMAIN};
    ssl_certificate /etc/letsencrypt/live/aurion/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/aurion/privkey.pem;
    ssl_dhparam /etc/nginx/dhparam.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {
        proxy_pass http://127.0.0.1:17170;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
  fi
  if [[ "$NO_FIREWALL" != true ]]; then
    ufw allow 443/tcp >/dev/null || true
  fi
  nginx_test_and_reload
}

env_set() {
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, sys
path, key, val = sys.argv[1:]
file = pathlib.Path(path)
lines = file.read_text(encoding="utf-8").splitlines() if file.exists() else []
out, found = [], False
for line in lines:
    if line.startswith(key + "="):
        out.append(f"{key}={val}")
        found = True
    else:
        out.append(line)
if not found:
    out.append(f"{key}={val}")
file.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
}

env_unset() {
  python3 - "$1" "$2" <<'PY'
import pathlib, sys
path, key = sys.argv[1:]
file = pathlib.Path(path)
if not file.exists():
    raise SystemExit
lines = [ln for ln in file.read_text(encoding="utf-8").splitlines() if not ln.startswith(key + "=")]
file.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
}

copy_mail_cert() {
  install -d -o stalwart -g stalwart -m 750 /etc/stalwart/tls
  install -o stalwart -g stalwart -m 644 /etc/letsencrypt/live/aurion/fullchain.pem /etc/stalwart/tls/fullchain.pem
  install -o stalwart -g stalwart -m 600 /etc/letsencrypt/live/aurion/privkey.pem /etc/stalwart/tls/privkey.pem
}

install_stalwart_renew_hook() {
  install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
  cat >/etc/letsencrypt/renewal-hooks/deploy/aurion-stalwart.sh <<'EOF'
#!/bin/bash
set -euo pipefail
[[ "${RENEWED_LINEAGE:-}" == */aurion ]] || exit 0
install -d -o stalwart -g stalwart -m 750 /etc/stalwart/tls
install -o stalwart -g stalwart -m 644 "$RENEWED_LINEAGE/fullchain.pem" /etc/stalwart/tls/fullchain.pem
install -o stalwart -g stalwart -m 600 "$RENEWED_LINEAGE/privkey.pem" /etc/stalwart/tls/privkey.pem
# shellcheck disable=SC1091
source /root/aurionmail-secrets.env
curl -fsS -u "recovery:${STALWART_ADMIN_PASSWORD}" -H 'Content-Type: application/json' \
  -X POST http://127.0.0.1:8080/jmap/ \
  -d '{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:Action/set",{"create":{"r":{"@type":"ReloadTlsCertificates"}}},"a"]]}' \
  || systemctl restart stalwart
EOF
  chmod 700 /etc/letsencrypt/renewal-hooks/deploy/aurion-stalwart.sh
}

stalwart_jmap() {
  local payload="$1"
  JMAP_USER=recovery JMAP_PASS="$STALWART_ADMIN_PASSWORD" python3 - "$payload" <<'PY'
import json, os, sys, urllib.error, urllib.request, base64
payload = open(sys.argv[1], encoding="utf-8").read()
user = os.environ["JMAP_USER"]
password = os.environ["JMAP_PASS"]
url = os.environ.get("JMAP_URL", "http://127.0.0.1:8080/jmap/")
req = urllib.request.Request(url, data=payload.encode(), method="POST")
token = base64.b64encode(f"{user}:{password}".encode()).decode()
req.add_header("Authorization", "Basic " + token)
req.add_header("Content-Type", "application/json")
try:
    with urllib.request.urlopen(req, timeout=90) as resp:
        body = resp.read().decode()
except urllib.error.HTTPError as exc:
    sys.stderr.write(exc.read().decode(errors="replace"))
    raise SystemExit(1)
print(body)
data = json.loads(body)
for item in data.get("methodResponses", []):
    name = item[0]
    body = item[1] if len(item) > 1 else {}
    if name == "error" or (isinstance(body, dict) and body.get("type") == "error"):
        sys.stderr.write(json.dumps(item) + "\n")
        raise SystemExit(2)
    if isinstance(body, dict) and (body.get("notCreated") or body.get("notUpdated")):
        sys.stderr.write(json.dumps(item) + "\n")
        raise SystemExit(2)
PY
}

setup_stalwart() {
  [[ "$SKIP_STALWART" == true ]] && { say "Skipping Stalwart"; return 0; }
  say "Installing Stalwart"
  install -d -m 750 /etc/stalwart
  if [[ ! -f /etc/stalwart/stalwart.env ]]; then
    cat >/etc/stalwart/stalwart.env <<EOF
STALWART_HOSTNAME=mail.${DOMAIN}
STALWART_PUBLIC_URL=https://mail.${DOMAIN}
STALWART_RECOVERY_MODE_BIND=127.0.0.1
STALWART_RECOVERY_MODE_PORT=8080
STALWART_RECOVERY_ADMIN=recovery:${STALWART_ADMIN_PASSWORD}
EOF
    chmod 640 /etc/stalwart/stalwart.env
  else
    env_set /etc/stalwart/stalwart.env STALWART_HOSTNAME "mail.${DOMAIN}"
    env_set /etc/stalwart/stalwart.env STALWART_PUBLIC_URL "https://mail.${DOMAIN}"
    env_set /etc/stalwart/stalwart.env STALWART_RECOVERY_MODE_BIND "127.0.0.1"
    env_set /etc/stalwart/stalwart.env STALWART_RECOVERY_MODE_PORT "8080"
    env_set /etc/stalwart/stalwart.env STALWART_RECOVERY_ADMIN "recovery:${STALWART_ADMIN_PASSWORD}"
  fi
  if ! command -v stalwart >/dev/null 2>&1; then
    if ! curl --proto '=https' --tlsv1.2 -fsSL https://get.stalw.art/install.sh -o /tmp/stalwart-install.sh; then
      curl -fsSL https://raw.githubusercontent.com/stalwartlabs/stalwart/main/install.sh -o /tmp/stalwart-install.sh
    fi
    sh /tmp/stalwart-install.sh
  fi
  copy_mail_cert
  install_stalwart_renew_hook
  if [[ ! -f /etc/stalwart/config.json ]]; then
    systemctl restart stalwart
    wait_http_code "http://127.0.0.1:8080/admin" 90 || die "Stalwart bootstrap listener did not open on 127.0.0.1:8080"
    say "Submitting the Stalwart bootstrap"
    cat >/tmp/aurion-bootstrap.json <<EOF
{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:Bootstrap/set",{"update":{"singleton":{
  "defaultHostname":"mail.${DOMAIN}",
  "defaultDomain":"${DOMAIN}",
  "requestTlsCertificate":false,
  "generateDkimKeys":true,
  "tracer":{"@type":"Log","path":"/var/log/stalwart/"}
}}},"c1"]]}
EOF
    local boot
    if ! boot="$(stalwart_jmap /tmp/aurion-bootstrap.json)"; then
      die "Stalwart bootstrap failed. The admin password is recovery / (see ${SECRETS_FILE}). A tunnel to port 8080 is: ssh -L 8080:127.0.0.1:8080"
    fi
    local old_umask
    old_umask="$(umask)"
    umask 077
    printf '%s\n' "$boot" >/root/aurionmail-stalwart-bootstrap.json
    chmod 600 /root/aurionmail-stalwart-bootstrap.json
    umask "$old_umask"
    python3 - <<'PY'
import json, os, pathlib, re
raw = pathlib.Path("/root/aurionmail-stalwart-bootstrap.json").read_text(encoding="utf-8")
data = json.loads(raw)
found = {}
def walk(node):
    if isinstance(node, dict):
        for k, v in node.items():
            if k.lower() in {"username", "password"} and isinstance(v, str) and v:
                found.setdefault(k.lower(), v)
            walk(v)
    elif isinstance(node, list):
        for item in node:
            walk(item)
walk(data)
secrets = pathlib.Path(os.environ.get("SECRETS_FILE", "/root/aurionmail-secrets.env"))
text = secrets.read_text(encoding="utf-8")
def put(key, val):
    global text
    line = f"{key}='{val}'"
    if re.search(rf"^{key}=.*$", text, re.M):
        text = re.sub(rf"^{key}=.*$", line, text, count=1, flags=re.M)
    else:
        text += "\n" + line + "\n"
if "username" in found:
    put("STALWART_BOOTSTRAP_USER", found["username"])
    print("bootstrap-user", found["username"])
if "password" in found:
    put("STALWART_BOOTSTRAP_PASSWORD", found["password"])
    print("bootstrap-password-saved")
secrets.write_text(text, encoding="utf-8")
os.chmod(secrets, 0o600)
PY
  fi
  if [[ -f /var/lib/aurion/.stalwart-tuned ]]; then
    say "Stalwart listeners were already configured"
  else
  say "Creating Stalwart listeners behind nginx (no public port 443 or 8080)"
  env_set /etc/stalwart/stalwart.env STALWART_RECOVERY_MODE true
  systemctl restart stalwart
  wait_http_code "http://127.0.0.1:8080/admin" 90 || die "Stalwart recovery listener did not come back"
  DOMAIN="$DOMAIN" python3 - <<'PY'
import json, os, urllib.request, base64, urllib.error, pathlib
domain = os.environ["DOMAIN"]
# password is read from the secrets file, not argv
secrets = {}
for line in pathlib.Path(os.environ.get("SECRETS_FILE", "/root/aurionmail-secrets.env")).read_text(encoding="utf-8").splitlines():
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    secrets[k] = v.strip().strip("'").strip('"')
password = secrets["STALWART_ADMIN_PASSWORD"]

def post(calls):
    body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"], "methodCalls": calls}).encode()
    req = urllib.request.Request("http://127.0.0.1:8080/jmap/", data=body, method="POST")
    token = base64.b64encode(f"recovery:{password}".encode()).decode()
    req.add_header("Authorization", "Basic " + token)
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=90) as resp:
            raw = resp.read().decode()
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")
        raise SystemExit(f"HTTP {exc.code} from Stalwart: {detail}")
    data = json.loads(raw)
    pathlib.Path("/var/log/aurion-stalwart-setup.json").write_text(raw, encoding="utf-8")
    for item in data.get("methodResponses", []):
        name, payload = item[0], item[1] if len(item) > 1 else {}
        if name == "error" or (isinstance(payload, dict) and (payload.get("type") == "error" or payload.get("notCreated") or payload.get("notUpdated"))):
            raise SystemExit("Stalwart rejected a call: " + json.dumps(item))
    return data

def binds(obj):
    raw = obj.get("bind") or {}
    if isinstance(raw, dict):
        return list(raw.keys())
    if isinstance(raw, list):
        return raw
    return []

listed = post([["x:NetworkListener/query", {}, "q"]])
ids = listed["methodResponses"][0][1].get("ids") or []
listeners = []
if ids:
    got = post([["x:NetworkListener/get", {"ids": ids}, "g"]])
    listeners = got["methodResponses"][0][1].get("list") or []

have = {str(item.get("name") or item.get("id")): item for item in listeners}
destroy = []
for item in listeners:
    blob = json.dumps(item)
    protocol = str(item.get("protocol") or "").lower()
    if item.get("id") and (":443" in blob or (item.get("implicitTls") is True and protocol == "http")):
        destroy.append(item.get("id"))
calls = []
if destroy:
    calls.append(["x:NetworkListener/set", {"destroy": destroy}, "del"])
create = {}
if "smtp" not in have:
    create["smtp"] = {"name": "smtp", "protocol": "smtp", "bind": {"[::]:25": True}}
if "submissions" not in have:
    create["submissions"] = {"name": "submissions", "protocol": "smtp", "bind": {"[::]:465": True}, "implicitTls": True}
if "imaps" not in have:
    create["imaps"] = {"name": "imaps", "protocol": "imap", "bind": {"[::]:993": True}, "implicitTls": True}
http = have.get("http")
if http is None:
    create["http"] = {"name": "http", "protocol": "http", "bind": {"127.0.0.1:8080": True}, "implicitTls": False, "useTls": False}
elif binds(http) != ["127.0.0.1:8080"]:
    calls.append(["x:NetworkListener/set", {"update": {http["id"]: {"bind": {"127.0.0.1:8080": True}, "implicitTls": False, "useTls": False}}}, "httpbind"])
if create:
    calls.append(["x:NetworkListener/set", {"create": create}, "mk"])
if calls:
    post(calls)

def try_post(calls):
    try:
        return post(calls)
    except SystemExit as exc:
        print("stalwart-warning:", exc)
        return None

def created_id(result, key):
    if not result:
        return None
    for item in result.get("methodResponses", []):
        payload = item[1] if len(item) > 1 else {}
        if not isinstance(payload, dict):
            continue
        info = (payload.get("created") or {}).get(key)
        if isinstance(info, dict):
            return info.get("id")
        if isinstance(info, str):
            return info
    return None

if try_post([["x:Http/set", {"update": {"singleton": {"usePermissiveCors": True, "clientIpSource": "xForwardedFor"}}}, "http"]]) is None:
    post([["x:Http/set", {"update": {"singleton": {"usePermissiveCors": True}}}, "http"]])

cert = try_post([["x:Certificate/set", {"create": {"le": {
    "certificate": {"@type": "File", "filePath": "/etc/stalwart/tls/fullchain.pem"},
    "privateKey": {"@type": "File", "filePath": "/etc/stalwart/tls/privkey.pem"},
}}}, "cert"]])
cert_id = created_id(cert, "le")
if cert_id:
    try_post([["x:SystemSettings/set", {"update": {"singleton": {"defaultCertificateId": cert_id}}}, "sys"]])

directory = {
    "@type": "Oidc",
    "description": "AurionMail",
    "issuerUrl": f"https://oauth.{domain}",
    "claimUsername": "email",
    "claimName": "name",
    "claimGroups": "groups",
    "usernameDomain": domain,
    "opaqueTokenValidation": "none",
    "unscopedTokens": "full",
    "skipAudienceValidation": True,
    "allowIdTokenClaims": True,
    "lenientIssuerMatch": True,
    "acceptedAudiences": {"stalwart": True},
}
created = try_post([["x:Directory/set", {"create": {"aurion": directory}}, "dir"]])
if created is None:
    directory.pop("acceptedAudiences", None)
    created = try_post([["x:Directory/set", {"create": {"aurion": directory}}, "dir"]])
dir_id = created_id(created, "aurion")
if dir_id:
    linked = try_post([["x:Authentication/set", {"update": {"singleton": {"directoryId": dir_id}}}, "auth"]])
    if linked is None:
        print("stalwart-warning: OIDC directory was created but is not the active login directory yet")
elif created is None:
    print("stalwart-warning: OIDC directory was not created. Finish it in the Stalwart admin under Authentication.")
print("stalwart-tuned", "cert", cert_id or "-", "directory", dir_id or "-")
PY
  install -d -m 750 /var/lib/aurion
  touch /var/lib/aurion/.stalwart-tuned
  fi
  env_unset /etc/stalwart/stalwart.env STALWART_RECOVERY_MODE
  systemctl restart stalwart
  wait_http_code "http://127.0.0.1:8080/admin" 90 || die "Stalwart did not come back on 127.0.0.1:8080"
  if ss -ltnp 2>/dev/null | awk '/:443/ && /stalwart/ { found=1 } END { exit(found ? 0 : 1) }'; then
    die "Stalwart is still bound to port 443, so nginx cannot serve HTTPS."
  fi
  harvest_dkim || say "DKIM records were not fetched automatically. Copy them from https://mail.${DOMAIN}/admin after the first login."
}

harvest_dkim() {
  python3 - <<'PY' || return 1
import json, pathlib, re, os, urllib.request, base64, urllib.error
secrets = {}
for line in pathlib.Path("/root/aurionmail-secrets.env").read_text(encoding="utf-8").splitlines():
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    secrets[k] = v.strip().strip("'").strip('"')
password = secrets.get("STALWART_ADMIN_PASSWORD", "")
user = secrets.get("STALWART_BOOTSTRAP_USER") or "recovery"
pw = secrets.get("STALWART_BOOTSTRAP_PASSWORD") or password
if user == "recovery":
    pw = password
body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"], "methodCalls": [
    ["x:Domain/query", {}, "q"],
]}).encode()
req = urllib.request.Request("http://127.0.0.1:8080/jmap/", data=body, method="POST")
token = base64.b64encode(f"{user}:{pw}".encode()).decode()
req.add_header("Authorization", "Basic " + token)
req.add_header("Content-Type", "application/json")
try:
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read().decode()
except urllib.error.HTTPError:
    raw = ""
text = raw
# Also pull any DKIM the setup log already captured.
log = pathlib.Path("/var/log/aurion-stalwart-setup.json")
if log.exists():
    text += "\n" + log.read_text(encoding="utf-8", errors="replace")
found = re.findall(r'([A-Za-z0-9._-]+\._domainkey)\s*(?:TXT\s*)?(?:"?)(v=DKIM1[^"\n]*)', text)
if not found:
    raise SystemExit(1)
lines = []
for name, value in found:
    value = value.replace('\\"', "")
    lines.append(f"{name} {value}")
pathlib.Path("/root/aurionmail-dkim.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"dkim-records {len(lines)}")
PY
}

prepare_plugin() {
  say "Building the Aurion PGP plugin zip"
  local dir=/root/aurion-pgp-plugin
  rm -rf "$dir"
  mkdir -p "$dir"
  local js_url man_url
  local -a js_asset=() man_asset=()
  mapfile -t js_asset < <(github_asset AurionMail/bulwark-pgp-plugin index.js)
  mapfile -t man_asset < <(github_asset AurionMail/bulwark-pgp-plugin manifest.json)
  js_url="${js_asset[0]:-}"
  man_url="${man_asset[0]:-}"
  [[ -n "$js_url" && -n "$man_url" ]] || die "Could not find the Aurion PGP plugin release"
  curl -fL --retry 3 -o "$dir/index.js" "$js_url"
  curl -fL --retry 3 -o "$dir/manifest.json" "$man_url"
  DOMAIN="$DOMAIN" python3 - <<'PY'
import os, pathlib
domain = os.environ["DOMAIN"]
root = pathlib.Path("/root/aurion-pgp-plugin")
repls = {
    "https://api.aurionmail.org": f"https://api.{domain}",
    "https://sso.aurionmail.org": f"https://sso.{domain}",
    "https://pad.aurionmail.org": f"https://pad.{domain}",
    "https://oauth.aurionmail.org": f"https://oauth.{domain}",
    "aurionmail.org": domain,
}
for name in ("manifest.json", "index.js"):
    file = root / name
    text = file.read_text(encoding="utf-8")
    for old, new in repls.items():
        text = text.replace(old, new)
    file.write_text(text, encoding="utf-8")
PY
  rm -f /root/aurion-pgp-plugin.zip
  (cd "$dir" && zip -X -q /root/aurion-pgp-plugin.zip manifest.json index.js)
  chmod 600 /root/aurion-pgp-plugin.zip
}

collect_setup_urls() {
  local logs token pad
  logs="$(journalctl -u aurion-orchestra --no-pager -o cat 2>/dev/null || true)"
  token="$(printf '%s\n' "$logs" | sed -n 's/.*setup?token=\([a-f0-9]\{16,\}\).*/\1/p' | head -n 1 || true)"
  if [[ -z "$token" ]]; then
    token="$(printf '%s\n' "$logs" | sed -n 's/.*Token:[[:space:]]*\([a-f0-9]\{16,\}\).*/\1/p' | head -n 1 || true)"
  fi
  pad="$(printf '%s\n' "$logs" | sed -n 's#.*\(https://[^ ]*/install/#[^ ]*\).*#\1#p' | head -n 1 || true)"
  local old_umask
  old_umask="$(umask)"
  umask 077
  {
    echo "Bulwark setup: ${token:+https://web.${DOMAIN}/setup?token=${token}}"
    [[ -z "$token" ]] && echo "Bulwark setup token was not in the log yet. Restart aurion-orchestra and read journalctl -u aurion-orchestra."
    echo "CryptPad install: ${pad:-not found yet}"
    echo "LDAP admin: https://ldap.${DOMAIN}  user admin"
    echo "Mail admin: https://mail.${DOMAIN}/admin  user recovery"
    echo "Account init: https://sso.${DOMAIN}/init"
    echo "Secrets: ${SECRETS_FILE}"
  } >/root/aurionmail-setup-urls.txt
  chmod 600 /root/aurionmail-setup-urls.txt
  umask "$old_umask"
}

summary() {
  collect_setup_urls
  write_dns_file
  if [[ -n "$CF_TOKEN" && -f /root/aurionmail-dkim.txt ]]; then
    cloudflare_sync || say "Cloudflare DKIM update failed. The records are in ${DNS_FILE}."
  fi
  printf '%s\n' "$DOMAIN" >"$STAMP"
  cat <<EOF

AurionMail is up for ${DOMAIN}.

Passwords (mode 600): ${SECRETS_FILE}
DNS zone:             ${DNS_FILE}
Setup links:          /root/aurionmail-setup-urls.txt
PGP plugin zip:       /root/aurion-pgp-plugin.zip

Still done in a browser, in this order:
  1. Set reverse DNS at the VPS provider so ${PUBLIC_IP} resolves to mail.${DOMAIN}.
  2. Open the Bulwark setup link in /root/aurionmail-setup-urls.txt and finish it.
  3. Open the CryptPad install link in that same file and create the admin account.
  4. In https://web.${DOMAIN}/admin upload /root/aurion-pgp-plugin.zip, then enable and enforce it.
     Cryptpad URL: https://pad.${DOMAIN}
     Aurion URL:   https://api.${DOMAIN}
     Hydra URL:    https://oauth.${DOMAIN}
     SSO URL:      https://sso.${DOMAIN}
     No trailing slash on any of those.
  5. In the same admin panel, install the "Calendar True End to End" plugin from the marketplace.
  6. At https://ldap.${DOMAIN} sign in as admin (password in the secrets file).
     Create a user with a name, a mail address at ${DOMAIN}, and a temporary password.
     That person opens https://sso.${DOMAIN}/init and replaces the temporary password.
  7. Mail admin, if you need it: https://mail.${DOMAIN}/admin as user recovery.
     If DKIM is not already in ${DNS_FILE}, copy the zone file from that admin screen into DNS.

Logs: journalctl -u aurion-orchestra -u stalwart -u lldap -u nginx
EOF
}

main() {
  parse_args "$@"
  install -d -m 755 /var/log
  exec > >(tee -a "$LOG_FILE") 2>&1
  say "Installing AurionMail for ${DOMAIN}"
  if [[ "$SKIP_LDAP" == true ]]; then
    SUBS=(web oauth sso pad sand api openpgpkey mail)
  fi
  if [[ "$SKIP_STALWART" == true ]]; then
    local kept=() name
    for name in "${SUBS[@]}"; do
      [[ "$name" == "mail" ]] && continue
      kept+=("$name")
    done
    SUBS=("${kept[@]}")
  fi
  preflight
  load_or_create_secrets
  export DOMAIN EMAIL LDAP_ADMIN_PASSWORD LDAP_JWT SECRETS_FILE
  install_packages
  detect_ip
  wait_for_dns
  configure_firewall
  setup_postgres
  install_lldap
  generate_opaque
  setup_orchestra
  write_nginx_http
  obtain_certs
  setup_stalwart
  write_nginx_https
  prepare_plugin
  summary
}

main "$@"
