# CircleCI Server: Postgres 12/14 → 18 upgrade script

NOTE: This script is intended only for CircleCI Server 4.10 and later (including 5.0). PostgreSQL 18 is **not** supported on Server 4.9. The script refuses to run against Server < 4.10 (it reads the `helm.sh/chart` label); if that label is missing, `--skip-version-check` overrides the check. If you are on 4.9, upgrade Server first.

`upgrade-postgres-to-18.sh` automates the on-disk PostgreSQL major-version upgrade inside your CircleCI Server installation. It upgrades a **PostgreSQL 12 or PostgreSQL 14** cluster **straight to PostgreSQL 18** in a single `pg_upgrade` step — customers on PG 12 should not go via PG 14. The script renders and applies a one-shot Kubernetes Job that runs `pg_upgrade --link` against your existing Postgres PVC, reindexes collation-dependent indexes, updates extensions, then prints the helm values block to update and the `helm upgrade` command to run.

> `--pg18-tag` currently has no default pinned in the script. Until a default is pinned you must pass it explicitly: `-t <tag>`. The examples below omit it for readability.

The full upgrade procedure — including platform-specific guidance on snapshots, rollback, and recovery — is documented separately at **docs.circleci.com** (CircleCI Server upgrade guide, "Upgrade PostgreSQL to 18"). This README focuses on operating the script and the end-to-end flow at a high level.

## What the script does

- Discovers your PVC name, postgres password secret, the source major version (12 or 14), and the source-cluster encoding/locale. Every value except the source version is overridable.
- Refuses to run on Server versions older than 4.10, on a source cluster that is not PG 12 or 14, and on a cluster that is already on PG 18.
- Refuses to run if the namespace enforces Pod Security `restricted`.
- Verifies that your application-layer deployments and StatefulSets (`layer=application`) are scaled to 0 before doing anything.
- **Suspends application-layer CronJobs** (`layer=application`, for example the insights-service crons and `partman-maintenance` where it exists) that aren't already suspended, and prints the commands to resume them. `helm upgrade` does not reliably clear `suspend`, so resuming is a manual step.
- If the postgres StatefulSet is running, captures version/encoding/locale from the live cluster and **scales postgres to 0** automatically, then waits for the underlying volume to detach.
- If postgres is already at 0, scales it back to 1 briefly to read the version and locale from the live cluster, then returns it to 0. This bounce happens even if you passed all three `--initdb-*` flags, because the source version is always needed. If postgres won't come back up the script hard-fails with a remediation message.
- Renders the upgrade Job manifest, applies it, and streams the Job's logs.
- Verifies completion by waiting for the Job's `Complete` condition.
- On success, prints the helm values block to paste into your CircleCI Server values file, the `helm upgrade` command, and the remaining manual steps.

### What happens inside the Job

The Job runs eight stages:

