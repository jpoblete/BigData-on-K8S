# Tracking queries from Hue: Hive, Impala, Spark, Trino

Usage Notice: This project is not meant for commercial use without permission and proper credit.
Author: j.martinez.poblete@gmail.com

What Hue records, where each engine's query details live, and why Cloudera's **Jobs > Queries** experience
is only partly available here.

## Summary

| Engine | Hue editor history | Hue **Jobs** section | Where the details live |
|---|---|---|---|
| Hive | Yes | No Hive tab (needs Cloudera's Query Processor) | `sys.query_history` (Iceberg table), HiveServer2 web UI |
| Impala | Yes | **Queries** tab works | Impala daemon web UI (`25000`) |
| Spark | Yes | No (Hue only finds Spark through YARN or Livy) | Spark History Server, live Thrift Server UI (`4040`) |
| Trino | Yes | No | Trino web UI (NodePort `30080`), `system.runtime.queries` |

## Editor history (all engines)

Every statement run from a Hue editor is stored in Hue's database: user, engine, SQL text, time, and status.

- **Query History** tab under each editor: re-open or re-run any entry.
- **Saved Queries** and the **Documents** page: named queries from every editor in one place.
- History is per user and per editor. There is no single cross-engine timeline.
- Only queries run **from Hue** appear. Queries from `beeline`, `spark-sql`, the Trino CLI, or `impala-shell` do not.

## Hue Jobs section (Job Browser)

The Job Browser is enabled, but most of its tabs read from services this cluster does not run:

| Tab | Source | Here |
|---|---|---|
| Jobs | YARN ResourceManager | Empty: no YARN; Spark runs on Kubernetes. |
| Queries: Impala | Impala daemon web UI (`[impala] daemon_api_port=25000`) | **Works** (`secure` and `warehouse`). Lists user, status, type, duration, rows. Hue reads one coordinator through the `impala` Service, so it shows that daemon's queries, not all three. |
| Queries: Hive | Cloudera Query Processor | Fails: `Expecting value: line 1 column 1 (char 0)`. Expected; see below. |
| Workflows, schedules | Oozie | Not deployed (`app_blacklist`). |

## Cloudera's Query Processor

In Cloudera Data Platform, the **Hive Queries** tab with per-query plans, Tez counters, and timings comes
from the **Query Processor**, a separate Cloudera service (a role of the Hue service, derived from Data
Analytics Studio):

1. Hive and Tez hooks write query events (SQL, plan, timings, counters) as protobuf files to HDFS.
2. The Query Processor loads them into its own database.
3. Hue's Job Browser reads it over HTTP (`[jobbrowser] [[query_store]] server_url`).

Apache Hue only ships the client side of this (the `query_store` setting). The service itself is part of
Cloudera's distribution, so it cannot be deployed on this cluster. It covers Hive (and Impala in later CDP
releases), not Spark or Trino.

## Hive 4 query history (the open-source replacement)

Hive 4 records every query itself, in the Iceberg table `sys.query_history`. It is on in `secure` and `warehouse`
(`overlays/<profile>/hiveserver2/hive-site.xml`):

```xml
hive.query.history.enabled              = true
hive.query.history.flush.interval.seconds = 900
```

Rows appear within 15 minutes of a query ending.

**Memory leak, [HIVE-30340](https://issues.apache.org/jira/browse/HIVE-30340).** Every flush that writes records
leaks memory in HiveServer2 until it restarts. `IcebergRepository.prepareConfForWrite()` registers a new
`QueryState` with `SessionState.addQueryState()`, and nothing calls `removeQueryState()`. Each leaked state keeps
a `sys.query_history` table copy (a full `Configuration` and every snapshot of the table) through
`QueryState.resourceMap`. Leaked memory therefore scales with (flushes since start) × (snapshots of the table).
With the original 60 s flush and the minute-by-minute lab-health canaries, it helped OOM-kill `hiveserver2-0`
after about 2.5 hours on 2026-12-08. The 900 s interval holds 24 hours of leak to roughly 400 MB. Cloudera ships
query history off, with a 1-hour flush. To confirm the leak on a running pod:

```bash
kubectl exec -n warehouse hiveserver2-0 -- bash -c 'jcmd $(pgrep -f server.HiveServer2) GC.class_histogram |
  grep -E " org.apache.hadoop.hive.ql.QueryState$| org.apache.iceberg.(BaseTable|TableMetadata)$"'
```

The counts grow by one per flush that had records. Raise the interval to slow the leak, or set
`hive.query.history.enabled=false` to stop it; with history off, `sys.query_history` and `hiveCtl query`'s
history section get no new rows. Query it from Hue's Hive editor:

```sql
SELECT start_time, end_user, query_state, total_time_ms, sql
FROM sys.query_history
ORDER BY start_time DESC
LIMIT 50;
```

| | Cloudera Query Processor | Hive 4 `sys.query_history` |
|---|---|---|
| Storage | Its own database | Iceberg table in the warehouse |
| Content | SQL, user, timings, visual plan, Tez counters | SQL, user, state, timings, and more per-query columns (`DESCRIBE sys.query_history`) |
| View in Hue | Jobs > Queries > Hive | SQL from any editor; save it as a query |
| Other engines | No | Trino, Impala, and Spark can read it (it is an Iceberg table) |

## Spark

- Hue cannot list Spark jobs: its Job Browser finds them only through YARN or Livy.
- **Spark History Server:** NodePort `31181` (`warehouse`), `31180` (`secure`). Sessions from `spark-client-0`
  appear as separate applications.
- **Spark SQL from Hue** all goes through one long-running Thrift Server application. Its queries are on the
  **SQL** and **JDBC/ODBC Server** tabs of its live UI:

  ```bash
  kubectl port-forward -n warehouse spark-thrift-0 4040:4040   # then http://localhost:4040
  ```

  That application reaches the History Server's completed list only when the Thrift Server restarts.

## Trino

- **Trino web UI** (NodePort `30080`): running and recent queries with plans and stage details.
- From Hue's Trino editor: `SELECT query_id, state, "user", query, created FROM system.runtime.queries ORDER BY created DESC;`
  This is in-memory: it holds recent queries only and is cleared when the coordinator restarts.
