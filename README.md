# BigData on Kubernetes Lab

> `hiveCtl.sh` manages the full lab stack (Hive, HDFS, Ranger, Kerberos, Cassandra, Trino, Impala, Hue), not only Hive.

> **Start here: the [lab health console](#lab-health-console)** is the suggested entry point to a running lab. One
> page shows whether every engine answers a query and links to every web UI, including each HiveServer2, LLAP,
> Impala, and Doris pod. Warehouse `http://<node-ip>:30891/`, secure `:30892`, user `admin`.

![lab-health console on the warehouse profile: summary counts, web UI links with per-pod menus, test queries per engine, and checks](docs/images/lab-health.png)

*The lab-health console on the `warehouse` profile: status counts, every web UI (▾ menus list each pod), a test query per engine and catalog every minute, then the checks ([details](docs/lab-health.md)).*

![Hue's Trino editor on the warehouse profile running MATCH_RECOGNIZE over a Cassandra table](docs/images/hue-trino-cassandra-match-recognize.png)

*Hue's Trino editor on the `warehouse` profile: `MATCH_RECOGNIZE` over the Cassandra table `cassandra.demo.sensor_readings` finds a sensor's overheating episode ([sample](samples/trino/cassandra-sensor-showcase.sql)).*

<table>
  <tr>
    <th>Trino SQL (Trino editor)</th>
    <th>HiveQL (Hive editor)</th>
  </tr>
  <tr>
    <td><img src="docs/images/hue-trino-hive-clickstream-rollup.png" alt="Hue's Trino editor running a sessionized funnel with ROLLUP over hive.demo.clickstream"></td>
    <td><img src="docs/images/hue-hive-clickstream-rollup.png" alt="Hue's Hive editor running the HiveQL translation of the same funnel over demo.clickstream"></td>
  </tr>
</table>

*The same sessionized conversion funnel with `ROLLUP` subtotals over the partitioned ORC table `demo.clickstream`, written once per dialect. Both return the same 21 rows ([Trino sample](samples/trino/hive-clickstream-showcase.sql), [HiveQL sample](samples/hive/clickstream-funnel.hql), [dialect differences](docs/warehouse-profile.md#trino-sql-vs-hiveql)).*

## Author

José Martínez-Poblete  
j.martinez.poblete@gmail.com

## Usage Notice

This project is not meant for commercial use without permission and proper credit.

Author: j.martinez.poblete@gmail.com

The same two-line header appears at the top of every source file in this repository (shell scripts, YAML manifests, XML config, and `kind` templates):

```text
# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
```

This project runs Apache Hive on Kubernetes using upstream/minimal container images from Docker Hub (`apache/hive`). Image tags differ by profile; see [Images by profile](docs/setup.md#images-by-profile).

The manifests intentionally complete the images at pod startup by installing small OS packages and writing runtime configuration from ConfigMaps. Because those images are minimal, the startup scripts use `root` for bootstrap work and then run Hive/Hadoop services as their application users.

## What's New (November–December 2026)

The **`warehouse`** profile runs Hive, Trino, Impala, Spark, and Apache Doris on one Kerberized Hive Metastore and
HDFS, so every engine sees the same tables, and each has an editor in Hue. Spark and Impala also run in `secure`.

- **Lab health console** (every profile): one password-protected page with a test query per engine every minute, checks on pods, keytabs, HDFS, disks, and logs, and a link to every web UI (Hue, Trino, Doris, Ranger, NameNode, Spark History, HiveServer2, LLAP, Impala), with one link per pod where there are several. Warehouse `http://<node-ip>:30891/`, secure `:30892`, standalone `:30893`, mini `:30894`, llap `:30895`, user `admin`, password from `./hiveCtl.sh get passwd <profile> lab-health`. [How to log in](#lab-health-console) · [Details](docs/lab-health.md)
- **Apache Doris 4.1.5** reads and writes Hive and Iceberg tables, reads MySQL, PostgreSQL, and Oracle (no Cassandra catalog), with per-user Doris accounts in Hue (no password prompt; Hue reads them from a Secret). [Doris runbook](docs/doris-evaluation.md)
- **Trino 484** queries the lake (`hive`, `iceberg`), Cassandra, MySQL, PostgreSQL, and Oracle. [Database catalogs](docs/trino-database-catalogs.md) · [Iceberg runbook](docs/trino-iceberg-runbook.md)
- **Impala 4.5.3** next to the DataNodes, patched for the Hive 4 metastore. [Impala](docs/warehouse-profile.md#impala)
- **Spark 3.5.9** on Kubernetes (no YARN), Iceberg 1.12, and a Spark SQL editor in Hue. [Spark and Iceberg](docs/spark-iceberg.md)
- **Ranger HDFS plugin** on the `warehouse` NameNode lets Doris, Trino, and Spark write any external database. [Ranger](docs/secure-ranger.md#phase-3--hdfs-plugin)
- **Replacing Sqoop and Oozie:** database ↔ lake copies with Trino, Spark JDBC, or Doris JDBC catalogs, all verified. [Details](docs/warehouse-profile.md#replacing-sqoop-and-oozie)
- **Hue features beyond the editors:** what works in this Hue 4.12 build, what doesn't, and why. [Hue guide](docs/hue.md)
- **One storage class, `bigdata-storage` (Retain), for every PVC:** network block storage (EBS, ...) when the cluster has it, with small starting sizes and `hiveCtl grow`; local-path otherwise. [Storage class](docs/operations.md#storage-class)
- Oracle keeps a day of RMAN backups. [Oracle backups](docs/trino-database-catalogs.md#oracle-archive-logs-and-backups)

Full notes per engine: [What's New (November 2026)](docs/whats-new-2026-11.md).

## Performance: LLAP, ACID, and a real cluster

Benchmarks on the Kerberized `secure` profile: sub-second LLAP aggregations (partition pruning ~0.11 s, cache hits
~0.56 s), ACID mutations on 10k-row ORC tables, and a ~177 MB spill workload without pod failure.
[Methodology and results](docs/benchmark-llap-acid-2026-11.md).

## Profiles

Kubernetes **namespace = profile name**. Run one profile at a time on a local lab. Each adds to the previous one:

| Profile | Adds | Hue | Guide |
|---------|------|-----|-------|
| `standalone` | Hive (embedded Derby metastore) + Hue in one pod | http://localhost:8885 | [Profiles](docs/profiles.md#standalone) |
| `mini` | HDFS, MySQL, Metastore, HiveServer2 | http://localhost:8886 | [Profiles](docs/profiles.md#mini) |
| `llap` | ZooKeeper, 2× Metastore/HiveServer2, 2× LLAP daemons | http://localhost:8887 | [Profiles](docs/profiles.md#llap) |
| `secure` | Kerberos KDC, 3 DataNodes, Impala, Spark, Ranger on HiveServer2, lab-health | http://localhost:8888 | [Secure profile](docs/secure-profile.md) |
| `warehouse` | Cassandra, Trino, PostgreSQL, Oracle, Doris, Ranger on HiveServer2 and HDFS, lab-health | http://localhost:8889 | [Warehouse profile](docs/warehouse-profile.md) |

`warehouse` needs a real multi-node cluster (~48 GiB+ RAM); `llap` is the largest profile that fits on kind.
[Hardware sizes](docs/setup.md#hardware-requirements).

## Lab health console

**Start here after `./hiveCtl.sh start <profile>`, and bookmark it instead of individual UI ports.** One page shows
whether the whole stack is healthy: critical/warning/ok counts, a test query per engine every minute (Hive, Impala,
Spark SQL; Trino and Doris against Hive, Iceberg, MySQL, PostgreSQL, Oracle, and Trino against Cassandra), checks on
pods, Kerberos keytabs, HDFS, disks and logs, and a link to every web UI (Hue, Trino, Doris, Ranger, HDFS NameNode,
Spark History, HiveServer2, LLAP, Impala). UIs with several pods get a ▾ menu with one link per pod (each
HiveServer2, LLAP daemon, `impalad`, Impala `catalogd`/`statestored`, Doris FE and BEs). Each profile shows only what
it runs. Per-pod ports are assigned at runtime and can change: see
[caveats](docs/lab-health.md#per-pod-web-uis-how-and-caveats).

| Profile | URL |
|---------|-----|
| `warehouse` | `http://<node-or-bastion-ip>:30891/` |
| `secure` | `http://<node-or-bastion-ip>:30892/` |
| `standalone` | `http://<node-or-bastion-ip>:30893/` |
| `mini` | `http://<node-or-bastion-ip>:30894/` |
| `llap` | `http://<node-or-bastion-ip>:30895/` |

To log in:

1. Get the password (an admin with `kubectl` access runs this):
   `./hiveCtl.sh get passwd <profile> lab-health`. It is also in the table printed after the
   profile's first start, row `lab-health`.
2. Open the URL; the browser asks for a user and password (HTTP basic auth).
3. User **`admin`**, password from step 1.

No NodePort access? `kubectl port-forward svc/lab-health -n warehouse 8892:8080`, then `http://localhost:8892/`.
The page is plain HTTP, so the password crosses the network unencrypted: lab use only.
[Details](docs/lab-health.md)

## Documentation

| Topic | Doc |
|-------|-----|
| Images, prerequisites, hardware | [setup.md](docs/setup.md) |
| Profiles in detail, browser UIs, ports, kind | [profiles.md](docs/profiles.md) |
| Backup/restore, credentials, bootstrap model, lab OS users | [operations.md](docs/operations.md) · [operations notes](docs/operations-notes.md) |
| Open source bugs found in this lab (Apache JIRAs) | [upstream-issues.md](docs/upstream-issues.md) |
| Smoke tests, validation | [testing.md](docs/testing.md) |
| Health supervisor (`secure`, `warehouse`), stable NameNode address | [lab-health.md](docs/lab-health.md) |
| Hue: features, query tracking | [hue.md](docs/hue.md) · [hue-query-tracking.md](docs/hue-query-tracking.md) |
| Kerberos `secure` profile, Ranger | [secure-profile.md](docs/secure-profile.md) · [secure-ranger.md](docs/secure-ranger.md) |
| `warehouse` profile, Sqoop/Oozie replacements | [warehouse-profile.md](docs/warehouse-profile.md) |
| Engines | [Trino catalogs](docs/trino-database-catalogs.md) · [Trino + Iceberg](docs/trino-iceberg-runbook.md) · [Spark + Iceberg](docs/spark-iceberg.md) · [Doris](docs/doris-evaluation.md) |
| Cassandra + Trino design | [auth](docs/cassandra-trino-auth-design.md) · [two DCs](docs/cassandra-trino-two-dc-design.md) |
| LLAP | [benchmark](docs/benchmark-llap-acid-2026-11.md) · [compaction cleaner anomalies](docs/llap-compaction-cleaner-anomalies.md) |

## hiveCtl quick reference

> [!WARNING]
> **Only cluster admins should run `hiveCtl.sh` or have `kubectl` access to the profile namespaces.** It reads and
> prints every lab password (`get passwd`), creates Kerberos principals and keytabs, and manages Secrets such as
> `hive-credentials` and `hue-doris-passwords` (every Doris user's password). Anyone who can run it, read those
> Secrets, or `kubectl exec` into the pods is effectively an admin of every service. Give end users Hue, JDBC, or
> client access only. See [Operations: admin-only access](docs/operations.md#admin-only-access).

Kubernetes **namespace = profile name** (`standalone`, `mini`, `llap`, `secure`, `warehouse`). Run **one profile at a time** on a local lab ([Hardware](docs/setup.md#hardware-requirements)).

| Action | Command |
|--------|---------|
| Start / stop | `./hiveCtl.sh start <profile>` · `./hiveCtl.sh stop <profile>` |
| One component | `./hiveCtl.sh start <profile> <component>` (e.g. `hue`, `llapdaemon`, `hadoop-namenode`) |
| Status | `./hiveCtl.sh status` (state, web UI NodePort, and every Service port per component) · `kubectl get pods,pvc,svc -n <profile>` |
| Backup / restore / cleanup | `./hiveCtl.sh backup|restore|cleanup <profile> [backup-dir]` |
| Kind **`/var`** disk | `./hiveCtl.sh disk` ([Kind disk space](docs/operations.md#kind-disk-space-imagepullbackoff)) |
| Grow a volume | `./hiveCtl.sh grow <profile> <pvc> <size>` (block storage only; [Storage class](docs/operations.md#storage-class)) |
| **`secure`** keytabs | `./hiveCtl.sh resync-keytabs secure` (after KDC host list changes) |
| **`warehouse`** keytabs | `./hiveCtl.sh resync-keytabs warehouse` (refreshes the Secret; then restart the Kerberos pods in `warehouse` yourself — only `secure` restarts automatically) |

**Hive CLI:** `kubectl exec -it hiveserver2-0 -n <profile> -- bash` (interactive shells auto **`su - hive`** with cwd **`/opt/hive`** on metastore / HS2 / LLAP pods) → `beeline`, `createTable.sh man managed_3_1 3 1 10 1`. **Standalone:** `hive-0` container `hiveserver2`. Details: [Smoke tests](docs/testing.md#smoke-tests).
