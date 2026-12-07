# Operations: data safety, bootstrap, lab users

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

## Admin-only access

> [!WARNING]
> `hiveCtl.sh`, `kubectl` on the profile namespaces, and the bastion are for cluster admins only.

What `hiveCtl.sh` (or plain `kubectl`) gives you:

- **Every password.** `./hiveCtl.sh get passwd <profile> <alias>` prints any lab password. Secret
  `hive-credentials` holds all of them; `hue-doris-passwords` holds every Doris user's password. The first
  successful `./hiveCtl.sh start` in a namespace also prints the whole list once (alias, key, value) so you can
  save it. The Secret annotation `hivectl/passwords-shown` stops repeats until cleanup deletes the namespace.
- **Kerberos admin.** It runs `kadmin.local` in `krb5kdc-0`, so it can create principals and export keytabs,
  including service keytabs (`hdfs`, `hive`, `doris`, ...) that act as superusers of those services.
- **Pod access.** `kubectl exec` into Hue, the NameNode, or the KDC bypasses Hue logins, Ranger, and Doris grants.

End users get only Hue (their Hue login), JDBC/ODBC endpoints, or Kerberos clients with their own principal. Don't
copy the repo's kubeconfig, Secrets, or keytabs to user machines.

## Data safety

### Kind disk space (`ImagePullBackOff`)

Applies to **`standalone`**, **`mini`**, **`llap`**, **`secure`**, and **`warehouse`** on Kind/Docker Desktop: large images (**`apache/hive`**, **`apache/hadoop`**, **`gethue/hue`**) can fill node **`/var`** and cause **`no space left on device`** on **`ImagePullBackOff`**.

**`hiveCtl.sh`** checks each cluster node’s Kind container before **`start`**, **`restore`**, and **`backup`** (once per invocation) and runs **`crictl rmi --prune`** when **`/var`** use exceeds **90%** (**`HIVECTL_DISK_MAX_USE_PERCENT`**, disable with **`HIVECTL_DISK_CHECK=0`**).

```bash
./hiveCtl.sh disk    # print /var use per node and prune if needed
```

If a node stays above **~98%**:

1. Increase **Docker Desktop** virtual disk (**≥100 GiB** recommended for **`llap`** / **`secure`**).
2. Prune unused images on each Kind node: **`docker exec <node> crictl rmi --prune`** (same as **`./hiveCtl.sh disk`**).
3. On the Docker host (review reclaimable space first): **`docker system df`**, then **`docker image prune -a -f`** if you can drop unused images.
4. Delete stuck pods and retry the pull.

