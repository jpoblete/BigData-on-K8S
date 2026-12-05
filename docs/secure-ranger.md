# Apache Ranger on `secure` and `warehouse`

Kerberos handles **authentication**; Ranger adds **authorization** (policies) and **audit**. Both Kerberized
profiles run Ranger Admin and the Ranger Hive authorizer on HiveServer2 by default.

See [secure-profile.md](secure-profile.md) and [warehouse-profile.md](warehouse-profile.md) for the stacks.

## Status

| Phase | What | `secure` | `warehouse` |
|-------|------|----------|-------------|
| **1** | Ranger Admin + MySQL (`jpoblete73/ranger:2.4.0`), SPNEGO for plugins | Default on | Default on |
| **2** | Hive plugin on HiveServer2 (`jpoblete73/hive-ranger:4-nightly`) | Default on | Default on |
| **3** | HDFS plugin on the NameNode | Not done | Done (see Phase 3) |
| **4** | Impala Ranger, HMS pre-event authorizer | Pending | Pending |

Switches (all default `1`):

| Variable | Effect when `0` |
|---|---|
| `HIVECTL_SECURE_RANGER` / `HIVECTL_WAREHOUSE_RANGER` | No Ranger Admin; HiveServer2 falls back to plain `overlays/<profile>/hiveserver2` |
| `HIVECTL_SECURE_RANGER_HS2` / `HIVECTL_WAREHOUSE_RANGER_HS2` | Ranger Admin runs, HiveServer2 without the plugin |

Start order: `krb5kdc → hadoop → mysql → ranger → zookeeper → hivemetastore → llapdaemon → hiveserver2 → …`.
Ranger comes before HiveServer2 so the plugin finds its service and policies on the first poll.

## Phase 1: Ranger Admin

```bash
./hiveCtl.sh start secure            # whole profile, Ranger included
./hiveCtl.sh start secure ranger     # Ranger alone
```

- **UI:** NodePort **30681** on `secure`, **30680** on `warehouse` (NodePorts are cluster-wide, so they differ).
  On `secure`, hiveCtl also port-forwards to http://127.0.0.1:6080/login.jsp (`HIVECTL_RANGER_PORT_FORWARD=0` to
  disable). The login page redirects to `policymgr_external_url`; set `HIVECTL_RANGER_EXTERNAL_URL` when browsing
  through the NodePort.
- **Login:** user `admin`, password `./hiveCtl.sh get passwd <profile> ranger-admin`.
- **What the overlay does:** a `ranger-mysql-init` Job creates DB `ranger` and user `rangeradmin` on the profile's
  MySQL; an init container renders `install.properties`; `ranger-0` runs `jpoblete73/ranger:2.4.0` (multi-arch;
  Admin only, DB audit, no Solr).
- **SPNEGO:** a Kerberized plugin always downloads from `/service/plugins/secure/...`, which needs Kerberos on
  Admin (otherwise **401** and an empty policy set). Both overlays set `hadoop.security.authentication=kerberos`,
  mount `krb5.conf` and Secret `ranger-spnego-keytab` (`HTTP/ranger.<ns>.svc.cluster.local`,
  `HTTP/ranger-0.ranger-headless...`; created by hiveCtl), and patch `ranger.spnego.kerberos.principal=*` and the
  keytab path into `ranger-admin-site.xml` at startup. The UI still uses form login. The `secure` overlay reuses
  `overlays/warehouse/ranger/statefulset-kerberos.yaml`.

**Service Manager UI:** Ranger 2.4 only creates the plugin types in `ranger.supportedcomponents` (`hive,hdfs`
here), once, when Admin first bootstraps the DB. To re-seed after changing it:

```bash
./hiveCtl.sh stop secure ranger
HIVECTL_RANGER_REINIT=1 ./hiveCtl.sh start secure ranger
```

**Smoke checks**

```bash
kubectl get pods -n secure -l app=ranger
kubectl logs -n secure ranger-0 -c ranger --tail=50
```

If Admin crash-loops, check the log for MySQL connectivity or a failed `setup.sh` (wrong password, missing DB).

## Phase 2: Hive plugin on HiveServer2

Cloudera layout: `doAs=false`, Ranger checks the session user, work runs as `hive`.

- **Image:** `jpoblete73/hive-ranger:4-nightly` on Docker Hub (public), pinned by digest in
  `overlays/<profile>/hiveserver2-ranger/kustomization.yaml`. Built from `docker/hive-ranger` for `linux/amd64` on
  the `apache/hive` digest the metastores run (both profiles run the same one):
  ```bash
  cd docker/hive-ranger && ./build-ranger-hive-plugin.sh   # only if dist/jars is missing
  docker buildx build --platform linux/amd64 --build-arg HIVE_BASE=apache/hive@<digest HMS runs> \
    -t jpoblete73/hive-ranger:4-nightly --push .
  ```
  Then update the digest in both kustomizations. The build patches the Ranger source so `USE <db>` (Hive 4 passes
  no action type) doesn't throw a NullPointerException.
- **Overlays:** `overlays/secure/hiveserver2-ranger` (authorizer addon, audit, SSL, and security XML) and
  `overlays/warehouse/hiveserver2-ranger` (reuses the `secure` addon, audit, and SSL XML). Each
  `ranger-hive-security.xml` points at service `<profile>_hive` on `http://ranger.<profile>.svc.cluster.local:6080`.
- **Policy download:** over SPNEGO as `hive`, so no Ranger admin password is stored on HiveServer2. Cache:
  `/opt/hive/ranger/policycache/hiveServer2_<profile>_hive.json`.
