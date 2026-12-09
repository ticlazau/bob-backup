# shellcheck shell=bash
# bob-br restore — rollback (same cluster) or new-cluster (fresh bobctl install + identity + data).
# SPDX-License-Identifier: MIT

restore_usage() {
  cat <<'EOF'
bob-br.sh restore <archive> --mode rollback|new-cluster [options]
  --mode rollback        same cluster, same Bob version: replace both databases with the backup
  --mode new-cluster     EXPERIMENTAL: empty cluster → bobctl install with the backed-up config, identity
                         secrets (CA, signing key, service keys), then the databases
  --passphrase-file FILE        for encrypted archives
  -n, --namespace NS            target instance namespace (default: the source namespace)
  --operator-namespace NS       default: detected (rollback) / from the backup's config.yaml (new-cluster)
  --with-secrets                rollback: also re-apply the identity secrets from the backup
  --bundle-dir DIR              new-cluster: bobctl bundle of the SAME Bob version
  --accept-license              new-cluster: passed to bobctl install (you accept the IBM licence)
  --no-safety-backup            rollback: skip the automatic backup taken before anything is changed
  --safety-dir DIR              where the safety backup goes (default ./backups)
  --yes                         no confirmation prompt
Global: --dry-run prints every change and makes none.
EOF
}

cmd_restore() {
  local arc="" mode="" pf="" ns="" opns="" with_secrets=0 bundle="" accept=0 safety=1 safety_dir=./backups
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode) mode=$2; shift 2;; --passphrase-file) pf=$2; shift 2;;
      -n|--namespace) ns=$2; shift 2;; --operator-namespace) opns=$2; shift 2;;
      --with-secrets) with_secrets=1; shift;; --bundle-dir) bundle=$2; shift 2;;
      --accept-license) accept=1; shift;; --no-safety-backup) safety=0; shift;;
      --safety-dir) safety_dir=$2; shift 2;; -h|--help) restore_usage; exit 0;;
      -*) die "restore: unknown option $1";; *) arc=$1; shift;;
    esac
  done
  [ -n "$arc" ] && [ -n "$mode" ] || { restore_usage; exit 2; }
  case "$mode" in rollback|new-cluster) ;; *) die "--mode must be rollback or new-cluster";; esac
  need python3
  open_archive "$arc" "$pf"
  python3 -I "$LIB/brhelper.py" checksums "$BK" >/dev/null || die "archive content checksums fail — run: bob-br.sh verify"
  kube_init
  local src_ver src_domain src_ns server
  src_ver=$(mjq source.bob_version); src_domain=$(mjq source.external_domain); src_ns=$(mjq source.namespace)
  ns=${ns:-$src_ns}
  server=$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  section "restore $(mjq id) → $server namespace $ns ($mode)"
  log "backup: Bob $src_ver, domain $src_domain, from $(mjq source.server) ns $src_ns, taken $(mjq created)"

  if [ "$mode" = rollback ]; then restore_rollback; else restore_new_cluster; fi
}

