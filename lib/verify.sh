# shellcheck shell=bash
# bob-br verify — checks an archive; read-only (the optional --online check streams dumps through a live PG pod).
# SPDX-License-Identifier: MIT

verify_usage() {
  cat <<'EOF'
bob-br.sh verify <archive> [options]
  --passphrase-file FILE   for encrypted archives
  --online                 parse each dump with pg_restore inside the live PostgreSQL pod (read-only)
  -n, --namespace NS       namespace for --online (default: the source namespace in the manifest)
EOF
}

cmd_verify() {
  local arc="" pf="" online=0 ns=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --passphrase-file) pf=$2; shift 2;; --online) online=1; shift;; -n|--namespace) ns=$2; shift 2;;
      -h|--help) verify_usage; exit 0;; -*) die "verify: unknown option $1";; *) arc=$1; shift;;
    esac
  done
  [ -n "$arc" ] || { verify_usage; exit 2; }
  section "verify $(basename "$arc")"
  local fails=0
  if [ -f "$arc.sha256" ]; then
    [ "$(sha256 "$arc")" = "$(cat "$arc.sha256")" ] && ok "archive checksum matches $arc.sha256" || { warn "archive checksum MISMATCH"; fails=$((fails+1)); }
  else warn "no $arc.sha256 next to the archive"; fi

  open_archive "$arc" "$pf"
  ok "archive opened: $(mjq id), Bob $(mjq source.bob_version), domain $(mjq source.external_domain), created $(mjq created)"
  local r; r=$(python3 -I "$LIB/brhelper.py" checksums "$BK") && ok "content checksums: $r" || { warn "content checksums: $r"; fails=$((fails+1)); }

  # identity secrets present?
  local missing
  missing=$(python3 -I - "$BK/secrets/identity.json" "$LIB" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[2]); from brhelper import IDENTITY_SECRETS
have = {o["metadata"]["name"] for o in json.load(open(sys.argv[1]))["items"]}
print(" ".join(n for n in IDENTITY_SECRETS if n not in have))
PY
)
  [ -z "$missing" ] && ok "identity secrets: all ${C_B}present${C_0}" || warn "identity secrets missing: $missing"
  [ -s "$BK/files/model-gateway.yaml" ] && ok "model-gateway config present" || warn "no model-gateway config (Helm values not captured)"

  # dumps
  local db cl tables n
  for db in "$BK"/db/*.dump; do
    cl=$(basename "$db" .dump)
    tables=$(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$BK/db/$cl.rows.json")
    [ "$(head -c 5 "$db")" = PGDMP ] || { warn "$cl: not a pg_dump custom-format file"; fails=$((fails+1)); continue; }
    if [ "$online" = 1 ]; then
      [ -n "$K" ] || kube_init
      local tns=${ns:-$(mjq source.namespace)} pod
      pod=$(k get clusters.pg.ibm.com "$cl" -n "$tns" -o jsonpath='{.status.currentPrimary}' 2>/dev/null) || true
      [ -n "$pod" ] || { warn "$cl: no live cluster in $tns for --online"; continue; }
      if k exec -i -n "$tns" "$pod" -c postgres -- pg_restore -f /dev/null < "$db" 2>/dev/null; then
        n=$(k exec -i -n "$tns" "$pod" -c postgres -- bash -c 'pg_restore -l | grep -c " TABLE DATA " || true' < "$db")
        [ "$n" = "$tables" ] && ok "$cl: dump reads in full, $n tables with data = row-count file" \
          || { warn "$cl: $n TABLE DATA entries, row-count file has $tables tables"; fails=$((fails+1)); }
      else warn "$cl: pg_restore cannot read the dump"; fails=$((fails+1)); fi
    elif command -v pg_restore >/dev/null 2>&1; then
      pg_restore -f /dev/null "$db" 2>/dev/null && ok "$cl: dump reads in full (local pg_restore)" || { warn "$cl: local pg_restore failed"; fails=$((fails+1)); }
    else
      ok "$cl: custom-format header OK, $tables tables (add --online for a full read)"
    fi
  done
  (( fails == 0 )) || die "$fails check(s) failed"
  ok "verify passed"
}