- **Service and policies:** `scripts/ranger-bootstrap-hive.sh <profile>` (idempotent; run by
  `./hiveCtl.sh start <profile> ranger`) creates `<profile>_hive` with `policy.download.auth.users=hive`, the Ranger
  users `hive` and `hue`, and gives `admin`, `hive`, and `hue` full access in Ranger's default policies
  (`all - database, table, column`, `all - database, udf`, `all - url`) plus `all - global` (TEMPUDFADMIN, which
  Hue's editor needs). Ranger allows one policy per resource set, so lab users go into those defaults. Everyone else
  is denied until a policy names them.
- **Verified on `warehouse` 2026-12-03:** `hive` ran `select count(*) from demo.clickstream` (56,000 rows); a
  throwaway principal `rangertest` got `Permission denied: user [rangertest] does not have [SELECT] privilege on
  [demo/clickstream]`.
- **Scope:** only HiveServer2 (and Hue's Hive editor through it). Trino, Impala, Spark Thrift, and Doris don't go
  through HiveServer2. Apache Ranger has no Spark plugin.
- **New users:** add a Kerberos principal (`kadmin.local -q "addprinc <user>"` in `krb5kdc-0`) for direct clients,
  create the Ranger user, and grant it in a Ranger policy. Hue users need only the Ranger user and policy.

### DoAs / impersonation

| Property | Value | Where |
|----------|-------|--------|
| `hive.server2.enable.doAs` | **`false`** | HS2, LLAP (`hive-site.xml`) |
| `hive.metastore.execute.setugi` | **`false`** | HMS, HS2, LLAP |
| `hive.metastore.event.db.notification.api.auth` | **`false`** | HMS, HS2 (Kerberos lab without full `hadoop.proxyuser.hive.*`) |

Enabling `doAs=true` needs `hadoop.proxyuser.hive.hosts` / `.groups` in `core-site.xml` and usually
`hive.metastore.event.db.notification.api.auth=true`, which conflicts with the usual Ranger posture
([Hive threat model](https://github.com/apache/hive/blob/master/THREAT_MODEL.md)).

**LLAP:** enforcement stays on the HiveServer2 session path; LLAP daemons have no plugin.

## Phase 3: HDFS plugin

Done in **`warehouse`** (not yet `secure`):

- **NameNode:** `dfs.namenode.inode.attributes.provider.class=org.apache.ranger.authorization.hadoop.RangerHdfsAuthorizer`. An init container fetches `ranger-hdfs-plugin` 2.4.0 and its dependencies from Maven Central (`ranger-hdfs-plugin.yaml`); config in `ranger/ranger-hdfs-security.xml` (service `warehouse_hdfs`, 30 s poll, cache `/hdfs/ranger/policycache`) and `ranger/ranger-hdfs-audit.xml` (log4j only). `xasecure.add-hadoop-authorization=true`: POSIX permissions apply where no policy matches.
- **Service and policies:** `scripts/warehouse-ranger-bootstrap-hdfs.sh` (idempotent; run by `./hiveCtl.sh start warehouse ranger`) creates `warehouse_hdfs` with `policy.download.auth.users=hdfs`, the Ranger users `doris`, `trino`, and `spark`, and "warehouse external - doris" (all three users; rwx, recursive, `/warehouse/tablespace/external/hive`).
- **Preflight:** `scripts/ranger-hdfs-plugin-preflight.sh` loads the plugin in a throwaway pod and evaluates sample requests before a NameNode restart. It runs without Kerberos, so it does not catch SPNEGO problems.
- **Verify:** the cache file `hdfs_warehouse_hdfs.json` lists the lab policy and the NameNode log has no `RangerAdminRESTClient ... 401`.
- **Not done:** Ranger audit to DB/Solr; the `secure` profile.

## Backup and restore (policies)

Ranger stores policies in MySQL database `ranger` on `mysql-0`. `./hiveCtl.sh backup secure` stops Ranger Admin
(when running), then writes `mysql-ranger.sql` next to the metastore and HDFS archives. `./hiveCtl.sh restore secure
<backup-dir>` loads it when present (after `mysql-hive.sql`, before HDFS), creating `rangeradmin` if needed, so
`secure_hive` and its policies come back. If the backup has no `secure_hive`, run
`./scripts/ranger-bootstrap-hive.sh secure` once Ranger is Ready. Wait ~30 s for the policy poll (or restart
HiveServer2) before testing authorization.

## Files in this repo

```text
components/ranger/                     # Admin StatefulSet, Service, ConfigMap template
overlays/<profile>/ranger/             # MySQL init Job, secret-render init, SPNEGO, namespace patches
overlays/<profile>/hiveserver2-ranger/ # HiveServer2 with the Ranger authorizer
docker/hive-ranger/                    # plugin build + image
scripts/ranger-bootstrap-hive.sh       # <profile>_hive service + lab policies
hiveCtl.sh                             # ensureRangerSecrets, ensureRangerSpnegoKeytab, ensureRangerHiveBootstrap
```

## Open decisions

1. **Ranger version:** stay on 2.4.0 Admin or move to 3.x.
2. **Usersync:** map KDC principals to Ranger users instead of creating them per policy.
3. **Solr audit:** skipped in the lab (`audit_store=db`).

## References

- [Apache Ranger Docker dev support](https://github.com/apache/ranger/tree/master/dev-support/ranger-docker)
- [Ranger Hive plugin on Kubernetes (example)](https://fatihmete.github.io/big-data-on-kubernetes/ranger-hive-plugin/)
