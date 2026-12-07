# Setup: images, prerequisites, hardware

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

## Images by profile

```text
standalone:   apache/hive:4.2.0   (embedded Metastore + HiveServer2 in one pod)
              gethue/hue:latest (Hue → HS2; MySQL pod for Hue DB only)
mini:         apache/hive:4.2.0   (Hive Metastore + HiveServer2)
              apache/hadoop:3.4.1 (single-node HDFS in one pod)
              gethue/hue:latest
llap:         apache/hive:nightly (Hive Metastore x2, HiveServer2 x2, LLAP daemon x2)
              apache/hadoop:3.4.1, gethue/hue:latest
secure:       apache/hive:nightly (same LLAP stack as llap: Metastore x2, HiveServer2 x2, LLAP daemon x2)
              apache/hadoop:3.4.1 (HDFS: 1 NameNode + 3 DataNode StatefulSets; Kerberos; dfs.replication=3, 2 on block storage)
              debian:bookworm-slim (MIT KDC in krb5kdc-0)
              gethue/hue:latest (Hue → HS2 and Impala with SASL/Kerberos backend)
              apache/impala:4.5.3-statestored + jpoblete73/impala:4.5.3-{catalogd,impalad_coord_exec}-hive4
                (same Impala layout as warehouse)
warehouse:    apache/hive:nightly, apache/hadoop:3.4.1, debian:bookworm-slim (MIT KDC)
              cassandra:4.1.12 + Kerberos authenticator (hive-on-k8s/cassandra-kerberos:4.1.12, custom)
              cassandra-trino: 1-node `trino` DC (password + mTLS) that Trino reads
              trinodb/trino:484 (hive, iceberg, cassandra, mysql, postgres, oracle catalogs)
              apache/impala:4.5.3-statestored + jpoblete73/impala:4.5.3-{catalogd,impalad_coord_exec}-hive4
                (custom: one patched class for the Hive 4 metastore; 3 impalad next to the DataNodes)
              hive-on-k8s/hue-trino (custom: gethue/hue + SQLAlchemy 1.4 + sqlalchemy-trino; Hive, Trino, Impala editors)
```

