# Spark and Iceberg on the secure and warehouse profiles

Usage Notice: This project is not meant for commercial use without permission and proper credit.
Author: j.martinez.poblete@gmail.com

Spark 3.5.9 runs natively on Kubernetes (no YARN) next to Hive, Trino, and Impala, and reads and writes the
same Iceberg tables. Keep this runbook next to `trino-iceberg-runbook.md`.

## Layout

| Piece | Where | Notes |
|---|---|---|
| `spark-client-0` | `components/spark/statefulset.yaml` | Idle edge pod. The driver runs here (client mode); executors are pods owned by it. An init container downloads `iceberg-spark-runtime-3.5_2.12` 1.12.0 from Maven Central. |
| `spark-history-0` | same file | History Server on `hdfs:///spark-history`. NodePort `31180` (`secure`), `31181` (`warehouse`). |
| `spark-conf` ConfigMap | `overlays/<profile>/spark/` | `spark-defaults.conf`, a metastore-client-only `hive-site.xml`, and the profile's `core-site.xml` / `hdfs-site.xml`. Also mounted into executors (`spark.kubernetes.hadoop.configMapName`). |
| Principals | KDC host lists | `spark/spark-client-0.spark-headless.<ns>.svc.cluster.local` and `spark/spark-history-0...`, mapped to the HDFS user `spark`. |
| `spark-thrift-0` | same file | Spark Thrift Server (HiveServer2 protocol) on `10000`, Kerberos, `doAs=false`. Principal `hive/spark-thrift-0.spark-headless.<ns>.svc.cluster.local`, because Hue reuses the Hive service name. Executors scale 0 to 4 with dynamic allocation. Backs Hue's **Spark SQL** editor. |
| Hive 3.1.3 client | `components/spark/hive-3.1.3-jars.txt` | 141 JARs (~157 MB) plus `iceberg-hive-runtime` 1.6.1, downloaded by the init container into `/opt/spark/extra-jars/hive`. Used by `spark_catalog` for plain Hive tables. |
| Iceberg REST catalog | `overlays/<profile>/hivemetastore/` | Served by each metastore on port `9001`, path `/iceberg`. |

`./hiveCtl.sh start <profile> spark` adds the principals to a KDC that predates Spark, syncs the
`kerberos-keytabs` Secret, and creates `/spark-history` (sticky, `1777`) and `/user/spark`.

Spark writes each event log with mode `770` as the submitting user (`hive` for the Thrift Server), so
`/spark-history` also carries a default ACL `user:spark:r-x`. Without it the History Server log shows
`Permission denied: user=spark, access=READ` and the UI lists no applications. The Thrift Server never finishes,
so it and the Spark SQL canary queries appear under **Show incomplete applications**, in its **SQL** tab. On a
profile started before the ACL existed, run:
`hdfs dfs -setfacl -m default:user:spark:r-x,default:mask::rwx /spark-history`, then
`hdfs dfs -setfacl -m user:spark:r-- <each existing file>`, then restart `spark-history-0`.

## Usage

```bash
kubectl exec -it -n warehouse spark-client-0 -c spark -- spark-sql
```

```sql
SELECT count(*) FROM iceberg.default.iceberg_orc_3_1;            -- table written by Hive
CREATE NAMESPACE IF NOT EXISTS iceberg.spark_lab
  LOCATION 'hdfs://nameservice:8020/user/spark/warehouse/spark_lab.db';
CREATE TABLE iceberg.spark_lab.orders (id BIGINT, status STRING, amount DOUBLE) USING iceberg;
MERGE INTO iceberg.spark_lab.orders t USING ... ;                   -- Iceberg row-level operations
SELECT * FROM iceberg.spark_lab.orders.snapshots;
```

Trino reads the same table as `iceberg.spark_lab.orders`. Create Spark databases under `/user/spark`: the
Hive warehouse directories are owned by `hive` with mode `755`.

## Catalogs and table names

Spark has two catalogs over the same metastore, so both list the same databases and tables:

| Catalog | Implementation | Loads |
|---|---|---|
| `spark_catalog` (default) | Iceberg `SparkSessionCatalog` | Iceberg tables through the REST catalog; everything else through the Hive 3.1.3 client. |
| `iceberg` | Iceberg `SparkCatalog`, `type=rest` | Iceberg tables only. |

So these return the same rows:

```sql
SELECT count(*) FROM default.iceberg_orc_3_1;          -- bare name, Iceberg table
SELECT count(*) FROM iceberg.default.iceberg_orc_3_1;  -- explicit catalog
SELECT count(*) FROM demo.clickstream;                 -- plain Hive table (Hive 3.1.3 client)
```

What to expect:

- **Plain (non-ACID) Hive tables:** read and write. The Hive 3.1.3 client uses metastore calls that Hive 4
  still serves; Spark's bundled Hive 2.3 client does not.
- **Hive ACID tables:** not readable. Spark cannot read their delta files; use Hive, Trino, or Impala.
- **Iceberg tables:** read, write, `MERGE`, metadata tables (`.snapshots`, `.history`) in either catalog.
  Create new Iceberg tables with `USING iceberg`.
