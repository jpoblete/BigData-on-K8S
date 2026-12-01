#!/usr/bin/env bash
# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
# Check the NameNode's Ranger HDFS plugin without touching the NameNode. A throwaway pod gets the same Hadoop
# 3.4.1 jars and the same plugin jars (the init container from overlays/<ns>/hadoop-namenode/ranger-hdfs-plugin.yaml),
# starts RangerHdfsAuthorizer, waits for the policy download from Ranger Admin, and evaluates two requests.
# A missing class here is a NameNode that won't start. Exit 0 only when everything passes.
set -euo pipefail
NS="${1:-warehouse}"
OVERLAY="./overlays/${NS}/hadoop-namenode"
POD="ranger-hdfs-preflight"

# Read the patch and the plugin XML directly, so the check runs before the NameNode overlay references them.
manifest="$({
   kubectl create --dry-run=client --validate=false -o json -f "${OVERLAY}/ranger-hdfs-plugin.yaml"
   kubectl create configmap "${POD}" -n "${NS}" --dry-run=client -o json \
      --from-file="${OVERLAY}/ranger/ranger-hdfs-security.xml" --from-file="${OVERLAY}/ranger/ranger-hdfs-audit.xml"
} | python3 -c 'import json, sys; d = json.JSONDecoder(); t = sys.stdin.read(); out = []; i = 0
while i < len(t):
    t2 = t[i:].lstrip()
    if not t2: break
    o, n = d.raw_decode(t2); out.append(o); i = len(t) - len(t2) + n
print(json.dumps({"items": out}))')"
kubectl delete pod "${POD}" -n "${NS}" --ignore-not-found --wait=true >/dev/null
printf '%s' "${manifest}" | NS="${NS}" POD="${POD}" python3 -c '
import json, os, sys
items = json.load(sys.stdin)["items"]
sts = next(i for i in items if i["kind"] == "StatefulSet")
cm = next(i for i in items if i["kind"] == "ConfigMap")
plugin_init = next(c for c in sts["spec"]["template"]["spec"]["initContainers"] if c["name"] == "ranger-hdfs-plugin")
test = r"""
import org.apache.ranger.authorization.hadoop.RangerHdfsAuthorizer;
import org.apache.ranger.plugin.policyengine.*;
import org.apache.ranger.plugin.service.RangerBasePlugin;
import java.io.File;
import java.util.Collections;
public class Preflight {
  static boolean allowed(RangerBasePlugin p, String path, String user, String access) {
    RangerAccessResourceImpl r = new RangerAccessResourceImpl();
    r.setValue("path", path);
    RangerAccessRequestImpl q = new RangerAccessRequestImpl(r, access, user, Collections.<String>emptySet(), null);
    RangerAccessResult res = p.isAccessAllowed(q);
    return res != null && res.getIsAllowed();
  }
  public static void main(String[] a) throws Exception {
    new RangerHdfsAuthorizer().start();
    System.out.println("PREFLIGHT authorizer started");
    RangerBasePlugin p = new RangerBasePlugin("hdfs", "hdfs");
    p.init();
    File cache = new File("/tmp/ranger-policycache/hdfs_warehouse_hdfs.json");
    for (int i = 0; i < 90 && !cache.exists(); i++) Thread.sleep(1000);
    if (!cache.exists()) { System.out.println("PREFLIGHT FAIL no policies downloaded"); System.exit(2); }
    Thread.sleep(2000);
    System.out.println("PREFLIGHT policies downloaded (" + cache.length() + " bytes)");
    boolean in = allowed(p, "/warehouse/tablespace/external/hive/demo.db/x", "doris", "write");
    boolean out = allowed(p, "/user/hive/x", "doris", "write");
    System.out.println("PREFLIGHT doris write demo.db=" + in + " (want true), /user/hive=" + out + " (want false)");
    System.exit(in && !out ? 0 : 3);
  }
}
"""
cp = "/work/hadoop/etc/hadoop:/opt/ranger-hdfs/conf:/opt/ranger-hdfs/lib/*:" + ":".join(
    "/work/hadoop/share/hadoop/%s" % d for d in ("common/lib/*", "common/*", "hdfs/lib/*", "hdfs/*"))
conf_xml = json.loads(json.dumps(cm["data"])).get("ranger-hdfs-security.xml", "")
conf_xml = conf_xml.replace("/hdfs/ranger/policycache", "/tmp/ranger-policycache")
pod = {
  "apiVersion": "v1", "kind": "Pod",
  "metadata": {"name": os.environ["POD"], "namespace": os.environ["NS"]},
  "spec": {
    "restartPolicy": "Never",
    "initContainers": [
      {"name": "hadoop", "image": "apache/hadoop:3.4.1", "command": ["bash", "-c",
        "mkdir -p /work/hadoop && cp -a /opt/hadoop/share /opt/hadoop/etc /work/hadoop/"],
       "volumeMounts": [{"name": "work", "mountPath": "/work"}]},
      plugin_init,
    ],
    "containers": [{
      "name": "preflight", "image": "eclipse-temurin:8-jdk",
      "command": ["bash", "-c",
        "set -o pipefail && mkdir -p /opt/ranger-hdfs/conf /tmp/src && cp /conf/ranger-hdfs-audit.xml /opt/ranger-hdfs/conf/ && "
        "printf %s \"$SECURITY_XML\" > /opt/ranger-hdfs/conf/ranger-hdfs-security.xml && "
        "printf %s \"$TEST\" > /tmp/src/Preflight.java && "
        "javac -cp \"" + cp + "\" -d /tmp/src /tmp/src/Preflight.java && "
        "java -cp \"/tmp/src:" + cp + "\" Preflight 2>&1 | grep -E \"PREFLIGHT|Exception|Error|ClassNotFound|NoClassDef\" | grep -v addResourceIfReadable"],
      "env": [{"name": "TEST", "value": test}, {"name": "SECURITY_XML", "value": conf_xml}],
      "volumeMounts": [{"name": "work", "mountPath": "/work"}, {"name": "ranger-lib", "mountPath": "/opt/ranger-hdfs/lib"},
                       {"name": "conf", "mountPath": "/conf"}],
    }],
    "volumes": [{"name": "work", "emptyDir": {}}, {"name": "ranger-lib", "emptyDir": {}},
                {"name": "conf", "configMap": {"name": cm["metadata"]["name"]}}],
  },
}
cm["metadata"].pop("annotations", None)
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [cm, pod]}))
' | kubectl apply -f - >/dev/null

echo "Waiting for ${POD} (downloads Hadoop and plugin jars, then runs the check) ..."
for _ in $(seq 1 120); do
   case "$(kubectl get pod "${POD}" -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null)" in
      Succeeded|Failed) break ;;
   esac
   sleep 5
done
kubectl logs "${POD}" -n "${NS}" -c preflight 2>&1 | tail -20
phase="$(kubectl get pod "${POD}" -n "${NS}" -o jsonpath='{.status.phase}')"
kubectl delete pod,configmap "${POD}" -n "${NS}" --wait=false >/dev/null
echo "Preflight: ${phase}"
[ "${phase}" = "Succeeded" ]
