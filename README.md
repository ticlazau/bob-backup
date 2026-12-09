# bob-br — backup and restore for IBM Bob On-Prem

`bob-br.sh` takes a complete, encrypted backup of an IBM Bob On-Prem instance, then restores it onto the same
cluster (rollback) or onto a new one (disaster recovery). It is a single shell tool with no agent in the cluster. It
works on OpenShift and on native Kubernetes, and uses your current `KUBECONFIG` context.

> **Independent tool.** Not an IBM product and not supported by IBM. Backup and verify are tested on a live system.
> The restore paths are tested without changing anything (dry run, SQL generation), but not yet with a real restore.
> See [Status](#status). Test a restore on your own systems before you rely on it.

---

## Contents

- [Why this tool exists](#why-this-tool-exists)
- [What a Bob instance is made of](#what-a-bob-instance-is-made-of)
- [Design principles](#design-principles)
- [Quick start](#quick-start)
- [What is backed up, and what is not](#what-is-backed-up-and-what-is-not)
- [How a backup works](#how-a-backup-works)
- [Restoring](#restoring)
- [Security](#security)
- [Commands](#commands)
- [Scheduling and off-site copies](#scheduling-and-off-site-copies)
- [Status](#status)
- [Limitations and open questions](#limitations-and-open-questions)
- [FAQ](#faq)
- [License](#license)

---

## Why this tool exists

IBM Bob On-Prem keeps everything that matters about its users in the cluster: who may log in, which teams they
belong to, their API keys, their budgets and how many Bobcoins they have spent. Losing it means more than an
outage. Every user needs a new login and a new API key, every client must trust a new certificate, and the usage
history is gone.

Bob 2.0.x has no backup or restore of its own:

- **`bobctl`**, the installer, can install, upgrade, configure login and TLS, and mirror images. It has no backup
  command.
- **The Bob CRD** has an undocumented `spec.postgresBackup` setting. When it is on, the operator looks for a
  ConfigMap labelled `bob.ibm.com/backup-config=true`. The format of that ConfigMap is not published, and the
  operator's log shows it writes to volumes inside the same cluster. That helps a rollback but not disaster recovery.
- **Generic Kubernetes backup** (OADP/Velero, storage snapshots) copies volumes and objects. It doesn't know that
  Bob's databases must be paused and restored together, that some secrets are Bob's identity while others get
  recreated, or that the restored cluster needs the same external domain.

We needed two things for our own installations, both on one Google Cloud GPU VM with Single Node OpenShift:

1. **Operations:** back up every night, and go back to yesterday after a bad change, without reinstalling.
2. **Disaster recovery:** rebuild Bob on another, similar cluster after the original is lost, so users keep their
   logins, API keys and history, and clients keep trusting the same certificate.

`bob-br` is the tool we built for that. It grew out of a one-off backup script after we explored how Bob stores its
state.

## What a Bob instance is made of

We looked at a running Bob 2.0.2 (read-only) to find what makes an instance *that* instance:

| Piece | Where it lives | If it is lost |
|---|---|---|
| Bob database (`bob`) | PostgreSQL cluster `bob-db` (IBM PG operator, CloudNativePG-based) | users, teams, API keys, budgets, usage history: gone |
| Keycloak database (`app`) | PostgreSQL cluster `bob-keycloak-db` | every login and password, LDAP/SSO settings: gone |
| Internal certificate authority | Secret `bob-internal-ca-key-pair` | every IDE, Bob shell and script must import a new CA |
| Token-signing key | Secret `bob-jwt-tls` | issued tokens, and probably API keys, stop working |
| Service keys | Secrets `bob-{admin,authn,gateway,inference}-secret` | services no longer match what the databases expect |
| External domain | Bob CR, immutable after install | URLs change and certificates no longer match |
| Model-gateway config | Helm values / operator config | no model routing until it is rebuilt by hand |
| Redis | in-memory, 3 replicas | caches, rate limits and probably current-period budget counters |

Two operators manage the workloads: the **Bob operator** owns the Bob deployments, and the **RHBK operator** owns
Keycloak. A consistent restore therefore has to pause both operators first. Otherwise they bring the pods back
while the databases are being replaced.

## Design principles

- **Know the application.** Back up what makes Bob *that* Bob (data and identity). Leave what the platform
  recreates (operators, CRDs, issued certificates, DB credentials) to the platform.
- **Read-only by default.** A backup changes nothing in the cluster. `--quiesce`, which pauses the gateway for a
  consistent point, is the only exception, and you have to ask for it.
- **Safe restores:**
  - a safety backup is taken before anything changes
  - each database is restored in **one transaction**, so it either fully succeeds or stays as it was
  - paused workloads are always scaled back, even after an error
- **Prove it.** Every archive carries SHA-256 checksums and the exact row count of every table. `verify` checks
  them, and a restore is only reported as done when the row counts match the backup.
- **Secrets stay secret.** The archive is encrypted. Passwords never appear on a command line: they reach
  `pg_dump`/`pg_restore` over stdin. No secret is printed or logged.
- **No moving parts in the cluster.** Nothing is installed: no CronJob, no image, no agent. Only `oc`/`kubectl`,
  `python3`, `tar` and `gpg` on an admin machine.
- **Refuse what is unsafe.** It won't restore into a different Bob version or domain, and it won't run a
  new-cluster restore over an existing Bob.

## Quick start

```bash
export KUBECONFIG=/path/to/kubeconfig            # cluster-admin on the cluster that runs Bob
( umask 077; openssl rand -base64 32 > ~/.bob-backup-passphrase )   # keep a copy in your password manager!

# back up (≈ 20 s for a fresh instance)
./bob-br.sh backup -n ibm-bob --bundle-dir ~/ibm-bob-install-<ver> \
  --passphrase-file ~/.bob-backup-passphrase -o ./backups

# see what you have, and prove the latest archive is good
./bob-br.sh list -o ./backups
./bob-br.sh verify ./backups/<id>.tar.gz.gpg --passphrase-file ~/.bob-backup-passphrase --online

# see exactly what a rollback would do, without doing it
./bob-br.sh --dry-run restore ./backups/<id>.tar.gz.gpg --mode rollback --passphrase-file ~/.bob-backup-passphrase
```

Requirements:
- bash ≥ 4 (macOS: `brew install bash`), `oc` or `kubectl`, `python3`, `tar`
- `gpg` for encryption (falls back to `openssl`)
- `helm` to capture the model-gateway configuration
- `gcloud` or `aws` only for `--upload`

## What is backed up, and what is not

| Part | Content | How |
|---|---|---|
| **Bob database** (`bob-db` → `bob`) | users and roles, teams, subscriptions, **API keys**, budgets and limits, Bobcoin usage history (monthly partitions), login domains, IdP routing, add-ons | `pg_dump -Fc` in the DB pod |
| **Keycloak database** (`bob-keycloak-db` → `app`) | realm `bob` (logins, password hashes, groups, LDAP federation, SSO identity providers you added) and realm `master` | `pg_dump -Fc` |
| **Identity secrets** | `bob-internal-ca-key-pair`, `bob-internal-ca-only`, `bob-jwt-tls`, `bob-{admin,authn,gateway,inference}-secret`, `bob-keycloak-initial-admin`, `ibm-usage-metering-upload-token`, `ibm-entitlement-key` | `secrets/identity.json` |
| Recreated secrets | DB credentials, issued TLS certificates, Redis password | `secrets/regenerated.json`, reference only |
| **Configuration** | Bob CR, BobIdp, PG clusters, Keycloak CR, ConfigMaps, Ingresses, Routes, Services, cert-manager Certificates/Issuers, operator Deployments, router `IngressController` (OpenShift), Helm values, **model-gateway config** | objects exported with server-side fields removed |
| bobctl inputs (`--bundle-dir`) | `config.yaml`, `config-idp.yaml`, chart version | file copy |
| Model serving (`--with-model NS`) | InferenceServices, ServingRuntimes, PVC specs | object export |
| Proof | exact row count of every table, SHA-256 of every file, versions, domain, PostgreSQL version | `manifest.json` |

**Not backed up, on purpose:**
- **Redis:** caches and rate limits. See [Limitations](#limitations-and-open-questions) for budget counters.
- Operators, pods, CRDs and images: `bobctl` and the registries provide them.
- **Model weights** (hundreds of GB): re-download them, or snapshot the volume with your storage tools.
- RAG/OpenSearch indexes and Z Understand data: not supported yet.

## How a backup works

```
 discover ─► objects ─► secrets ─► databases ─► manifest ─► archive ─► encrypt ─► upload / retention
   Bob CR,     k8s/      split by    pg_dump +     sha256 +     tar.gz     gpg        gs:// or s3://,
   version,              restore     exact row     versions,                AES256     keep newest N
   domain,               role        counts        domain
   operators
```

1. **Discover:** finds the Bob CR, its version and external domain, and the operator namespace (the one whose
   `ibm-bob-operator` watches your namespace).
2. **Objects:** exports the configuration objects, without server-side fields (UIDs, resource versions, status,
   owner references), so they can be applied on another cluster.
3. **Secrets:** exports every secret of the namespace and splits them into *identity* (carried to a new cluster),
   *regenerated* (kept for reference) and *other*.
4. **Databases:** for every PostgreSQL cluster in the namespace, runs `pg_dump` in the primary pod as the database
   owner (password over stdin) and counts the rows of every table.
5. **Manifest, archive, encryption:** writes `manifest.json` with checksums and metadata, packs everything, encrypts
   it and writes a checksum and a non-secret `info.json` next to it.

Archive layout:

```
<cluster>-<ns>-<UTC>.tar.gz.gpg          encrypted archive (.enc when openssl is used)
<cluster>-<ns>-<UTC>.tar.gz.gpg.sha256   checksum of the archive
<cluster>-<ns>-<UTC>.info.json           non-secret summary (used by `list`)
  inside: manifest.json  k8s/  secrets/{identity,regenerated,other}.json  db/<cluster>.dump  db/<cluster>.rows.json  files/
```

## Restoring

### Rollback: same cluster, go back in time

For "something went wrong, take us back to last night".

1. **Guards:** the target must run the same Bob version and the same external domain as the backup.
2. **Safety backup:** the current state is backed up first, so the rollback itself can be undone.
   `--no-safety-backup` skips it.
3. **Pause:** `ibm-bob-operator` and `rhbk-operator` are scaled to 0, then every Deployment/StatefulSet owned by Bob
   or Keycloak. The replica counts are recorded, and resumed on exit even after an error.
4. **Restore:** each database is replaced in a single transaction, as its owner (`pg_restore --clean --if-exists
   --single-transaction`). Extensions such as `citext` belong to the database's superuser and are left in place. If
   any statement fails, the database is unchanged.
5. **Identity:** with `--with-secrets`, the identity secrets are put back too. Otherwise the tool only reports whether
   they differ.
6. **Resume and prove:**
   - everything is scaled back
   - every table's row count must equal the backup's
   - the Bob CR must become `Available`
   - the CA fingerprint is compared with the backup's

Bob is unavailable for a few minutes while it is paused.

### New cluster: disaster recovery (EXPERIMENTAL)

For "the cluster is gone, rebuild Bob somewhere else". The target needs:
- an empty cluster with cert-manager and the storage classes named in the backed-up `config.yaml`
- **the same base domain**: Bob's external domain can't change after install, and certificates and clients depend
  on it
- the bobctl bundle of **the same Bob version** (`--bundle-dir`), and `--accept-license`

Steps:
1. Take `config.yaml` and `config-idp.yaml` from the backup. The bundle's own copies are kept as `*.bak-<UTC>`.
2. Run `bobctl generate-cluster-resources` and apply the result.
3. Create the **identity secrets before the install**, so the new Bob keeps the old CA and signing key.
4. Run `bobctl install` with the backed-up model-gateway config. After install, the tool checks whether the operator
   kept the identity secrets. If it replaced them, the backup's are applied again before the pods restart.
5. Pause Bob, restore both databases, resume.
6. Run `configure-idp` and the router timeout setting. Then the same checks as for rollback.

Then point DNS at the new cluster, apply the model-serving objects from `k8s/model-*.json` once the weights are in
place, and run your own end-to-end tests.

## Security

- **The archive is sensitive.** It contains the CA private key, the token-signing key, service keys and database
  credentials. Anyone who has the archive and the passphrase can impersonate your Bob.
- **Always encrypt** with `--passphrase-file`:
  - gpg with AES256 and an integrity check; openssl AES-256-CBC with PBKDF2 when gpg is missing
  - without it the tool warns, and the archive is protected only by its file mode (600)
- **Keep the passphrase away from the archives,** e.g. in a password manager or a secret store. If you lose it, the
  backups can't be opened.
- **Nothing secret on the command line:** database passwords go to `pg_dump`/`pg_restore` over stdin, and nothing
  secret is printed or written to the log.
- **Off-site copies** (`--upload`) inherit the bucket's access control. Use a private bucket with uniform access and
  a retention policy.

## Commands

```
bob-br.sh [--dry-run] [--yes] [--log FILE] <command> [options]        # every command has --help

backup   -n NS                    Bob instance namespace (default ibm-bob)
         --operator-namespace NS  default: detected
         -o DIR / --name PREFIX   output folder / archive name prefix
         --bundle-dir DIR         also keep bobctl config.yaml, config-idp.yaml, chart version
         --with-model NS          also export model-serving objects of NS (repeatable)
         --quiesce                pause bob-gateway during the dumps (consistent point, short outage)
         --passphrase-file F      encrypt (strongly recommended)
         --upload gs://…|s3://…   off-site copy
         --keep N                 keep only the newest N local archives
         --keep-dir               also keep the unpacked folder

list     -o DIR

verify   <archive> --passphrase-file F [--online [-n NS]]
         archive checksum, every file against the manifest, identity secrets and gateway config present,
         dumps readable; --online streams each dump through pg_restore in the live DB pod (read-only)

restore  <archive> --mode rollback|new-cluster --passphrase-file F [-n NS] [--with-secrets]
         [--bundle-dir DIR --accept-license] [--no-safety-backup] [--safety-dir DIR]
```

`--dry-run` prints every change a command would make and makes none. Use it before every real restore.

## Scheduling and off-site copies

Daily at 02:00 from an admin machine, keeping 14 archives, with a copy in a bucket:

```cron
0 2 * * * KUBECONFIG=/path/kubeconfig /path/bob-br.sh --log /var/log/bob-br.log backup -n ibm-bob \
  --bundle-dir /path/bundle --passphrase-file /path/passphrase -o /backups --keep 14 --upload gs://my-bucket/bob
```

Run `verify` on the latest archive regularly. A backup you have never checked is only a hope.

## Status

Version 1.0.0, tested on 2026-12-09 against Bob 2.0.2 (app 2.0.2-7) on OpenShift 4.20.48 Single Node, Google Cloud,
PostgreSQL 18.7, on the live system (backup and verify only read from the cluster).

| Test | Result |
|---|---|
| Encrypted backup, with bundle files and model objects | ✅ 21 s, 464 KB; `bob` 76 tables, `app` 90 tables; 10 identity and 15 recreated secrets |
| `verify --online` | ✅ archive checksum, 28 file checksums, dumps read in full, table counts match |
| Wrong passphrase | ✅ refused |
| `restore --mode rollback --dry-run` | ✅ guards pass; plan pauses 2 operators, 8 Deployments and Keycloak, then brings them back |
| Restore SQL, written to a file instead of the database | ✅ one transaction, runs as `bob`, 82 tables dropped and recreated, 76 data loads, no extension statements |
| `restore --mode new-cluster` guards | ✅ refuses an existing Bob, a missing bundle, a bundle of another Bob version |
| **Real rollback restore** | ⏳ not yet: it interrupts the running system |
| **Real new-cluster restore** | ⏳ not yet: needs a second cluster |

Lessons from building it, now handled in the code:
- **Partitioned tables:** Bob splits its usage and spend tables by month. The parents hold no rows, so the row
  counts use only plain tables and partitions. Otherwise rows are counted twice and don't match the dump.
- **No libxml:** the PostgreSQL build has none, so the counts use `psql \gexec` instead of `query_to_xml`.
- **Extensions:** `citext` is owned by the bootstrap superuser. A `pg_restore --clean` as the database owner would
  fail on it, so extension entries are left out of the restore list.
- **Streaming over `oc exec`:** long output streamed back through `oc exec -i` can be cut off when stdin closes, so
  checks count inside the pod and only send a number back.

## Limitations and open questions

- **New-cluster restore is unproven.** The main unknown is whether the Bob operator keeps identity secrets that
  already exist when it installs. The tool checks this and re-applies them if needed, but only a restore drill can
  confirm the result: same CA, valid API keys, working logins.
- **Redis is not restored.** Current-period budget counters seem to live in Redis. After a restore, a user's usage
  for the running period may start from zero, while the history in the database is correct.
- **Consistency across the two databases.** They are dumped one after the other, seconds apart. Each dump is
  consistent on its own. For a strict common point in time, use `--quiesce` (short gateway outage).
- **Same version, same domain only.** Restoring into another Bob version or another external domain is refused. Use
  `bobctl upgrade` after a restore, not before.
- **Not covered:** RAG/OpenSearch, Z Understand, model weights, cluster-level settings outside Bob (except the router
  timeout).
- **Size.** It's designed for Bob's small databases (MB range). Every backup is a full logical dump; there is no
  point-in-time recovery between backups.

## FAQ

**Why not just snapshot the volumes?** Snapshots are a good extra layer for the same cluster, and we use cloud disk
snapshots too. But a snapshot taken while Bob runs is only crash-consistent, it is tied to that storage system, and
it doesn't separate Bob's identity from what the platform recreates. A logical backup can be checked, read
anywhere, and restored onto a different cluster.

**Why not OADP/Velero?** It's a fine general tool. It would still need Bob-specific hooks: pausing both operators,
restoring the databases in the right order, keeping the identity secrets, checking the domain. `bob-br` is those
hooks, plus checks that the restore worked.

**Does a backup affect users?** No. It reads from the cluster and runs `pg_dump`, which doesn't block Bob. It takes
about 20 s. Only `--quiesce` pauses the gateway.

**Can I restore just one user or one table?** Not with the tool. The archive has standard `pg_dump` custom-format
files, so a DBA can use `pg_restore -t <table>` by hand.

**Where should the passphrase live?** In a password manager or a secret store, not next to the archives.

## License

MIT, see [LICENSE](LICENSE).