- **Table listings** (`SHOW TABLES`, Hue's table browser) go through the Hive 3.1.3 client even for Iceberg
  tables. It needs `HiveIcebergStorageHandler` on its classpath, which only `iceberg-hive-runtime` 1.6.1 (the
  last release) provides. It is loaded inside the Hive client only; queries use the Iceberg 1.12 runtime.

## Spark SQL in Hue

Hue's **Spark SQL** editor (`sparksql` interpreter, `interface=hiveserver2`) connects to
`spark-thrift-0.spark-headless.<ns>.svc.cluster.local:10000` (`[spark]` in the Hue ConfigMap, `use_sasl=true`).

- **Identity:** Hue authenticates as `hive` and sends `hive.server2.proxy.user`. The Thrift Server has
  `doAs=false`, so every query runs as `hive`, whoever is logged into Hue.
- **Left panel:** lists the databases of `spark_catalog` only. Hue has no catalog switcher for HiveServer2
  connections, so **there is no `iceberg` entry**. That is expected: Iceberg tables appear under their
  databases (`default.iceberg_orc_3_1`, `spark_lab.orders`) and open with their bare names.
- **First query** after a quiet period takes longer: the Thrift Server keeps no executors when idle
  (dynamic allocation 0 to 4, 120 s idle timeout) and starts executor pods on demand.
- **Errors** appear in the Hue result pane with the Spark stack trace; the full log is
  `kubectl logs -n <ns> spark-thrift-0 -c spark`.

## Why the REST catalog, not Thrift

Hive 4 removed the `get_table` Thrift call (HIVE-26537). Spark 3.5 and 4.x bundle the Hive 2.3 metastore
client, which still uses it, and Iceberg's `HiveCatalog` always goes through that client
([apache/iceberg#12878](https://github.com/apache/iceberg/issues/12878)). With `type=hive` Spark lists
namespaces and tables but fails on every table load:

```
org.apache.thrift.TApplicationException: Invalid method name: 'get_table'
```

The Hive 4 metastore ships an Iceberg REST catalog (`hive-standalone-metastore-rest-catalog`). Spark uses
Iceberg's REST client (`type=rest`), so no Hive client is involved. The metastore runs the catalog
operations itself, as the user from the request.

## Security model

- **HDFS data:** Kerberos. The driver logs in from its keytab and sends HDFS delegation tokens to executors.
- **Catalog:** `metastore.catalog.servlet.auth=simple`. The metastore trusts the `x-actor-username` header
  (Spark sends `spark`) and impersonates that user through its own `hive` login
  (`hadoop.proxyuser.hive.*`). The servlet has no Kerberos/SPNEGO mode; JWT and OAuth2 need an identity
  provider.
- **NetworkPolicy** `hivemetastore-iceberg-rest`: only `app=spark` pods can reach `9001`. Every other
  metastore port stays open to the cluster.

## Failure modes found along the way

| Symptom | Root cause | Fix |
|---|---|---|
| `Invalid method name: 'get_table'` | Spark's Hive 2.3 client against Hive 4. | Iceberg REST catalog. |
| REST: `Failed to specify server's Kerberos principal name`, `DestHost:destPort nameservice:8020` | The servlet builds its Hadoop configuration from the metastore settings only, without `hdfs-site.xml`. | The HDFS client settings are copied into the metastore `hive-site.xml`. |
| `Could not initialize class ...messaging.MessageBuilder` on every DDL | An `<xi:include>` in `hive-site.xml`: Hive parses it as a restricted resource, where XInclude is refused. | Do not use XInclude in `hive-site.xml`; copy the properties. |
| `Error in loading storage handler.org.apache.iceberg.mr.hive.HiveIcebergStorageHandler` on a bare table name | `spark_catalog` was the plain Hive session catalog, which cannot load Iceberg tables. | `spark_catalog` is `SparkSessionCatalog` (Iceberg first, Hive fallback). |
| Same error on `GET_TABLES` in Hue's table browser | Table listings use the Hive 3.1.3 client, which instantiates each table's storage handler. | `iceberg-hive-runtime` 1.6.1 in the Hive client JARs. |
| `spark.sql.hive.metastore.jars=maven` fails to download | Spark ignores `spark.jars.ivy` for this, and the image's home directory is not writable. | Fixed JAR list (`hive-3.1.3-jars.txt`) downloaded by the init container. |
| Thrift Server starts two executors at boot | Default `spark.executor.instances`. | `spark.executor.instances=0` with dynamic allocation. |
| `Timed out waiting ... for [Pod] with name:[spark-thrift-0]` once at startup | The driver waits for its own pod to be Ready, but readiness depends on port `10000`, which opens later. | Harmless; ignore. |
| `Expected state FINISHED, but found RUNNING` in the Thrift log | A client fetched results before the query ended. | Harmless; the client retries. |
| `kustomize build overlays/<profile>/spark`: file `...core-site.xml` is not in or below the overlay | `spark-conf` reuses the metastore's `core-site.xml` and `hdfs-site.xml`. | Use `hiveCtl.sh`, or `kustomize build --load-restrictor LoadRestrictionsNone`. |
| Spark pods start but cannot reach the metastore | Port `9001` from a pod without `app=spark`. | Expected; see the NetworkPolicy. |

Metastore logs are in `/opt/hive/log/hivemetastore-*.log` inside the pod, not in `kubectl logs`.
