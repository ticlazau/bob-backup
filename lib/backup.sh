# shellcheck shell=bash
# bob-br backup — read-only against the cluster (except the optional --quiesce, which pauses the gateway).
# SPDX-License-Identifier: MIT

backup_usage() {
  cat <<'EOF'
bob-br.sh backup [options]
  -n, --namespace NS          Bob instance namespace (default ibm-bob)
  --operator-namespace NS     default: the namespace whose ibm-bob-operator watches NS
  -o, --output-dir DIR        where archives go (default ./backups)
  --name NAME                 archive name prefix (default <cluster>-<ns>)
  --bundle-dir DIR            bobctl bundle folder: also keep config.yaml, config-idp.yaml, bundle version
  --with-model NS             also export InferenceServices/ServingRuntimes/PVC specs of NS (repeatable)
  --quiesce                   scale bob-gateway to 0 during the DB dumps (consistent point; short outage)
  --passphrase-file FILE      encrypt the archive (gpg AES256; openssl if gpg is missing). Strongly recommended
  --upload URI                copy the archive to gs://… (gcloud) or s3://… (aws)
  --keep N                    keep only the newest N local archives with this name prefix
  --keep-dir                  keep the unpacked backup folder next to the archive
EOF
}

cmd_backup() {
  local ns=ibm-bob opns="" outdir=./backups name="" bundle="" quiesce=0 pf="" upload="" keep="" keepdir=0
  local -a model_ns=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -n|--namespace) ns=$2; shift 2;;  --operator-namespace) opns=$2; shift 2;;
      -o|--output-dir) outdir=$2; shift 2;;  --name) name=$2; shift 2;;
      --bundle-dir) bundle=$2; shift 2;;  --with-model) model_ns+=("$2"); shift 2;;
      --quiesce) quiesce=1; shift;;  --passphrase-file) pf=$2; shift 2;;
      --upload) upload=$2; shift 2;;  --keep) keep=$2; shift 2;;  --keep-dir) keepdir=1; shift;;
      -h|--help) backup_usage; exit 0;;  *) die "backup: unknown option $1";;
    esac
  done
  need python3; need tar
  [ -z "$pf" ] || [ -r "$pf" ] || die "passphrase file not readable: $pf"
  kube_init
  section "backup of Bob in namespace $ns"

  # ---- discover
  local bobcr ver domain
  bobcr=$(k get bob -n "$ns" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || true
  [ -n "$bobcr" ] || die "no Bob CR in namespace $ns"
  ver=$(k get bob "$bobcr" -n "$ns" -o jsonpath='{.spec.version}')
  domain=$(k get bob "$bobcr" -n "$ns" -o jsonpath='{.status.externalDomain}')
  [ -n "$opns" ] || opns=$(detect_operator_ns "$ns") || die "operator namespace not found: pass --operator-namespace"
  local server cluster_label; server=$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  cluster_label=$(sed -E 's#https?://(api\.)?##; s#[:/].*##; s#\..*##' <<<"$server"); [ -n "$cluster_label" ] || cluster_label=cluster
  [ -n "$name" ] || name="$cluster_label-$ns"
  local ts; ts=$(date -u +%Y%m%d-%H%M%SZ)
  local id="$name-$ts"
  mkdir -p "$outdir"; outdir=$(cd "$outdir" && pwd)
  local d="$outdir/$id"
  ( umask 077; mkdir -p "$d"/{k8s,secrets,db,files} )
  log "Bob $ver · CR $bobcr · domain $domain · operators in $opns · platform $([ "$IS_OPENSHIFT" = 1 ] && echo OpenShift || echo Kubernetes)"

  # ---- 1. Kubernetes objects (no secrets)
  section "1/5 objects"
  exp() { local f=$1; shift; if k get "$@" -o json 2>/dev/null | python3 -I "$LIB/brhelper.py" clean > "$d/k8s/$f.json"; then :; else rm -f "$d/k8s/$f.json"; fi; }
  exp bob-cr            bob -n "$ns"
  exp bobidp            bobidp -n "$ns"
  exp pg-clusters       clusters.pg.ibm.com -n "$ns"
  exp keycloak          keycloaks.k8s.keycloak.org -n "$ns"
  exp configmaps        configmap -n "$ns"
  exp ingresses         ingress -n "$ns"
  exp services          service -n "$ns"
  exp certificates      certificates.cert-manager.io,issuers.cert-manager.io -n "$ns"
  exp operator-deploys  deploy -n "$opns"
  [ "$IS_OPENSHIFT" = 1 ] && { exp routes route -n "$ns"; exp ingresscontroller ingresscontroller default -n openshift-ingress-operator; }
  local mns; for mns in "${model_ns[@]+"${model_ns[@]}"}"; do
    exp "model-$mns" inferenceservice,servingruntime,pvc -n "$mns"
  done
  ok "$(ls "$d/k8s" | wc -l | tr -d ' ') object files"

  # ---- 2. Secrets (all of the instance namespace + the operator pull secret), split by restore role
  section "2/5 secrets"
  local split
  { k get secret -n "$ns" -o json; } > "$d/secrets/.all.json"
  split=$(python3 -I "$LIB/brhelper.py" secrets-split "$d/secrets/.all.json" "$d/secrets"); rm -f "$d/secrets/.all.json"
  k get secret ibm-entitlement-key -n "$opns" -o json 2>/dev/null | python3 -I "$LIB/brhelper.py" clean > "$d/secrets/operator-pull-secret.json" || rm -f "$d/secrets/operator-pull-secret.json"
  if command -v helm >/dev/null 2>&1; then
    helm get values ibm-bob -n "$ns" -o yaml > "$d/secrets/helm-values.yaml" 2>/dev/null || rm -f "$d/secrets/helm-values.yaml"
    helm list -n "$ns" -o json 2>/dev/null > "$d/files/helm-releases.json" || true
    [ -f "$d/secrets/helm-values.yaml" ] && python3 -I "$LIB/brhelper.py" model-config "$d/secrets/helm-values.yaml" > "$d/files/model-gateway.yaml" || true
    [ -s "$d/files/model-gateway.yaml" ] || rm -f "$d/files/model-gateway.yaml"
  else warn "helm not found: Helm values (model-gateway config) not saved"; fi
  k get secret bob-internal-ca-key-pair -n "$ns" -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d > "$d/files/bob-ca.crt" 2>/dev/null || true
  [ -s "$d/files/bob-ca.crt" ] || k get secret bob-internal-ca-key-pair -n "$ns" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$d/files/bob-ca.crt" 2>/dev/null || true
  ok "secrets: $(python3 -I -c 'import json,sys;d=json.loads(sys.argv[1]);print(", ".join(f"{k} {len(v)}" for k,v in d.items()))' "$split")"

  # ---- 3. files from the bobctl bundle
  if [ -n "$bundle" ]; then
    local f; for f in config.yaml config-idp.yaml README.md; do [ -f "$bundle/$f" ] && cp "$bundle/$f" "$d/files/bundle-$f"; done
    grep -hE '^(version|appVersion):' "$bundle"/charts/ibm-bob/Chart.yaml > "$d/files/bundle-chart-version.txt" 2>/dev/null || true
  fi

  # ---- 4. databases
  section "3/5 databases"
  local scaled_gw=""
  if [ "$quiesce" = 1 ]; then
    scaled_gw=$(k get deploy bob-gateway -n "$ns" -o jsonpath='{.spec.replicas}')
    # The Bob operator would scale it back: pause it too, restore both on exit.
    trap 'k scale deploy ibm-bob-operator -n "'"$opns"'" --replicas=1 >/dev/null 2>&1; k scale deploy bob-gateway -n "'"$ns"'" --replicas='"${scaled_gw:-1}"' >/dev/null 2>&1' EXIT
    run k scale deploy ibm-bob-operator -n "$opns" --replicas=0
    run k scale deploy bob-gateway -n "$ns" --replicas=0
    wait_until 120 5 "gateway pods gone" bash -c "[ -z \"\$($K get pods -n $ns -l app=bob-gateway -o name 2>/dev/null)\" ]" || warn "gateway pods still terminating"
  fi
  local cl clusters dbmeta="[]"
  clusters=$(k get clusters.pg.ibm.com -n "$ns" -o jsonpath='{.items[*].metadata.name}')
  [ -n "$clusters" ] || die "no PostgreSQL clusters (clusters.pg.ibm.com) in $ns"
  for cl in $clusters; do
    pg_cluster_info "$ns" "$cl"
    pg_exec "$ns" "$cl" 'exec pg_dump -U "$PGU" -d "$PGD" -Fc --no-owner --no-acl' </dev/null > "$d/db/$cl.dump" \
      || die "pg_dump of $cl failed"
    pg_row_counts "$ns" "$cl" > "$d/db/$cl.rows.json" || die "row count of $cl failed"
    local tables rows pgver
    read -r tables rows < <(python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));print(len(d), sum(d.values()))' "$d/db/$cl.rows.json")
    pgver=$(pg_exec "$ns" "$cl" 'psql -U "$PGU" -d "$PGD" -Atq -c "show server_version"' </dev/null)
    dbmeta=$(python3 -I -c 'import json,sys;l=json.loads(sys.argv[1]);l.append(dict(cluster=sys.argv[2],database=sys.argv[3],owner=sys.argv[4],pod=sys.argv[5],tables=int(sys.argv[6]),rows=int(sys.argv[7]),server_version=sys.argv[8]));print(json.dumps(l))' \
             "$dbmeta" "$cl" "$PG_DB" "$PG_USER" "$PG_POD" "$tables" "$rows" "$pgver")
    ok "$cl ($PG_DB, PostgreSQL $pgver): $(du -h "$d/db/$cl.dump" | cut -f1), $tables tables, $rows rows"
  done
  if [ "$quiesce" = 1 ]; then
    run k scale deploy bob-gateway -n "$ns" --replicas="${scaled_gw:-1}"
    run k scale deploy ibm-bob-operator -n "$opns" --replicas=1
    trap - EXIT
  fi

  # ---- 5. manifest, archive, encryption, upload, retention
  section "4/5 manifest and archive"
  python3 -I - "$outdir/.$id.meta.json" <<PY
