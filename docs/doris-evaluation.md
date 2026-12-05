# Apache Doris in the warehouse profile

Usage Notice: This project is not meant for commercial use without permission and proper credit.
Author: j.martinez.poblete@gmail.com

Doris is a regular `warehouse` component (no longer a preview): it starts and stops with the profile. This
runbook records how it is deployed next to Trino, how it reaches the Kerberized metastore and HDFS, the failure
modes found along the way, and a first comparison with Trino.
Keep it next to `warehouse-profile.md` and `trino-iceberg-runbook.md`.

## Status (December 2026)

| Area | Status |
|---|---|
| Doris 4.1.5, 1 FE + 3 BE, Doris Operator 26.0.1 | Working |
| `hive` catalog (Kerberized HMS + HDFS HA) | Working: `hive.demo.clickstream` returns 56,000 rows |
| `iceberg` catalog (through the metastore, like Trino) | Working: `default.iceberg_orc_3_1` 1,000 rows, `spark_lab.orders` 100,000 rows |
| Iceberg tables through the `hive` catalog | Working: `hive.default.iceberg_orc_3_1` 1,000 rows |
| `mysql`, `postgres`, `oracle` JDBC catalogs (Trino's database users, drivers from Maven Central) | Working: each lists its databases (`bigdata`) |
| Cassandra | No native catalog; Trino connector catalog tested, not deployed (see Limitations) |
| Hue editor (Doris, MySQL protocol), one Doris account per user | Working |
| Writes: Doris, Hive (`hive.doris_lab`), and Iceberg (`iceberg.doris_lab`) tables | Working; Trino reads back the Hive and Iceberg rows Doris wrote |

## Start and stop

```bash
./hiveCtl.sh start warehouse           # whole profile; Doris starts after Trino
./hiveCtl.sh stop warehouse            # whole profile; Doris stops before Trino
HIVECTL_WAREHOUSE_DORIS=0 ./hiveCtl.sh start warehouse   # profile without Doris
./hiveCtl.sh start warehouse doris     # Doris alone: operator, DorisCluster, users, catalogs
./hiveCtl.sh stop warehouse doris      # deletes the DorisCluster; PVCs and the operator stay
```

`start` is idempotent and does, in order:

1. Creates the Doris passwords in `hive-credentials` (`doris-root-password`, `doris-admin-password`, and
   `doris-user-<name>-password` for each `HIVECTL_DORIS_USERS` entry, default `admin hue`) and the
   `kubernetes.io/basic-auth` Secret `doris-admin`, plus Secret `hue-doris-passwords` (one key per Doris user,
   value = its password) for the Hue editor.
2. Adds the principal `doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB` to the KDC and stores its keytab
   in Secret `doris-keytab` (key `doris.keytab`), and creates the HDFS paths
   `/warehouse/tablespace/external/hive/doris_lab.db` and `/user/doris` owned by `doris`.
3. Applies the operator from `overlays/warehouse/doris/operator/` server-side (the CRD is too large for
   client-side apply). The operator runs in namespace `doris` and watches all namespaces.
4. Applies `overlays/warehouse/doris/` (DorisCluster `doris` and its ConfigMaps) and waits for StatefulSets
   `doris-fe` and `doris-be`.
5. First boot only: as passwordless `root`, creates `doris_admin` (ADMIN) and sets the root password, labels
   `doris-admin` with `doris-bootstrapped=true`, and patches `spec.authSecret: doris-admin` into the DorisCluster.
   Later starts patch `authSecret` right after apply.
6. Drops and recreates the `hive`, `iceberg`, `mysql`, `postgres`, and `oracle` catalogs (Doris has no Cassandra catalog) from `catalogs.sql` (ConfigMap `doris-catalogs`), and
   (re)grants the `doris_rw` role.
7. Creates or resets the Doris users in `HIVECTL_DORIS_USERS` and grants them `doris_rw`.

Changing `authSecret` restarts the BEs once. That is expected.

## Where the configuration lives

All Doris configuration is in `overlays/warehouse/doris/`:

- `doriscluster.yaml`: FE (1 CPU / 4 GiB request, 10 GiB metadata PVC) and BE (2 CPU / 6 GiB request, 20 GiB
  storage PVC, one per node via anti-affinity, `vm.max_map_count=2000000` init). `kerberosInfo` mounts
  `krb5.conf` from ConfigMap `kerberos-client` and Secret `doris-keytab` at `/etc/keytab`.
- `fe.conf`, `be.conf`: ports, FQDN mode, heap sizes.
- `catalogs.sql`: the external catalogs.
- `operator/`: vendored `crds.yaml` and `operator.yaml` (image pinned to `apache/doris:operator-26.0.1`).

Outside the overlay:

- `overlays/warehouse/hue/configmap.yaml`: the `[[[doris]]]` interpreter.

## Symptoms and root causes

| Symptom | Root cause | Fix |
|---|---|---|
| `HA requires at least 2 namenodes for service: nameservice` on `CREATE CATALOG` | Doris validates the HA config and rejects a nameservice with a single NameNode. | `nn2` repeats `nn1` in `catalogs.sql`; the failover proxy retries the same host. |
| `LoginException: Unable to obtain password from user` | The operator mounts `kerberosInfo` keytabs at `/etc/keytab`, whatever `keytabPath` says, and `/etc/doris` holds the FE config. | `hadoop.kerberos.keytab = /etc/keytab/doris.keytab`. |
| `TTransportException: GSS initiate failed` | `hive/_HOST` expands to the URI host. Service `hivemetastore` has no `hive/<service>` principal. | List the pod FQDNs (`hivemetastore-0/1.hivemetastore-headless...`) in `hive.metastore.uris`. |
| `mismatched input 'default'` | `default` is a reserved word in Doris SQL. | Quote it: ``iceberg.`default`.iceberg_orc_3_1``. |
| `AccessControlException: Client cannot authenticate via:[TOKEN, KERBEROS]` on any table of an Iceberg **REST** catalog (`iceberg.catalog.type = rest`, `:9001/iceberg`) | The REST catalog lists namespaces (SIMPLE auth), but Doris 4.1.5 then reads HDFS without Kerberos. Neither `hadoop.kerberos.*`, `hdfs.authentication.*`, nor `fs.hdfs.support=true` changes it. | Use `iceberg.catalog.type = hms`, as Trino does. Doris's metastore client works with Hive 4 (no `get_table` call), so the REST catalog Spark needs is not needed here. |
| `TTransportException` reading Iceberg tables (`hive.default.iceberg_orc_3_1`) | Doris loads Iceberg tables through Iceberg's own `HiveClientPool`, which opens a non-SASL metastore connection unless the client Kerberos settings are explicit. Not the Hive 4 `get_table` error (no `Invalid method name`). | `hive.metastore.authentication.type = kerberos`, `hive.metastore.client.principal`, `hive.metastore.client.keytab` in both catalogs. |
| `SAWarning: Exception attempting to detect unicode returns` in Hue | SQLAlchemy's MySQL dialect probes with a `CAST(... CHARACTER SET ...)` that Doris does not parse. | Harmless; queries run. |

## Users, privileges, and writes

| Doris user | Purpose | Privileges |
|---|---|---|
| `root` | Built-in; password `doris-root` | Everything |
| `doris_admin` | Operator (`authSecret`) and hiveCtl; password `doris-admin` | ADMIN |
| `admin` | Built-in Doris user, reused for Hue's `admin`; password `doris-user-admin` | ADMIN (built-in role) plus `doris_rw` |
| `hue`, and any other `HIVECTL_DORIS_USERS` entry | One account per Hue user; password `doris-user-<name>` | `doris_rw` |

Passwords: `./hiveCtl.sh get passwd warehouse <alias>`. Add users with
`HIVECTL_DORIS_USERS="admin hue alice" ./hiveCtl.sh start warehouse doris`.

`doris_rw` (in `catalogs.sql`):

- `internal`: SELECT, LOAD, ALTER, CREATE, DROP, SHOW VIEW. Doris-native tables, for example
  `internal.doris_lab.events_by_country` (`DISTRIBUTED BY HASH(...) BUCKETS 3`, `replication_num = 3`).
- `hive`: the same. `CREATE DATABASE`, `CREATE TABLE ... ENGINE=hive`, `INSERT INTO`, `INSERT OVERWRITE`.
- `iceberg`: the same. `CREATE TABLE`, `INSERT INTO` (Iceberg format v2 by default), for example
  `iceberg.doris_lab.events_by_device`.
- `mysql`, `postgres`, `oracle`: SELECT and SHOW VIEW only. The catalogs log in as the databases' `trino` user;
  hiveCtl fills in `@<DB>_TRINO_PASSWORD@` in `catalogs.sql` from `hive-credentials` (`<db>-trino-password`).
  Writes back to a database (`INSERT INTO postgres.bigdata.<table>`) need `doris_admin`.

Hive and Iceberg writes, what to know:

- HMS and HDFS see the Kerberos principal `doris`, not the Doris user. Files are owned by `doris`, and Ranger and
  HDFS permissions cannot tell Doris users apart. Doris grants are the only per-user control.
- The `doris` principal writes where HDFS permissions or a Ranger HDFS policy allow it. The `warehouse` NameNode
  runs the Ranger HDFS plugin (service `warehouse_hdfs`), and the policy "warehouse external - doris" grants
  `doris` read/write/execute on `/warehouse/tablespace/external/hive` (recursive), so Doris can write into any
  external database, for example `demo.db`, which `trino` owns. Elsewhere POSIX permissions still apply
  (`/user/hive` stays denied). Policies: `scripts/warehouse-ranger-bootstrap-hdfs.sh`, run by
  `./hiveCtl.sh start warehouse ranger`. hiveCtl also still pre-creates `doris_lab.db` owned by `doris`.
- INSERT stages under `hive.staging_dir = /user/doris/.doris_staging`; the default `/tmp/.doris_staging` fails
  because HDFS `/tmp` is `hive`-owned 700.
- Hive ACID (managed transactional) tables are read-only from Doris.

| Symptom | Root cause | Fix |
|---|---|---|
| `Failed to create external path .../doris_lab.db` on `CREATE DATABASE hive.doris_lab` | The metastore creates the path as `doris`, which cannot write the `hive`-owned warehouse root. | hiveCtl pre-creates `doris_lab.db` owned by `doris`; the Ranger HDFS policy now also covers it. |
| `Permission denied: user=doris` under `/warehouse/tablespace/external/hive` | Ranger HDFS policies not loaded on the NameNode (POSIX fallback). | Check the NameNode log for `RangerAdminRESTClient` errors; rerun `scripts/warehouse-ranger-bootstrap-hdfs.sh warehouse`. |
| `Permission denied: user=doris, access=EXECUTE, inode="/tmp"` on `INSERT` | Default staging under HDFS `/tmp` (`hive`, 700). | `hive.staging_dir` in the `hive` catalog. |

## Hue editor

Doris speaks the MySQL protocol on FE port 9030, and the Hue image already has `mysqlclient`:

```ini
[[[doris]]]
name=Doris
interface=sqlalchemy
options='{"url": "mysql://${USER}:${PASSWORD}@doris-fe-service.warehouse.svc.cluster.local:9030/", "password_dir": "/etc/hue/doris-passwords"}'
```

Each Hue user logs in to Doris as the Doris user of the same name, with no password prompt. Stock Hue can't do
that: with `${PASSWORD}` in the URL it asks every user for a password on the first query of a session. Doris has
no Kerberos user login (Kerberos is only used between Doris and HMS/HDFS), so Hue's Kerberos ticket can't be
reused either. The repo adds a password lookup instead:

- `./hiveCtl.sh start warehouse` writes Secret `hue-doris-passwords`: one key per `HIVECTL_DORIS_USERS` entry,
  value = that user's `doris-user-<name>-password` from `hive-credentials`.
- The Hue StatefulSet mounts it at `/etc/hue/doris-passwords` (`defaultMode: 0440`, pod `fsGroup: 1000`, so the
  `hue` user can read it; `optional: true`, so Hue starts without it).
- `patch-sqlalchemy-passwords.py` (in the Hue ConfigMap) runs in `entrypoint.sh` before Hue starts and patches
  `desktop/libs/notebook/src/notebook/connectors/sql_alchemy.py`:
  - When the editor sends no password and the interpreter has a `password_dir` option, it reads
    `<password_dir>/<Hue username>` (names limited to `[A-Za-z0-9._-]`).
  - It removes `password_dir` from the options passed to SQLAlchemy's `create_engine()`, which rejects unknown keys.
  - It is idempotent. If a Hue image changes that code, the script exits with an error and Hue does not start,
    rather than silently falling back to the prompt. Check it when bumping the pinned Hue image.
- Only interpreters with `password_dir` use the lookup; Doris is the only one. Hue users without a Doris account
  of the same name still get the prompt.
- To add a user: `HIVECTL_DORIS_USERS="admin hue alice" ./hiveCtl.sh start warehouse doris`. A running Hue pod
  picks up the updated Secret without a restart (about a minute).
- Trade-off: anyone who can read the Secret, or exec into the Hue pod, can read every Doris user's password.

Other notes:

- Hue caches one connection per user.
- The left panel shows the `internal` catalog. Query external tables with three-part names
  (`hive.demo.clickstream`), or `SWITCH hive;` first.
- Hue highlights with its MySQL dialect, so Doris-only syntax may be flagged even though it runs.
- The right assist panel ("Tables") is not reliable for Doris, as for every editor other than Hive and Impala
  (see [warehouse-profile.md](warehouse-profile.md#hue--trino-and-cassandra)). Collapse it with the chevron at
  its top edge.

## Doris vs Trino on `demo.clickstream`

Same SQL on both engines (`hive` catalog, 56,000 rows, user `hue`; Doris `hue` was read-only then), three runs each. Doris times are the MySQL
client's; Trino times are `system.runtime.queries` (`end - created`). Results were identical.

| Query | Doris first run | Doris warm | Trino first run | Trino warm |
|---|---|---|---|---|
| `SELECT COUNT(*)` | 0.04 s | 0.04–0.06 s | 0.24 s | 0.18 s |
| Group by country, event_type, with `COUNT(DISTINCT user_id)` | 0.11 s | 0.05–0.06 s | 0.47 s | 0.21–0.24 s |
| Count per `event_date` (partition key) | 0.13 s | 0.05–0.08 s | 0.21 s | 0.16 s |

```sql
SELECT COUNT(*) AS n FROM hive.demo.clickstream;
SELECT country, event_type, COUNT(*) AS events, ROUND(SUM(amount_eur), 2) AS eur, COUNT(DISTINCT user_id) AS users
FROM hive.demo.clickstream GROUP BY country, event_type ORDER BY events DESC, country, event_type LIMIT 5;
SELECT event_date, COUNT(*) AS events FROM hive.demo.clickstream
WHERE event_date >= DATE '2026-01-01' GROUP BY event_date ORDER BY event_date DESC LIMIT 3;
```

The table is tiny, so this measures per-query overhead (planning, scheduling, metadata caching), not scan
throughput. Doris caches HMS metadata in the FE and has no coordinator/worker HTTP round trips, which is where its
lead comes from here. A fair comparison needs a larger table.

## Limitations

Engine and catalogs:

- **JDBC drivers need internet access.** The `mysql`, `postgres`, and `oracle` catalogs set `driver_url` to Maven
  Central, and the Doris FE and BE pods download the drivers from there. Without egress, `CREATE CATALOG` or the
  first query fails. For an air-gapped cluster, copy the jars into `jdbc_drivers/` on the FE and BEs and set
  `driver_url` to the file name.
- **No Cassandra catalog.** Doris has no Cassandra connector, and its JDBC catalog accepts only a fixed list of
  databases, chosen from the JDBC URL prefix. A Cassandra JDBC driver (`jdbc:cassandra://...`) fails with
  `Unsupported jdbc database type`. Query Cassandra from Trino, or copy the tables into Iceberg (for example
  `CREATE TABLE iceberg.<db>.<t> AS SELECT * FROM cassandra.<ks>.<t>` in Trino) and read them through `iceberg`.
- **Cassandra through the Trino connector catalog (tested, not deployed).** Doris 4.1.5 bundles Trino 435 and can
  load Trino plugins (`'type' = 'trino-connector'`). With `trino-cassandra-435` unpacked in `connectors/` on the FE
  and every BE, and the `trino-cassandra-tls` keystores on each pod, a catalog against `cassandra-trino-headless`
  with the `cassandra-trino-role` user listed keyspaces and queried `demo.sensor_readings` (23,040 rows). Caveats:
  - Columns of type `uuid` fail (`Cannot transform unknown type: uuid`), so `demo.dummy_10_10_10` cannot be read.
  - Properties follow Trino 435, not the Trino the lab runs: there is no `cassandra.security`; set
    `trino.cassandra.username` and `trino.cassandra.password` directly.
  - Deploying it needs the plugin and keystores baked into the Doris images or mounted on every FE and BE.
- **Recommended Cassandra path.** Only Cassandra needs this; Hive, Iceberg, MySQL, Postgres, and Oracle are native
  Doris catalogs. In order of practicality:
  1. Materialize in Iceberg with Trino (`CREATE TABLE ... AS SELECT`, then a scheduled `INSERT` or `MERGE`). No
     Doris changes, portable to any cluster, and Trino converts `uuid`. Data is as fresh as the last refresh.
  2. Custom Doris images (`FROM apache/doris:fe-4.1.5` / `be-4.1.5`) with `trino-cassandra-435` in `connectors/`,
     and the `trino-cassandra-tls` keystores mounted from the secret. Live reads, but rebuild on every Doris upgrade,
     no `uuid` columns, and tied to the Trino 435 plugin.
  3. Download the plugin at pod start (init container). No custom images, but depends on the Doris operator
     supporting extra init containers and mounts (not verified).

- **Iceberg goes through the metastore, not the REST catalog.** The Iceberg REST catalog (`:9001`) cannot read
  Kerberized HDFS from Doris 4.1.5. The metastore route reads and writes the same tables Spark, Trino, and Impala
  use, so nothing is lost, but REST-only features (vended credentials, REST commit semantics) are not used.
- **Single NameNode workaround.** Doris requires two NameNodes in an HA nameservice, so `catalogs.sql` declares
  `nn2` as a copy of `nn1`. Revisit it if the NameNode address changes or a second NameNode is added.
- **`default` is reserved** in Doris SQL; quote it (`` hive.`default`.t ``).

Security:

- **No Kerberos for users.** Doris authenticates users with its own passwords; Kerberos is only used between
  Doris and HMS/HDFS. Hue fills in the Doris password from Secret `hue-doris-passwords` (see
  [Hue editor](#hue-editor)); other clients (MySQL protocol, JDBC) still need the password.
- **Hadoop sees one identity.** Every read and write reaches HMS and HDFS as `doris/doris.warehouse.svc.cluster.local`.
  Files written from Doris are owned by `doris`, and Ranger and HDFS permissions cannot tell Doris users apart.
  Doris grants (`doris_rw`) are the only per-user control. Ranger authorizes the `doris` principal on HDFS, but
  there is no Ranger plugin for Doris itself.
- **`admin` is a Doris superuser.** Doris ships a built-in `admin` user with full rights; reusing the name for
  Hue's `admin` gives that Hue user Doris ADMIN, not just `doris_rw`.

Writes:

- **Only under the external warehouse.** The Ranger HDFS policy covers `/warehouse/tablespace/external/hive`, so
  Doris can write into tables other engines own (for example `demo.db`, owned by `trino`). Outside it, POSIX
  permissions apply. If Ranger Admin is down at NameNode start, the plugin uses its policy cache; with no cache,
  Doris falls back to writing only where `doris` owns the directory.
- **Hive ACID tables are read-only** from Doris.
- **Iceberg writes were tested with `INSERT INTO` only;** `UPDATE`, `DELETE`, and `MERGE` from Doris were not.

Hue:

- The left panel shows only the `internal` catalog; use three-part names or `SWITCH hive;`.
- Highlighting uses the MySQL dialect, so Doris-only syntax may be flagged; SQLAlchemy logs a harmless
  `SAWarning` on connect.
- Login without a prompt was verified in the browser (log out, log back in, run a Doris query) and through Hue's
  connector in the pod (`current_user()` = `'admin'@'%'`).
- The password lookup is a local patch to Hue's code; recheck it when the Hue image changes.

Operations:

- **Part of the profile.** `./hiveCtl.sh start|stop warehouse` includes Doris; `HIVECTL_WAREHOUSE_DORIS=0` skips
  it on start. It adds 7 CPU / 22 GiB of requests (see Resources).
- **The operator stays.** `stop warehouse doris` deletes the DorisCluster but keeps the operator (namespace
  `doris`, cluster-scoped CRD and webhooks), the PVCs, and the Doris metadata (users, grants, internal tables).
- **Changing `authSecret` restarts the BEs** once (first start and after a stop/start).
- **hiveCtl SQL uses a throwaway pod** (`mysql:8.4`), so the image must be pullable.
- **Active check.** The operator's StatefulSets don't carry `app=doris`, so hiveCtl treats Doris as active when
  the DorisCluster `doris` exists.
- **Not verified:** `backup`/`restore` of the Doris PVCs.

Evaluation:

- **The benchmark is small.** 56,000 rows measures per-query overhead, not scan throughput. Doris has 3 BEs and
  Trino 2 workers.

## Resources

Requests: FE 1 CPU / 4 GiB, each BE 2 CPU / 6 GiB, so 7 CPU / 22 GiB in total, about 4.5 GiB per worker node.
`secure` kept running.
