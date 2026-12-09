# shellcheck shell=bash
# bob-br common helpers: logging, dry-run, kube client, archive crypto.
# SPDX-License-Identifier: MIT

BR_VERSION=1.0.0

if [ -t 2 ]; then C_B=$'\e[1m'; C_R=$'\e[31m'; C_Y=$'\e[33m'; C_G=$'\e[32m'; C_0=$'\e[0m'
else C_B=; C_R=; C_Y=; C_G=; C_0=; fi
LOG_FILE=${LOG_FILE:-/dev/null}
DRY_RUN=${DRY_RUN:-0}
ASSUME_YES=${ASSUME_YES:-0}

_ts()    { date -u +%H:%M:%SZ; }
log()    { printf '%s  %s\n' "$(_ts)" "$*" | tee -a "$LOG_FILE" >&2; }
ok()     { printf '%s  %s✔%s %s\n' "$(_ts)" "$C_G" "$C_0" "$*" >&2; printf '%s  OK %s\n' "$(_ts)" "$*" >> "$LOG_FILE"; }
warn()   { printf '%s  %sWARN%s %s\n' "$(_ts)" "$C_Y" "$C_0" "$*" >&2; printf '%s  WARN %s\n' "$(_ts)" "$*" >> "$LOG_FILE"; }
die()    { printf '%s  %sERROR%s %s\n' "$(_ts)" "$C_R" "$C_0" "$*" >&2; printf '%s  ERROR %s\n' "$(_ts)" "$*" >> "$LOG_FILE"; exit 1; }
section(){ printf '\n%s== %s ==%s\n' "$C_B" "$*" "$C_0" >&2; printf '\n== %s ==\n' "$*" >> "$LOG_FILE"; }

# run <cmd…>: changes something → printed, skipped in --dry-run. Never pass secrets as arguments.
run() {
  if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN  $*"; return 0; fi
  log "+ $*"; "$@"
}

need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1${2:+ ($2)}"; }

confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  [ "$DRY_RUN" = 1 ] && { log "DRY-RUN  would ask: $1"; return 0; }
  [ -t 0 ] || die "$1 — needs confirmation; re-run with --yes"
  local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy]([Ee][Ss])?$ ]]
}

wait_until() {   # wait_until <timeout-s> <interval-s> <what> <cmd…>
  local timeout=$1 interval=$2 what=$3 start; shift 3; start=$(date +%s)
  until "$@"; do
    (( $(date +%s) - start > timeout )) && return 1
    log "  waiting: $what ($(( $(date +%s) - start )) s)"; sleep "$interval"
  done
}

# ---- Kubernetes client: oc on OpenShift, kubectl elsewhere -------------------------------------------------
K=""
kube_init() {
  if command -v oc >/dev/null 2>&1; then K=oc; elif command -v kubectl >/dev/null 2>&1; then K=kubectl
  else die "need oc or kubectl"; fi
  $K version --request-timeout=15s >/dev/null 2>&1 || $K get ns default --request-timeout=15s >/dev/null 2>&1 \
    || die "cannot reach the cluster with $K (KUBECONFIG=${KUBECONFIG:-~/.kube/config})"
  IS_OPENSHIFT=0; $K api-resources --api-group=route.openshift.io --no-headers 2>/dev/null | grep -q . && IS_OPENSHIFT=1
  return 0
}
k() { $K "$@"; }
has_api() { $K api-resources --no-headers 2>/dev/null | awk '{print $1}' | grep -qx "$1"; }

