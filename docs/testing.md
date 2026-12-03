# Smoke tests and validation

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

## Smoke tests

Standalone Beeline:

```bash
kubectl exec hive-0 -c hiveserver2 -n standalone -it -- /bin/bash
su - hive
beeline -e "show databases;"
```

Mini HDFS:

```bash
kubectl exec hadoop-0 -n mini -- hdfs dfs -ls /
```

Mini Beeline:

```bash
kubectl exec hiveserver2-0 -n mini -it -- /bin/bash
su - hive
beeline -e "show databases;"
```

LLAP HDFS:

```bash
kubectl exec hadoop-0 -n llap -- hdfs dfs -ls /
```

LLAP ZooKeeper (HiveServer2 and LLAP worker registration):

```bash
kubectl exec zookeeper-0 -n llap -- zkCli.sh ls /hiveserver2
kubectl exec zookeeper-0 -n llap -- zkCli.sh ls /llap-unsecure/user-hive/llap0/workers
```

LLAP Beeline (ZooKeeper service discovery; `BEELINE_URL` is set inside Hive pods):

```bash
kubectl exec hiveserver2-0 -n llap -it -- /bin/bash
su - hive
beeline -e "show databases;"
beeline -e "select count(*) from managed_3_1;"
```

LLAP **`admin`** OS user (`admin` / `admin`, **`supergroup`**):

```bash
kubectl exec hiveserver2-0 -n llap -it -- su - admin -c 'id && hdfs dfs -ls /users 2>/dev/null || true'
```

LLAP Hue — [Browser UIs](profiles.md#browser-uis-and-kind-standalone--mini--llap--secure--warehouse):

```bash
kubectl get pods,svc -n llap -l app=hue
kubectl wait --for=condition=ready pod -l app=hue -n llap --timeout=300s
# → http://localhost:8887 (kind template or port-forward)
```

LLAP daemon UI — [Browser UIs](profiles.md#browser-uis-and-kind-standalone--mini--llap--secure--warehouse):

```bash
kubectl get pods -n llap -l app=llapdaemon
kubectl wait --for=condition=ready pod/llapdaemon-0 -n llap --timeout=300s
# → http://localhost:15002 (hiveCtl port-forward after start llap llapdaemon)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:15002/
```

Secure KDC and HDFS (Kerberos):

```bash
kubectl get pods -n secure -l app=krb5kdc
kubectl exec krb5kdc-0 -n secure -- kadmin.local -q 'list_principals' | head
kubectl exec hadoop-namenode-0 -n secure -- bash -lc \
  'sudo -u hadoop kinit -kt /home/hadoop/host-service.keytab "hdfs/$(hostname -f)@SECURE.LAB"; hdfs dfs -ls /'
kubectl get pods -n secure -l app=hadoop-datanode
```

Secure Beeline and **`createTable.sh`** (Kerberos; use an interactive shell or **`script -qefc '...' /dev/null`** under **`kubectl exec`**):

```bash
kubectl exec -it hiveserver2-0 -n secure -- bash
kinit -kt /home/hive/host-service.keytab "hive/$(hostname -f)@SECURE.LAB"
beeline -u "${BEELINE_URL}" -e "select 1;"
cd /opt/hive/setup && ./createTable.sh man managed_3_1 3 1 10 1
beeline -u "${BEELINE_URL}" -e "select c1, count(*) from managed_3_1 group by c1 order by c1;"
```

After HS2 or ConfigMap changes: **`./hiveCtl.sh restart secure hiveserver2`** so both pods run **`.hiveJars`** cleanup/seed ([details](secure-profile.md#per-pod-install-dir-and-tez-jar-cache-hivejars)). If ZK discovery sends you to an HS2 without a seeded cache, pin JDBC to **`hiveserver2-0`** (documented in **secure-profile**).

Secure backup / restore smoke (destructive **`cleanup`** prompts for confirmation):

```bash
./hiveCtl.sh backup secure
./hiveCtl.sh cleanup secure    # offers backup; type profile name to confirm
./hiveCtl.sh restore secure ./backups/secure-YYYYMMDD-HHMMSS
# Optional Ranger (same as start): HIVECTL_SECURE_RANGER=1 HIVECTL_SECURE_RANGER_HS2=1 ./hiveCtl.sh restore secure ./backups/secure-YYYYMMDD-HHMMSS
```

On **Apple Silicon / aarch64** Kind, the first LLAP GROUP BY after HS2 restart may fail with shuffle **`IO_ERROR`** and succeed on **retry** when Tez co-locates tasks on one daemon — see [docs/secure-profile.md — LLAP cross-node shuffle](secure-profile.md#llap-cross-node-shuffle-kind-on-apple-silicon).

Secure Hue — [Browser UIs](profiles.md#browser-uis-and-kind-standalone--mini--llap--secure--warehouse):

```bash
kubectl get pods,svc -n secure -l app=hue
kubectl wait --for=condition=ready pod/hue-0 -n secure --timeout=300s
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8888/
```

## Validation

Render all overlays:

```bash
for d in overlays/standalone/hive overlays/standalone/mysql overlays/standalone/hue \
         overlays/mini/hadoop overlays/mini/mysql overlays/mini/hivemetastore overlays/mini/hiveserver2 overlays/mini/hue \
         overlays/llap/hadoop overlays/llap/mysql overlays/llap/zookeeper overlays/llap/hivemetastore overlays/llap/llapdaemon overlays/llap/hiveserver2 overlays/llap/hue \
         overlays/secure/krb5kdc overlays/secure/hadoop-namenode overlays/secure/hadoop-datanode overlays/secure/mysql \
         overlays/secure/zookeeper overlays/secure/hivemetastore overlays/secure/llapdaemon overlays/secure/hiveserver2 overlays/secure/hue; do
  kustomize build "$d" --load-restrictor LoadRestrictionsNone | kubectl apply --dry-run=client -f -
done
```

Lint the controller script:

```bash
shellcheck hiveCtl.sh
```
