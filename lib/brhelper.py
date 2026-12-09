#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""bob-br helper: clean exported Kubernetes objects, secret categories, manifest, checks.

  brhelper.py clean                      stdin JSON (object or List) → List without server-side fields
  brhelper.py secrets-split <in> <dir>   split exported Secrets into identity / regenerated / other files
  brhelper.py manifest <dir> <meta.json> write <dir>/manifest.json (meta + sha256 of every file)
  brhelper.py checksums <dir>            verify files against manifest.json
  brhelper.py compare-counts <a> <b>     compare two {table: rows} JSON files
  brhelper.py model-config <helm.yaml>   print bob.modelGateway.modelConfig from Helm values (needs PyYAML or simple parse)
"""
import hashlib
import json
import os
import re
import sys

DROP_META = ("uid", "resourceVersion", "generation", "creationTimestamp", "managedFields", "selfLink")

# Secrets that make up the identity of a Bob instance. Restored on a new cluster so clients keep trusting the
# CA, tokens/API keys stay valid and the service keys match the databases.
IDENTITY_SECRETS = [
    "bob-internal-ca-key-pair",      # Bob Internal CA (cert-manager self-signed) — every client trusts it
    "bob-internal-ca-only",
    "bob-jwt-tls",                   # token signing
    "bob-admin-secret", "bob-authn-secret", "bob-gateway-secret", "bob-inference-secret",
    "bob-keycloak-initial-admin",    # matches the master-realm admin stored in the Keycloak DB
    "ibm-usage-metering-upload-token",
    "ibm-entitlement-key",           # image pull secret
]
# Recreated by the platform on a new cluster (cert-manager, PG operator, Redis operator, Helm).
REGENERATED_PATTERNS = [r"^bob(-keycloak)?-db-(app|ca|replication|server)$", r"-tls$", r"^bob-bundle-tls$",
                        r"^bob-admin-redis$", r"^ibm-usage-metering-instance$", r"^sh\.helm\.release\."]


def clean_obj(o, keep_owner=False):
    m = o.get("metadata", {})
    for k in DROP_META:
        m.pop(k, None)
    if not keep_owner:
        m.pop("ownerReferences", None)
    ann = m.get("annotations") or {}
    ann.pop("kubectl.kubernetes.io/last-applied-configuration", None)
    o.pop("status", None)
    return o


def items_of(d):
    return d.get("items", []) if d.get("kind", "").endswith("List") else [d]


def cmd_clean():
    d = json.load(sys.stdin)
    print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [clean_obj(o) for o in items_of(d)]}, indent=1))


def category(name):
    if name in IDENTITY_SECRETS:
        return "identity"
    if any(re.search(p, name) for p in REGENERATED_PATTERNS):
        return "regenerated"
    return "other"


def cmd_secrets_split(src, outdir):
    d = json.load(open(src))
    groups = {"identity": [], "regenerated": [], "other": []}
    for o in items_of(d):
        name = o["metadata"]["name"]
        if name.startswith("sh.helm.release."):
            continue
        groups[category(name)].append(clean_obj(o))
    for g, objs in groups.items():
        with open(os.path.join(outdir, f"{g}.json"), "w") as f:
            json.dump({"apiVersion": "v1", "kind": "List", "items": objs}, f, indent=1)
    print(json.dumps({g: sorted(o["metadata"]["name"] for o in objs) for g, objs in groups.items()}))


def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def walk(d):
    for root, _, files in os.walk(d):
        for fn in sorted(files):
            p = os.path.join(root, fn)
            rel = os.path.relpath(p, d)
            if rel != "manifest.json":
                yield rel, p


def cmd_manifest(d, metafile):
    meta = json.load(open(metafile))
    meta["files"] = {rel: {"sha256": sha256(p), "bytes": os.path.getsize(p)} for rel, p in walk(d)}
    with open(os.path.join(d, "manifest.json"), "w") as f:
        json.dump(meta, f, indent=1, sort_keys=True)


def cmd_checksums(d):
    m = json.load(open(os.path.join(d, "manifest.json")))
    bad = [rel for rel, info in m["files"].items()
           if not os.path.exists(os.path.join(d, rel)) or sha256(os.path.join(d, rel)) != info["sha256"]]
    extra = [rel for rel, _ in walk(d) if rel not in m["files"]]
    print(json.dumps({"files": len(m["files"]), "bad": bad, "extra": extra}))
    sys.exit(1 if bad else 0)


def cmd_compare_counts(a, b):
    x, y = json.load(open(a)), json.load(open(b))
    diff = {t: [x.get(t), y.get(t)] for t in sorted(set(x) | set(y)) if x.get(t) != y.get(t)}
    print(json.dumps({"tables": len(x), "rows": sum(v for v in x.values() if isinstance(v, int)), "diff": diff}))
    sys.exit(1 if diff else 0)


def cmd_model_config(path):
    text = open(path).read()
    try:
        import yaml  # noqa
        v = yaml.safe_load(text) or {}
        mc = ((v.get("bob") or {}).get("modelGateway") or {}).get("modelConfig")
        if mc:
            sys.stdout.write(mc)
        return
    except ImportError:
        pass
    # fallback: block scalar under "modelConfig: |"
    m = re.search(r"^(\s*)modelConfig:\s*\|[-+]?\s*\n((?:\1\s+.*\n|\s*\n)+)", text, re.M)
    if m:
        ind = len(m.group(1)) + 2
        sys.stdout.write("".join(l[ind:] if len(l) > ind else "\n" for l in m.group(2).splitlines(True)))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"clean": lambda: cmd_clean(), "secrets-split": lambda: cmd_secrets_split(*a),
     "manifest": lambda: cmd_manifest(*a), "checksums": lambda: cmd_checksums(*a),
     "compare-counts": lambda: cmd_compare_counts(*a), "model-config": lambda: cmd_model_config(*a)}[c]()
