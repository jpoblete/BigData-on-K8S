# Profiles, browser UIs, and kind

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

## Profiles

Profiles are documented **simplest first**, each step adding services and operational complexity:

```text
standalone  →  mini  →  llap  →  secure  →  warehouse
  Derby+Hue      HDFS+MySQL     ZK; 2 HMS/HS2/LLAP  same Hive tier +
  one pod        1 MS, 1 HS2    + Hue               KDC, Kerberos HDFS
                 + Hue          (all four ship Hue)
```

### `standalone`

| | |
|--|--|
| **Adds** | One pod: embedded Metastore + HiveServer2, Derby, local PVC warehouse; MySQL (Hue DB only); Hue |
| **Stack** | `mysql → hive → hue` (Derby metastore stays in the Hive pod) |
| **Overlays** | `overlays/standalone/hive`, `mysql`, `hue` |
| **Start / stop** | `./hiveCtl.sh start standalone` · `./hiveCtl.sh stop standalone` |
| **UIs** | Hue **http://localhost:8885** ([Browser UIs](#browser-uis-and-kind-standalone--mini--llap--secure--warehouse)) |
| **Try it** | [Smoke tests → standalone](testing.md#smoke-tests) |

### `mini`

| | |
|--|--|
| **Adds** | HDFS (one Hadoop pod), MySQL, Hive Metastore, HiveServer2, Hue |
| **Stack** | `hadoop → mysql → hivemetastore → hiveserver2 → hue` |
| **Overlays** | `overlays/mini/*` |
| **Start / stop** | `./hiveCtl.sh start mini` · `./hiveCtl.sh stop mini` |
| **UIs** | Hue **http://localhost:8886** ([Browser UIs](#browser-uis-and-kind-standalone--mini--llap--secure--warehouse)) |
| **HDFS** | `kubectl exec hadoop-0 -n mini -- hdfs dfs -ls /` |
| **Try it** | [Smoke tests → mini](testing.md#smoke-tests) |

### `llap`

| | |
|--|--|
| **Adds (on top of `mini`)** | ZooKeeper, **2×** Hive Metastore & HiveServer2, **2×** LLAP daemons, Hue |
| **Image** | `apache/hive:nightly` (Tez/LLAP fixes; see [Images by profile](setup.md#images-by-profile)) |
| **Hive tier** | **2** Metastore · **2** HiveServer2 · **2** LLAP daemons (StatefulSets, `replicas: 2`) |
| **Stack** | `hadoop → mysql → zookeeper → hivemetastore×2 → llapdaemon×2 → hiveserver2×2 → hue` |
| **Overlays** | `overlays/llap/*` — shared `hive-site.xml` in `llap/hivemetastore` |
| **Prerequisite** | Label **two** workers `node-role.kubernetes.io/llap` or use [`kind/llap-cluster.yaml`](../kind/llap-cluster.yaml) ([details](#browser-uis-and-kind-standalone--mini--llap--secure--warehouse)) |
| **Start / stop** | `./hiveCtl.sh start llap` · `./hiveCtl.sh stop llap` |
| **UIs** | Hue **http://localhost:8887** · LLAP **http://localhost:15002** ([Browser UIs](#browser-uis-and-kind-standalone--mini--llap--secure--warehouse)) |
| **Query path** | Tez AM in HiveServer2 (**local mode**, no YARN) → fragments on `@llap0` daemons; Beeline via ZK (`BEELINE_URL` in pods) |
| **Logs on HDFS** | `hdfs://nameservice:8020/user/hive/logs/llap/…` — `tez/application_*`, `llap/application_*`, stable `*.log` ([`samples/logging/`](../samples/logging/README.md)) |
| **Try it** | [Smoke tests → llap](testing.md#smoke-tests) |

### `secure`

| | |
|--|--|
| **Adds (on top of `llap`-shaped Hive)** | MIT KDC; **HDFS with three DataNodes** (`hadoop-datanode-0/1/2`, one pod per worker, **`dfs.replication=3`**, 2 on block storage); **Kerberos SASL ZooKeeper**; **LLAP×2, Hue, 2×** Metastore & HiveServer2 (same scale as **`llap`**, all Kerberos-enabled); **Impala** (statestore, CatalogD, 3× `impalad` next to the DataNodes) with a Hue Impala editor, same as **`warehouse`**. **Ranger** Admin and the Ranger Hive authorizer on HiveServer2 ([docs/secure-ranger.md](secure-ranger.md)); **lab-health** page on NodePort 30892 ([docs/lab-health.md](lab-health.md)) |
| **Image** | `apache/hive:nightly` (see [Images by profile](setup.md#images-by-profile)) |
| **Hive tier** | **2** Metastore · **2** HiveServer2 · **2** LLAP daemons (same as **`llap`**, Kerberos-enabled) |
| **Stack** | `krb5kdc → hadoop-namenode (+ 3× datanode) → mysql → zookeeper → hivemetastore×2 → llapdaemon×2 → hiveserver2×2 → impala → hue` |
| **Prerequisite** | **Three** workers for DataNodes; **two** workers labeled **`node-role.kubernetes.io/llap`** (or [`kind/llap-cluster.yaml`](../kind/llap-cluster.yaml) with enough nodes) |
| **Query path** | Same as **`llap`**: Tez AM in HiveServer2 (**local mode**) → fragments on **`@llap0`**; Beeline via ZK after **`kinit`** (`BEELINE_URL` in HS2 pods) |
| **Components** | `components/krb5kdc`, `hadoop-namenode`, `hadoop-datanode` · `overlays/secure/*` |
| **Start / stop** | `./hiveCtl.sh start secure` (KDC → Hadoop → …; first start waits for **3 DNs**) · `./hiveCtl.sh stop secure` |
| **Shells** | `hadoop-namenode-0`, `hiveserver2-0` (`su - hive`) |
| **UIs** | Hue **http://localhost:8888** · LLAP **http://localhost:15002** ([Browser UIs](#browser-uis-and-kind-standalone--mini--llap--secure--warehouse)) |
| **Logs on HDFS** | `hdfs://nameservice:8020/user/hive/logs/secure/…` — **`tez/`** and **`llap/`** query exports ([`samples/logging/`](../samples/logging/README.md)) |
| **Try it** | [Smoke tests → secure](testing.md#smoke-tests) |

**Kerberos (summary):** realm **`SECURE.LAB`**, KDC pod **`krb5kdc-0`**, keytabs in Secret **`kerberos-keytabs`** (synced by `hiveCtl` from KDC PVC). Host principals **`hdfs/`**, **`hive/`**, **`hue/`** + FQDN; Tez local mode needs short-name principals (e.g. **`hive/hiveserver2-0@…`**). Resync after KDC changes: **`HIVECTL_KRB5_RESYNC_KEYTABS=1 ./hiveCtl.sh start secure`**.

**HDFS:** **Three DataNode pods** (`kubectl get pods -n secure -l app=hadoop-datanode` → **3/3**) back the **`nameservice`** nameservice with **`dfs.replication=3`** (2 on block storage, [Storage class](operations.md#storage-class)). Kerberos auth + **`dfs.data.transfer.protection=authentication`** on NN/DN; ops via **`hadoop-namenode-0`** (not the single **`hadoop-0`** pod used in **`mini`** / **`llap`**). Tez jar scratch under **`/opt/hive/install_dir/<pod>/hive/.hiveJars`** uses **`dfs.replication=1`** in HS2 bootstrap so small DN PVCs are not triple-replicated for cache files.

**Hive:** Metastore SASL, **`hive.server2.authentication=KERBEROS`**, **`tez.local.mode=true`**, LLAP execution (**`hive.execution.mode=llap`**). **`hive.server2.tez.initialize.default.sessions=true`** (same as **`llap`**: one Tez session per HS2 JVM for LLAP metrics + Kerberos local AM IPC). Per-pod **`hive.user.install.directory`** and minimal **`.hiveJars`** seed (**`HIVE_TEZ_JAR_SEED=minimal`**). Beeline: **`kinit`** then **`beeline -u "${BEELINE_URL}"`** inside an HS2 pod (ZK discovery + Kerberos).

**Hue:** **`use_sasl=true`** to HS2; File Browser WebHDFS to **`nameservice:9870`** as **`hue/…`**. Literal HS2 principal in `hue-hive-conf/hive-site.xml` (not `hive/_HOST`). Impala editor and **Jobs → Queries** through Service **`impala`**, as in [`warehouse`](warehouse-profile.md#impala).

**More:** [docs/secure-profile.md](secure-profile.md) — ZK FQDN, LLAP ZK SASL, Tez jar troubleshooting, disk recovery, **`createTable.sh`** smoke steps.

<a id="secure-hue"></a>

### `warehouse`

| | |
|--|--|
| **Purpose** | Kerberos-secured warehouse: Hive on the `secure` stack plus **Cassandra**, **Trino**, and **Impala**, all queryable from **Hue** |
| **Realm / namespace** | `WAREHOUSE.LAB` · namespace `warehouse` |
| **Adds (on top of `secure`)** | Kerberos Cassandra 4.1.12 (custom authenticator); a password-auth Cassandra node for Trino; PostgreSQL and Oracle; Trino 484 with `hive`, `iceberg`, `cassandra`, `mysql`, `postgres`, `oracle` catalogs; Impala 4.5.3 (statestored, catalogd, 3 impalad next to the DataNodes); Hue on a custom image with SQLAlchemy 1.4 + `sqlalchemy-trino` |
| **Stack** | `krb5kdc → zookeeper → hadoop-namenode (+3 datanode) → cassandra (kerberos) → cassandra-trino → mysql → postgres → oracle → ranger → hivemetastore → llapdaemon → hiveserver2 → impala → trino → hue` |
| **Components** | `overlays/warehouse/*` · `docker/cassandra-kerberos`, `docker/hue-trino`, `docker/impala-hive4` |
| **Start / stop** | `./hiveCtl.sh start warehouse` · `./hiveCtl.sh stop warehouse` (reverse order) |
| **UIs** | Hue **http://localhost:8889** ([Browser UIs](#browser-uis-and-kind-standalone--mini--llap--secure--warehouse)) |
| **Try it** | Hue → Hive (`hiveserver2`), Hue → Trino (all catalogs), Hue → Impala (Service `impala`, any coordinator) |

Full details, custom-image build steps, the Cassandra password-node design, and Impala placement and Kerberos: [docs/warehouse-profile.md](warehouse-profile.md).

## Browser UIs and kind (`standalone` / `mini` / `llap` / `secure` / `warehouse`)

All five profiles ship **[Hue](https://gethue.com/)** (`gethue/hue:latest`). **`standalone`**, **`mini`**, and **`llap`**: JDBC user **`hive`** / **`beeline-password`**. **`secure`**: browser login stays Hue-local; HS2 uses Kerberos ([secure Hue](#secure-hue)).

Each profile uses a **different localhost port** so two stacks can stay up without colliding (NodePorts **30886–30889**).

| Profile | Hue URL (typical) | NodePort |
|---------|-------------------|----------|
| **`standalone`** | **http://localhost:8885/hue/accounts/login** | **30886** |
| **`mini`** | **http://localhost:8886/hue/accounts/login** | **30887** |
| **`llap`** | **http://localhost:8887/hue/accounts/login** | **30888** |
| **`secure`** | **http://localhost:8888/hue/accounts/login** | **30889** |
| **`warehouse`** | **http://localhost:8889/hue/accounts/login** | **30890** |

**HiveServer2** (Thrift **10000**, HTTP **10001**, Web UI **10002**) is exposed the same way: **`svc/hiveserver2`** is **NodePort** in every profile, and **`hiveCtl`** port-forwards three localhost ports per profile (no collision across overlays):

| Profile | Beeline / JDBC (Thrift) | HTTP transport | Web UI | NodePorts (10000 / 10001 / 10002) |
|---------|-------------------------|----------------|--------|-----------------------------------|
| **`standalone`** | **localhost:11000** | **11001** | **http://localhost:11002/** | **31000–31002** |
| **`mini`** | **localhost:11100** | **11101** | **http://localhost:11102/** | **31010–31012** |
| **`llap`** | **localhost:11200** | **11201** | **http://localhost:11202/** | **31020–31022** |
| **`secure`** | **localhost:11300** | **11301** | **http://localhost:11302/** | **31030–31032** |
| **`warehouse`** | **localhost:11400** | **11401** | **http://localhost:11402/** | **31040–31042** |

On **`secure`**, optional **NodePort** browser entry points (same ranges as Hue/HS2 on real clusters, or map them in **`kind/llap-cluster.yaml`**): **HDFS NameNode Web UI** **`http://<node-ip>:30971/`** (Service **`hadoop-namenode-ui`**, container port **9870**; **`nameservice`** stays headless for **`hdfs://nameservice:8020`**), **LLAP daemon UI** **`<node-ip>:31512`** (in-cluster **15002**; `warehouse` uses 30970 and 31502, so both profiles can run at once), **Ranger Admin** **`<node-ip>:30681`** (`warehouse`: 30680; see **[secure-ranger.md](secure-ranger.md)**).

| UI | `hiveCtl` |
|----|-----------|
| Hue | Auto **`kubectl port-forward`** per active profile after **`start`** / **`restore`** |
| HiveServer2 | Auto forward **`svc/hiveserver2`** after **`hive`** / **`hiveserver2`** start |
| LLAP daemon (`llap` / `secure`) | **http://localhost:15002** — forwards **`llapdaemon-0`** after start |

```bash
./hiveCtl.sh start standalone   # or: mini, llap, secure, warehouse
# Manual if needed (match local port to profile):
kubectl port-forward svc/hue -n standalone 8885:8888
kubectl port-forward svc/hue -n mini 8886:8888
kubectl port-forward svc/hue -n llap 8887:8888
kubectl port-forward svc/hue -n secure 8888:8888
kubectl port-forward svc/hiveserver2 -n mini 11100:10000 11101:10001 11102:10002
kubectl port-forward pod/llapdaemon-0 -n llap 15002:15002
```

| Env | Default | Purpose |
|-----|---------|---------|
| `HIVECTL_HUE_PORT_FORWARD` | `auto` | `0` = no Hue port-forward |
| `HIVECTL_HUE_LOCAL_PORT` | *(per profile)* | Overrides **all** profiles to one port (avoid unless only one Hue is running) |
| `HIVECTL_HS2_PORT_FORWARD` | `auto` | `0` = no HiveServer2 port-forward |
| `HIVECTL_HS2_LOCAL_PORT_BASE` | *(per profile)* | Overrides the **first** local HS2 port (http/webui use base+1/+2) |
| `HIVECTL_LLAP_DAEMON_LOCAL_PORT` | `15002` | Local LLAP UI port |

**kind:** LLAP daemons need **two** workers labeled **`node-role.kubernetes.io/llap`**. Recommended: **`kind create cluster --config kind/llap-cluster.yaml`** (labels **`desktop-worker4`** / **`desktop-worker5`**, maps Hue **8885→30886** through **8888→30889** and HS2 **11000→31000** through **11302→31032** on the control-plane). **`secure`** also needs **three** schedulable workers for DataNode PVCs. Recreate the cluster after changing port mappings. Otherwise: `kubectl label node <worker4> <worker5> node-role.kubernetes.io/llap=` before start.
