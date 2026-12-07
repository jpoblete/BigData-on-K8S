# Warehouse profile

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

The `warehouse` profile is a Kerberos-secured data warehouse in the `warehouse` namespace, realm `WAREHOUSE.LAB`. It builds on the [`secure`](secure-profile.md) Hive stack and adds **Cassandra**, **Trino**, and **Impala**, all queryable from **Hue**. **Apache Doris** (1 FE, 3 BE) starts and stops with the profile (`HIVECTL_WAREHOUSE_DORIS=0` skips it); see [doris-evaluation.md](doris-evaluation.md). Ranger authorizes HiveServer2 (service `warehouse_hive`; users not named in a policy are denied) and HDFS on the NameNode; see [secure-ranger.md](secure-ranger.md#done-in-warehouse).

> **Entry point:** open the [lab-health](lab-health.md) console at `http://<node-ip>:30891/` (user `admin`,
> `./hiveCtl.sh get passwd warehouse lab-health`). It tests every engine and catalog each minute and links to every
> web UI, one per pod where there are several.

> **Resource warning:** `warehouse` is memory heavy. It requests ~7 CPU and ~31 GiB RAM (limits ~67 GiB) and uses ~20.6 GiB at idle. Run it on a real cluster with 48 GiB+ of Kubernetes memory for meaningful testing; it does not fit a kind / Docker Desktop lab on a laptop. In our tests the `llap` profile runs fine on kind. Full sizing: [README hardware requirements](setup.md#hardware-requirements).

## Components

| Layer | Component | Image / source |
|-------|-----------|----------------|
| KDC | MIT Kerberos | `debian:bookworm-slim` (overlay `overlays/warehouse/krb5kdc`, host list `warehouse-hosts.list`) |
| HDFS | 1 NameNode + 3 DataNodes, `dfs.replication=3` (2 on block storage) | `apache/hadoop:3.4.1` |
| ZooKeeper | SASL/Kerberos | overlay `overlays/warehouse/zookeeper` |
| Cassandra (Kerberos ring) | 3 nodes, Kerberos-only auth | `jpoblete73/cassandra-kerberos:4.1.12` (custom, amd64 + arm64, see below) |
| Cassandra (`trino` DC) | 1 node (`cassandra-trino`), password auth + mTLS, read by Trino | `jpoblete73/cassandra-kerberos:4.1.12` (overlay `overlays/warehouse/cassandra-trino`) |
| MySQL | Hive metastore + Ranger DB, plus `bigdata` database for Trino | `mysql:8.4` (overlay `overlays/warehouse/mysql`) |
| PostgreSQL | `bigdata` database (schema `bigdata`) for Trino | `postgres:16` (component `components/postgres`) |
| Oracle | `bigdata` for Trino (user/schema `bigdata`, quoted in SQL) | `container-registry.oracle.com/database/free:23.9.0.0-amd64` (23ai Free, component `components/oracle`) |

Trino database catalogs (MySQL, PostgreSQL, Oracle) and their setup are in [trino-database-catalogs.md](trino-database-catalogs.md).
Backup, restore, cleanup, and live-cluster notes are in [operations-notes.md](operations-notes.md).

### Image sources (portability)

Every image the warehouse namespace runs is public or hosted in this repo's Docker Hub account, so the stack deploys to another cluster without logins:

| Image | Source |
| --- | --- |
| `apache/hadoop:3.4.1`, `apache/hive:nightly`, `gethue/hue:latest`, `mysql:8.4`, `postgres:16`, `trinodb/trino:484`, `zookeeper:3.8`, `debian:bookworm-slim` | Public upstream (Docker Hub) |
| `jpoblete73/cassandra-kerberos:4.1.12` | Docker Hub (this repo's account); multi-arch amd64 + arm64 |
| `jpoblete73/ranger:2.4.0` | Docker Hub multi-arch tag: upstream `apache/ranger:2.4.0` (arm64, the only platform upstream publishes for 2.4.0) + `jpoblete73/ranger:2.4.0-amd64` built from `docker/ranger-admin` |
| `jpoblete73/oracle-free:23.9.0.0-amd64` | Docker Hub copy of Oracle's `container-registry.oracle.com/database/free:23.9.0.0-amd64` |

Oracle's original registry requires a login and license acceptance, which is why the copy is hosted here.
| Ranger | Admin (Hive policies) | overlay `overlays/warehouse/ranger` |
| Hive | Metastore + HiveServer2 (Kerberos), LLAP | `apache/hive:nightly` |
| Trino | 1 coordinator + 2 workers, Trino 484 | `trinodb/trino:484` |
| Impala | statestored + catalogd + 3 impalad (one per DataNode node), Impala 4.5.3 | `apache/impala:4.5.3-statestored`, `jpoblete73/impala:4.5.3-{catalogd,impalad_coord_exec}-hive4` (custom, see below; overlay `overlays/warehouse/impala`, amd64 only) |
| Hue | Hive + Trino interpreters | `hive-on-k8s/hue-trino` (custom, see below) |

## Startup and shutdown order

Startup: KDC → ZooKeeper / Hadoop (1 NN + 3 DN) → Cassandra ring → Cassandra `trino` DC → MySQL → PostgreSQL → Oracle → Ranger → Hive Metastore → LLAP → HiveServer2 → Impala → Trino → Hue.

On start, `hiveCtl.sh` also provisions what used to be manual: the Trino database passwords in `hive-credentials`, each database's `bigdata` schema and `trino` user (`components/*/setup/apply-bigdata-schema.sh`, idempotent), and the Cassandra `trino` DC (internal CA, server and Trino client keystores, the `trino@WAREHOUSE.LAB` superuser role, `trino` replication on every keyspace, and `nodetool rebuild` when replication was added). Existing Secrets and data are kept.
Shutdown is the reverse.

```bash
./hiveCtl.sh start warehouse
./hiveCtl.sh stop warehouse
```

## Custom images

These are our own builds. Each Dockerfile or source file carries an in-file label stating whether it is original or a modification of upstream.

### `hive-on-k8s/cassandra-kerberos:4.1.12` (`docker/cassandra-kerberos`)

Cassandra 4.1.12 with the Kerberos SASL authenticator. Built from `authenticator-src/` (Maven reactor: `base` + `cassandra-4.1`, shaded into one jar).

- `base/.../BaseKerberosAuthenticator.java`: **unmodified** upstream (Instaclustr `cassandra-kerberos` v4.1.0-1.0.0).
- `cassandra-4.1/.../KerberosAuthenticator.java`: **modified** — the role lookup passes `Dispatcher.RequestTime.forImmediateExecution()` instead of `System.nanoTime()`, required by Cassandra 4.1.12 (the upstream 4.1.0 jar fails with `NoSuchMethodError` on `SelectStatement.execute`).
- `docker-entrypoint-krb5.sh`: verifies reverse DNS, writes the Kerberos properties, runs `kinit` for the `cassandra` service principal.
- `cql-krb.py`: a GSSAPI CQL client that canonicalises peer IPs to FQDNs so the principal matches the KDC.

The unused upstream jar `cassandra-kerberos-4.1.0-1.0.0.jar` is kept out of the image; it is not referenced by the build.

### `jpoblete73/impala:4.5.3-*-hive4` (`docker/impala-hive4`)

`apache/impala:4.5.3-catalogd` and `-impalad_coord_exec` with one class replaced in `impala-frontend`: `org.apache.impala.compat.MetastoreShim` (**modified** from the 4.5.3 tag). The upstream images are built against Cloudera Hive and reject any table whose metastore `accessType` is unset; Hive 4 leaves it unset unless the client sends processor capabilities, which catalogd's table load does not. The patched class treats unset as `READWRITE`; tables the metastore does mark keep their value. ACID and bucketing checks are unchanged.

```bash
for role in catalogd impalad_coord_exec; do
  docker buildx build --platform linux/amd64 --build-arg ROLE=$role \
    -t jpoblete73/impala:4.5.3-$role-hive4 --push docker/impala-hive4
done
```

### `hive-on-k8s/hue-trino` (`docker/hue-trino`)

`gethue/hue:latest` bundles SQLAlchemy 1.3.8, which cannot load `sqlalchemy-trino`. This image upgrades SQLAlchemy to **1.4.x** and installs `sqlalchemy-trino==0.5.0` and `trino==0.329.0` into Hue's own venv (`/usr/share/hue/build/env`). It is built for `linux/amd64` because the upstream base is amd64 only.

```bash
docker build --platform linux/amd64 -t hive-on-k8s/hue-trino:latest docker/hue-trino
kind load docker-image hive-on-k8s/hue-trino:latest --name desktop
```

## Hue → Trino and Cassandra

Hue has a `trino` interpreter (`sqlalchemy` interface, `trino://…/hive/default`). Cassandra is reached through Trino's `cassandra` catalog, not directly from Hue.

Verified: from the Hue pod, SQLAlchemy lists the `hive` schema (`default`) and the `cassandra` catalog's keyspaces (including `system_auth`). HiveServer2 (10000) and Trino (8080) are reachable over TCP from Hue.

Not yet verified: running a query end to end through Hue's UI for both Hive and Trino.

Known cosmetic issue: the Tables panel shows orange warnings for queries that use `catalog.schema.table` names or `WITH`. Hue 4.12 takes the editor's SQL dialect from the interpreter section name, ignores a `dialect=` key, and ships no `trino` parser, so the Trino editor uses the generic parser. That parser reads `hive.demo.clickstream` as table `demo` in database `hive`, and treats `WITH` names as tables. Renaming the section to `[[[presto]]]` picks the Presto parser and removes the warnings, but results then never show: the editor only tracks Trino's `next_uri` when the type is `trino` (tried and reverted 2026-11-21). With the right schema selected in the editor, short table names (`FROM clickstream`) avoid the first warning.

The right assist panel ("Tables") is not reliable outside Hive and Impala. For Trino and Doris it usually stays empty or fills in only sometimes (it cannot resolve three-part names); Postgres, MySQL, and Oracle have not been tested. Hue has no setting to turn it off: collapse it with the chevron at its top edge (remembered per browser, for all editors).

Pin the Hue image by digest (`overlays/warehouse/hue/statefulset.yaml`). With `gethue/hue:latest`, each node keeps whichever build it pulled first, and a pod that moves to a node with an older build fails every login against the newer schema ("Field 'session_hash' doesn't have a default value").

## Trino SQL vs HiveQL

Trino and Hive read the same metastore tables but speak different SQL dialects. A query written in Hue's Trino editor usually fails in the Hive editor, and the reverse. Impala's dialect is closer to HiveQL, but it is a third dialect.

References:

- Trino: [SQL statements](https://trino.io/docs/current/sql.html), [functions and operators](https://trino.io/docs/current/functions.html), [Hive connector](https://trino.io/docs/current/connector/hive.html).
- Hive: [LanguageManual](https://cwiki.apache.org/confluence/display/Hive/LanguageManual), [built-in functions (UDFs)](https://cwiki.apache.org/confluence/display/Hive/LanguageManual+UDF), [windowing and analytics](https://cwiki.apache.org/confluence/display/Hive/LanguageManual+WindowingAndAnalytics), [GROUPING SETS / ROLLUP](https://cwiki.apache.org/confluence/display/Hive/Enhanced+Aggregation%2C+Cube%2C+Grouping+and+Rollup).
- Impala: [SQL reference](https://impala.apache.org/docs/build/html/topics/impala_langref.html).

Differences that come up in this lab's samples:

| Trino | HiveQL |
|-------|--------|
| `hive.demo.clickstream` (catalog.schema.table) | `demo.clickstream` (database.table) |
| `CAST(x AS varchar)` | `CAST(x AS STRING)` (`varchar` needs a length) |
| `date_diff('minute', a, b)` | `(unix_timestamp(b) - unix_timestamp(a)) / 60` |
| `bool_or(cond)` | `max(IF(cond, 1, 0)) = 1` |
| `count_if(cond)` | `sum(IF(cond, 1, 0))` |
| `approx_percentile(x, 0.5)` | `percentile_approx(x, 0.5)` |
| `GROUP BY ROLLUP (a, b)` | `GROUP BY a, b WITH ROLLUP` (newer Hive also accepts `ROLLUP (a, b)`) |
| `grouping(a, b)` (bitmask over several columns) | `grouping(a)` per column, or `GROUPING__ID` |
| `GROUP BY 1, 2` | Column names (positions need `hive.groupby.position.alias=true`) |
| `MATCH_RECOGNIZE`, `max_by`, `UNNEST` | Not available (`LATERAL VIEW explode()` replaces `UNNEST`) |

The samples in [`samples/trino/`](../samples/trino/) are Trino SQL; run them in the Trino editor. [`samples/hive/clickstream-funnel.hql`](../samples/hive/clickstream-funnel.hql) is the HiveQL translation of the clickstream funnel and returns the same rows in the Hive editor (verified 2026-11-21).

## Cassandra for Trino (two datacenters)

Trino's Cassandra connector supports only `PASSWORD` auth, so it can't read the Kerberos ring directly. The ring (`cassandra-0..2`, DC `warehouse`, RF=3) stays Kerberos-only. A single node `cassandra-trino` in a second DC, `trino` (RF=1), joins the same cluster with `PasswordAuthenticator` and mutual TLS; Trino reads and writes only that DC, and replication keeps the two DCs in sync. Design and provisioning steps: [cassandra-trino-two-dc-design.md](cassandra-trino-two-dc-design.md).

`hiveCtl.sh start warehouse` starts `cassandra-trino` after the ring and provisions its certificates, role, and replication when they're missing.

## Impala

Impala shares the Hive Metastore with Hive and Trino, so all three engines see the same tables and HDFS files. Trino has no Impala connector; Trino and Impala meet at the metastore, not through each other.

- **Automatic sync.** The metastore runs `DbNotificationListener` (`hive.metastore.transactional.event.listeners`), and catalogd polls its events. Tables created or altered from Hive or Trino appear in Impala within seconds, without `INVALIDATE METADATA`. Databases created before the listener was enabled need one `INVALIDATE METADATA` in Impala.
- **File format.** Create shared tables as ORC (the Trino `hive` catalog default here, `hive.storage-format=ORC`). Impala can't read Trino-written Parquet: `uses an unsupported encoding: DELTA_LENGTH_BYTE_ARRAY`.
- **Trino reading Impala tables.** Query them as `hive.<db>.<table>`.

| Pod | Role | Kerberos principal |
|-----|------|--------------------|
| `impala-statestored-0` | Cluster membership | `impala/impala-statestored-0.impala-headless.warehouse.svc.cluster.local` |
| `impala-catalogd-0` | Reads the Hive Metastore (both HMS pods, SASL), polls HMS events, sends metadata to the impalads | `impala/impala-catalogd-0...` |
| `impalad-0..2` | Coordinator + executor | `impala/impalad-N...` |

Placement: each `impalad` must run on a node that has a `hadoop-datanode` pod, and no two `impalad`s share a node. The DataNodes stay on their nodes because their local-path PVs are node-bound, and in `warehouse` one DataNode per node is now required (it was only preferred). After a restore that moves the volumes, the `impalad`s follow.

Reads are remote. `impalad` and the DataNode have different pod IPs, so Impala does not count any block as local, and short-circuit reads are off (no shared socket). Traffic stays on the node when the scan lands next to the data. Real locality would need host networking on both the DataNodes and `impalad`.

HDFS access is as user `impala`, a `supergroup` member created by the NameNode setup script. Clients connect to Service `impala` (`21050` HS2 protocol, `21000` Beeswax, `25000` web UI) with Kerberos:

The impalad image ships no `impala-shell`; use Hue's Impala editor, or a client with Kerberos (a ticket for any
`WAREHOUSE.LAB` principal). Connect to the Service name, not a pod: impalad serves clients as
`impala/impala.warehouse.svc.cluster.local`, so a ticket for `impala/impalad-0...` fails with
`found in keytab but does not match`:

```bash
impala-shell -k -i impala.warehouse.svc.cluster.local:21000
# or Python (pip install impyla kerberos pure-sasl):
python -c "from impala.dbapi import connect; c=connect(host='impala.warehouse.svc.cluster.local', port=21050, auth_mechanism='GSSAPI', kerberos_service_name='impala').cursor(); c.execute('select count(*) from demo.clickstream'); print(c.fetchall())"
```

Hue has an **Impala** editor (`[impala]` in `overlays/warehouse/hue/configmap.yaml`): the HS2 protocol on Service `impala:21050` with Hue's own Kerberos ticket, no impersonation (queries run as `hue`). Any impalad can coordinate:

- Every impalad keytab also holds `impala/impala.warehouse.svc.cluster.local`, exported once with `ktadd -norandkey` so all three share the key. impalad serves clients with it (`-principal`) and keeps `impala/<pod fqdn>` for daemon traffic (`-be_principal`). `start warehouse impala` adds it when missing.
- Service `impala` uses `sessionAffinity: ClientIP`: an HS2 session and its query handles live on one coordinator, and Hue may reconnect to fetch results. With one Hue pod this gives failover (a coordinator that fails readiness leaves the Service), not load spreading. Verified 2026-11-20: deleting the coordinator Hue was pinned to sent the next query to another impalad with no Hue change.

Hue stays at one pod by decision. More Hue pods would spread Impala traffic only loosely (affinity hashes client IPs, it does not round-robin), and the coordinators are not the bottleneck. Scale Hue for its own availability instead (two pods is enough). That needs `hue-1`/`hue-2` Kerberos principals in `warehouse-hosts.list`, the `hue-migrate` init container running on one pod only (it migrates the shared MySQL database and resets `admin` on every start), and `hiveCtl.sh` port-forward and NodePort helpers that don't assume `hue-0`. Sessions and query history are already in MySQL with one `hue-secret-key`, so users can move between pods.

### Query profiles

Each coordinator keeps the profiles of its last 100 queries in memory (`-query_log_size`) and serves them on its web UI (port `25000`); they are lost when the pod restarts. The query ID is in Hue's query output (`Query <id> 100% Complete`). Since the Service may have sent the query to any impalad, ask all three. The impalad image has no `curl`, so run it from `hue-0`; an impalad that doesn't know the query still answers 200 with a short error, hence the `grep`:

```bash
QID=d9495254cb968ed5:829f8d6b00000000
for i in 0 1 2; do
  kubectl -n warehouse exec hue-0 -c hue -- \
    curl -s "http://impalad-$i.impala-headless.warehouse.svc.cluster.local:25000/query_profile_plain_text?query_id=$QID" \
    > /tmp/profile-$QID.txt
  grep -q "Query (id=$QID)" /tmp/profile-$QID.txt && { echo "impalad-$i coordinated it: /tmp/profile-$QID.txt"; break; }
done
```

Other pages take the same `query_id`: `query_summary` (exec summary), `query_plan`, `query_profile_encoded`. To browse, `kubectl -n warehouse port-forward pod/impalad-0 25000:25000` and open `http://localhost:25000/queries`. In `impala-shell`, `profile;` right after a query prints it.

Hue's **Jobs → Queries** tab (Job Browser, `daemon_api_port=25000`) lists queries and profiles too, but it reaches the web UI through Service `impala`, and ClientIP affinity is per Service port, so it shows only the coordinator that port-25000 traffic is pinned to. Use the loop above when a query is missing there. The YARN/Spark tabs of the Job Browser are empty (no YARN in this profile).

On a cluster whose KDC predates Impala, `start warehouse impala` re-applies the KDC host list, creates the missing `impala/*` principals, and refreshes `kerberos-keytabs`.

## Replacing Sqoop and Oozie

Neither is deployed, and both are blacklisted in Hue (`app_blacklist`). Sqoop runs imports as MapReduce jobs and
Oozie launches every action on YARN; this lab has no YARN, and Sqoop was retired to the Apache Attic in 2021.

### Database ↔ lake copies (instead of Sqoop)

Trino already has `postgres`, `mysql`, and `oracle` catalogs next to `hive` and `iceberg`, so a copy is one SQL
statement. Verified 2026-12-02 (Hive `INSERT` and `default` on 2026-12-03) with `bigdata.sample_customers` (3 rows) in each database:

```sql
-- Import (sqoop import): database table -> Hive table
CREATE TABLE hive.demo.customers AS SELECT * FROM postgres.bigdata.sample_customers;

-- Export (sqoop export): lake table -> database table
CREATE TABLE postgres.bigdata.customers_export AS SELECT * FROM hive.demo.customers;

-- Incremental append (sqoop --incremental append): use Iceberg
CREATE TABLE iceberg.demo.customers AS SELECT * FROM postgres.bigdata.sample_customers WHERE id <= 2;
INSERT INTO iceberg.demo.customers
SELECT * FROM postgres.bigdata.sample_customers
WHERE id > (SELECT coalesce(max(id), 0) FROM iceberg.demo.customers);

-- Upsert (sqoop --incremental lastmodified --merge-key): MERGE on Iceberg
MERGE INTO iceberg.demo.customers t USING mysql.bigdata.sample_customers s ON t.id = s.id
WHEN MATCHED THEN UPDATE SET name = s.name, city = s.city
WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.name, s.city);
```

What to know:

- **HDFS permissions.** Trino and Spark write as `trino` and `spark`. The Ranger HDFS policy "warehouse external -
  doris" grants `doris`, `trino`, and `spark` rwx on `/warehouse/tablespace/external/hive`, so any external
  database works, including `default` (owned by `hive`). Without it, writes fail with `Error creating ORC file`
  (Trino) or `Permission denied: user=spark` (Spark).
- **Hive tables: INSERT yes, UPDATE no.** The metastore registers Trino-created tables as `EXTERNAL`, so Trino needs
  `hive.non-managed-table-writes-enabled=true` (set in `trino/hive.properties`) to `INSERT` into them.
  `UPDATE`/`DELETE`/`MERGE` need transactional (managed ACID) Hive tables, which Trino cannot create. Use Iceberg
  for upserts.
- **Iceberg tables: INSERT from every engine.** Verified 2026-12-03 on a table created in Hive
  (`CREATE TABLE demo.ice_hive (...) STORED BY ICEBERG`, external, Parquet, format v2): Hive, Trino
  (`iceberg.demo.ice_hive`), Spark, and Doris each inserted a row, and all four rows were visible in Hive. Hive
  also inserts into Iceberg tables created by Trino.
- **No saved jobs or last-value tracking.** Sqoop's `--last-value` bookkeeping becomes the `max(id)` (or
  `max(updated_at)`) subquery above, and the job definition becomes a scheduled SQL file.

#### Spark JDBC (large, parallel copies)

Trino reads a JDBC table in a single split. Spark's JDBC reader splits on a numeric column, like Sqoop's mappers.
The Spark image has no JDBC drivers; `--packages` fetches them. Verified 2026-12-03 (read, write to Iceberg and
Hive, export back to PostgreSQL):

```python
# spark-submit --conf spark.jars.ivy=/tmp/ivy --packages org.postgresql:postgresql:42.7.4 copy.py
url = "jdbc:postgresql://postgres.warehouse.svc.cluster.local:5432/bigdata"
props = {"user": "trino", "password": pw, "driver": "org.postgresql.Driver"}
df = spark.read.jdbc(url, "bigdata.sample_customers", column="id", lowerBound=1, upperBound=3,
                     numPartitions=3, properties=props)
df.writeTo("iceberg.demo.customers").create()          # or df.write.saveAsTable("demo.customers")
spark.table("iceberg.demo.customers").write.jdbc(url, "bigdata.customers_export", mode="overwrite",
                                                 properties=props)
```

Spark caps partitions at `upperBound - lowerBound`, so the 3-row test ran 2 partitions.

#### Doris JDBC catalogs

Doris now has permanent `mysql`, `postgres`, and `oracle` catalogs (`overlays/warehouse/doris/catalogs.sql`, see
[doris-evaluation.md](doris-evaluation.md)). The example below is the 2026-12-03 test. Doris downloads the driver
from `driver_url`, so the Doris pods need internet access:

```sql
CREATE CATALOG pg PROPERTIES (
  "type"="jdbc", "user"="trino", "password"="...",
  "jdbc_url"="jdbc:postgresql://postgres.warehouse.svc.cluster.local:5432/bigdata",
  "driver_url"="https://repo1.maven.org/maven2/org/postgresql/postgresql/42.7.4/postgresql-42.7.4.jar",
  "driver_class"="org.postgresql.Driver");
-- MySQL: jdbc:mysql://mysql.warehouse.svc.cluster.local:3306/bigdata, mysql-connector-j 8.4.0, com.mysql.cj.jdbc.Driver
```

Import into Iceberg (CTAS), incremental `INSERT ... WHERE id > max(id)`, `INSERT` into Hive, and export with
`INSERT INTO pg.bigdata.<existing table>` all worked. `MERGE INTO` on Iceberg ran without error. CTAS into a
**Hive** table fails with `hive catalog doesn't support column with 'NOT NULL'` when the source has a primary
key; create the Hive table first, then `INSERT`.

### Scheduling (instead of Oozie)

There is no job orchestrator in this lab. Options, from lightest to heaviest:

- **Kubernetes CronJobs** running `trino --execute`, `beeline`, or `spark-submit` with a keytab. No new services;
  dependencies between steps go in one script.
- **Apache Airflow**, the usual Oozie replacement: DAGs with dependencies and retries, a KubernetesExecutor, and
  Trino, Hive, and Spark operators. Adds its own UI, scheduler, and database, and needs keytabs for Kerberos.
- **Argo Workflows**: Kubernetes-native DAGs, fewer data-tool integrations.

None of these appears in Hue's left menu; Hue's Scheduler only drives Oozie. Newer Hue releases can schedule
queries through Hue's own task server (Celery and Redis); not checked for this Hue build.

## Ports and access

| Service | Port | Note |
|---------|------|------|
| Hue | `8889` (port-forward) · NodePort `30890` | Own range; does not conflict with `secure` (`8888` / `30889`) |
| HiveServer2 | Thrift `31040`, HTTP `31041`, Web UI `31042` (NodePorts) · forwards `11400` / `11401` / `11402` | Own range; `secure` uses `31030–31032` / `11300–11302` |

`secure` and `warehouse` can run at the same time on the port side. Both still compete for the same cluster CPU, memory, and disk; see the hardware notes in the README.

## Secrets

| Secret | Keys | Purpose |
|--------|------|---------|
| `kerberos-keytabs` | per-pod keytabs | Kerberos principals (synced from the KDC PVC by `hiveCtl`) |
| `cassandra-trino-role` | `username`, `password` | Trino's superuser role on the `trino` DC. Generated by `hiveCtl.sh` on first start. |
| `cassandra-trino-tls`, `trino-cassandra-tls`, `trino-cassandra-client-tls` | keystores, truststores, passwords, PEM client cert | mTLS between Trino and the `trino` DC, signed by an internal CA. Generated by `hiveCtl.sh` on first start. |

Keytab resync for this profile: `./hiveCtl.sh resync-keytabs warehouse` refreshes the Secret. Restart the Kerberos pods in `warehouse` afterward; only `secure` restarts automatically.

## Status

| Item | State |
|------|-------|
| Kerberos ring (3 Cassandra nodes), authenticated query | Verified |
| Trino (coordinator + 2 workers), Hive and Cassandra catalogs | Verified |
| Hue SQLAlchemy → Trino (`hive`, `cassandra` catalogs) | Verified |
| Hue → HiveServer2 TCP | Verified |
| Hue → Hive query through UI | Not yet verified |
| Hue → Trino query through UI | Not yet verified |
| Fresh cluster bring-up from zero | Not yet verified |
| Impala (catalogd ↔ Hive 4 metastore, queries on HDFS and Iceberg tables) | Verified (2026-11-20) |
| Hue → Impala editor | Verified via Hue's client (`INSERT`, `SELECT`, Iceberg `GROUP BY`) |
| Cloudera / EC2 deployment | Not started |

## What a healthy warehouse looks like

Reference snapshot from the live cluster (2026-11-21): 1 control-plane node and 5 workers, `warehouse` fully up with Ranger, Trino, and Impala. 29 pods, all `1/1 Running` with 0 restarts.

```text
$ kubectl get nodes -o wide
NAME                          STATUS   ROLES           AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION   CONTAINER-RUNTIME
ip-10-0-44-129.ec2.internal   Ready    llap            25d   v1.34.3   10.0.44.129   <none>        Ubuntu 22.04.5 LTS   6.8.0-1051-aws   containerd://2.1.4
ip-10-0-46-20.ec2.internal    Ready    llap            25d   v1.34.3   10.0.46.20    <none>        Ubuntu 22.04.5 LTS   6.8.0-1051-aws   containerd://2.1.4
ip-10-0-64-153.ec2.internal   Ready    llap            25d   v1.34.3   10.0.64.153   <none>        Ubuntu 22.04.5 LTS   6.8.0-1051-aws   containerd://2.1.4
ip-10-0-70-68.ec2.internal    Ready    llap            25d   v1.34.3   10.0.70.68    <none>        Ubuntu 22.04.5 LTS   6.8.0-1051-aws   containerd://2.1.4
ip-10-0-78-233.ec2.internal   Ready    control-plane   25d   v1.34.3   10.0.78.233   <none>        Ubuntu 22.04.5 LTS   6.8.0-1051-aws   containerd://2.1.4
ip-10-0-86-220.ec2.internal   Ready    llap            25d   v1.34.3   10.0.86.220   <none>        Ubuntu 22.04.5 LTS   6.8.0-1051-aws   containerd://2.1.4

$ kubectl get pods -n warehouse -o wide
NAME                   READY   STATUS    RESTARTS   AGE     IP               NODE                          NOMINATED NODE   READINESS GATES
cassandra-0            1/1     Running   0          3d19h   10.233.103.118   ip-10-0-70-68.ec2.internal    <none>           <none>
cassandra-1            1/1     Running   0          3d19h   10.233.96.108    ip-10-0-46-20.ec2.internal    <none>           <none>
cassandra-2            1/1     Running   0          3d19h   10.233.112.181   ip-10-0-86-220.ec2.internal   <none>           <none>
cassandra-trino-0      1/1     Running   0          2d22h   10.233.96.140    ip-10-0-46-20.ec2.internal    <none>           <none>
hadoop-datanode-0      1/1     Running   0          20h     10.233.96.11     ip-10-0-46-20.ec2.internal    <none>           <none>
hadoop-datanode-1      1/1     Running   0          20h     10.233.112.184   ip-10-0-86-220.ec2.internal   <none>           <none>
hadoop-datanode-2      1/1     Running   0          20h     10.233.103.120   ip-10-0-70-68.ec2.internal    <none>           <none>
hadoop-namenode-0      1/1     Running   0          20h     10.233.74.33     ip-10-0-44-129.ec2.internal   <none>           <none>
hivemetastore-0        1/1     Running   0          19h     10.233.74.44     ip-10-0-44-129.ec2.internal   <none>           <none>
hivemetastore-1        1/1     Running   0          19h     10.233.77.171    ip-10-0-64-153.ec2.internal   <none>           <none>
hiveserver2-0          1/1     Running   0          15h     10.233.77.177    ip-10-0-64-153.ec2.internal   <none>           <none>
hiveserver2-1          1/1     Running   0          15h     10.233.74.60     ip-10-0-44-129.ec2.internal   <none>           <none>
hue-0                  1/1     Running   0          16h     10.233.74.50     ip-10-0-44-129.ec2.internal   <none>           <none>
impala-catalogd-0      1/1     Running   0          19h     10.233.74.47     ip-10-0-44-129.ec2.internal   <none>           <none>
impala-statestored-0   1/1     Running   0          20h     10.233.77.167    ip-10-0-64-153.ec2.internal   <none>           <none>
impalad-0              1/1     Running   0          18h     10.233.96.164    ip-10-0-46-20.ec2.internal    <none>           <none>
impalad-1              1/1     Running   0          18h     10.233.112.188   ip-10-0-86-220.ec2.internal   <none>           <none>
impalad-2              1/1     Running   0          18h     10.233.103.126   ip-10-0-70-68.ec2.internal    <none>           <none>
krb5kdc-0              1/1     Running   0          3d19h   10.233.96.110    ip-10-0-46-20.ec2.internal    <none>           <none>
llapdaemon-0           1/1     Running   0          3d19h   10.233.103.119   ip-10-0-70-68.ec2.internal    <none>           <none>
llapdaemon-1           1/1     Running   0          3d19h   10.233.112.182   ip-10-0-86-220.ec2.internal   <none>           <none>
mysql-0                1/1     Running   0          3d19h   10.233.74.236    ip-10-0-44-129.ec2.internal   <none>           <none>
oracle-0               1/1     Running   0          3d19h   10.233.77.164    ip-10-0-64-153.ec2.internal   <none>           <none>
postgres-0             1/1     Running   0          3d19h   10.233.74.237    ip-10-0-44-129.ec2.internal   <none>           <none>
ranger-0               1/1     Running   0          3d19h   10.233.96.116    ip-10-0-46-20.ec2.internal    <none>           <none>
trino-coordinator-0    1/1     Running   0          2d22h   10.233.74.247    ip-10-0-44-129.ec2.internal   <none>           <none>
trino-worker-0         1/1     Running   0          2d22h   10.233.96.141    ip-10-0-46-20.ec2.internal    <none>           <none>
trino-worker-1         1/1     Running   0          2d22h   10.233.74.246    ip-10-0-44-129.ec2.internal   <none>           <none>
zookeeper-0            1/1     Running   0          3d19h   10.233.96.111    ip-10-0-46-20.ec2.internal    <none>           <none>
```

What to check against this snapshot (pod IPs, node names, and ages will differ):

| Component | Pods | Healthy placement |
|-----------|------|-------------------|
| KDC, ZooKeeper | `krb5kdc-0`, `zookeeper-0` | Any worker |
| HDFS | `hadoop-namenode-0`, `hadoop-datanode-0..2` | Three DataNodes on three different nodes (required anti-affinity) |
| Impala | `impala-statestored-0`, `impala-catalogd-0`, `impalad-0..2` | Each `impalad` on a DataNode node, one per node. Here `impalad-0/1/2` share `ip-10-0-46-20`, `-86-220`, `-70-68` with `hadoop-datanode-0/1/2` |
| Hive | `hivemetastore-0/1`, `hiveserver2-0/1`, `llapdaemon-0/1` | LLAP daemons on `node-role.kubernetes.io/llap` workers |
| Cassandra | `cassandra-0..2` (Kerberos ring), `cassandra-trino-0` (`trino` DC) | Ring members on different nodes |
| Trino | `trino-coordinator-0`, `trino-worker-0/1` | Any worker |
| Databases | `mysql-0`, `postgres-0`, `oracle-0` | Any worker |
| Ranger, Hue | `ranger-0`, `hue-0` | Any worker; one Hue pod by design |

Nothing runs on the control-plane node except `impalad`, which tolerates it but only lands there if a DataNode does. A pod stuck `Pending` usually means a node-bound local-path PV whose node is gone, or an `impalad` with no free DataNode node. `0/1 Running` for long on `hadoop-namenode-0` means it is waiting for 3 live DataNodes. `./hiveCtl.sh status` gives the same view per component with ready/total counts.
