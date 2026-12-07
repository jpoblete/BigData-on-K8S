# lab-health: health supervisor for every profile

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

A small Deployment (`lab-health`, `python:3.12-slim` plus `kubectl`) that checks its namespace every 5 minutes, runs test queries every minute, and reports. It never restarts anything. The same code
runs in every profile: each run lists the namespace's Services and skips checks and test queries for services it doesn't
have, so `secure` gets no Trino, Doris, Cassandra, PostgreSQL, or Oracle rows. `overlays/<profile>/lab-health` reuses
the `warehouse` files with its own realm and NodePort. `standalone`, `mini` and `llap` set an empty realm, which
turns off `kinit` and the keytab check; HDFS is checked on `hadoop-0` (one DataNode expected), and `standalone`
(no HDFS) runs the Hive test query on `hive-0`.

![lab-health console on the warehouse profile](images/lab-health.png)

## Logging in

| Profile | NodePort | URL |
|---------|----------|-----|
| `warehouse` | `30891` | `http://<node-ip>:30891/` |
| `secure` | `30892` | `http://<node-ip>:30892/` |
| `standalone` | `30893` | `http://<node-ip>:30893/` |
| `mini` | `30894` | `http://<node-ip>:30894/` |
| `llap` | `30895` | `http://<node-ip>:30895/` |

`<node-ip>` is any cluster node, or the bastion's IP (its HAProxy forwards the NodePort range).

1. **Get the password.** Someone with `kubectl` access to the namespace runs:

   ```bash
   ./hiveCtl.sh get passwd warehouse lab-health     # or any other profile
   ```

   The value is key `lab-health-password` in Secret `hive-credentials`, generated the first time lab-health
   starts. It is also in the password table printed at the end of the profile's first `./hiveCtl.sh start`
   (row `lab-health`). Without `hiveCtl.sh`:
   `kubectl get secret hive-credentials -n warehouse -o jsonpath='{.data.lab-health-password}' | base64 -d; echo`
2. **Open the URL.** The browser shows a user/password prompt (HTTP basic auth).
3. **Log in** as user **`admin`** with the password from step 1. The browser remembers it for the session.

No route to the NodePorts? Forward the Service and open `http://localhost:8892/`:

```bash
kubectl port-forward svc/lab-health -n warehouse 8892:8080
```

The page is plain HTTP: the password crosses the network unencrypted, so treat it as a lab-only screen, not
access control. `/healthz` stays open (no login) for probes.

## Page

- **Layout:** status tiles (critical, warnings, ok), links to every NodePort web UI (Doris, HDFS NameNode,
  HiveServer2, Hue, Impala, LLAP daemon, Ranger, Spark History, Trino; found from the Services, so new ones show up
  by themselves), the test queries with a history strip of the last hour, then the checks. Refreshes every 30 s.
- **One link per front end:** a UI with several pods behind it gets a ▾ menu: "any (load-balanced)" plus one entry
  per pod (HiveServer2, LLAP, `impalad`). Impala also lists `catalogd` and `statestored`, Doris its FE and every BE.
  A UI with a single pod is labeled with that pod (`FE: doris-fe-0`).
  The web UIs have their own logins: `./hiveCtl.sh list passwd <profile>` shows which password belongs to which UI.
- **JSON:** `/api/status` (checks plus test query history). **Pod logs:** `/logs?pod=hue-0&tail=200` (optional `container=`, `since=1h`).
  **All logs:** `/logs/bundle?since=1h` downloads a tar.gz with every container's logs.
- **Problems** also go to the pod log: `kubectl logs deploy/lab-health -n <profile>`.
- **Start/stop:** `./hiveCtl.sh start|stop <profile> lab-health` (also started with the full profile).

## Checks

