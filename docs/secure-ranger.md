# Apache Ranger on `secure`

Kerberos on **`secure`** handles **authentication**; Ranger adds **authorization** (policies) and **audit**. Hive/HDFS **plugins are not enabled yet** — only Phase **1** (Admin UI) is scaffolded in git.

See [secure-profile.md](secure-profile.md) for the running stack.

## Status

| Phase | What | Repo state |
|-------|------|------------|
| **1** | Ranger Admin + MySQL (`jpoblete73/ranger:2.4.0`) | **`components/ranger`**, **`overlays/secure/ranger`** — opt-in |
| **2** | Hive plugin on HS2 (`apache/hive:nightly`) | **`docker/hive-ranger`**, **`overlays/secure/hiveserver2-ranger`**, `HIVECTL_SECURE_RANGER_HS2=1` |
| **3** | HDFS plugin on NameNode | **`warehouse`** only: **`overlays/warehouse/hadoop-namenode`** (see Phase 3) |
| **4** | HMS pre-event + Hue | Pending |

Default **`./hiveCtl.sh start secure`** does **not** start Ranger. Enable with env or start the component alone.

## Phase 1 — try Ranger Admin (lab)

**Prerequisites:** `secure` MySQL up, **~2 GiB** free on Docker disk for the Ranger image (~1 GiB), **`mysql-0` Ready**.

```bash
# After secure stack is up (or full stack with Ranger):
./hiveCtl.sh start secure ranger
# Or enable for full stack starts:
HIVECTL_SECURE_RANGER=1 ./hiveCtl.sh start secure

# hiveCtl starts kubectl port-forward to localhost:6080 (same pattern as Hue on :8888).
# Browser: http://127.0.0.1:6080/login.jsp
# Disable: HIVECTL_RANGER_PORT_FORWARD=0
# Manual fallback: kubectl port-forward -n secure svc/ranger 6080:6080
```

**Hue** on **`standalone`** / **`mini`** / **`llap`** / **`secure`** uses the same mechanism at **http://localhost:8885/** through **:8888/** (`HIVECTL_HUE_PORT_FORWARD=0` to disable).

**Browser URL:** use **http://127.0.0.1:6080/login.jsp** (matches `policymgr_external_url` in the overlay). If you use a different host/port, set **`RANGER_EXTERNAL_URL`** on the render init container (via kustomize) or login may loop back to the login page.

**Credentials** (stored in Secret `hive-credentials` on first start; Ranger requires upper+lower+digit in the admin password):

```bash
kubectl get secret hive-credentials -n secure -o jsonpath='{.data.ranger-admin-password}' | base64 -d; echo
# UI user: admin   password: <ranger-admin-password above>
```

**What the overlay does**

1. **`ranger-mysql-init` Job** — creates DB `ranger` and user `rangeradmin` on `mysql.secure.svc.cluster.local`.
2. **Init container** — renders `install.properties` from templates + secrets (root + ranger DB passwords).
3. **`ranger-0` StatefulSet** — runs **`jpoblete73/ranger:2.4.0`**, a multi-arch tag over upstream **`apache/ranger:2.4.0`** (arm64) and **`docker/ranger-admin`** (amd64) (Admin only; **DB audit**, no Solr).

**Service Manager UI:** The grid lists every row in **`x_service_def`**. Ranger 2.4 only *creates* embedded plugin types listed in **`policymgr_supportedcomponents`** / **`ranger.supportedcomponents`** (comma-separated: **`hive,hdfs`** here — the install template comment about semicolons is wrong upstream). That filter runs **once** when the Admin JVM bootstraps the DB; changing XML later does not remove types already inserted. After upgrading this overlay, re-seed once:

```bash
./hiveCtl.sh stop secure ranger
HIVECTL_RANGER_REINIT=1 ./hiveCtl.sh start secure ranger
# Same admin password as before unless ensureRangerSecrets rotated it.
```

Then Service Manager should show only **HDFS** and **Hadoop SQL** (Hive). No `dev_*` demo services are created (Phase 1 skips `create-ranger-services.py`).

**Stop / retry**

```bash
./hiveCtl.sh stop secure ranger   # deletes Job + ranger StatefulSet
./hiveCtl.sh start secure ranger    # re-runs MySQL init Job
```

**Platforms:** upstream **`apache/ranger:2.4.0`** is published for **linux/arm64** only; **`jpoblete73/ranger:2.4.0`** adds the **linux/amd64** build from **`docker/ranger-admin`**, so Kind on Apple Silicon and amd64 clusters use the same tag. Hive **nightly** remains **arm64** with **x86_64** Hadoop natives — separate issue for Phase 2.

