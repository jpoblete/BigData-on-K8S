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
| Hive 3.1.3 client | `components/spark/hive-3.1.3-jars.txt` | 141 JARs (~157 MB) downloaded by the init container into `/opt/spark/extra-jars/hive`. Used for the `spark_catalog` (plain Hive tables). |
| Iceberg REST catalog | `overlays/<profile>/hivemetastore/` | Served by each metastore on port `9001`, path `/iceberg`. |

`./hiveCtl.sh start <profile> spark` adds the principals to a KDC that predates Spark, syncs the
`kerberos-keytabs` Secret, and creates `/spark-history` (sticky, `1777`) and `/user/spark`.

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

## Plain Hive tables

`spark_catalog` talks to the metastore through the Hive 3.1.3 client
(`spark.sql.hive.metastore.version=3.1.3`, `spark.sql.hive.metastore.jars=path`), which uses calls that Hive 4
still serves. It reads and writes non-ACID Hive tables (`SELECT count(*) FROM demo.clickstream`). Hive ACID
tables stay out of reach: Spark cannot read their delta files.

## Spark SQL in Hue

Hue's `sparksql` interpreter connects to `spark-thrift-0:10000` (`[spark]` in the Hue ConfigMap). Hue
connects as `hive` and sends `hive.server2.proxy.user`. Queries run as `hive`, because the Thrift Server has
`doAs=false`. `spark_catalog` is Iceberg's `SparkSessionCatalog`: bare names load Iceberg tables through the REST catalog and
plain Hive tables through the Hive 3.1.3 client. That makes every table in Hue's table browser (which only lists
`spark_catalog`) queryable without the `iceberg.` prefix.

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
| Spark pods start but cannot reach the metastore | Port `9001` from a pod without `app=spark`. | Expected; see the NetworkPolicy. |

Metastore logs are in `/opt/hive/log/hivemetastore-*.log` inside the pod, not in `kubectl logs`.