| Group | What | Bad when |
|-------|------|----------|
| pods | Phase, readiness, waiting reasons (CrashLoopBackOff, ImagePullBackOff), restarts in the last 24 h (finished Job pods are skipped) | Not running or ready; restart in the last hour (warn; listed as ok with its detail for the rest of the 24 h) |
| endpoints | TCP to the KDC, ZooKeeper, NameNode, metastores, HiveServer2, LLAP, Impala, Spark Thrift and History, Doris, Ranger, the databases, Cassandra; HTTP to Trino (`starting:false`), Hue, the Impala coordinator, and the Doris FE | Unreachable |
| keytabs | Every principal in Secrets `kerberos-keytabs` and `doris-keytab` (`warehouse` only) against its key version (kvno) in the KDC | kvno differs or principal missing: that pod's keytab is stale; run `./hiveCtl.sh resync-keytabs <profile>` and restart it |
| hdfs | `hdfs dfsadmin` on the NameNode (as `hdfs`): safe mode, live DataNodes, missing and corrupt blocks | Safe mode or missing blocks (crit); fewer than 3 DataNodes (warn) |
| disks | `df` on every PVC mount; for local-path volumes (same device as the node's root disk) the folder's own size (`du`) plus the node disk's use | 80% (warn), 90% (crit) of the volume, or of the node disk for local-path |
| logs | The last 5 minutes of every container's log for known failure patterns | Matches (below) |

Log patterns, from problems already seen on this lab:

- **kerberos:** `GSS initiate failed`, `Clock skew too great`, `Checksum failed`, `Ticket expired`, `Unable to obtain
  password from user`, `Server not found in Kerberos database`, `No valid credentials provided`. Impala hit
  `GSS initiate failed` after 13 days up; a restart fixed it.
- **stale-namenode:** `Address change detected`, `Lease timeout of 0 seconds expired`. Long-running clients kept
  dialing an old NameNode IP; the `hadoop-namenode` Service (below) prevents it.
- **hdfs-permission:** `Permission denied: user=` (missing Ranger HDFS policy).
- **oom**, **disk:** `OutOfMemoryError`, `No space left on device`.

Add patterns in `LOG_PATTERNS` and endpoints in `TCP_CHECKS`/`HTTP_CHECKS` in `overlays/warehouse/lab-health/health.py`.

## Test queries

Every minute (`CANARY_INTERVAL_SECONDS`), one count per engine; red on error, orange over 20 s:

| Name | Query |
|------|-------|
| Hive, Impala, Spark SQL | `SELECT count(*) FROM default.lab_canary` through Beeline in `hiveserver2-0` (Kerberos, one exec for all three) |
| Trino: hive, MySQL, PostgreSQL, Oracle | `default.lab_canary`, and `bigdata.sample_customers` in each database catalog (expects 3) |
| Trino: Cassandra | `system_schema.keyspaces` (expects at least one row) |
| Trino: Iceberg | `iceberg.default.lab_canary_iceberg` (expects 3; created and filled through Trino if missing) |
| Doris: hive, Iceberg | `` hive.`default`.lab_canary `` and `` iceberg.`default`.lab_canary_iceberg `` as Doris `root` (runs `REFRESH DATABASE` once if the table is new to Doris) |
| Doris: MySQL, PostgreSQL, Oracle | `bigdata.sample_customers` in each JDBC catalog (expects 3; Doris has no Cassandra catalog) |

On `secure`, only Hive, Impala, and Spark SQL run. With the Ranger Hive plugin on, the Hive canary works because it
runs as `hive`, which the lab policies allow.

`default.lab_canary` is an external Parquet table with three rows. lab-health creates it on start if it's missing
and leaves it in place.

## Per-pod web UIs: how and caveats

A NodePort Service balances across its pods, so lab-health creates one NodePort Service per pod, `ui-<pod>-<port>`
(label `lab-health/pod-ui=true`, nodePort auto-assigned), and deletes it when the pod is gone. Caveats:

- **Ports change.** Auto-assigned nodePorts are kept while the Service lives, but a recreated Service (pod
  renamed, Service deleted) gets a new one. Bookmark the lab-health page, not the per-pod port.
- **HiveServer2 and LLAP go through lab-health.** Their Jetty UIs only answer when the `Host` header carries their
  own port (`No handler found for port`, HTTP 500), which is why their main NodePort equals the container port. Their
  per-pod Services point at the lab-health pod (ports 40000+), which forwards to the pod with the `Host` header
  rewritten. A lab-health restart breaks these links for up to a minute; large pages are buffered in memory.
- **Shared NodePort range.** Each pod UI takes one port from the cluster's NodePort range (30000–32767 by default);
  `warehouse` uses about 12.
- **The page refresh closes an open menu** (every 30 s).
- **Trino workers** have no useful web UI and are not listed; Spark executors are short-lived and not listed.
- **Created outside kustomize.** `./hiveCtl.sh stop <profile> lab-health` (and a full profile stop) deletes them;
  if lab-health is removed another way, run `kubectl delete svc -l lab-health/pod-ui=true -n <profile>`.

## Updating

`./hiveCtl.sh start <profile> lab-health` re-applies lab-health even when it's running, so `health.py` changes reach
every profile. Changes apply only to profiles that are started again.

## Permissions

Role `lab-health`: read pods, logs, PVCs, events, and Services; create and delete Services (per-pod web UIs); `pods/exec` (for `kadmin.local` on `krb5kdc-0`,
`hdfs dfsadmin` on `hadoop-namenode-0`, `df`, Beeline on `hiveserver2-0`, and `mysql` on `doris-fe-0`); and `get`
on the two keytab Secrets only. The page and Doris root passwords arrive as environment variables. `pods/exec` is broad (it can run anything
in any pod of the namespace), which is acceptable for a lab, not for production.

## Stable NameNode address

HDFS clients in `warehouse` (metastore, HiveServer2, LLAP, Impala, Trino, Spark, Doris) dial Service
`hadoop-namenode` (ClusterIP, port 8020) instead of the pod name `hadoop-namenode-0.hadoop-namenode-headless`. A
NameNode restart changes the pod IP but not the ClusterIP, so long-running JVMs keep working. Verified 2026-12-03:
after deleting `hadoop-namenode-0` (new IP), Hive, Impala, Spark SQL, Trino, and Doris all queried without
restarts. Clients keep the explicit principal `hdfs/hadoop-namenode-0.hadoop-namenode-headless...` (not
`hdfs/_HOST`), so Kerberos still asks for the NameNode's real principal. The NameNode itself still binds to its pod
name. `secure` has no `hadoop-namenode` ClusterIP Service, so lab-health checks the NameNode pod address in both.
