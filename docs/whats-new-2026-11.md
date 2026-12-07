# What's New (November 2026)

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

The **`warehouse`** profile now has Trino and Impala next to Hive, and **Spark** runs in both `secure` and `warehouse`. All engines use the same Kerberized Hive Metastore and HDFS, so Hive, Trino, Impala, and Spark see the same tables, and each has an editor in Hue. **Apache Doris** is part of `warehouse` too, next to Trino.

## Apache Doris: part of the warehouse profile

- **Doris 4.1.5** through the Doris Operator 26.0.1 (1 FE, 3 BE). Starts and stops with `./hiveCtl.sh start|stop warehouse` (skip it with `HIVECTL_WAREHOUSE_DORIS=0`); on its own: `./hiveCtl.sh start|stop warehouse doris`. No longer a preview.
- **`hive` catalog** over the Kerberized metastore and HDFS (`doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB`). On `demo.clickstream` it matched Trino's results and was about 3x faster warm, on a table too small to measure scans.
- **`iceberg` catalog** through the metastore, like Trino: reads the same Iceberg tables as Spark, Trino, and Impala (`spark_lab.orders`, `default.iceberg_orc_3_1`).
- **Writes:** Doris tables, and Hive and Iceberg tables in `doris_lab` (Trino reads them back).
- **Hue:** a **Doris editor** (MySQL protocol, FE port 9030) where each Hue user logs in with their own Doris account (`role doris_rw`). Hue fills in the password from Secret `hue-doris-passwords` (a local Hue patch; see [doris-evaluation.md](doris-evaluation.md#hue-editor)), so there is no prompt. For other clients: `./hiveCtl.sh get passwd warehouse doris-user-<name>`.
- **Limitations:**
  - Iceberg uses the metastore, not the Iceberg REST catalog, which can't read Kerberized HDFS from Doris 4.1.5.
  - Users log in with Doris passwords, not Kerberos. HMS and HDFS see every Doris user as the `doris` principal, so Doris grants are the only per-user control.
  - Hive ACID tables are read-only.
  - Hue's `admin` maps to Doris's built-in superuser `admin`.
- **Ranger HDFS plugin on the `warehouse` NameNode:** a Ranger policy lets the `doris`, `trino`, and `spark` principals write any external Hive/Iceberg database (for example `demo.db`, owned by `trino`); POSIX permissions apply elsewhere. Ranger Admin now accepts Kerberos (SPNEGO) so the Kerberized NameNode can download policies. See [Ranger, Phase 3](secure-ranger.md#phase-3--hdfs-plugin).

Guide, with every limitation and fix: [Doris runbook](doris-evaluation.md).

## Trino: one engine for the lake and the databases

- **Trino 484**, one coordinator and two workers, Kerberos to the Hive Metastore (`trino/<host>@WAREHOUSE.LAB`).
- **Catalogs:**
  - `hive` and `iceberg` read the HDFS warehouse.
  - `cassandra` reads a Kerberos-only Cassandra ring through a password + mTLS node in a second datacenter ([design](cassandra-trino-two-dc-design.md)).
  - `mysql`, `postgres`, and `oracle` read each database's `bigdata` schema ([catalogs](trino-database-catalogs.md)).
- **Provisioning:** `./hiveCtl.sh start warehouse` creates the passwords, schemas, Trino database users, Cassandra certificates, and Cassandra role, so a new cluster comes up with every catalog working.
- **Dialect:** Trino SQL is not HiveQL, so a query from the Trino editor usually fails in the Hive editor. See [Trino SQL vs HiveQL](warehouse-profile.md#trino-sql-vs-hiveql) for references and common translations.
- **Access:** a **Trino editor in Hue** (custom `hue-trino` image), and the Trino UI on NodePort `30080`. Guides: [Iceberg runbook](trino-iceberg-runbook.md), [warehouse profile](warehouse-profile.md).

## Impala: an MPP engine next to the DataNodes

- **Impala 4.5.3**: statestore, CatalogD, and three `impalad`s that coordinate and execute. Each `impalad` runs on a node with an HDFS DataNode, one per node. Placement follows the DataNodes' local-path volumes, so the `impalad`s move with them after a restore. Reads still go over the pod network, so Impala doesn't count them as local.
- **Shared metastore:** CatalogD reads the Hive 4 Metastore over Kerberos and picks up Hive changes through metastore events (`hive.metastore.dml.events=true`). Tables written by Hive appear in Impala without a manual refresh.
- **Hive 4 compatibility:** the official Impala images reject Hive 4 tables ("access type is: NONE"). This repo ships `jpoblete73/impala:4.5.3-*-hive4`, the official images with one patched class ([`docker/impala-hive4`](../docker/impala-hive4)).
- **Impala editor in Hue** goes through Service `impala`, so any coordinator can serve it:
  - The `impalad`s share the Kerberos principal `impala/impala.warehouse.svc.cluster.local`.
  - The Service uses client-IP affinity, which keeps an HS2 session on one coordinator.
  - If that coordinator goes down, the next query runs on another one.
- **Startup order:** Impala starts after HiveServer2 and before Trino, and stops in reverse order. `hiveCtl.sh` creates the Impala Kerberos principals, even on a cluster whose KDC predates Impala.
- **Also in `secure`:** the same Impala layout and Hue editor, with realm `SECURE.LAB` and principal `impala/impala.secure.svc.cluster.local`.
- **Verified on the live cluster (`warehouse`):** `INSERT` and `SELECT` on Parquet, and `SELECT` with `GROUP BY` on Iceberg. Row counts match Trino.

Details: [warehouse profile, Impala section](warehouse-profile.md#impala) · [operations notes](operations-notes.md).

## Spark: Iceberg and Hive tables, plus a Spark SQL editor in Hue

- **Spark 3.5.9 on Kubernetes**, no YARN, in `secure` and `warehouse`. `spark-client-0` is an idle edge pod: `spark-sql`, `spark-submit`, and `pyspark` run the driver there (client mode), and executors are pods created per session and deleted when it ends.
- **Spark Thrift Server** (`spark-thrift-0:10000`, Kerberos) backs Hue's new **Spark SQL** editor. Its executors scale to zero when idle, so the first query after a pause takes a few seconds longer.
- **One namespace for all tables.** Bare names work for both table types: `SELECT * FROM default.iceberg_orc_3_1` (Iceberg) and `SELECT * FROM demo.clickstream` (plain Hive). Iceberg tables load through the metastore's **Iceberg REST catalog** (port `9001`); plain Hive tables through a **Hive 3.1.3** metastore client. The `iceberg.` prefix also works.
- **Iceberg 1.12:** read, write, `MERGE`, snapshots. Tables written by Spark are read by Hive, Trino, and Impala, and the other way round.
- **History Server** (`spark-history-0`) reads event logs from `hdfs:///spark-history`. UI on NodePort `31181` (`warehouse`) and `31180` (`secure`).
- **Expectations:**
  - Hue's Spark SQL panel lists Spark's default catalog only, so there is **no separate `iceberg` entry**; Iceberg tables appear under their databases.
  - **Hive ACID tables are not readable from Spark**; use Hive, Trino, or Impala for them.
  - Queries from Hue run as `hive` (the Thrift Server does not impersonate the Hue user).
- **Security:** HDFS access uses Kerberos (`spark/<pod fqdn>`, delegation tokens for executors). The REST catalog uses SIMPLE auth (the `x-actor-username` header), so a NetworkPolicy limits port `9001` to `app=spark` pods.
- **Start:** `./hiveCtl.sh start <profile> spark` adds the Spark principals to a running KDC and creates the HDFS directories.

Details: [Spark and Iceberg runbook](spark-iceberg.md). Where each engine's query history lives: [Tracking queries from Hue](hue-query-tracking.md).

## Storage, supervisor, and Oracle backups (December 2026)

- **One storage class for every PVC:** `bigdata-storage`, always `Retain`. `hiveCtl.sh` creates it on the
  cluster's network block storage (EBS, GCE PD, Azure Disk, ...) when there is one, so volumes follow their pods
  to any node, start small (most 5Gi), and grow in place with `./hiveCtl.sh grow <profile> <pvc> <size>`.
  Without block storage (Docker Desktop, kind) it uses local-path, where sizes aren't enforced.
  `cleanup` removes the block-storage disks it discards. On block storage HDFS and Cassandra keep 2 copies
  instead of 3. [Storage class](operations.md#storage-class)
- **Supervisor pod `lab-health`** (`warehouse` on NodePort `30891`, `secure` on `30892`): pods, endpoints, keytab
  versions against the KDC, HDFS, disks, and log patterns every 5 minutes; a count query per engine every minute
  (Hive, Impala, Spark SQL, Trino catalogs, Doris); links to every web UI; log retrieval and bundles. Basic auth
  (user `admin`, `./hiveCtl.sh get passwd <profile> lab-health`) over plain HTTP. [Lab health](lab-health.md)
- **Passwords printed once:** the first successful `./hiveCtl.sh start` in a namespace prints all its passwords
  for the admin to save. [Operations](operations.md)
- **Oracle:** archived redo used to fill its volume (~0.6 GB/day while idle). It now keeps a compressed daily
  RMAN backup and one day of archived logs. [Oracle backups](trino-database-catalogs.md#oracle-archive-logs-and-backups)
- **Stable NameNode address:** HDFS clients use the ClusterIP Service `hadoop-namenode`, so a NameNode pod
  restart with a new IP no longer breaks Spark, Trino, Impala, or Doris.