# Find the namespace whose ibm-bob-operator watches the instance namespace.
detect_operator_ns() {
  local ns=$1 d
  while read -r d; do
    [ -z "$d" ] && continue
    local opns=${d%%/*}
    [ "$($K get deploy ibm-bob-operator -n "$opns" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="WATCH_NAMESPACE")].value}' 2>/dev/null)" = "$ns" ] \
      && { echo "$opns"; return 0; }
  done < <($K get deploy -A --field-selector=metadata.name=ibm-bob-operator -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)
  return 1
}

# ---- Postgres helpers (CloudNativePG-based IBM PG operator, clusters.pg.ibm.com) ---------------------------
# pg_cluster_info <ns> <cluster> → sets PG_POD PG_USER PG_DB; password is read again where needed (never stored)
pg_cluster_info() {
  PG_POD=$($K get clusters.pg.ibm.com "$2" -n "$1" -o jsonpath='{.status.currentPrimary}')
  [ -n "$PG_POD" ] || die "no primary for PG cluster $2"
  local sec; sec=$($K get secret "$2-app" -n "$1" -o json) || die "secret $2-app missing"
  PG_USER=$(b64field "$sec" username); PG_DB=$(b64field "$sec" dbname)
}
b64field() { python3 -I -c 'import sys,json,base64;print(base64.b64decode(json.loads(sys.argv[1])["data"][sys.argv[2]]).decode())' "$1" "$2"; }
pg_password() { $K get secret "$2-app" -n "$1" -o json | python3 -I -c 'import sys,json,base64;print(base64.b64decode(json.load(sys.stdin)["data"]["password"]).decode())'; }

# pg_exec <ns> <cluster> <bash script> [arg] — the script sees $PGU $PGD $ARG, PGPASSWORD and PGHOST=localhost.
# The password goes over stdin (first line), never on a command line; the rest of stdin follows (e.g. a dump).
pg_exec() {
  local ns=$1 cl=$2 script=$3 arg=${4:-}
  pg_cluster_info "$ns" "$cl"
  { pg_password "$ns" "$cl"; cat; } | $K exec -i -n "$ns" "$PG_POD" -c postgres -- bash -c \
    'read -r PGPASSWORD; export PGPASSWORD PGHOST=localhost PGU="$1" PGD="$2" ARG="$4"; eval "$3"' _ "$PG_USER" "$PG_DB" "$script" "$arg"
}

# Exact row counts of every public table, as JSON {table: count}. psql \gexec runs one count(*) per table
# (no server extensions needed; Bob's databases are small).
# Plain tables and partitions only (relkind r): partitioned parents hold no rows of their own (Bob partitions spend
# and submission logs by month), so counting them would double-count and not match the dump's TABLE DATA entries.
PG_COUNT_SQL="select format('select %L, count(*) from only %I.%I', c.relname, n.nspname, c.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind = 'r' order by 1 \\gexec"
pg_row_counts() {
  pg_exec "$1" "$2" 'printf "%s\n" "$ARG" | psql -U "$PGU" -d "$PGD" -Atq -v ON_ERROR_STOP=1' "$PG_COUNT_SQL" </dev/null \
    | python3 -I -c 'import sys,json
d={}
for l in sys.stdin:
    t,_,n=l.rstrip("\n").rpartition("|")
    if t: d[t]=int(n)
print(json.dumps(d, sort_keys=True))'
}

# ---- archive crypto: gpg (AES256 + integrity check) preferred, openssl as fallback -------------------------
encrypt_file() {   # encrypt_file <in> <out-base> <passphrase-file> → prints the output path
  local in=$1 base=$2 pf=$3
  if command -v gpg >/dev/null 2>&1 && [ "${BR_CIPHER:-gpg}" = gpg ]; then
    gpg --batch --yes --quiet --pinentry-mode loopback --passphrase-file "$pf" --symmetric --cipher-algo AES256 -o "$base.gpg" "$in"
    echo "$base.gpg"
  else
    openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -salt -pass "file:$pf" -in "$in" -out "$base.enc"
    echo "$base.enc"
  fi
}
decrypt_file() {   # decrypt_file <in> <out> <passphrase-file>
  case "$1" in
    *.gpg) gpg --batch --yes --quiet --pinentry-mode loopback --passphrase-file "$3" -d -o "$2" "$1" ;;
    *.enc) openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -pass "file:$3" -in "$1" -out "$2" ;;
    *) cp "$1" "$2" ;;
  esac
}

# open_archive <archive> [passphrase-file] → sets BK (extracted backup dir in a private temp dir, removed on exit)
open_archive() {
  local a=$1 pf=${2:-}
  [ -f "$a" ] || die "archive not found: $a"
  TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/bob-br.XXXXXX"); chmod 700 "$TMP_ROOT"
  case "$TMP_ROOT" in "${TMPDIR:-/tmp}"*/bob-br.*) ;; *) die "unexpected temp dir $TMP_ROOT";; esac
  trap 'rm -rf "$TMP_ROOT"' EXIT
  local tgz="$TMP_ROOT/archive.tar.gz"
  case "$a" in
    *.gpg|*.enc) [ -n "$pf" ] || die "encrypted archive: pass --passphrase-file"; decrypt_file "$a" "$tgz" "$pf" || die "decryption failed (wrong passphrase?)";;
    *) cp "$a" "$tgz";;
  esac
  tar -xzf "$tgz" -C "$TMP_ROOT" || die "archive is not a valid tar.gz"
  rm -f "$tgz"
  BK=$(find "$TMP_ROOT" -mindepth 1 -maxdepth 1 -type d | head -1)
  [ -f "$BK/manifest.json" ] || die "no manifest.json in archive"
}

mjq() { python3 -I -c 'import sys,json
d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    d = d.get(k, "") if isinstance(d, dict) else ""
print(json.dumps(d) if isinstance(d,(dict,list)) else d)' "$BK/manifest.json" "$1"; }

sha256() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}' || sha256sum "$1" | awk '{print $1}'; }