On **`secure`**, a full **`/var`** often shows up as failed Tez **`hdfs://…/.hiveJars/…`** localization (partial uploads). See [docs/secure-profile.md — Disk](secure-profile.md#disk-space-kind--docker-desktop).

PVCs hold the persistent data. Deleting PVCs can cause data loss.

### Storage class

Every PVC in the repo uses one StorageClass, **`bigdata-storage`**, always with **`reclaimPolicy: Retain`**:
deleting a PVC keeps its volume and data. Before **`start`** / **`restore`**, **`hiveCtl.sh`** creates the class
when it's missing and picks its backend for the cluster:

| Cluster has | `bigdata-storage` is | Sizes | Pod placement |
|---|---|---|---|
| A network block-storage CSI driver (AWS EBS, GCE PD, Azure Disk, OpenStack Cinder, vSphere, Longhorn, Ceph RBD) | that driver, with the parameters of the cluster's class for it (default class first), `allowVolumeExpansion: true` | Enforced; start small and grow | Any node in the volume's zone; the volume reattaches when the pod moves |
| Nothing of the above (Docker Desktop, kind, bare nodes) | Rancher **`rancher.io/local-path`** (installed from `HIVECTL_LOCAL_PATH_STORAGE_URL` when missing) | Not enforced: a volume is a folder on the node's disk | Bound to the node holding the folder |

| Variable | Effect |
|---|---|
| `HIVECTL_STORAGE_BACKEND=block` / `local` | Force a backend (`block` fails if the cluster has none). Default `auto`. |
| `HIVE_STORAGE_CLASS_NAME=<name>` | Use another class name; manifests are rewritten at apply time. It must have `Retain`. |
| `HIVECTL_STORAGE_CHECK=0` | Skip the check and creation. |

A class's backend and reclaim policy can't be changed after creation. To switch backends, delete `bigdata-storage`
(existing PVs keep working) and let `hiveCtl.sh` create it again; existing PVCs stay on their old volumes until
their data is migrated.

Starting sizes are small (most volumes 5Gi, Oracle 15Gi, the KDC and standalone volumes 1Gi). On block storage,
grow a volume in place with no restart:

```bash
./hiveCtl.sh grow <namespace> <pvc> <size>     # e.g. ./hiveCtl.sh grow warehouse oracle-data-oracle-0 30Gi
```

Volumes can't shrink. On local-path, `grow` refuses because sizes aren't enforced there. The
[supervisor](lab-health.md) warns at 80% use; for local-path volumes it reports the folder's own size and the
node disk's use.

**Replication follows the backend.** On local-path a volume is the only copy of its data, so HDFS keeps 3 copies
of each block and Cassandra 3 copies of each row (`warehouse` DC). Block storage is already redundant and follows
its pod to another node, so the copies there only keep data readable while a pod restarts or moves; `hiveCtl.sh`
sets 2. At apply time it writes `dfs.replication` into every `hdfs-site.xml` (NameNode, DataNodes, metastore,
HiveServer2, LLAP, Spark, Trino, Impala) and `KS_RF` on `cassandra-trino-0`, which `createCassandraTable.sh` uses
for new keyspaces. `HIVECTL_REPLICATION=<n>` overrides. Existing HDFS files and keyspaces keep their replication;
change them with `hdfs dfs -setrep -R <n> /` and `ALTER KEYSPACE`.

`cleanup` discards data on purpose: before deleting the PVCs it switches the namespace's block-storage PVs to
`Delete`, so the CSI driver removes the disks instead of leaving billed, orphaned volumes behind.

Clusters set up before December 2026 used `hive-on-k8s-local-path` (and the cluster default class for Oracle,
Postgres, and Cassandra). `restore` maps that recorded class to `bigdata-storage`. Re-applying a StatefulSet
whose existing PVCs use another class is rejected by Kubernetes (`volumeClaimTemplates` is immutable); migrate
the data or re-create the StatefulSet object with `kubectl delete sts <name> --cascade=orphan` first.

`hiveCtl.sh` creates namespace-local Kubernetes Secrets at startup instead of storing passwords in Git. Backups include a portable copy of those generated credentials:

```text
hive-credentials.secret.json
```

Typical keys in Secret **`hive-credentials`** (namespace = profile name):

| Key | Used for |
|-----|----------|
| `root-password` | `root` in Hive/Hadoop pods (bootstrap only) |
| `hive-password` | Unix `hive`, SSH between Hive pods |
| `hadoop-password` | Unix `hadoop` in the Hadoop pod |
| `beeline-password` | Beeline / JDBC user **`hive`** |
| `hive-metastore-password` | MySQL user for the Hive metastore schema |
| `mysql-root-password` | MySQL `root` |
| `admin-password` | Documented copy of the fixed lab **`admin`** password (always **`admin`**) |
| `hue-admin-password` | Hue UI user **`admin`**; Hue's init container applies it on every start (`./hiveCtl.sh get passwd <profile> hue-admin`) |
| `hue-mysql-password`, `hue-secret-key` | **`standalone`**, **`mini`**, **`llap`**, **`secure`**, and **`warehouse`** Hue |
| `krb5-master-password`, `krb5-kadmin-password` | **`secure`** MIT KDC only |
| `doris-root-password`, `doris-admin-password`, `doris-user-<name>-password` | **`warehouse`** Doris `root`, `doris_admin`, and one per `HIVECTL_DORIS_USERS` entry (`./hiveCtl.sh get passwd warehouse doris-user-<name>`). hiveCtl copies the per-user ones into Secret **`hue-doris-passwords`**, which Hue reads so its Doris editor logs in without a prompt ([Hue editor](doris-evaluation.md#hue-editor)) |

**Hue `admin` password.** The Secret is the source of truth: on every Hue start, the `hue-migrate` init container creates or updates Django user `admin` to match `hue-admin-password`. New clusters (and existing ones that lack the key) get a generated value on `./hiveCtl.sh start`; read it with `./hiveCtl.sh get passwd <profile> hue-admin`. A password changed in the Hue UI works only until the next Hue restart, when it is reset to the Secret value, and `get passwd` keeps showing the Secret value in the meantime (Hue stores only a hash, so a UI change can't be copied back). To change it:

```bash
kubectl patch secret hive-credentials -n <profile> --type merge -p '{"stringData":{"hue-admin-password":"<new password>"}}'
./hiveCtl.sh restart <profile> hue
```

Treat backup directories as sensitive because they contain both data and credentials. Design, the `warehouse` cleanup/restore test, and open items: [docs/operations-notes.md](operations-notes.md).

**Backup contents (every profile):** the whole namespace, so a restore needs no manual steps.

| File | Contents |
|---|---|
| `secrets.json` | Every Secret in the namespace (credentials, keytabs, TLS, registry pull secrets) |
| `pvc/<pvc>.tgz` | File contents of every bound PVC: MySQL (all databases and users), HDFS NameNode/DataNodes, KDC, Cassandra, Postgres, Oracle, Derby, … |
| `pvcs.txt` | PVC name, StorageClass, size, access mode, and the node/zone it lived on |
| `workloads.txt` | Replica count of every StatefulSet/Deployment |
| `overlays.txt` | Overlays that were active |
| `manifests.json` | StatefulSets, Deployments, Services, ConfigMaps, ServiceAccounts, Roles, RoleBindings (re-creates anything applied outside an overlay) |

Backup scales every workload to zero while it copies the PVCs (so databases are captured consistently) and then scales them back; expect a short outage. Volumes are copied by a helper pod (`busybox:1.36`, override with **`HIVECTL_PVC_HELPER_IMAGE`**). Restore applies the Secrets, re-creates the PVCs (preferring the original node/zone) and loads their data, runs `start`, starts any other overlay or hand-applied object that was running, and returns every workload to its recorded replica count. Backups made before this format (`mysql-hive.sql` + `hdfs-backup.tgz`, or `standalone-hive.tgz`) still restore with the previous logic.

`stop` keeps the PVCs and gives each pod its grace period to shut its services down cleanly. When the Kubernetes API can't be reached, `hiveCtl.sh` reports the error and stops rather than treating components as stopped or missing.

Use backup before cleanup:

```bash
./hiveCtl.sh backup standalone
./hiveCtl.sh backup mini
./hiveCtl.sh backup llap
./hiveCtl.sh backup secure
./hiveCtl.sh backup warehouse
```

Restore:

```bash
./hiveCtl.sh restore standalone <backup-dir>
./hiveCtl.sh restore mini <backup-dir>
./hiveCtl.sh restore llap <backup-dir>
./hiveCtl.sh restore secure <backup-dir>
./hiveCtl.sh restore warehouse <backup-dir>
```

Restore works on a running namespace, after cleanup, or on a new cluster. On a running namespace it stops the workloads and replaces their data and Secrets with the backup's.

Destructive cleanup requires confirmation and offers to create a backup first. For every profile (`standalone`, `mini`, `llap`, `secure`, `warehouse`), cleanup deletes **all** PVCs in the namespace, **all** PVs bound to that namespace, and matching **`local-path-provisioner`** directories on Kind nodes (not only a fixed PVC name list).

```bash
./hiveCtl.sh cleanup standalone
./hiveCtl.sh cleanup mini
./hiveCtl.sh cleanup llap
./hiveCtl.sh cleanup secure
./hiveCtl.sh cleanup warehouse
```

## Bootstrap model

The startup scripts use `root` to:

- install missing packages with retry logic (Hadoop installs its tools in the background and keeps the RPMs on its volume under `/hdfs/rpm-cache`, so only the first start of a new volume needs the CentOS mirrors)
- copy mounted ConfigMap files into Hive/Hadoop config directories
- prepare users, permissions, SSH, and symlinks
- ensure Unix group **`supergroup`**, add **`hive`** to it, and create OS user **`admin`** (also in **`supergroup`**) with fixed lab password **`admin`** — see **[Lab OS users](#lab-os-users-supergroup)**

The long-running services then run as:

- `hadoop` for Hadoop (**`mini`** / **`llap`**: one pod; **`secure`**: NameNode and DataNode pods)
- `hive` for Hive Metastore, HiveServer2, and the LLAP daemons
- `zookeeper` for ZooKeeper (`llap` and `secure`; the image drops privileges itself)
- `root`-installed scripts on **`krb5kdc-0`** then KDC daemons as packaged by Debian (`secure` only)

This keeps the upstream images unchanged while still making the lab reproducible.

After HiveServer2 is Ready, `hiveCtl` initializes the Hive **SYS** schema once on a single pod: `schematool -initSchema -dbType hive`, using that pod's `BEELINE_URL`. The pod is `hiveserver2-0` for **mini**, **llap**, **secure**, and **warehouse**, and `hive-0` container `hiveserver2` for **standalone**. `-metaDbType` is `mysql` for **mini**, **llap**, **secure**, and **warehouse**, and `derby` for **standalone**. **secure** and **warehouse** run `kinit -kt /home/hive/host-service.keytab hive/<pod FQDN>@<REALM>` (`SECURE.LAB` or `WAREHOUSE.LAB`) as user `hive` before `schematool`. The step is skipped when database `sys` is already present: MySQL `hive.DBS`, or the Derby warehouse directory `sys.db` (the embedded Derby metastore stays locked by the Metastore JVM). If `schematool` reports the schema is already initialized, startup continues. HiveServer2 JDBC (including ZooKeeper discovery) is retried briefly after Ready. Disable with `HIVECTL_HIVE_SYS_SCHEMA=0`.

The Hadoop container restarts itself when HDFS stops answering: its liveness probe runs `hdfs dfs -ls -R /` and checks the DataNode port every 30 seconds, and three failures in a row restart it. The daemon logs live on the Hadoop volume under `/hdfs/logs`, so they survive the restart for a post mortem:

```bash
kubectl exec hadoop-0 -n mini -- ls -l /hdfs/logs
kubectl exec hadoop-namenode-0 -n secure -- ls -l /hdfs/logs
```

Deleting the Hadoop pod stops the HDFS daemons cleanly, in reverse start order, instead of waiting out the grace period. On **`secure`**, stop **`hadoop-namenode`** (via **`hiveCtl`**) to tear down NameNode and all DataNodes together. YARN stays configured but isn't started, since HiveServer2 runs Tez itself; to bring it back, add the ResourceManager and NodeManager to the daemon list in `components/hadoop/configmap.yaml` (**`mini`** / **`llap`** only).

## Lab OS users (`supergroup`)

Hadoop treats members of Unix group **`supergroup`** like a superuser group for HDFS (similar to a default **`hdfs`** admin group). This lab creates **`supergroup`** at pod bootstrap and puts both service and break-glass users in it.

| Unix user | Password (this exercise) | Group(s) | Where created | Runs long-lived service? |
|-----------|---------------------------|----------|---------------|---------------------------|
| **`hive`** | `hive-password` in Secret (random; **`hive`** on legacy **mini** PVC) | **`supergroup`**, `hive` | Hive + Hadoop bootstrap | Yes — Metastore, HS2, LLAP |
| **`admin`** | **`admin`** (fixed; also stored as `admin-password` in Secret) | **`supergroup`**, `admin` | Hive + Hadoop bootstrap | No — interactive / debugging |
| **`hadoop`** | `hadoop-password` in Secret | (image default) | Hadoop bootstrap | Yes — HDFS daemons |
| **`root`** | `root-password` in Secret | — | bootstrap only | No — installs packages, then services drop privileges |

**Not for production** — fixed **`admin`/`admin`** is intentional for local labs only.

On **`mini`** / **`llap`**, first HDFS format (Hadoop pod) creates **`/users/admin`** owned **`admin:supergroup`**, alongside **`/users/hive`** and warehouse paths owned **`hive:supergroup`**. On **`secure`**, the same layout is created under **`/user/...`** and **`/warehouse/...`** when the NameNode formats (after three DataNodes register).

Log in as **`admin`** inside a Hive pod:

```bash
kubectl exec -it hiveserver2-0 -n llap -- su - admin
# password: admin
id    # should list supergroup
```

Same on **`hadoop-0`** (**`mini`** / **`llap`**) or **`hadoop-namenode-0`** (**`secure`**) for HDFS CLI as **`admin`** (Kerberos **`kinit`** as **`hdfs/...`** on **`secure`** before **`hdfs dfs`**):

```bash
kubectl exec -it hadoop-0 -n llap -- su - admin
hdfs dfs -ls /
kubectl exec -it hadoop-namenode-0 -n secure -- bash -lc 'sudo -u hadoop kinit -kt /home/hadoop/host-service.keytab "hdfs/$(hostname -f)@SECURE.LAB"; sudo -u admin hdfs dfs -ls /'
```

After upgrading manifests, **restart** Hive/Hadoop pods (or `./hiveCtl.sh restart <profile> <component>`) so **`staging.sh`** / **`root-tasks.sh`** recreate group membership. Existing clusters get **`admin-password`** patched to **`admin`** on the next `./hiveCtl.sh start`.

Implementation: **`ensureSupergroupLabUsers`** in `base/configmap.yaml` (Hive), matching logic in `components/hadoop/configmap.yaml` (**`mini`** / **`llap`**), `components/hadoop-namenode/configmap.yaml` and `components/hadoop-datanode/configmap.yaml` (**`secure`**), and `overlays/standalone/hive/configmap.yaml`.