# ---- shared steps -------------------------------------------------------------------------------------------
RESTORE_STATE=""
quiesce_bob() {   # stop everything that writes to the databases; record replicas for resume_bob
  local ns=$1 opns=$2
  RESTORE_STATE="$TMP_ROOT/replicas.json"
  python3 -I - "$RESTORE_STATE" <<PY
import json, subprocess, sys
def get(*a):
    return json.loads(subprocess.run(["$K", "get", *a, "-o", "json"], capture_output=True, text=True, check=True).stdout)
st = {"operators": {}, "workloads": {}}
for name in ("ibm-bob-operator", "rhbk-operator"):
    try:
        st["operators"][name] = get("deploy", name, "-n", "$opns")["spec"]["replicas"]
    except Exception:
        pass
for kind in ("deploy", "sts"):
    for o in get(kind, "-n", "$ns")["items"]:
        owner = (o["metadata"].get("ownerReferences") or [{}])[0].get("kind")
        if owner in ("Bob", "Keycloak"):
            st["workloads"][kind + "/" + o["metadata"]["name"]] = o["spec"].get("replicas", 1)
json.dump(st, open(sys.argv[1], "w"), indent=1)
PY
  [ "$DRY_RUN" = 1 ] || cp "$RESTORE_STATE" "$safety_dir/restore-replicas-$(date -u +%Y%m%d-%H%M%SZ).json" 2>/dev/null || true
  local name w
  for name in $(python3 -I -c 'import json,sys;print(" ".join(json.load(open(sys.argv[1]))["operators"]))' "$RESTORE_STATE"); do
    run k scale deploy "$name" -n "$opns" --replicas=0
  done
  for w in $(python3 -I -c 'import json,sys;print(" ".join(json.load(open(sys.argv[1]))["workloads"]))' "$RESTORE_STATE"); do
    run k scale "$w" -n "$ns" --replicas=0
  done
  QUIESCED=1
  [ "$DRY_RUN" = 1 ] && return 0
  trap 'resume_bob "'"$ns"'" "'"$opns"'"; rm -rf "$TMP_ROOT"' EXIT
  wait_until 300 10 "Bob and Keycloak pods stopped" workloads_stopped "$ns" || die "pods did not stop in 5 min"
  ok "Bob paused: operators ibm-bob-operator/rhbk-operator and $(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["workloads"]))' "$RESTORE_STATE") workloads at 0"
}
workloads_stopped() {
  local w r
  for w in $(python3 -I -c 'import json,sys;print(" ".join(json.load(open(sys.argv[1]))["workloads"]))' "$RESTORE_STATE"); do
    r=$(k get "$w" -n "$1" -o jsonpath='{.status.replicas}' 2>/dev/null); [ -z "$r" ] || [ "$r" = 0 ] || return 1
  done
}
QUIESCED=0
resume_bob() {
  [ "$QUIESCED" = 1 ] || return 0
  local ns=$1 opns=$2
  log "resuming Bob (replicas from $RESTORE_STATE)"
  python3 -I -c 'import json,sys
st=json.load(open(sys.argv[1]))
for w,r in st["workloads"].items(): print("W",w,r)
for o,r in st["operators"].items(): print("O",o,r)' "$RESTORE_STATE" | while read -r t name r; do
    if [ "$t" = W ]; then run k scale "$name" -n "$ns" --replicas="$r" || true
    else run k scale deploy "$name" -n "$opns" --replicas="$r" || true; fi
  done
  QUIESCED=0
}

