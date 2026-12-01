# Apache Doris in the warehouse profile (Trino alternative evaluation)

Usage Notice: This project is not meant for commercial use without permission and proper credit.
Author: j.martinez.poblete@gmail.com

This runbook records how Apache Doris was deployed next to Trino in the `warehouse` profile, how it reaches the
Kerberized metastore and HDFS, the failure modes found along the way, and a first comparison with Trino.
Keep it next to `warehouse-profile.md` and `trino-iceberg-runbook.md`.

## Status (November 2026)

| Area | Status |
|---|---|
| Doris 4.1.5, 1 FE + 3 BE, Doris Operator 26.0.1 | Working |
| `hive` catalog (Kerberized HMS + HDFS HA) | Working: `hive.demo.clickstream` returns 56,000 rows |
| `iceberg` catalog (Iceberg REST, `:9001/iceberg`) | Lists databases; table reads fail (see below) |
| Iceberg tables through the `hive` catalog | Fails (see below) |
| Hue editor (Doris, MySQL protocol) | Working |

## Start and stop

```bash
./hiveCtl.sh start warehouse doris     # operator, DorisCluster, users, catalogs
./hiveCtl.sh stop warehouse doris      # deletes the DorisCluster; PVCs and the operator stay
```

`start` is idempotent and does, in order:

1. Creates the Doris passwords in `hive-credentials` (`doris-root-password`, `doris-admin-password`,
   `doris-hue-password`) and the `kubernetes.io/basic-auth` Secret `doris-admin`.
2. Adds the principal `doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB` to the KDC and stores its keytab
   in Secret `doris-keytab` (key `doris.keytab`).
3. Applies the operator from `overlays/warehouse/doris/operator/` server-side (the CRD is too large for
   client-side apply). The operator runs in namespace `doris` and watches all namespaces.
4. Applies `overlays/warehouse/doris/` (DorisCluster `doris` and its ConfigMaps) and waits for StatefulSets
   `doris-fe` and `doris-be`.
5. First boot only: as passwordless `root`, creates `doris_admin` (ADMIN) and `hue` (SELECT, SHOW VIEW on
   `*.*.*`), sets the root password, labels `doris-admin` with `doris-bootstrapped=true`, and patches
   `spec.authSecret: doris-admin` into the DorisCluster. Later starts patch `authSecret` right after apply.
6. Drops and recreates the `hive` and `iceberg` catalogs from `catalogs.sql` (ConfigMap `doris-catalogs`).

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

- `overlays/warehouse/hivemetastore/networkpolicy.yaml`: port 9001 (Iceberg REST, SIMPLE auth) now admits
  `app=doris` pods as well as `app=spark`.
- `overlays/warehouse/hue/`: the `[[[doris]]]` interpreter and the optional `DORIS_HUE_PASSWORD` env.

## Symptoms and root causes

| Symptom | Root cause | Fix |
|---|---|---|
| `HA requires at least 2 namenodes for service: nameservice` on `CREATE CATALOG` | Doris validates the HA config and rejects a nameservice with a single NameNode. | `nn2` repeats `nn1` in `catalogs.sql`; the failover proxy retries the same host. |
| `LoginException: Unable to obtain password from user` | The operator mounts `kerberosInfo` keytabs at `/etc/keytab`, whatever `keytabPath` says, and `/etc/doris` holds the FE config. | `hadoop.kerberos.keytab = /etc/keytab/doris.keytab`. |
| `TTransportException: GSS initiate failed` | `hive/_HOST` expands to the URI host. Service `hivemetastore` has no `hive/<service>` principal. | List the pod FQDNs (`hivemetastore-0/1.hivemetastore-headless...`) in `hive.metastore.uris`. |
| `mismatched input 'default'` | `default` is a reserved word in Doris SQL. | Quote it: ``iceberg.`default`.iceberg_orc_3_1``. |
| `AccessControlException: Client cannot authenticate via:[TOKEN, KERBEROS]` on any Iceberg REST table | Open. The REST catalog lists namespaces (SIMPLE auth), but the FE's Iceberg file IO reads HDFS without the keytab. Neither the `hadoop.kerberos.*` nor the `hdfs.authentication.*` properties, nor `fs.hdfs.support=true`, change it. | Not fixed. Next: FE debug logging, or test Doris 3.1.x. |
| `TTransportException` reading `hive.default.iceberg_orc_3_1` | Doris loads Iceberg tables in HMS through Iceberg's own `HiveClientPool`, and the metastore drops that connection. It is not the Hive 4 `get_table` error (no `Invalid method name`). | Not fixed. Use the REST catalog once it reads HDFS. |
| `SAWarning: Exception attempting to detect unicode returns` in Hue | SQLAlchemy's MySQL dialect probes with a `CAST(... CHARACTER SET ...)` that Doris does not parse. | Harmless; queries run. |

## Hue editor

Doris speaks the MySQL protocol on FE port 9030, and the Hue image already has `mysqlclient`:

```ini
[[[doris]]]
name=Doris
interface=sqlalchemy
options='{"url": "mysql://hue:__DORIS_HUE_PASSWORD__@doris-fe-service.warehouse.svc.cluster.local:9030/"}'
```

- Every Hue user runs as the Doris user `hue`. Doris has no Kerberos user login; Kerberos is only used between
  Doris and HMS/HDFS.
- The left panel shows the `internal` catalog. Query external tables with three-part names
  (`hive.demo.clickstream`), or `SWITCH hive;` first.
- Hue highlights with its MySQL dialect, so Doris-only syntax may be flagged even though it runs.

## Doris vs Trino on `demo.clickstream`

Same SQL on both engines (`hive` catalog, 56,000 rows, user `hue`), three runs each. Doris times are the MySQL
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

## Resources

Requests: FE 1 CPU / 4 GiB, each BE 2 CPU / 6 GiB, so 7 CPU / 22 GiB in total, about 4.5 GiB per worker node.
`secure` kept running.