import json, sys
json.dump({
  "tool": "bob-br", "tool_version": "$BR_VERSION", "created": "$ts", "id": "$id",
  "source": {"server": "$server", "namespace": "$ns", "operator_namespace": "$opns", "bob_cr": "$bobcr",
             "bob_version": "$ver", "external_domain": "$domain", "openshift": bool($IS_OPENSHIFT)},
  "quiesced": bool($quiesce), "databases": json.loads('''$dbmeta'''),
  "model_namespaces": "${model_ns[*]+${model_ns[*]}}".split(),
}, open(sys.argv[1], "w"), indent=1)
PY
  python3 -I "$LIB/brhelper.py" manifest "$d" "$outdir/.$id.meta.json"; rm -f "$outdir/.$id.meta.json"
  python3 -I -c 'import json,sys;m=json.load(open(sys.argv[1]));m.pop("files");print(json.dumps(m,indent=1))' "$d/manifest.json" > "$outdir/$id.info.json"
  local arc="$outdir/$id.tar.gz"
  ( umask 077; tar -czf "$arc" -C "$outdir" "$id" )
  if [ -n "$pf" ]; then
    local enc; enc=$(encrypt_file "$arc" "$arc" "$pf"); rm -f "$arc"; arc=$enc
    ok "encrypted: $(basename "$arc")"
  else
    warn "archive is NOT encrypted and contains secrets (CA key, signing key, DB credentials) — use --passphrase-file"
  fi
  chmod 600 "$arc" "$outdir/$id.info.json"
  sha256 "$arc" > "$arc.sha256"
  [ "$keepdir" = 1 ] || rm -rf "$d"
  ok "archive: $arc ($(du -h "$arc" | cut -f1))"

  section "5/5 off-site copy and retention"
  if [ -n "$upload" ]; then
    case "$upload" in
      gs://*) need gcloud; run gcloud storage cp "$arc" "$arc.sha256" "$outdir/$id.info.json" "${upload%/}/";;
      s3://*) need aws; local f; for f in "$arc" "$arc.sha256" "$outdir/$id.info.json"; do run aws s3 cp "$f" "${upload%/}/"; done;;
      *) die "--upload supports gs:// and s3:// only";;
    esac
    ok "uploaded to $upload"
  else log "no --upload: the archive is only on this machine"; fi
  if [ -n "$keep" ]; then
    local old
    old=$(ls -1t "$outdir/$name"-2*Z.tar.gz* 2>/dev/null | grep -vE '\.sha256$' | tail -n +"$((keep + 1))" || true)
    for f in $old; do run rm -f "$f" "$f.sha256" "${f%%.tar.gz*}.info.json"; done
    [ -n "$old" ] && ok "retention: removed $(wc -w <<<"$old" | tr -d ' ') old archive(s), kept $keep"
  fi
  echo "$arc"
}

# ---------------------------------------------------------------------------------------------------------------
cmd_list() {
  local outdir=./backups
  while [ $# -gt 0 ]; do case "$1" in -o|--output-dir) outdir=$2; shift 2;; *) die "list: unknown option $1";; esac; done
  [ -d "$outdir" ] || die "no folder $outdir"
  printf '%-44s %-8s %-36s %-9s %s\n' ID BOB DOMAIN ENCRYPT DATABASES >&2
  local i
  for i in $(ls -1 "$outdir"/*.info.json 2>/dev/null | sort); do
    python3 -I - "$i" "$outdir" <<'PY'
import json, os, sys, glob
m = json.load(open(sys.argv[1])); s = m["source"]
arc = [a for a in glob.glob(os.path.join(sys.argv[2], m["id"] + ".tar.gz*")) if not a.endswith(".sha256")]
enc = "yes" if arc and arc[0].endswith((".gpg", ".enc")) else ("no" if arc else "missing")
dbs = ", ".join(f'{d["database"]}:{d["tables"]}t/{d["rows"]}r' for d in m["databases"])
print(f'{m["id"]:<44} {s["bob_version"]:<8} {s["external_domain"]:<36} {enc:<9} {dbs}')
PY
  done
}