restore_dbs() {
  local ns=$1 dump cl fails=0
  for dump in "$BK"/db/*.dump; do
    cl=$(basename "$dump" .dump)
    k get clusters.pg.ibm.com "$cl" -n "$ns" >/dev/null 2>&1 || die "target has no PostgreSQL cluster $cl in $ns"
    pg_cluster_info "$ns" "$cl"
    if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN  pg_restore --clean --if-exists --single-transaction $cl → $PG_DB on $PG_POD (owner $PG_USER), extensions kept"; continue; fi
    log "restoring $cl → database $PG_DB on $PG_POD"
    # Inside the pod: keep the dump in TMPDIR, drop EXTENSION entries (owned by the bootstrap superuser, already
    # present), restore everything else in one transaction as the database owner.
    pg_exec "$ns" "$cl" '
      t=$(mktemp -d); trap "unlink $t/d.dump 2>/dev/null; unlink $t/d.list 2>/dev/null; rmdir $t" EXIT; cat > "$t/d.dump"
      pg_restore -l "$t/d.dump" | grep -vE " EXTENSION | COMMENT - EXTENSION " > "$t/d.list"
      pg_restore -L "$t/d.list" --clean --if-exists --no-owner --no-acl --role="$PGU" --single-transaction --exit-on-error \
        -U "$PGU" -d "$PGD" "$t/d.dump"' < "$dump" || die "pg_restore of $cl failed — the transaction was rolled back, the database is unchanged"
    pg_row_counts "$ns" "$cl" > "$TMP_ROOT/$cl.after.json"
    local cmp
    if cmp=$(python3 -I "$LIB/brhelper.py" compare-counts "$BK/db/$cl.rows.json" "$TMP_ROOT/$cl.after.json"); then
      ok "$cl restored: $(python3 -I -c 'import json,sys;d=json.loads(sys.argv[1]);print(d["tables"],"tables,",d["rows"],"rows — identical to the backup")' "$cmp")"
    else warn "$cl row counts differ from the backup: $cmp"; fails=$((fails+1)); fi
  done
  (( fails == 0 )) || die "$fails database(s) differ after restore"
}

apply_identity() {    # apply_identity <ns> <opns>: identity secrets from the backup into the target namespaces
  [ "$DRY_RUN" = 1 ] && { log "DRY-RUN  apply identity secrets ($(python3 -I -c 'import json,sys;print(", ".join(o["metadata"]["name"] for o in json.load(open(sys.argv[1]))["items"]))' "$BK/secrets/identity.json")) to $1, pull secret to $2"; return 0; }
  python3 -I - "$BK/secrets/identity.json" "$1" <<'PY' | k apply -f - >/dev/null
import json, sys
d = json.load(open(sys.argv[1]))
for o in d["items"]:
    o["metadata"]["namespace"] = sys.argv[2]
print(json.dumps(d))
PY
  if [ -f "$BK/secrets/operator-pull-secret.json" ]; then
    python3 -I - "$BK/secrets/operator-pull-secret.json" "$2" <<'PY' | k apply -f - >/dev/null
import json, sys
d = json.load(open(sys.argv[1]))
for o in d["items"]:
    o["metadata"]["namespace"] = sys.argv[2]
print(json.dumps(d))
PY
  fi
  ok "identity secrets applied to $1 (pull secret also to $2)"
}

identity_matches() {  # true when every identity secret in the cluster has the backup's data
  python3 -I - "$BK/secrets/identity.json" "$1" "$K" <<'PY'
import json, subprocess, sys
bad = []
for o in json.load(open(sys.argv[1]))["items"]:
    n = o["metadata"]["name"]
    r = subprocess.run([sys.argv[3], "get", "secret", n, "-n", sys.argv[2], "-o", "json"], capture_output=True, text=True)
    if r.returncode or json.loads(r.stdout).get("data") != o.get("data"):
        bad.append(n)
print(" ".join(bad)); sys.exit(1 if bad else 0)
PY
}

bob_available() { [ "$(k get bob -n "$1" -o jsonpath='{.items[0].status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" = True ]; }

post_checks() {
  local ns=$1
  [ "$DRY_RUN" = 1 ] && return 0
  wait_until 1200 20 "Bob CR Available" bob_available "$ns" || die "Bob not Available 20 min after restore — oc get bob -n $ns -o yaml"
  ok "Bob CR Available"
  local fp_now fp_bk
  fp_bk=$(openssl x509 -in "$BK/files/bob-ca.crt" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
  fp_now=$(k get secret bob-internal-ca-key-pair -n "$ns" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
  if [ -n "$fp_bk" ] && [ "$fp_bk" = "$fp_now" ]; then ok "Bob CA unchanged ($fp_now) — clients keep working"
  else warn "Bob CA differs from the backup — clients must import the new CA (bobctl get-ca-cert)"; fi
  warn "Redis was not restored: current-period budget counters may differ from the restored usage history"
}

# ---- rollback ---------------------------------------------------------------------------------------------------
restore_rollback() {
  local ver domain
  ver=$(k get bob -n "$ns" -o jsonpath='{.items[0].spec.version}' 2>/dev/null) || true
  [ -n "$ver" ] || die "no Bob in namespace $ns — use --mode new-cluster"
  domain=$(k get bob -n "$ns" -o jsonpath='{.items[0].status.externalDomain}')
  [ "$ver" = "$src_ver" ] || die "Bob version on the cluster is $ver, the backup is $src_ver — restore only into the same version"
  [ "$domain" = "$src_domain" ] || die "external domain differs ($domain vs $src_domain)"
  [ -n "$opns" ] || opns=$(detect_operator_ns "$ns") || die "operator namespace not found: --operator-namespace"
  ok "target: Bob $ver, domain $domain, operators in $opns"
  if identity_matches "$ns" >/dev/null; then ok "identity secrets in the cluster equal the backup's"
  else
    [ "$with_secrets" = 1 ] && log "identity secrets differ: $(identity_matches "$ns" || true) — will be re-applied (--with-secrets)" \
      || warn "identity secrets differ from the backup: $(identity_matches "$ns" || true) — add --with-secrets to restore them too"
  fi
  confirm "Replace Bob's databases in $ns with backup $(mjq id)? Bob is unavailable for a few minutes." || die "stopped"
  mkdir -p "$safety_dir"
  if [ "$safety" = 1 ]; then
    if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN  safety backup of the current state to $safety_dir"
    else
      section "safety backup of the current state"
      local sb; sb=$( "$SELF" backup -n "$ns" --operator-namespace "$opns" -o "$safety_dir" --name "pre-restore-$ns" ${pf:+--passphrase-file "$pf"} ) \
        || die "safety backup failed — nothing was changed"
      ok "safety backup: $sb"
    fi
  fi
  section "pause Bob"
  quiesce_bob "$ns" "$opns"
  [ "$with_secrets" = 1 ] && apply_identity "$ns" "$opns"
  section "restore databases"
  restore_dbs "$ns"
  section "resume Bob"
  resume_bob "$ns" "$opns"; trap 'rm -rf "$TMP_ROOT"' EXIT
  post_checks "$ns"
  ok "rollback done"
}

# ---- new cluster (EXPERIMENTAL) -----------------------------------------------------------------------------
restore_new_cluster() {
  warn "new-cluster restore is EXPERIMENTAL: not yet proven in a restore drill"
  [ -n "$bundle" ] && [ -x "$bundle/bobctl" ] || die "--bundle-dir <bobctl bundle of Bob $src_ver> is required"
  [ "$accept" = 1 ] || die "--accept-license is required (bobctl install); licence: $bundle/charts/ibm-bob/LICENSE"
  local bver; bver=$(sed -n 's/^version: //p' "$bundle/charts/ibm-bob/Chart.yaml" | head -1)
  [ "$bver" = "$src_ver" ] || die "bundle is Bob $bver, backup is $src_ver — use the same version"
  k get bob -n "$ns" -o name 2>/dev/null | grep -q . && die "Bob already exists in $ns — use --mode rollback"
  [ -f "$BK/files/bundle-config.yaml" ] || die "the backup has no bobctl config.yaml (take backups with --bundle-dir)"
  opns=${opns:-$(sed -n 's/^ *operatorNamespace: *//p' "$BK/files/bundle-config.yaml" | awk '{print $1}')}
  local cfgns; cfgns=$(sed -n 's/^ *instanceNamespace: *//p' "$BK/files/bundle-config.yaml" | awk '{print $1}')
  [ "$cfgns" = "$ns" ] || die "config.yaml instanceNamespace is $cfgns, target is $ns"
  warn "the new cluster must use the domain $src_domain (Bob's external domain cannot change); DNS must point to it"
  confirm "Install Bob $src_ver into $ns on $server and restore backup $(mjq id)?" || die "stopped"

  section "bobctl config from the backup"
  local stamp f; stamp=$(date -u +%Y%m%d-%H%M%SZ)
  for f in config.yaml config-idp.yaml; do
    [ -f "$BK/files/bundle-$f" ] || continue
    [ -f "$bundle/$f" ] && run cp "$bundle/$f" "$bundle/$f.bak-$stamp"
    run cp "$BK/files/bundle-$f" "$bundle/$f"
  done
  ( cd "$bundle" && run ./bobctl generate-cluster-resources ) || die "generate-cluster-resources failed"
  run k apply -f "$bundle/work/cluster-resources.yaml" --server-side --force-conflicts

  section "identity secrets before install"
  apply_identity "$ns" "$opns"

  section "bobctl install"
  local mc=()
  [ -s "$BK/files/model-gateway.yaml" ] && { cp "$BK/files/model-gateway.yaml" "$TMP_ROOT/model-gateway.yaml"; mc=(--model-config "$TMP_ROOT/model-gateway.yaml"); }
  ( cd "$bundle" && run ./bobctl install --accept-license "${mc[@]+"${mc[@]}"}" ) || die "bobctl install failed (logs: $bundle/logs)"
  if [ "$DRY_RUN" != 1 ]; then
    wait_until 1200 20 "Bob CR Available" bob_available "$ns" || die "Bob not Available after install"
    ok "Bob installed"
    local diff
    if diff=$(identity_matches "$ns"); then ok "operator kept the pre-created identity secrets"
    else warn "operator replaced: $diff — re-applying the backup's (pods restart below)"; apply_identity "$ns" "$opns"; fi
  fi

  section "pause Bob, restore databases"
  mkdir -p "$safety_dir"
  quiesce_bob "$ns" "$opns"
  restore_dbs "$ns"
  resume_bob "$ns" "$opns"; trap 'rm -rf "$TMP_ROOT"' EXIT

  section "login (BobIdp) and router"
  if [ -f "$BK/files/bundle-config-idp.yaml" ]; then
    ( cd "$bundle" && run ./bobctl configure-idp --config "$bundle/config-idp.yaml" ) || warn "configure-idp failed"
  elif [ -f "$BK/k8s/bobidp.json" ]; then run k apply -f "$BK/k8s/bobidp.json"; fi
  local to; to=$(python3 -I -c 'import json,sys
try:
  d=json.load(open(sys.argv[1])); print(((d["items"][0].get("spec") or {}).get("tuningOptions") or {}).get("serverTimeout",""))
except Exception: print("")' "$BK/k8s/ingresscontroller.json" 2>/dev/null)
  if [ -n "$to" ] && [ "$IS_OPENSHIFT" = 1 ]; then
    run k patch ingresscontroller default -n openshift-ingress-operator --type=merge -p "{\"spec\":{\"tuningOptions\":{\"serverTimeout\":\"$to\"}}}"
  fi
  post_checks "$ns"
  [ -n "$(mjq model_namespaces | tr -d '[]" ')" ] && log "model serving objects are in $BK/k8s/model-*.json — apply them after the model weights are in place"
  ok "new-cluster restore done — point DNS for $src_domain at this cluster and run your checks"
}
