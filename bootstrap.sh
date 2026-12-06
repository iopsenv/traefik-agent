#!/usr/bin/env bash
#
# bootstrap.sh - prepare and start the x-traefik-agent stack
#
# Run 1: creates the directory layout in the chosen stack directory, copies the
#        stack files and a .env template, then tells you what to fill in
#        (.env values + the mTLS CA certificate).
# Run 2: validates .env, the CA certificate, Docker and the external network,
#        then starts the stack with `docker compose up -d`.
#
# Usage:
#   ./bootstrap.sh [options] [STACK_DIR]
#
# Options:
#   -y, --yes      Non-interactive: use the default stack dir if none is given,
#                  and create the external Docker network if it is missing.
#   -u, --update   Overwrite compose.yaml, dynamic/0-mtls.yaml, bootstrap.sh and
#                  README.md in STACK_DIR with the repo versions (a .bak copy of
#                  each replaced file is kept). .env, certs and acme are never touched.
#   -n, --no-start Validate everything but do not start the stack.
#   -h, --help     Show this help.

set -Eeuo pipefail

DEFAULT_TARGET="/srv/stacks/x-traefik-agent"
CA_FILE_NAME="local-ca.crt"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ASSUME_YES=0
UPDATE=0
NO_START=0
TARGET=""

# ---------- output helpers ----------
if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YLW=$'\e[33m'; C_BLU=$'\e[34m'; C_BLD=$'\e[1m'; C_RST=$'\e[0m'
else
  C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_BLD=""; C_RST=""
fi
info() { printf '%s==>%s %s\n' "$C_BLU" "$C_RST" "$*"; }
ok()   { printf '%s ok%s  %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%swarn%s %s\n' "$C_YLW" "$C_RST" "$*" >&2; }
err()  { printf '%sfail%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; }

# Prefix shown in printed commands when the script runs through sudo
SUDO_HINT=""
[[ -n "${SUDO_USER:-}" ]] && SUDO_HINT="sudo "

# ---------- arguments ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes)      ASSUME_YES=1 ;;
    -u|--update)   UPDATE=1 ;;
    -n|--no-start) NO_START=1 ;;
    -h|--help)     usage; exit 0 ;;
    -*)            die "Unknown option: $1 (see --help)" ;;
    *)             [[ -z "$TARGET" ]] || die "Only one STACK_DIR may be given"; TARGET="$1" ;;
  esac
  shift
done