1. **Verify the source cluster.** Checks `PG_VERSION` is 12 or 14 and matches what the live cluster reported. Refuses to continue if it finds leftovers from a prior run: `data-<old>`, `data-18`, `data-<old>.preupgrade`, or `upgrade-logs-18`. It warns (but continues) if it finds a `data-12.preupgrade` left over from an earlier 12 → 14 upgrade.
2. **Stage directories and configs.** Moves `data` to `data-<old>` and creates `data-18` and `upgrade-logs-18`.
3. **`initdb` the new PG 18 cluster** with the source encoding and locale. Data checksums are matched to the source cluster (PG 18 enables them by default; `pg_upgrade` requires both clusters to agree).
4. **`pg_upgrade --link --jobs=4`.**
5. **Start a temporary PG 18 server** (unix socket only).
6. **Reindex.** The PG 12/14 images are Debian 11 (glibc 2.31) and the PG 18 image is Debian 12 (glibc 2.36). Text sort order changed between those glibc versions, and postgres does **not** warn about it after `pg_upgrade`, so indexes whose ordering depends on a libc collation could silently return wrong results or miss rows. The Job rebuilds them. See [Reindex mode and timing](#reindex-mode-and-timing).
7. **Update extensions.** Runs `ALTER EXTENSION ... UPDATE` for every extension, in every database, that has a newer version available. This covers `pg_partman` and `citext`; `pg_upgrade`'s own `update_extensions.sql` misses `pg_partman`.
8. **Swap directories.** Moves `data-18` into `data` and keeps the old cluster at `/bitnami/postgresql/data-<old>.preupgrade`.

### Reindex mode and timing

| Mode | Behavior |
|---|---|
| `--reindex-mode text` (default) | Rebuilds only indexes that depend on a non-`C`/`POSIX` collation. |
| `--reindex-mode full` | Rebuilds every index (`reindexdb --all --jobs 4`). Slower, most thorough. |

Rough guidance, from emulated tests on small hardware: `text` mode takes roughly 30 seconds per GB of text index, and `full` mode roughly 50 seconds per GB. Your numbers will differ with storage and CPU. Treat these as order-of-magnitude figures, and plan a maintenance window accordingly.

## What the script does NOT do

- **It does not take backups.** Snapshotting the PVC or pre-provisioning a PVC clone is your responsibility and platform-specific (CSI VolumeSnapshot, your cloud provider's snapshot CLI, Velero, etc.). The script assumes you have a known-good restore path before you invoke it.
- **It does not scale your application layer.** You scale `layer=application` deployments and StatefulSets to 0 before invoking the script. The script verifies this and refuses to proceed otherwise. (It does scale the postgres StatefulSet itself, and suspends application CronJobs — see above.)
- **It does not run `helm upgrade`.** That step is yours — the script tells you exactly what to run. The `helm upgrade` afterward restores replicas to their correct counts for both postgres and your application layer.
- **It does not rebuild statistics or clean up.** Running `vacuumdb`, resuming CronJobs, and deleting the old data directory are manual steps printed at the end.

## End-to-end upgrade procedure

1. **Pre-flight.**
   - Confirm your CircleCI Server version is 4.10 or later.
   - Confirm your cluster can pull the target `server-postgres` PG 18 image and the `server-postgres-upgrade:18` image. By default the script pulls from CircleCI's ACR (`cciserver.azurecr.io`); use `--dockerhub` if you pull from Docker Hub.
   - Decide on a rollback strategy: a point-in-time snapshot of the postgres PVC, or a pre-provisioned PVC clone, or both. *How* you take either depends on your platform — see the detailed upgrade guide on docs.circleci.com.
   - Check the extensions installed in **every** database. The PG 18 image must provide each of them. In `psql`, run `\dx` in each database, or:
     ```
     PGP=$(kubectl -n <ns> get secret <secret-name> \
       -o jsonpath='{.data.postgres-password}' | base64 -d)
     for db in $(kubectl -n <ns> exec postgresql-0 -- env PGPASSWORD="$PGP" \
         psql -U postgres -tAc \
         "SELECT datname FROM pg_database WHERE datistemplate=false"); do
       echo "=== $db ==="
       kubectl -n <ns> exec postgresql-0 -- env PGPASSWORD="$PGP" \
         psql -U postgres -d "$db" -c "SELECT extname, extversion FROM pg_extension"
     done
     ```
   - Source-cluster version, encoding and locale: in the standard flow, the script captures these for you from the live cluster. You don't need to query manually. If you'd like to verify the locale ahead of time:
     ```
     kubectl -n <ns> exec postgresql-0 -- env PGPASSWORD="$PGP" \
       psql -U postgres -tAc \
       "SELECT pg_encoding_to_char(encoding), datcollate, datctype \
        FROM pg_database WHERE datname='template1'"
     ```
     A locale or encoding mismatch causes `pg_upgrade` to abort partway through its consistency checks with an error naming the offending database and value. Override with `--initdb-encoding`, `--initdb-lc-collate` and `--initdb-lc-ctype` if needed.
   - Plan a maintenance window. Total downtime depends on your database size, storage performance, the number of databases and extensions, the reindex mode (see [Reindex mode and timing](#reindex-mode-and-timing)), and post-upgrade statistics time.

2. **Take a backup.** Snapshot the PVC, or pre-provision a clone PVC, or both. The remaining steps assume you can restore from one of these if anything goes wrong.

3. **Quiesce the application layer.** Scale your application deployments and StatefulSets to 0. Leave the postgres StatefulSet alone — the script will scale it down itself after capturing the live cluster's version and locale:
   ```
   kubectl -n <ns> scale deploy -l layer=application --replicas=0
   kubectl -n <ns> scale sts -l layer=application --replicas=0
   ```
   The script refuses to proceed if any `layer=application` deployment or StatefulSet still has replicas > 0.

4. **Run the upgrade.** With the application layer quiesced:
   ```
   ./upgrade-postgres-to-18.sh -n <namespace>
   ```
   See [Flags](#flags) for overrides. The script will:
   - Check the Server version, Pod Security label, and application layer.
   - Query the live postgres pod for version/encoding/locale.
   - Show one consolidated list of planned actions and ask for a single confirmation.
   - Suspend application CronJobs, scale the postgres StatefulSet to 0, and wait for the underlying volume to detach (the cloud-side detach round-trip typically takes 30–90 seconds).
   - Apply the upgrade Job and stream its logs.
   - Exit 0 once the Job completes and the new PG 18 cluster is in place at `/bitnami/postgresql/data`.

5. **Update your helm values.** On success, the script prints the `postgresql.image` registry/repository/tag to set in your CircleCI Server values file. For the default (ACR) run:

   ```yaml
   postgresql:
     image:
       registry: cciserver.azurecr.io
       repository: server-postgres
       tag: <pg18-tag>
   ```

   If you ran the script with `--dockerhub`, the printed registry is `docker.io` and the repository is `circleci/server-postgres`.

6. **Roll forward.** Run `helm upgrade` against your CircleCI Server release. This deploys the new postgres image and restores correct replica counts for postgres and your application workloads — you don't need a separate scale-up:
   ```
   helm upgrade circleci-server \
     oci://cciserver.azurecr.io/circleci-server \
     --version <server-version> \
     -f <path-to-your-values-file>
   ```
   The new postgres pod mounts the upgraded data directory and starts on PG 18. If `helm upgrade` didn't scale the application layer back up, the script's output includes the commands to do so.

7. **Validate and rebuild statistics.**
   ```
   PGP=$(kubectl -n <ns> get secret <secret-name> \
     -o jsonpath='{.data.postgres-password}' | base64 -d)
   kubectl -n <ns> exec -it postgresql-0 -- \
     env PGPASSWORD="$PGP" psql -U postgres -c 'SELECT version();'
   kubectl -n <ns> exec -it postgresql-0 -- \
     env PGPASSWORD="$PGP" vacuumdb -U postgres --all --analyze-in-stages --missing-stats-only
   kubectl -n <ns> exec -it postgresql-0 -- \
     env PGPASSWORD="$PGP" vacuumdb -U postgres --all --analyze-only
   ```
   PG 18 carries most optimizer statistics across `pg_upgrade`, so the first `vacuumdb` only fills in what is missing and the second refreshes everything. Run them once the application layer is back up.

   We also recommend an explicit index integrity check with `amcheck`. In **each** database (`conductor_production`, `insights`, and so on), run:
   ```sql
   CREATE EXTENSION IF NOT EXISTS amcheck;

   SELECT bt_index_check(c.oid, true)
   FROM pg_index i
   JOIN pg_class c ON c.oid = i.indexrelid
   JOIN pg_am am ON am.oid = c.relam
   JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE am.amname = 'btree'
     AND c.relkind = 'i'  -- skip partitioned (parent) indexes
     AND i.indisvalid
     AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast');
   ```
   For example, with `psql -d circle` inside the postgres pod. The query raises an error naming the first corrupt index it finds; if it returns rows without error, the btree indexes are consistent. Leaving the `amcheck` extension installed is harmless; `DROP EXTENSION amcheck;` removes it.

   Smoke-test your CircleCI install (log in, trigger a workflow) and watch the postgres logs for any startup warnings.

8. **Resume CronJobs.** The script printed one `kubectl patch cronjob` command for each CronJob it suspended. Run them once postgres is healthy:
   ```
   kubectl -n <ns> patch cronjob <name> -p '{"spec":{"suspend":false}}'
   ```
   List what is still suspended with:
   ```
   kubectl -n <ns> get cronjob -l layer=application
   ```

9. **Clean up.** After at least 24 hours of healthy operation on PG 18 (the upgrade Job auto-deletes 24h after completion via `ttlSecondsAfterFinished`, so no manual Job deletion is needed):
   - Remove the old data directory kept by the script, and any `data-12.preupgrade` left over from an earlier 12 → 14 upgrade:
     ```
     kubectl -n <ns> exec -it postgresql-0 -- \
       rm -rf /bitnami/postgresql/data-<old version>.preupgrade
     kubectl -n <ns> exec -it postgresql-0 -- \
       rm -rf /bitnami/postgresql/data-12.preupgrade
     ```
   - Delete your snapshot or pre-provisioned clone PVC if you no longer need them.

## Quick start

```bash
# Standard install: everything auto-discovered, ACR by default.
# (Until a default PG 18 tag is pinned in the script, also pass -t <tag>.)
./upgrade-postgres-to-18.sh -n circleci-server

# Pull server-postgres from Docker Hub instead of ACR
./upgrade-postgres-to-18.sh -n circleci-server --dockerhub

# Rebuild every index, not just collation-dependent ones
./upgrade-postgres-to-18.sh -n circleci-server --reindex-mode full

# Preview the rendered Job manifest without applying
./upgrade-postgres-to-18.sh -n circleci-server --dry-run

# Use a custom image pull secret (instead of the default 'regcred')
./upgrade-postgres-to-18.sh -n circleci-server --image-pull-secret my-acr-secret

# Omit imagePullSecrets entirely (cluster-wide pull credentials already configured)
./upgrade-postgres-to-18.sh -n circleci-server --image-pull-secret ""

# Fully explicit, no confirmation prompts
./upgrade-postgres-to-18.sh -n circleci-server \
  --pvc-name data-postgresql-0 --secret-name postgresql \
  --initdb-lc-collate en_US.UTF-8 --initdb-lc-ctype en_US.UTF-8 \
  -y
```

## Flags

| Flag | Default | Purpose |
|---|---|---|
| `-n, --namespace NS` | *(required)* | Namespace where your postgres StatefulSet runs. |
| `-t, --pg18-tag TAG` | the tag pinned in the script | server-postgres PG 18 image tag to upgrade to. See the note at the top of this README: until a default is pinned, you must pass it. |
| `--reindex-mode MODE` | `text` | Index rebuild after `pg_upgrade`: `text` rebuilds only indexes that depend on a non-C collation; `full` rebuilds every index (slower, most thorough). |
| `--job-timeout DURATION` | `120m` | How long to wait for the Job to complete. Format: number plus `s`, `m` or `h`. Raise this for large databases. |
| `--pvc-name NAME` | auto-discovered | Source PVC. Defaults to whatever has `app.kubernetes.io/name=postgresql` in your namespace. |
| `--secret-name NAME` | auto-discovered | Secret holding the postgres superuser password. |
| `--secret-key KEY` | `postgres-password` | Key within that secret. |
| `--initdb-encoding ENC` | discovered | New cluster encoding. |
| `--initdb-lc-collate LOC` | discovered | New cluster `LC_COLLATE`. Must match source. |
| `--initdb-lc-ctype LOC` | discovered | New cluster `LC_CTYPE`. Must match source. |
| `--dockerhub` | off | Pull both the `server-postgres` image (`circleci/server-postgres`) and the upgrade Job image (`circleci/server-postgres-upgrade:18`) from Docker Hub instead of ACR. |
| `--acr-path PATH` | `cciserver.azurecr.io/server-postgres` | Override the ACR repository path. |
| `--upgrade-job-image IMG` | `cciserver.azurecr.io/server-postgres-upgrade:18` (ACR), or `circleci/server-postgres-upgrade:18` with `--dockerhub` | Image used by the upgrade Job itself. It contains the PG 12, 14 and 18 binaries; the Job picks the old binaries from the data directory's `PG_VERSION`. |
| `--image-pull-secret NAME` | `regcred` | `imagePullSecrets` entry added to the upgrade Job pod spec. Pass an empty string (`--image-pull-secret ""`) to omit `imagePullSecrets` entirely (e.g. if your cluster already has cluster-wide pull credentials). |
| `--skip-version-check` | off | Don't refuse to run when the Server version can't be determined from the `helm.sh/chart` label. Does not bypass the check when the version is detected and older than 4.10. |
| `-y, --yes` | off | Skip confirmation prompts. |
| `--dry-run` | off | Render the Job manifest and exit without applying. |
| `-h, --help` | — | Show usage. |

## Prerequisites

- `kubectl` configured for the target cluster (verify with `kubectl config current-context`).
- CircleCI Server 4.10 or later (4.10, 5.0 and later). PG 18 does not run on Server 4.9.
- A standard CircleCI Server internal installation of `postgresql`, currently on PG 12 or PG 14.
- A snapshot or PVC clone of the postgres PVC.
- Network reachability from your cluster to the registry hosting the PG 18 `server-postgres` image (ACR by default), with pull credentials available. The script adds `imagePullSecrets: [{name: regcred}]` to the upgrade Job by default; use `--image-pull-secret` to specify a different secret name, or `--image-pull-secret ""` to omit it if your cluster has cluster-wide pull credentials.
- Network reachability from your cluster to the registry hosting the upgrade Job image — by default `cciserver.azurecr.io/server-postgres-upgrade:18` from ACR, or `circleci/server-postgres-upgrade:18` from Docker Hub with `--dockerhub`. If your cluster can't reach either, mirror that image to your own registry and pass it via `--upgrade-job-image`.
- Your application-layer workloads (`layer=application`, Deployments and StatefulSets) scaled to 0 before invocation — the script verifies this and refuses to proceed otherwise. The postgres StatefulSet does *not* need to be scaled in advance; the script handles that.
- The target namespace does not enforce Pod Security `restricted` admission. The Job needs to run as root (UID 0) for a chown step that bridges the upgrade image's UID 999 and the chart's UID 1001. If your namespace has `pod-security.kubernetes.io/enforce=restricted`, the script will fail pre-flight with a remediation message (temporarily relax the label to `baseline`, run the upgrade, restore).
- Every extension in use is available in the PG 18 image (checked per database during pre-flight).

## Auto-discovery behavior

The script reads the cluster to fill in placeholder values, so a typical invocation needs only `--namespace` (plus `--pg18-tag` until a default is pinned).

- **PVC name and secret name** are looked up via the `app.kubernetes.io/name=postgresql` label. If more than one match is found the script stops and asks you to pass `--pvc-name` / `--secret-name`.
- **Source major version, encoding and locale** are queried from the live postgres pod's `template1` catalog when the script starts. Discovery happens *before* the script scales postgres down, so it succeeds in the standard flow. If postgres is already at 0 when the script starts (e.g. you scaled it down yourself), the script briefly scales it back to 1 just to read them, then returns it to 0. If postgres won't come back up within 5 minutes, or `psql` against `template1` fails, the script hard-fails with a remediation message; re-run after fixing postgres. Explicit `--initdb-*` flags win over discovered values.
- **Server version** is read from the `helm.sh/chart: circleci-server-<version>` label on the `layer=application` workloads.
- **CronJobs to suspend** are the `layer=application` CronJobs that aren't already suspended.

## Image source defaults

- **server-postgres image** defaults to `cciserver.azurecr.io/server-postgres:<tag>` from CircleCI's ACR. Use `--dockerhub` to pull `circleci/server-postgres:<tag>` from Docker Hub instead, or `--acr-path` to override the ACR path.
- **Upgrade utility image** defaults to `cciserver.azurecr.io/server-postgres-upgrade:18` from CircleCI's ACR. Use `--dockerhub` to pull `circleci/server-postgres-upgrade:18` from Docker Hub instead, or `--upgrade-job-image` to point at any other registry (e.g. a mirror).
- **Image pull secret** — the upgrade Job pod spec includes `imagePullSecrets: [{name: regcred}]` by default. Override with `--image-pull-secret <name>` to use a different secret, or pass `--image-pull-secret ""` to omit the field entirely.

## What success looks like

The script prints the next-step block at the end of a successful run:

```
═══════════════════════════════════════════════════════════════════════════
NEXT STEPS
═══════════════════════════════════════════════════════════════════════════

1. UPDATE your helm values file. Ensure the following three fields under
   postgresql.image are set to:

      registry: cciserver.azurecr.io
      repository: server-postgres
      tag: <pg18-tag>

2. RUN helm upgrade ...
3. VALIDATE ... and rebuild planner statistics
4. SCALE application deployments back up (if helm upgrade didn't already)
5. RESUME the CronJobs this script suspended
6. AFTER ≥24h of healthy operation, remove the old data directory ...
═══════════════════════════════════════════════════════════════════════════
```

Step 5 only appears if the script suspended any CronJobs. After updating the values file, run `helm upgrade circleci-server oci://cciserver.azurecr.io/circleci-server --version <server-version> -f <path-to-your-values-file>` to roll forward.

## Troubleshooting

### Re-running after a failed Job

If the Job fails, your data is left in `data-<old version>` (`data-12` or `data-14`) on the PVC, and the script's CronJob suspensions stay in place. The Job's first step refuses to re-run if `data-<old>`, `data-18`, `data-<old>.preupgrade`, or `upgrade-logs-18` exist. Read the Job logs first to understand why it failed. To recover, either restore the PVC from your snapshot, or run a one-shot pod that mounts the PVC and resets the state. Set `OLD` to the version you were upgrading from (`12` or `14`):

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: pg-upgrade-cleanup
  namespace: <your-namespace>
spec:
  restartPolicy: Never
  securityContext:
    runAsUser: 0
    runAsGroup: 0
  containers:
    - name: cleanup
      image: busybox:latest
      env:
        - name: OLD
          value: "<12-or-14>"
      command:
        - sh
        - -c
        - |
          set -ex
          cd /bitnami/postgresql
          if [ -d "data-$OLD" ] && [ ! -e data ]; then mv "data-$OLD" data; fi
          rm -rf data-18 upgrade-logs-18
          chown -R 1001:1001 data
      volumeMounts:
        - name: data
          mountPath: /bitnami/postgresql
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: <your-postgres-pvc>
```

Apply, wait for it to reach phase `Succeeded`, delete it, then re-run `upgrade-postgres-to-18.sh`. The script prompts to delete the failed `postgres-upgrade-to-18` Job if it still exists.

Because `pg_upgrade --link` was in use, do not start PG 12/14 against `data-<old>` after `pg_upgrade` has started the new cluster unless the Job failed before the `pg_upgrade` stage; if in doubt, restore from the snapshot.

### Common failures

- **Locale mismatch** — `lc_collate values for database "<name>" do not match` aborts the consistency checks. Re-run with `--initdb-lc-collate` / `--initdb-lc-ctype` set to the source cluster's actual values.
- **Missing extension build / could not load library** — if your databases use extensions (e.g. `pg_stat_statements`, `pgcrypto`, `uuid-ossp`, `pg_partman`), the PG 18 image must include them. Catalog all extensions per database during pre-flight (see step 1 above).
- **Data checksum mismatch** — should not happen: the Job reads the source cluster's checksum setting and initializes the new cluster to match.
- **Leftover directories** — `FATAL: leftover <dir> from a prior run found.` means a previous attempt left `data-<old>`, `data-18`, `data-<old>.preupgrade` or `upgrade-logs-18` on the PVC. Use the cleanup pod above. A `WARN` about `data-12.preupgrade` is only informational; remove it after the upgrade to reclaim disk space.
- **Server version check failed** — the script could not read a `circleci-server-<version>` `helm.sh/chart` label. If you are certain you are on 4.10 or later, re-run with `--skip-version-check`.
- **Pod Security `restricted`** — relax the namespace label to `baseline` for the duration of the upgrade, then restore it.
- **Authentication failure connecting to source cluster** — confirm `--secret-name` and `--secret-key` are correct by running:
  ```
  PGP=$(kubectl -n <ns> get secret <secret-name> \
    -o jsonpath='{.data.<secret-key>}' | base64 -d)
  kubectl -n <ns> exec postgresql-0 -- env PGPASSWORD="$PGP" \
    psql -U postgres -c 'SELECT 1'
  ```
  *before* quiescing the cluster.
- **Job times out** — `--job-timeout` only controls how long the script waits; the Job itself keeps running. Check `kubectl -n <ns> logs -f job/postgres-upgrade-to-18` and `kubectl -n <ns> get job postgres-upgrade-to-18` before taking any action.

For anything outside these common cases — including rollback procedures — refer to the CircleCI Server upgrade guide on docs.circleci.com.

## Where to go next

The detailed customer-facing upgrade documentation (with platform-specific snapshot and PVC clone procedures, rollback playbooks, and the full troubleshooting reference) is on **docs.circleci.com** under the CircleCI Server upgrade guide, "Upgrade PostgreSQL to 18".

If you are still on PG 12 or 14 and want the legacy PG 12 → 14 script, see [`../upgrade-postgres-to-14/README.md`](../upgrade-postgres-to-14/README.md). It is legacy: PG 14 is end-of-life, and this script upgrades PG 12 or 14 directly to PG 18.