**Smoke checks**

```bash
kubectl get pods -n secure -l app=ranger
kubectl logs -n secure ranger-0 -c ranger --tail=50
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:6080/login.jsp   # via port-forward
```

If Admin stays in CrashLoop, inspect logs for MySQL connectivity or failed `setup.sh` (wrong password, DB missing).

## Backup and restore (policies)

Ranger stores policies in MySQL database **`ranger`** on **`mysql-0`**. **`./hiveCtl.sh backup secure`** stops Ranger Admin (when running), then writes **`mysql-ranger.sql`** alongside the Hive metastore and HDFS archives. If Ranger was never started, backup skips the Ranger file and prints a hint.

**Restore:** **`./hiveCtl.sh restore secure <backup-dir>`** loads **`mysql-ranger.sql`** when present (after **`mysql-hive.sql`**, before HDFS). It creates the **`rangeradmin`** user if needed, then imports the dump so **`secure_hive`** and policies reappear without re-running the UI setup.

```bash
./hiveCtl.sh backup secure
# optional: HIVECTL_SECURE_RANGER=1 for full stack including Ranger on restore
./hiveCtl.sh restore secure ./backups/secure-YYYYMMDD-HHMMSS
```

After restore with Phase 2 HS2, rebuild/load the custom image if Kind pruned it (`docker/hive-ranger/README.md`), then **`HIVECTL_SECURE_RANGER_HS2=1 ./hiveCtl.sh start secure hiveserver2`**. Wait ~30s for policy poll or restart HS2 before testing authorization.