`mini` and `standalone` pin the released **4.2.0** image. **`llap` and `secure` use the moving `nightly` tag** (Beeline reports **4.3.0-SNAPSHOT** today) so Tez and LLAP pick up fixes not in 4.2.0—notably [HIVE-29566](https://issues.apache.org/jira/browse/HIVE-29566), where reopening a Tez session in the same HiveServer2 JVM could fail with `JvmMetrics already exists` on grouped/aggregating queries. After an image bump, metastore pods run `schematool` on startup if the schema version changed. Leave headroom on kind or Docker Desktop nodes when pulling `nightly` (~1.5 GiB per node that schedules a Hive pod). To pin `llap` / `secure` to a release tag again, change the image patch in each profile’s `hivemetastore`, `hiveserver2`, and `llapdaemon` kustomizations.

## Prerequisites

Install these tools on the machine where you run `hiveCtl.sh` (the same host you use for `kubectl`, not inside cluster nodes):

| Tool | Required | Notes |
|------|----------|--------|
| **`kubectl`** | Yes | Cluster admin or sufficient RBAC to create namespaces, StatefulSets, PVCs, Secrets, etc. |
| **`kustomize`** | Yes (auto) | `hiveCtl.sh` runs `kustomize build … \| kubectl apply -f -` for every component (not `kubectl apply -k`). If **`kustomize`** is missing, **`hiveCtl`** downloads it into **`.bin/kustomize`** on first **`start`** / **`restore`** (needs **`curl`**). Disable: **`HIVECTL_KUSTOMIZE_INSTALL=0`**. Pin: **`HIVECTL_KUSTOMIZE_VERSION=5.4.3`**. |
| **`curl`** | Yes* | Required only when kustomize must be bootstrapped into `.bin/`. |
| **`shellcheck`** | No | Optional; used by [Validation](testing.md#validation). |

Manual **kustomize** install (optional — any copy on `PATH` is used before `.bin/`):

```bash
curl -s "https://raw.githubusercontent.com/kubernetes-sigs/kustomize/master/hack/install_kustomize.sh" | bash
sudo install -m 0755 kustomize /usr/local/bin/kustomize
kustomize version
```

You also need a Kubernetes cluster reachable from that host, for example:

```text
Docker Desktop Kubernetes
kind
minikube
```

## Hardware Requirements

The manifests define resource requests and limits for local Kubernetes labs. The sizes below assume **one profile (overlay) running at a time** — do not start `standalone`, `mini`, `llap`, `secure`, and `warehouse` together on the same cluster. Each profile uses its own namespace and PVCs, but they still compete for **the same Docker Desktop / kind VM memory and disk** (duplicate **~1.5 GiB** `apache/hive` / **~1.2 GiB** `apache/hadoop` pulls per node, plus PVCs). Stop other profiles first: `./hiveCtl.sh stop <other>` (PVCs are kept). For **`llap`** and **`secure`**, treat **one active overlay** as required on a **~36 GB RAM** host with default Docker disk.

For the `mini` profile, a cluster with **3 worker nodes** is suggested so Hadoop, MySQL, Metastore, and HiveServer2 have room to schedule cleanly across the local cluster.

Minimum practical host sizes (**one profile active**):

```text
standalone only:
  host RAM:        12 GB+
  Kubernetes RAM:  6 GB+
  CPUs:            2+
  disk:            10 GB+

mini only:
  host RAM:        16 GB+
  Kubernetes RAM:  10-12 GB+
  CPUs:            4+
  disk:            20 GB+

llap only:
  host RAM:        32 GB+
  Kubernetes RAM:  20-24 GB+
  CPUs:            6+
  disk:            30 GB+
  worker nodes:    2+ (one LLAP daemon per node)

secure only:
  host RAM:        36 GB+
  Kubernetes RAM:  26-30 GB+
  CPUs:            8+
  disk:            50 GB+ host Docker VM (see below; PVCs request ~26 Gi on secure)
  worker nodes:    3+ for DataNodes; 2+ labeled llap (same as llap profile) for LLAP daemons

warehouse only (measured on the live cluster, Nov 2026; use a real cluster):
  pod requests:    ~7 CPU, ~31 GiB RAM (Trino and cassandra-trino set none, so real need is higher)
                   + Impala ~2 CPU, ~14 GiB (3 impalad x 4 GiB, catalogd 2 GiB, statestored 256 MiB)
  pod limits:      ~28 CPU, ~67 GiB RAM (+ Impala ~8 CPU, ~22 GiB)
  idle usage:      ~0.5 CPU, ~20.6 GiB RAM, before any query
  Kubernetes RAM:  48 GiB+ for meaningful testing (64 GiB+ comfortable)
  CPUs:            12+
  disk:            ~86 GiB of PVCs requested (Oracle 15, Cassandra 4x5, HDFS 4x5, Doris 4x5, MySQL 5,
                   Postgres 5, KDC 1); actual use is a few GiB. Block storage grows on demand
                   (./hiveCtl.sh grow); on local-path the sizes are not enforced (docs/operations.md#storage-class)
  worker nodes:    5+ (3 DataNodes, 3 Cassandra, 2 labeled llap); amd64 recommended
```

> **`warehouse` is memory heavy. Use a real multi-node cluster for any meaningful testing, not kind.** On a 36 GB Apple M3 Pro, Docker Desktop gets ~23.4 GiB, and every kind node reports that same amount. The scheduler then sees ~140 GiB, places all pods, and they hit OOM kills. The idle stack alone (~20.6 GiB) nearly fills the VM. Several images are amd64-only (`apache/hadoop:3.4.1`, `gethue/hue:latest`, `jpoblete73/oracle-free:23.9.0.0-amd64`), so on Apple Silicon they run under emulation and are much slower. In our tests the **`llap`** profile runs fine on kind; it is the largest profile we recommend locally.

**`secure`** is **`llap` + Kerberos** (same ZooKeeper, **2×** Metastore / HiveServer2 / LLAP daemon, and Hue; HDFS **1 NN + 3 DN**; realm **`SECURE.LAB`**). **`warehouse`** is the `secure` stack plus Cassandra, Trino, and Impala (realm **`WAREHOUSE.LAB`**). Only one of **`llap`**, **`secure`**, or **`warehouse`** should be up on a lab sized for the rows above.

With kind on Docker Desktop, every node is a container in the **same** VM: **`df` on each node reflects one shared virtual disk**, not six independent disks. Adding workers spreads pods; it does not add RAM or disk. Give Docker Desktop **enough memory** for the profile and **≥100 GiB disk** if you run **`llap`** or **`secure`** with **`apache/hive:nightly`**. Before large starts: `./hiveCtl.sh disk` (auto-prunes unused images when **`/var`** is above **90%**).

Container limits are above JVM heap (overhead + native memory): Hive **3 Gi**, Hadoop **6 Gi**, MySQL **2 Gi**, LLAP daemon **5 Gi**, ZooKeeper **512 Mi**, Hue **2 Gi**. Cassandra and Trino limits for **`warehouse`** are set in `overlays/warehouse/cassandra` and `overlays/warehouse/trino`.