if [[ -z "$TARGET" ]]; then
  if [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    read -r -p "Stack directory [${DEFAULT_TARGET}]: " TARGET
  fi
  TARGET="${TARGET:-$DEFAULT_TARGET}"
fi
TARGET="${TARGET%/}"
[[ "$TARGET" == /* ]] || die "Stack directory must be an absolute path (got: $TARGET)"

# ---------- helpers ----------
# Read KEY from a .env file without sourcing it (values are not executed).
env_get() {
  local key="$1" file="$2" line
  line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n1 || true)"
  line="${line#*=}"
  line="${line%$'\r'}"
  line="${line#\"}"; line="${line%\"}"
  line="${line#\'}"; line="${line%\'}"
  printf '%s' "$line"
}

# Resolve a path from .env relative to the stack dir (compose does the same).
resolve_path() {
  local p="$1"
  if [[ "$p" == /* ]]; then printf '%s' "$p"; else printf '%s/%s' "$TARGET" "${p#./}"; fi
}

# Copy a file into the stack dir: only if missing, or (with --update) replace it keeping a .bak.
install_file() {
  local src="$1" dst="$2" mode="$3"
  [[ -f "$src" ]] || die "Missing source file: $src"
  if [[ "$(cd "$(dirname "$src")" && pwd)/$(basename "$src")" == "$dst" ]]; then
    return 0  # running from inside the stack dir, nothing to copy
  fi
  if [[ -e "$dst" ]]; then
    if [[ $UPDATE -eq 1 ]] && ! cmp -s "$src" "$dst"; then
      cp -p "$dst" "${dst}.bak"
      install -m "$mode" "$src" "$dst"
      ok "updated $dst (previous version kept as ${dst}.bak)"
    fi
    return 0
  fi
  install -m "$mode" "$src" "$dst"
  ok "created $dst"
}

ask_yes_no() {
  local prompt="$1" reply
  [[ $ASSUME_YES -eq 1 ]] && return 0
  [[ -t 0 ]] || return 1
  read -r -p "$prompt [y/N]: " reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# =====================================================================
# Phase 1 - directory layout and stack files
# =====================================================================
info "Stack directory: ${C_BLD}${TARGET}${C_RST}"

if ! mkdir -p "$TARGET/dynamic/certs" "$TARGET/acme" 2>/dev/null; then
  die "Cannot create $TARGET (permission denied?). Re-run with sudo: sudo $0 $TARGET"
fi
[[ -w "$TARGET" ]] || die "$TARGET is not writable. Re-run with sudo: sudo $0 $TARGET"

install_file "$SRC_DIR/compose.yaml"          "$TARGET/compose.yaml"          644
install_file "$SRC_DIR/dynamic/0-mtls.yaml"   "$TARGET/dynamic/0-mtls.yaml"   644
install_file "$SRC_DIR/env.example"           "$TARGET/env.example"           644
install_file "$SRC_DIR/bootstrap.sh"          "$TARGET/bootstrap.sh"          755
[[ -f "$SRC_DIR/README.md" ]] && install_file "$SRC_DIR/README.md" "$TARGET/README.md" 644

ENV_FILE="$TARGET/.env"
if [[ ! -f "$ENV_FILE" ]]; then
  install -m 600 "$TARGET/env.example" "$ENV_FILE"
  ok "created $ENV_FILE from env.example (fill it in)"
fi
chmod 600 "$ENV_FILE"   # holds the Cloudflare API token

# Directories as configured in .env (default ./dynamic and ./acme)
DYN_DIR="$(resolve_path "$(env_get TRAEFIK_DYNAMIC_DIR "$ENV_FILE")")"
ACME_DIR="$(resolve_path "$(env_get TRAEFIK_ACME_DIR "$ENV_FILE")")"
[[ "$DYN_DIR"  == "$TARGET/" ]] && DYN_DIR="$TARGET/dynamic"
[[ "$ACME_DIR" == "$TARGET/" ]] && ACME_DIR="$TARGET/acme"
mkdir -p "$DYN_DIR/certs" "$ACME_DIR"
chmod 700 "$ACME_DIR"

# Traefik refuses an ACME storage file readable by others
if [[ ! -f "$ACME_DIR/acme.json" ]]; then
  : > "$ACME_DIR/acme.json"
  ok "created $ACME_DIR/acme.json"
fi
chmod 600 "$ACME_DIR/acme.json"

CA_FILE="$DYN_DIR/certs/$CA_FILE_NAME"

# =====================================================================
# Phase 2 - validation
# =====================================================================
info "Checking configuration"
problems=0

# Old typo "KEY:value" instead of "KEY=value"
if grep -nE '^[A-Z_]+:[^=]*$' "$ENV_FILE" >/dev/null; then
  while IFS= read -r l; do warn ".env line ${l%%:*} uses ':' instead of '=' -> ${l#*:}"; done \
    < <(grep -nE '^[A-Z_]+:[^=]*$' "$ENV_FILE")
  problems=$((problems + 1))
fi

REQUIRED_KEYS=(TRAEFIK_AGENT_HOSTNAME TRAEFIK_AGENT_DASH_PREFIX TRAEFIK_BRIDGE TRAEFIK_AGENT_PORT
               TRAEFIK_MAIN_TRUSTED_IPS TRAEFIK_DYNAMIC_DIR TRAEFIK_ACME_DIR CF_API_TOKEN CF_USER_EMAIL)
for key in "${REQUIRED_KEYS[@]}"; do
  val="$(env_get "$key" "$ENV_FILE")"
  if [[ -z "$val" || "$val" == set_* || "$val" == "email@example.com" ]]; then
    err ".env: $key is not set (current: '${val}')"
    problems=$((problems + 1))
  fi
done

prefix="$(env_get TRAEFIK_AGENT_DASH_PREFIX "$ENV_FILE")"
if [[ -n "$prefix" && "$prefix" != set_* && "$prefix" != /* ]]; then
  err ".env: TRAEFIK_AGENT_DASH_PREFIX must start with '/' (e.g. /agent1), got '$prefix'"
  problems=$((problems + 1))
fi

for key in TRAEFIK_AGENT_PORT TRAEFIK_ENTRYPOINT_PORT; do
  val="$(env_get "$key" "$ENV_FILE")"
  if [[ -n "$val" && ! "$val" =~ ^[0-9]+$ ]]; then
    err ".env: $key must be a port number, got '$val'"
    problems=$((problems + 1))
  fi
done

# Example values that look real - warn only, they may be intended
for key in TRAEFIK_AGENT_IP TRAEFIK_MAIN_TRUSTED_IPS; do
  val="$(env_get "$key" "$ENV_FILE")"
  ex="$(env_get "$key" "$TARGET/env.example")"
  if [[ -n "$val" && "$val" == "$ex" ]]; then
    warn ".env: $key is still the example value ($val) - make sure that is intended"
  fi
done

# mTLS CA certificate
if [[ ! -s "$CA_FILE" ]]; then
  err "mTLS CA certificate missing: $CA_FILE"
  problems=$((problems + 1))
elif grep -q "PRIVATE KEY" "$CA_FILE"; then
  err "$CA_FILE contains a PRIVATE KEY - copy only the CA certificate (public part)"
  problems=$((problems + 1))
elif command -v openssl >/dev/null 2>&1; then
  if ! openssl x509 -noout -in "$CA_FILE" >/dev/null 2>&1; then
    err "$CA_FILE is not a valid PEM certificate"
    problems=$((problems + 1))
  else
    ok "CA certificate: $(openssl x509 -noout -subject -in "$CA_FILE" | sed 's/^subject= *//')"
    ok "CA valid until: $(openssl x509 -noout -enddate -in "$CA_FILE" | cut -d= -f2)"
    if ! openssl x509 -checkend 0 -noout -in "$CA_FILE" >/dev/null; then
      err "CA certificate has EXPIRED"
      problems=$((problems + 1))
    elif ! openssl x509 -checkend 2592000 -noout -in "$CA_FILE" >/dev/null; then
      warn "CA certificate expires in less than 30 days"
    fi
  fi
  chmod 644 "$CA_FILE"
else
  warn "openssl not found - skipping certificate content check"
fi

if [[ $problems -gt 0 ]]; then
  cat <<MSG

${C_BLD}Directory layout is ready. To finish the setup:${C_RST}

  1. Edit the environment file and replace every placeholder:
       ${SUDO_HINT}nano $ENV_FILE

  2. Copy the CA certificate that signed the main Traefik's client certificate
     (PEM format, public certificate only - no private key):
       ${SUDO_HINT}cp /path/to/your-ca.crt $CA_FILE

  3. Run the bootstrap again to validate and start the stack:
       ${SUDO_HINT}$TARGET/bootstrap.sh $TARGET

MSG
  exit 2
fi
ok ".env looks complete"

# Docker
command -v docker >/dev/null 2>&1 || die "docker is not installed"
docker compose version >/dev/null 2>&1 || die "'docker compose' (v2 plugin) is not available"
docker info >/dev/null 2>&1 || die "Cannot talk to the Docker daemon (is it running? are you root / in the docker group?)"
ok "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?') / compose $(docker compose version --short 2>/dev/null || echo '?')"

BRIDGE="$(env_get TRAEFIK_BRIDGE "$ENV_FILE")"
if docker network inspect "$BRIDGE" >/dev/null 2>&1; then
  ok "external network '$BRIDGE' exists"
else
  warn "external network '$BRIDGE' does not exist"
  if ask_yes_no "Create Docker network '$BRIDGE' now?"; then
    docker network create "$BRIDGE" >/dev/null
    ok "created network '$BRIDGE'"
  else
    die "Create it first: docker network create $BRIDGE"
  fi
fi

COMPOSE=(docker compose --project-directory "$TARGET" -f "$TARGET/compose.yaml" --env-file "$ENV_FILE")
if ! "${COMPOSE[@]}" config -q; then
  die "docker compose config check failed (see the error above)"
fi
ok "compose file is valid"

if [[ $NO_START -eq 1 ]]; then
  info "--no-start given: everything is valid, not starting."
  exit 0
fi

# =====================================================================
# Phase 3 - start
# =====================================================================
info "Starting the stack"
"${COMPOSE[@]}" pull --quiet
"${COMPOSE[@]}" up -d
"${COMPOSE[@]}" ps

cat <<MSG

${C_GRN}${C_BLD}x-traefik-agent is up.${C_RST}
  Logs:     ${SUDO_HINT}docker logs -f x-traefik-agent
  Restart:  cd $TARGET && ${SUDO_HINT}docker compose restart
  Stop:     cd $TARGET && ${SUDO_HINT}docker compose down
MSG