**Localhost UIs:** **`restore`** and **`start`** call **`ensureProfileUiPortForwards`** so **Hue** (per-profile localhost ports; **`secure`** → **http://localhost:8888/**) and **Ranger** (`http://localhost:6080/login.jsp`) get **`kubectl port-forward`** plus the background monitor. Disable with **`HIVECTL_HUE_PORT_FORWARD=0`** / **`HIVECTL_RANGER_PORT_FORWARD=0`**.

If the backup has no **`secure_hive`** rows in **`mysql-ranger.sql`**, start HS2 with **`HIVECTL_SECURE_RANGER_HS2=1`** so bootstrap runs automatically, or run **`./scripts/secure-ranger-bootstrap-hive.sh secure`** once Ranger is Ready.

## Architecture (target)

```text
mysql  ── hive DB + ranger DB
ranger-0  (6080)  ◄── policy REST ──  (future) HS2 / NN plugins
krb5kdc → hadoop → zookeeper → hivemetastore×2 → llapdaemon×2 → hiveserver2×2 → hue
```

**Start order (with Ranger):** `krb5kdc → hadoop-namenode → mysql → **ranger** → zookeeper → …`

## Phase 2 — Hive plugin (next implementation)

### DoAs / impersonation (required for Ranger)

With **Ranger** as the authorization plugin, Hive must **not** impersonate end users on HDFS/YARN. The **`secure`** overlay is aligned for Phase 2:

| Property | Value | Where |
|----------|-------|--------|
| `hive.server2.enable.doAs` | **`false`** | HS2, LLAP (`hive-site.xml`) |
| `hive.metastore.execute.setugi` | **`false`** | HMS, HS2, LLAP |
| `hive.metastore.event.db.notification.api.auth` | **`false`** | HMS, HS2 (Kerberos lab without full `hadoop.proxyuser.hive.*`) |

HS2 still authenticates clients (Kerberos); **Ranger** evaluates the session user. Work runs as the **`hive`** service principal. If you later enable **`doAs=true`**, you must configure **`hadoop.proxyuser.hive.hosts`** / **`.groups`** in `core-site.xml` and typically set **`hive.metastore.event.db.notification.api.auth=true`** — that path conflicts with the usual Ranger posture ([Hive threat model](https://github.com/apache/hive/blob/master/THREAT_MODEL.md)).

After changing these properties, restart **HMS**, **HS2**, and **LLAP** (`./hiveCtl.sh restart secure hiveserver2` etc.).

Stock **`apache/hive:nightly`** has **no** Ranger jars. This repo ships:

1. **`docker/hive-ranger/build-ranger-hive-plugin.sh`** — builds **`hive-agent`** from **Ranger `master`** (Hive **4.3 nightly** API); REST deps from Maven + **`apache/ranger:2.4.0`** Admin image as fallback.
2. **`docker/hive-ranger/Dockerfile`** — `FROM apache/hive:nightly`, copies plugin JARs into `/opt/hive/lib`.
3. HS2 overlay injects **`ranger.plugin.hive.policy.rest.client.*`** (admin password from **`hive-credentials`**) because Phase 1 Admin uses local login, not Kerberos SPNEGO.
3. **`overlays/secure/hiveserver2-ranger`** — Ranger XML + HS2 authorizer properties; opt-in with **`HIVECTL_SECURE_RANGER_HS2=1`**.

```bash
cd docker/hive-ranger && ./build-ranger-hive-plugin.sh
docker build -t hive-on-k8s/hive-ranger:2.4.0-nightly .
kind load docker-image hive-on-k8s/hive-ranger:2.4.0-nightly   # if using Kind

./hiveCtl.sh start secure ranger
HIVECTL_SECURE_RANGER_HS2=1 ./hiveCtl.sh start secure hiveserver2
```

With **`HIVECTL_SECURE_RANGER_HS2=1`**, **`hiveCtl`** runs **`scripts/secure-ranger-bootstrap-hive.sh`** after HS2 is Ready: it creates **`secure_hive`** (REST **`forceSave=true`**, Kerberos JDBC URL) and **`secure-ranger-admin-default-and-owner.sh`**. Disable with **`HIVECTL_SECURE_RANGER_BOOTSTRAP_HIVE=0`**.

Plugin REST URL: **`http://ranger.secure.svc.cluster.local:6080`**. Service name **`secure_hive`**.

6. Smoke: deny/allow via Beeline with Kerberos. Lab **`admin`** (`admin/admin@SECURE.LAB`) is a Hive superuser (global `*` policies, including **`sys`**). `{OWNER}` rows still grant creators access to objects they own. Wait ~30s for HS2 policy poll or restart HS2 after bootstrap.

**LLAP:** Enforcement stays on the **HS2** session path; no separate LLAP daemon plugin in most deployments.

**Metastore (Hive 4):** Optional **`hive.metastore.pre.event.listeners`** with `HiveMetaStoreAuthorizer` after HS2 policies work ([HIVE-21753](https://issues.apache.org/jira/browse/HIVE-21753)).

### Done in `warehouse`

HiveServer2 on `warehouse` runs the Ranger Hive authorizer by default (Cloudera layout: `doAs=false`, Ranger
checks the session user, work runs as `hive`).

- **Image:** `jpoblete73/hive-ranger:4-nightly` on Docker Hub (public), pinned by digest in
  `overlays/warehouse/hiveserver2-ranger/kustomization.yaml`. Built from `docker/hive-ranger` for `linux/amd64` on
  the same `apache/hive` digest the metastore runs:
  ```bash
  cd docker/hive-ranger && ./build-ranger-hive-plugin.sh   # only if dist/jars is missing
  docker buildx build --platform linux/amd64 --build-arg HIVE_BASE=apache/hive@<digest HMS runs> \
    -t jpoblete73/hive-ranger:4-nightly --push .
  ```
  Then update the digest in the kustomization.
- **Overlay:** `overlays/warehouse/hiveserver2-ranger` (reuses the `secure` addon, audit, and SSL XML;
  `ranger-hive-security.xml` points at service `warehouse_hive`). hiveCtl picks it when Ranger is part of the
  profile; `HIVECTL_WAREHOUSE_RANGER_HS2=0` (or `HIVECTL_WAREHOUSE_RANGER=0`) uses plain `overlays/warehouse/hiveserver2`.
- **Policy download:** over SPNEGO as `hive` (Ranger Admin already accepts Kerberos for the HDFS plugin), so no Ranger
  admin password is stored on HS2. Cache: `/opt/hive/ranger/policycache/hiveServer2_warehouse_hive.json`.
- **Service and policies:** `scripts/warehouse-ranger-bootstrap-hive.sh` (idempotent; run by
  `./hiveCtl.sh start warehouse ranger`) creates `warehouse_hive` with `policy.download.auth.users=hive` and adds
  `admin`, `hive`, and `hue` with full access to Ranger's default policies (`all - database, table, column`,
  `all - database, udf`, `all - url`). Ranger allows one policy per resource set, so lab users go into those
  defaults. Everyone else is denied until a policy names them.
- **Verified 2026-12-03:** `hive` ran `select count(*) from demo.clickstream` (56,000 rows); a throwaway principal
  `rangertest` got `HiveAccessControlException Permission denied: user [rangertest] does not have [SELECT]
  privilege on [demo/clickstream]`.
- **Scope:** only HiveServer2 (and Hue's Hive editor through it). Trino, Impala, Spark Thrift, and Doris don't go
  through HS2; Impala's own Ranger support and the `secure` profile are next. Apache Ranger has no Spark plugin.
- **New users:** add a Kerberos principal (`kadmin.local -q "addprinc <user>"` in `krb5kdc-0`) for direct clients,
  create the Ranger user, and grant it in a Ranger policy. Hue users need only the Ranger user and policy.

## Phase 3 — HDFS plugin

Done in **`warehouse`** (not yet `secure`):

- **NameNode:** `dfs.namenode.inode.attributes.provider.class=org.apache.ranger.authorization.hadoop.RangerHdfsAuthorizer`. An init container fetches `ranger-hdfs-plugin` 2.4.0 and its dependencies from Maven Central (`ranger-hdfs-plugin.yaml`); config in `ranger/ranger-hdfs-security.xml` (service `warehouse_hdfs`, 30 s poll, cache `/hdfs/ranger/policycache`) and `ranger/ranger-hdfs-audit.xml` (log4j only). `xasecure.add-hadoop-authorization=true`: POSIX permissions apply where no policy matches.
- **Ranger Admin SPNEGO:** a Kerberized plugin always downloads from `/service/plugins/secure/...`, which needs Kerberos on Admin (otherwise **401** and an empty policy set). `overlays/warehouse/ranger` sets `hadoop.security.authentication=kerberos`, mounts `krb5.conf` and Secret `ranger-spnego-keytab` (`HTTP/ranger.warehouse.svc.cluster.local`, `HTTP/ranger-0.ranger-headless...`; created by hiveCtl), and patches `ranger.spnego.kerberos.principal=*` and the keytab path into `ranger-admin-site.xml` at startup. The UI still uses form login.
- **Service and policies:** `scripts/warehouse-ranger-bootstrap-hdfs.sh` (idempotent; run by `./hiveCtl.sh start warehouse ranger`) creates `warehouse_hdfs` with `policy.download.auth.users=hdfs`, the Ranger users `doris`, `trino`, and `spark`, and "warehouse external - doris" (all three users; rwx, recursive, `/warehouse/tablespace/external/hive`).
- **Preflight:** `scripts/ranger-hdfs-plugin-preflight.sh` loads the plugin in a throwaway pod and evaluates sample requests before a NameNode restart. It runs without Kerberos, so it does not catch SPNEGO problems.
- **Verify:** the cache file `hdfs_warehouse_hdfs.json` lists the lab policy and the NameNode log has no `RangerAdminRESTClient ... 401`.
- **Not done:** Ranger audit to DB/Solr; the `secure` profile.

## Kerberos (later)

Phase 1 Admin uses **local** Ranger users (`admin` + generated password). For SPNEGO/Kerberos on Admin and plugin keytabs:

- Add to **`secure-lab-hosts.list`**:  
  `ranger-0.ranger-headless.secure.svc.cluster.local|ranger|ranger-0`
- `./hiveCtl.sh resync-keytabs secure` and restart **`ranger-0`**.

## Files in this repo

```text
components/ranger/           # Admin StatefulSet, Service, ConfigMap template
overlays/secure/ranger/      # MySQL init Job, secret-render init, namespace patches
hiveCtl.sh                   # ensureRangerSecrets, HIVECTL_SECURE_RANGER, start/stop ranger
```

## Open decisions

1. **Pin Ranger** — Stay on **2.4.0** image vs build **3.x** against Hive 4.3 nightly.
2. **Custom Hive image** — Single **`hive:nightly-ranger`** in CI vs init-container plugin extract on every pod start.
3. **Usersync** — Map **`hive` / `admin`** KDC principals to Ranger users for Hue tests.
4. **Solr audit** — Skip in lab (current **`audit_store=db`**) unless you need full audit UI.

## References

- [Apache Ranger Docker dev support](https://github.com/apache/ranger/tree/master/dev-support/ranger-docker)
- [Ranger Hive plugin on Kubernetes (example)](https://fatihmete.github.io/big-data-on-kubernetes/ranger-hive-plugin/)
- [Hive testbench](https://github.com/hortonworks/hive-testbench) — pending; needs disk + Phase 2 for meaningful policy tests
