# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
"""Lab health supervisor: report-only checks for the secure or warehouse namespace, served on :8080.

Checks and canaries for services the namespace does not run (Trino, Doris, Cassandra, ... on secure) are skipped.

/            HTML summary: canary queries, service links, checks
/api/status  JSON of the last run and the canary history
/logs        ?pod=&container=&tail=200&since=1h  (plain text from kubectl logs)
/logs/bundle ?since=1h  (tar.gz with every container's logs)
/healthz     unauthenticated readiness probe

Every page except /healthz needs HTTP basic auth (LAB_HEALTH_USER / LAB_HEALTH_PASSWORD). Plain HTTP: the
password is only base64-encoded on the wire.
"""
import base64, collections, datetime as dt, hmac, html, io, json, os, re, socket, struct, subprocess, tarfile
import threading, time
import http.client, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

NS = os.environ.get("NAMESPACE", "warehouse")
REALM = os.environ.get("REALM", "WAREHOUSE.LAB")  # empty on the profiles without Kerberos
INTERVAL = int(os.environ.get("INTERVAL_SECONDS", "300"))
SVC = lambda name: "%s.%s.svc.cluster.local" % (name, NS)

TCP_CHECKS = [
    ("kdc", SVC("krb5kdc"), 88), ("zookeeper", SVC("zookeeper"), 2181),
    ("namenode-rpc", "hadoop-namenode-0." + SVC("hadoop-namenode-headless"), 8020),
    ("namenode-rpc", SVC("nameservice"), 8020), ("mysql", SVC("mysql"), 3306),
    ("postgres", SVC("postgres"), 5432), ("oracle", SVC("oracle"), 1521), ("cassandra", SVC("cassandra"), 9042),
    ("metastore-0", "hivemetastore-0." + SVC("hivemetastore-headless"), 9083),
    ("metastore-1", "hivemetastore-1." + SVC("hivemetastore-headless"), 9083),
    ("hiveserver2", SVC("hiveserver2"), 10000), ("impala", SVC("impala"), 21050),
    ("spark-thrift", SVC("spark-thrift"), 10000), ("doris-fe", SVC("doris-fe-service"), 9030),
    ("ranger", SVC("ranger"), 6080), ("llapdaemon", SVC("llapdaemon"), 15001),
    ("spark-history", SVC("spark-history"), 18080),
]
HTTP_CHECKS = [
    ("trino", "http://%s:8080/v1/info" % SVC("trino"), lambda b: '"starting":false' in b.replace(" ", "")),
    ("hue", "http://%s:8888/desktop/debug/is_alive" % SVC("hue"), None),
    ("impala-coordinator", "http://%s:25000/healthz" % SVC("impala"), None),
    ("doris-fe", "http://%s:8030/api/health" % SVC("doris-fe-service"), None),
]
# Log lines that have meant trouble on this lab. Scanned over the last interval of every container.
LOG_PATTERNS = {
    "kerberos": r"GSS initiate failed|Clock skew too great|Checksum failed|Ticket expired|"
                r"Unable to obtain password from user|Server not found in Kerberos database|No valid credentials provided",
    "stale-namenode": r"Address change detected|Lease timeout of 0 seconds expired",
    "hdfs-permission": r"Permission denied: user=",
    "oom": r"java\.lang\.OutOfMemoryError|OOMKilled",
    "disk": r"No space left on device",
}
DISK_WARN, DISK_CRIT = 80, 90
# Local Hive log trees on the container's root disk (not a PVC, so check_disks does not see them). Canaries add to
# them every minute: HS2/HMS logs, Tez/LLAP per-application logs, and operation logs.
HIVE_LOG_PODS = re.compile(r"^(hiveserver2|hivemetastore|llapdaemon)-\d+$")
HIVE_LOG_DIRS = "/opt/hive/log /tmp/hive"
LOG_DIR_WARN_MB = int(os.environ.get("LOG_DIR_WARN_MB", "500"))
LOG_DIR_CRIT_MB = int(os.environ.get("LOG_DIR_CRIT_MB", "1500"))
# Block-storage PVCs past PVC_GROW_AT% used are grown so usage drops to PVC_GROW_TO%. EBS allows one modification
# per volume every 6 hours; the last grow time is kept in a PVC annotation so restarts do not lose it.
PVC_AUTOGROW = os.environ.get("PVC_AUTOGROW", "1") == "1"
PVC_GROW_AT = int(os.environ.get("PVC_GROW_AT", "80"))
PVC_GROW_TO = int(os.environ.get("PVC_GROW_TO", "35"))
PVC_GROW_MAX_GI = int(os.environ.get("PVC_GROW_MAX_GI", "100"))
PVC_GROW_COOLDOWN = dt.timedelta(hours=6)
GROWN_AT_ANNOTATION = "lab-health/grown-at"
SKIP_LOG_PODS = re.compile(r"-exec-\d+$|^lab-health-")  # short-lived Spark executors, and this pod during rollouts

AUTH_USER = os.environ.get("LAB_HEALTH_USER", "admin")
AUTH_PASSWORD = os.environ.get("LAB_HEALTH_PASSWORD", "")
CANARY_INTERVAL = int(os.environ.get("CANARY_INTERVAL_SECONDS", "60"))
CANARY_SLOW_MS = int(os.environ.get("CANARY_SLOW_MS", "20000"))
DORIS_ROOT_PASSWORD = os.environ.get("DORIS_ROOT_PASSWORD", "")
CANARY_TABLE = "default.lab_canary"  # 3 rows, created by the first Hive canary run
ICEBERG_CANARY_TABLE = "default.lab_canary_iceberg"  # 3 rows, created through Trino when missing
HIVE_URLS = {
    # Hive through ZooKeeper discovery ($BEELINE_URL in the HiveServer2 pod), Impala and the Spark Thrift Server
    # with the principals Hue uses. All three speak the HiveServer2 protocol, so one Beeline tests them.
    "Hive": "$BEELINE_URL",
    "Impala": "jdbc:hive2://%s:21050/default;principal=impala/%s@%s" % (SVC("impala"), SVC("impala"), REALM),
    "Spark SQL": "jdbc:hive2://spark-thrift-0.%s:10000/default;principal=hive/spark-thrift-0.%s@%s"
                 % (SVC("spark-headless"), SVC("spark-headless"), REALM),
}
TRINO_CANARIES = [
    ("Trino: hive", "SELECT count(*) FROM hive.%s" % CANARY_TABLE, 3),
    ("Trino: MySQL", "SELECT count(*) FROM mysql.bigdata.sample_customers", 3),
    ("Trino: PostgreSQL", "SELECT count(*) FROM postgres.bigdata.sample_customers", 3),
    ("Trino: Oracle", "SELECT count(*) FROM oracle.bigdata.sample_customers", 3),
    ("Trino: Cassandra", "SELECT count(*) FROM cassandra.system_schema.keyspaces", None),
    ("Trino: Iceberg", "SELECT count(*) FROM iceberg.%s" % ICEBERG_CANARY_TABLE, 3),
]
DORIS_CANARIES = [
    ("Doris: hive", "SELECT count(*) FROM hive.`%s`.%s" % tuple(CANARY_TABLE.split("."))),  # `default` is reserved
    ("Doris: MySQL", "SELECT count(*) FROM mysql.bigdata.sample_customers"),
    ("Doris: PostgreSQL", "SELECT count(*) FROM postgres.bigdata.sample_customers"),
    ("Doris: Oracle", "SELECT count(*) FROM oracle.bigdata.sample_customers"),
    ("Doris: Iceberg", "SELECT count(*) FROM iceberg.`%s`.%s" % tuple(ICEBERG_CANARY_TABLE.split("."))),
]
CANARY_ORDER = list(HIVE_URLS) + [c[0] for c in TRINO_CANARIES] + [c[0] for c in DORIS_CANARIES]
# Service each canary needs; a canary whose Service is missing from the namespace is not run or shown.
CANARY_SERVICE = dict({"Hive": "hiveserver2", "Impala": "impala", "Spark SQL": "spark-thrift"},
                      **{c[0]: "trino" for c in TRINO_CANARIES}, **{c[0]: "doris-fe-service" for c in DORIS_CANARIES})
# Web UIs reachable through NodePorts, by Service and port name; anything else HTTP-looking is listed by name.
UI_NAMES = {("hue", "http"): "Hue", ("trino", "http"): "Trino", ("ranger", "http"): "Ranger",
            ("hadoop-namenode-ui", "http"): "HDFS NameNode", ("spark-history", "http"): "Spark History",
            ("hiveserver2", "webui"): "HiveServer2", ("llapdaemon", "web"): "LLAP daemon",
            ("doris-fe-service", "http-port"): "Doris", ("impala-webui", "webui"): "Impala"}
# Landing page per UI group. The Spark Thrift Server never completes, so its app is only in the incomplete list.
# Kerberized WebHDFS rejects anonymous calls, which breaks Browse Directory; user.name sets a signed hadoop.auth
# cookie that the file browser then sends. dr.who is unprivileged: it browses, but HDFS permissions still apply.
UI_PATHS = {"Spark History": "?showIncomplete=true", "HDFS NameNode": "?user.name=dr.who"}
# Daemon UIs with no NodePort of their own, listed under an existing UI group: (group, selector, port, role).
EXTRA_UIS = [("Impala", {"app": "impala", "role": "catalogd"}, 25020, "catalogd"),
             ("Impala", {"app": "impala", "role": "statestored"}, 25010, "statestored"),
             ("Doris", {"app.doris.ownerreference/name": "doris-be"}, 8040, "BE")]
MAIN_ROLES = {"Doris": "FE", "Impala": "impalad"}
POD_UI_LABEL = "lab-health/pod-ui"
PROXY_BASE = 40000

state = {"started": None, "finished": None, "checks": [], "running": False}
canaries = collections.OrderedDict((n, collections.deque(maxlen=60)) for n in CANARY_ORDER)
active_canaries = set(CANARY_ORDER)
lock = threading.Lock()


def sh(args, timeout=60, stdin=None):
    p = subprocess.run(args, capture_output=True, text=True, timeout=timeout, input=stdin)
    return p.returncode, p.stdout, p.stderr


def kubectl(*args, timeout=60):
    return sh(["kubectl", "-n", NS] + list(args), timeout=timeout)


def kjson(*args):
    rc, out, err = kubectl(*args, "-o", "json")
    if rc:
        raise RuntimeError(err.strip())
    return json.loads(out)


def services():
    try:
        return {s["metadata"]["name"] for s in kjson("get", "svc")["items"]}
    except Exception:
        return None  # unknown: run everything rather than hide checks


def service_of(host):
    """Service name in <svc>.<ns>.svc... or <pod>.<svc>.<ns>.svc..."""
    parts = host.split(".")
    return parts[parts.index(NS) - 1] if NS in parts else parts[0]


def present(svcs, name):
    return svcs is None or name in svcs


def check(results, group, name, status, detail=""):
    results.append({"group": group, "name": name, "status": status, "detail": detail})


def parse_ts(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)


def check_pods(results, pods):
    for p in pods:
        name, st = p["metadata"]["name"], p.get("status", {})
        if SKIP_LOG_PODS.search(name):
            continue
        if st.get("phase") not in ("Running", "Succeeded"):
            check(results, "pods", name, "crit", "phase %s" % st.get("phase"))
            continue
        if st.get("phase") == "Succeeded":
            continue  # finished Job pods: their containers are never "ready"
        for cs in st.get("containerStatuses", []):
            waiting = cs.get("state", {}).get("waiting", {}).get("reason")
            last = cs.get("lastState", {}).get("terminated", {})
            if waiting:
                check(results, "pods", name, "crit", "%s: %s" % (cs["name"], waiting))
            elif not cs.get("ready"):
                check(results, "pods", name, "warn", "%s not ready" % cs["name"])
            elif last and parse_ts(last.get("finishedAt", "1970-01-01T00:00:00Z")) > now() - dt.timedelta(hours=24):
                # Warn for the first hour after a restart, then keep the row as ok for the rest of the day.
                finished = parse_ts(last["finishedAt"])
                check(results, "pods", name, "warn" if finished > now() - dt.timedelta(hours=1) else "ok",
                      "%s restarted %s ago (%s, exit %s)" % (cs["name"], ago(finished), last.get("reason"), last.get("exitCode")))
    if not any(r["group"] == "pods" and r["status"] != "ok" for r in results):
        check(results, "pods", "all", "ok", "%d pods running and ready" % len(pods))


def check_endpoints(results):
    svcs = services()
    for name, host, port in TCP_CHECKS:
        if not present(svcs, service_of(host)):
            continue
        try:
            socket.create_connection((host, port), timeout=5).close()
            check(results, "endpoints", name, "ok", "%s:%d" % (host.split(".")[0], port))
        except OSError as e:
            check(results, "endpoints", name, "crit", "%s:%d %s" % (host, port, e))
    for name, url, ok in HTTP_CHECKS:
        if not present(svcs, service_of(urlparse(url).hostname)):
            continue
        try:
            body = urllib.request.urlopen(url, timeout=10).read().decode("utf-8", "replace")
            good = ok(body) if ok else True
            check(results, "endpoints", name, "ok" if good else "warn", url.split("/", 3)[-1] if good else body[:120])
        except Exception as e:
            check(results, "endpoints", name, "crit", "%s %s" % (url, e))


def parse_keytab(data):
    """Return {principal: kvno} from an MIT keytab (format 0x0502)."""
    out, i = {}, 2
    while i + 4 <= len(data):
        size = struct.unpack(">i", data[i:i + 4])[0]
        i += 4
        if size <= 0:
            i += -size
            continue
        e, j = data[i:i + size], 0
        n = struct.unpack(">H", e[j:j + 2])[0]; j += 2
        ln = struct.unpack(">H", e[j:j + 2])[0]; realm = e[j + 2:j + 2 + ln].decode(); j += 2 + ln
        comps = []
        for _ in range(n):
            ln = struct.unpack(">H", e[j:j + 2])[0]; comps.append(e[j + 2:j + 2 + ln].decode()); j += 2 + ln
        j += 8  # name_type, timestamp
        kvno = e[j]; j += 1
        j += 2; klen = struct.unpack(">H", e[j:j + 2])[0]; j += 2 + klen
        if len(e) - j >= 4:
            kvno = struct.unpack(">I", e[j:j + 4])[0] or kvno
        p = "/".join(comps) + "@" + realm
        out[p] = max(out.get(p, 0), kvno)
        i += size
    return out


def check_keytabs(results, pods):
    if not REALM:
        return
    keytabs = {}
    for secret in ("kerberos-keytabs", "doris-keytab"):
        try:
            s = kjson("get", "secret", secret, "--show-managed-fields")
        except Exception as e:
            if "NotFound" not in str(e) or secret == "kerberos-keytabs":
                check(results, "keytabs", secret, "warn", str(e)[:160])
            continue
        changed = max([parse_ts(m["time"]) for m in s["metadata"].get("managedFields", []) if m.get("time")]
                      or [parse_ts(s["metadata"]["creationTimestamp"])])
        for key, b64 in s.get("data", {}).items():
            for p, v in parse_keytab(base64.b64decode(b64)).items():
                keytabs.setdefault(p, []).append((secret, key, v))
        # Pods that started before the Secret last changed may hold old keys (keytabs copied at startup). Only a
        # hint: the Secret also changes when other principals are added, so the kvno check below is what counts.
        users = [p["metadata"]["name"] for p in pods if any(
            (vol.get("secret") or {}).get("secretName") == secret for vol in p["spec"].get("volumes", []))]
        old = [n for n in users for p in pods if p["metadata"]["name"] == n
               and p["status"].get("startTime") and parse_ts(p["status"]["startTime"]) < changed]
        check(results, "keytabs", secret + " age", "ok",
              ("changed %s ago; pods started before that: %s" % (ago(changed), ", ".join(old))) if old
              else "changed %s ago; all %d mounting pods started after" % (ago(changed), len(users)))
    principals = sorted(keytabs)
    script = 'for p in %s; do printf "%%s " "$p"; kadmin.local -q "getprinc $p" 2>/dev/null ' \
             '| sed -n "s/^Key: vno \\([0-9]*\\).*/\\1/p" | head -1; echo; done' % " ".join(principals)
    rc, out, err = kubectl("exec", "krb5kdc-0", "--", "sh", "-c", script, timeout=120)
    if rc:
        check(results, "keytabs", "kdc", "crit", err.strip()[:200])
        return
    kdc = dict((l.split() + [""])[:2] for l in out.splitlines() if l.strip())
    bad = []
    for p in principals:
        for secret, key, v in keytabs[p]:
            if not kdc.get(p):
                bad.append("%s (%s/%s): missing in KDC" % (p, secret, key))
            elif int(kdc[p]) != v:
                bad.append("%s (%s/%s): keytab kvno %d, KDC kvno %s" % (p, secret, key, v, kdc[p]))
    check(results, "keytabs", "kvno vs KDC", "crit" if bad else "ok",
          "; ".join(bad[:10]) if bad else "%d principals match the KDC" % len(principals))


def check_hdfs(results, pods):
    # secure/warehouse: NameNode pod + 3 DataNodes; mini/llap: one hadoop-0 pod runs all of HDFS; standalone: none
    names = {p["metadata"]["name"] for p in pods}
    if "hadoop-namenode-0" in names:
        target, datanodes = ["hadoop-namenode-0", "-c", "hadoop-namenode"], "3"
    elif "hadoop-0" in names:
        target, datanodes = ["hadoop-0"], "1"
    else:
        return
    script = ('export KRB5CCNAME=/tmp/krb5cc_labhealth; '
              + ('kinit -kt /home/hadoop/host-service.keytab hdfs/$(hostname -f)@%s && ' % REALM if REALM else '')
              + '/opt/hadoop/bin/hdfs dfsadmin -safemode get && /opt/hadoop/bin/hdfs dfsadmin -report '
              '| grep -E "Live datanodes|Missing blocks|corrupt replicas|DFS Used%" | head -5')
    rc, out, err = kubectl("exec", *target, "--", "bash", "-c", script, timeout=120)
    if rc:
        check(results, "hdfs", "report", "crit", (err or out).strip()[-200:])
        return
    get = lambda k: (re.search(k + r"\s*[:=]?\s*(\S+)", out) or [None, "?"])[1]
    live = (re.search(r"Live datanodes \((\d+)\)", out) or [None, "?"])[1]
    safemode = "ON" in out.split("\n")[0]
    missing, corrupt = get("Missing blocks"), get("Blocks with corrupt replicas")
    used = get("DFS Used%")
    pct = float(used.rstrip("%")) if re.fullmatch(r"[\d.]+%", used) else 0.0
    # Block placement starts refusing datanodes well before 100%: at ~80% Tez sessions fail and HS2 exits.
    status = ("crit" if safemode or missing not in ("0", "?") or pct >= 75
              else "warn" if live != datanodes or pct >= 60 else "ok")
    check(results, "hdfs", "namenode", status, "safemode %s, live datanodes %s, missing blocks %s, corrupt %s, used %s"
          % ("ON" if safemode else "off", live, missing, corrupt, used))


def gib(quantity):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([KMGTE]i?)?", quantity or "")
    if not m:
        return 0.0
    exp = "KMGTE".index(m.group(2)[0]) + 1 if m.group(2) else 0
    base = 1024 if (m.group(2) or "").endswith("i") else 1000
    return float(m.group(1)) * base ** exp / 1024 ** 3


def grow_pvc(pvc, used_kb):
    """Grow pvc so used_kb lands near PVC_GROW_TO%. Returns (status, detail) for the report."""
    meta, spec, cap = pvc["metadata"], pvc["spec"], pvc.get("status", {}).get("capacity", {})
    name = meta["name"]
    requested = gib(spec.get("resources", {}).get("requests", {}).get("storage"))
    if gib(cap.get("storage")) < requested or pvc.get("status", {}).get("conditions"):
        return "warn", "resize to %gGi in progress" % requested
    grown_at = meta.get("annotations", {}).get(GROWN_AT_ANNOTATION)
    if grown_at and now() - parse_ts(grown_at) < PVC_GROW_COOLDOWN:
        until = (parse_ts(grown_at) + PVC_GROW_COOLDOWN).strftime("%H:%MZ")
        return "crit", "grown at %s; EBS blocks another resize until %s" % (grown_at, until)
    target = min(PVC_GROW_MAX_GI, int(-(-used_kb * 100 // PVC_GROW_TO) // 1024 ** 2) + 1)
    if target <= requested:
        return "crit", "at the %dGi cap (PVC_GROW_MAX_GI)" % PVC_GROW_MAX_GI
    patch = {"metadata": {"annotations": {GROWN_AT_ANNOTATION: now().strftime("%Y-%m-%dT%H:%M:%SZ")}},
             "spec": {"resources": {"requests": {"storage": "%dGi" % target}}}}
    rc, _, err = kubectl("patch", "pvc", name, "--type", "merge", "-p", json.dumps(patch))
    if rc:
        return "crit", "grow to %dGi failed: %s" % (target, err.strip()[-150:])
    return "warn", "grew %gGi -> %dGi" % (requested, target)


def check_disks(results, pods):
    try:
        pvcs = {c["metadata"]["name"]: c for c in kjson("get", "pvc")["items"]} if PVC_AUTOGROW else {}
    except Exception:
        pvcs = {}
    for p in pods:
        name = p["metadata"]["name"]
        claim_of = {v["name"]: v["persistentVolumeClaim"]["claimName"]
                    for v in p["spec"].get("volumes", []) if v.get("persistentVolumeClaim")}
        claims = set(claim_of)
        for c in p["spec"]["containers"]:
            for m in c.get("volumeMounts", []):
                if m["name"] not in claims:
                    continue
                # /etc/hostname is bind-mounted from the node's root disk; a PVC on the same device is a
                # local-path folder, whose df is the whole node disk, so report its own size too.
                rc, out, _ = kubectl("exec", name, "-c", c["name"], "--", "sh", "-c",
                                     'df -P "$1" /etc/hostname && du -sk "$1"', "sh", m["mountPath"], timeout=60)
                lines = out.strip().splitlines()
                if rc or len(lines) < 4:
                    continue
                vol, node = lines[1].split(), lines[2].split()
                pct = int(vol[4].rstrip("%"))
                status = "crit" if pct >= DISK_CRIT else "warn" if pct >= DISK_WARN else "ok"
                if vol[0] == node[0]:
                    used_mb = int(lines[3].split()[0]) // 1024
                    detail = "%d MB in volume; node disk %d%% used (local-path, no size limit)" % (used_mb, pct)
                else:
                    detail = "%d%% used" % pct
                    pvc = pvcs.get(claim_of[m["name"]])
                    if pvc and pct > PVC_GROW_AT:
                        status, grew = grow_pvc(pvc, int(vol[2]))
                        detail += "; " + grew
                check(results, "disks", "%s %s" % (name, m["mountPath"]), status, detail)
            break  # PVCs are mounted by the first container


def check_logs(results, pods):
    since = "%ds" % (INTERVAL + 30)
    found = False
    for p in pods:
        name = p["metadata"]["name"]
        if SKIP_LOG_PODS.search(name) or p["status"].get("phase") != "Running":
            continue
        for c in p["spec"]["containers"]:
            rc, out, _ = kubectl("logs", name, "-c", c["name"], "--since=" + since, timeout=60)
            if rc:
                continue
            for kind, rx in LOG_PATTERNS.items():
                hits = [l for l in out.splitlines() if re.search(rx, l)]
                if hits:
                    found = True
                    check(results, "logs", "%s/%s %s" % (name, c["name"], kind),
                          "crit" if kind in ("stale-namenode", "oom", "disk") else "warn",
                          "%d lines in the last %s; latest: %s" % (len(hits), since, hits[-1].strip()[:220]))
    if not found:
        check(results, "logs", "all", "ok", "no known error patterns in the last %s" % since)


def check_log_dirs(results, pods):
    script = ('for d in %s; do [ -d "$d" ] && du -sm "$d"; done; '
              'find %s -type f -printf "%%s %%p\\n" 2>/dev/null | sort -rn | head -1') % (HIVE_LOG_DIRS, HIVE_LOG_DIRS)
    for p in pods:
        name = p["metadata"]["name"]
        if not HIVE_LOG_PODS.match(name) or p["status"].get("phase") != "Running":
            continue
        rc, out, _ = kubectl("exec", name, "-c", p["spec"]["containers"][0]["name"], "--", "sh", "-c", script,
                             timeout=60)
        if rc:
            continue
        sizes = {l.split("\t")[1]: int(l.split("\t")[0]) for l in out.splitlines() if "\t" in l}
        total = sum(sizes.values())
        big = [l for l in out.splitlines() if "\t" not in l and l.strip()]
        detail = "%d MB (%s)" % (total, ", ".join("%s %d MB" % kv for kv in sizes.items()))
        if big:
            size, path = big[-1].split(" ", 1)
            detail += "; largest %s %d MB" % (path, int(size) // 2 ** 20)
        status = "crit" if total >= LOG_DIR_CRIT_MB else "warn" if total >= LOG_DIR_WARN_MB else "ok"
        check(results, "log dirs", name, status, detail)


def now():
    return dt.datetime.now(dt.timezone.utc)


def ago(t):
    s = int((now() - t).total_seconds())
    return "%dd%dh" % (s // 86400, s % 86400 // 3600) if s >= 86400 else "%dh%dm" % (s // 3600, s % 3600 // 60)


def run_once():
    results = []
    with lock:
        state["running"] = True
    started = now()
    try:
        pods = kjson("get", "pods")["items"]
    except Exception as e:
        pods = []
        check(results, "pods", "list", "crit", str(e)[:200])
    for fn, args in ((check_pods, (results, pods)), (check_endpoints, (results,)), (check_keytabs, (results, pods)),
                     (check_hdfs, (results, pods)), (check_disks, (results, pods)), (check_logs, (results, pods)),
                     (check_log_dirs, (results, pods))):
        try:
            fn(*args)
        except Exception as e:
            check(results, fn.__name__.replace("check_", ""), "error", "warn", repr(e)[:200])
    for r in results:
        if r["status"] != "ok":
            print("%s %-5s %-10s %s: %s" % (now().strftime("%H:%M:%S"), r["status"].upper(), r["group"], r["name"],
                                            r["detail"]), flush=True)
    bad = sum(r["status"] != "ok" for r in results)
    print("%s run finished in %ds: %d checks, %d not ok" % (now().strftime("%H:%M:%S"),
          (now() - started).total_seconds(), len(results), bad), flush=True)
    with lock:
        state.update(started=started.isoformat(), finished=now().isoformat(), checks=results, running=False)


def loop():
    while True:
        try:
            run_once()
        except Exception as e:
            print("run failed: %r" % e, flush=True)
        time.sleep(INTERVAL)


def record(name, ok, ms, detail):
    with lock:
        canaries[name].append({"at": now().isoformat(), "ok": ok, "ms": ms, "detail": detail[:300]})


def beeline_canaries(setup, active):
    """Run the HiveServer2-protocol canaries in one exec on the HiveServer2 pod, as hive (host keytab if Kerberos)."""
    urls = collections.OrderedDict((n, u) for n, u in HIVE_URLS.items() if n in active)
    if "Hive" not in urls:
        return
    sql = "SELECT count(*) FROM %s" % CANARY_TABLE
    pod = "hiveserver2-0" if kubectl("get", "pod", "hiveserver2-0")[0] == 0 else "hive-0"  # standalone: hive-0
    lines = ["export KRB5CCNAME=/tmp/krb5cc_labhealth",
             'kinit -kt /home/hive/host-service.keytab "hive/$(hostname -f)@%s" || exit 9' % REALM if REALM else ":",
             'bl(){ script -qec "beeline -u \\"$1\\" -n hive --silent=true --outputformat=csv2 --showHeader=false -e \\"$2\\"" '
             '/dev/null </dev/null 2>&1 | tr -d "\\r" | grep -v "^$" | tail -4; }']
    if setup:
        lines += ['bl "$BEELINE_URL" "CREATE EXTERNAL TABLE IF NOT EXISTS %s (id INT) STORED AS PARQUET" >/dev/null'
                  % CANARY_TABLE,
                  'n=$(bl "$BEELINE_URL" "%s" | grep -E "^[0-9]+$" | tail -1)' % sql,
                  '[ "$n" = "0" ] && bl "$BEELINE_URL" "INSERT INTO %s VALUES (1),(2),(3)" >/dev/null' % CANARY_TABLE]
        if "Impala" in urls:
            lines.append('bl "%s" "INVALIDATE METADATA %s" >/dev/null' % (urls["Impala"], CANARY_TABLE))
    for name, url in urls.items():
        lines += ['s=$(date +%s%3N); out=$(bl "' + url + '" "' + sql + '"); e=$(date +%s%3N)',
                  'echo "@@' + name + '|$((e - s))"; echo "$out"']
    rc, out, err = sh(["kubectl", "-n", NS, "exec", "-i", pod, "--", "bash", "-s"],
                      timeout=CANARY_INTERVAL * 3, stdin="\n".join(lines) + "\n")
    if rc == 9 or "@@" not in out:
        why = "kinit failed" if rc == 9 else "exec failed (pod restarting?)"
        for name in urls:
            record(name, False, 0, "%s on %s: " % (why, pod) + (err or out).strip()[-200:])
        return
    for block in out.split("@@")[1:]:
        head, _, body = block.partition("\n")
        name, ms = head.split("|")
        nums = [l for l in body.splitlines() if re.fullmatch(r"\d+", l.strip())]
        ok = bool(nums) and nums[-1].strip() == "3"
        record(name, ok, int(ms), ("%s rows" % nums[-1].strip()) if nums else body.strip()[-250:] or "no output")


def trino(sql, timeout=30):
    req = urllib.request.Request("http://%s:8080/v1/statement" % SVC("trino"), data=sql.encode(),
                                 headers={"X-Trino-User": "lab-health"})
    resp, rows, deadline = json.load(urllib.request.urlopen(req, timeout=timeout)), [], time.time() + timeout
    while True:
        if resp.get("error"):
            raise RuntimeError(resp["error"].get("message", "error")[:250])
        rows += resp.get("data", [])
        if not resp.get("nextUri") or time.time() > deadline:
            return rows
        time.sleep(0.1)
        resp = json.load(urllib.request.urlopen(resp["nextUri"], timeout=timeout))


def trino_canaries(active):
    for name, sql, expect in TRINO_CANARIES:
        if name not in active:
            continue
        t = time.time()
        try:
            try:
                n = trino(sql)[0][0]
            except RuntimeError as e:
                if name != "Trino: Iceberg" or "does not exist" not in str(e):
                    raise
                trino("CREATE TABLE IF NOT EXISTS iceberg.%s (id INT)" % ICEBERG_CANARY_TABLE)
                if trino("SELECT count(*) FROM iceberg.%s" % ICEBERG_CANARY_TABLE)[0][0] == 0:
                    trino("INSERT INTO iceberg.%s VALUES 1, 2, 3" % ICEBERG_CANARY_TABLE, timeout=120)
                t = time.time()
                n = trino(sql)[0][0]
            record(name, n == expect if expect is not None else n > 0, int((time.time() - t) * 1000), "%s rows" % n)
        except Exception as e:
            record(name, False, int((time.time() - t) * 1000), str(e))


def doris_canary(active):
    refresh = {"Doris: hive": "hive.`%s`" % CANARY_TABLE.split(".")[0],
               "Doris: Iceberg": "iceberg.`%s`" % ICEBERG_CANARY_TABLE.split(".")[0]}
    for name, sql in DORIS_CANARIES:
        if name not in active:
            continue
        if not DORIS_ROOT_PASSWORD:
            record(name, False, 0, "DORIS_ROOT_PASSWORD not set")
            continue
        for attempt in (1, 2):
            t = time.time()
            rc, out, err = kubectl("exec", "doris-fe-0", "--", "env", "MYSQL_PWD=" + DORIS_ROOT_PASSWORD, "mysql",
                                   "-h127.0.0.1", "-P9030", "-uroot", "-N", "-e", sql, timeout=60)
            ms = int((time.time() - t) * 1000)
            if rc == 0:
                n = out.strip().splitlines()[-1].strip() if out.strip() else "?"
                record(name, n == "3", ms, "%s rows" % n)
                break
            if attempt == 1 and name in refresh and "lab_canary" in err:  # table created after Doris cached the list
                kubectl("exec", "doris-fe-0", "--", "env", "MYSQL_PWD=" + DORIS_ROOT_PASSWORD, "mysql", "-h127.0.0.1",
                        "-P9030", "-uroot", "-e", "REFRESH DATABASE %s" % refresh[name], timeout=60)
                continue
            record(name, False, ms, err.strip()[-250:])
            break


def canary_loop():
    setup = True
    while True:
        started = time.time()
        svcs = services()
        active = {n for n in CANARY_ORDER if present(svcs, CANARY_SERVICE[n])}
        with lock:
            active_canaries.clear()
            active_canaries.update(active)
        for fn, args in ((beeline_canaries, (setup, active)), (trino_canaries, (active,)), (doris_canary, (active,))):
            try:
                fn(*args)
            except Exception as e:
                print("canary %s failed: %r" % (fn.__name__, e), flush=True)
        with lock:
            setup = not canaries["Hive"] or not canaries["Hive"][-1]["ok"]
        time.sleep(max(5, CANARY_INTERVAL - (time.time() - started)))


def pod_ui_service(pod, port, group, label, proxy_port=None):
    # Per-pod NodePort so one specific replica/daemon UI is reachable; nodePort is auto-assigned.
    # UIs that only answer when the Host header carries their own port go through a lab-health proxy instead.
    ann = {"lab-health/group": group, "lab-health/label": label, "lab-health/pod": pod}
    if proxy_port:
        ann.update({"lab-health/proxy-port": str(proxy_port), "lab-health/backend-port": str(port)})
    return {"apiVersion": "v1", "kind": "Service",
            "metadata": {"name": "ui-%s-%d" % (pod, port), "namespace": NS, "labels": {POD_UI_LABEL: "true"},
                         "annotations": ann},
            "spec": {"type": "NodePort",
                     "selector": {"app": "lab-health"} if proxy_port else {"statefulset.kubernetes.io/pod-name": pod},
                     "ports": [{"name": "ui", "port": port, "targetPort": proxy_port or port}]}}


proxies = {}  # local port -> [pod ip, backend port]


class UIProxy(BaseHTTPRequestHandler):
    def forward(self):
        ip, port = proxies.get(self.server.server_address[1], (None, None))
        if not ip:
            return self.send_error(503, "backend pod not known yet")
        n = int(self.headers.get("Content-Length") or 0)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "connection")}
        headers["Host"] = "%s:%d" % (ip, port)
        try:
            c = http.client.HTTPConnection(ip, port, timeout=60)
            c.request(self.command, self.path, self.rfile.read(n) if n else None, headers)
            r = c.getresponse()
            body = r.read()
        except Exception as e:
            return self.send_error(502, str(e)[:200])
        self.send_response(r.status)
        for k, v in r.getheaders():
            if k.lower() in ("transfer-encoding", "connection", "content-length"):
                continue
            if k.lower() == "location":
                v = v.replace("%s:%d" % (ip, port), self.headers.get("Host", ""))
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = forward

    def log_message(self, *a):
        pass


def ensure_proxy(local_port, ip, port):
    if local_port not in proxies:
        threading.Thread(target=ThreadingHTTPServer(("0.0.0.0", local_port), UIProxy).serve_forever,
                         daemon=True).start()
    proxies[local_port] = [ip, port]


def matches(pod, selector):
    labels = pod["metadata"].get("labels", {})
    return bool(selector) and all(labels.get(k) == v for k, v in selector.items())


ui_lock = threading.Lock()


def service_links(host):
    with ui_lock:
        return reconcile_links(host)


def reconcile_links(host):
    """[(group, [(label, url)])]; groups with several front ends get one entry per pod."""
    groups = collections.defaultdict(list)
    try:
        svcs = kjson("get", "svc")["items"]
        pods = [p for p in kjson("get", "pods")["items"] if p["status"].get("phase") == "Running"
                and "statefulset.kubernetes.io/pod-name" in p["metadata"].get("labels", {})]
        wanted = {}
        for s in svcs:
            if s["spec"].get("type") != "NodePort" or s["metadata"]["name"] == "lab-health" \
                    or POD_UI_LABEL in s["metadata"].get("labels", {}):
                continue
            ports = s["spec"]["ports"]
            names = {p.get("name") for p in ports}
            # "http" next to a dedicated UI port is a protocol transport (HiveServer2 Thrift over HTTP), not a page.
            ui_ports = ("webui", "web", "ui") if names & {"webui", "web", "ui"} else ("http",)
            for p in ports:
                key = (s["metadata"]["name"], p.get("name", ""))
                if key in UI_NAMES or (p.get("name") in ui_ports and p.get("nodePort")):
                    group = UI_NAMES.get(key, "%s (%s)" % key)
                    target = p.get("targetPort") if isinstance(p.get("targetPort"), int) else p["port"]
                    backends = [q for q in pods if matches(q, s["spec"].get("selector"))]
                    label = "any (load-balanced)" if len(backends) != 1 else \
                        ("%s: %s" % (MAIN_ROLES[group], backends[0]["metadata"]["name"]) if group in MAIN_ROLES
                         else backends[0]["metadata"]["name"])
                    groups[group].append((label, "http://%s:%d/%s" % (host, p["nodePort"], UI_PATHS.get(group, ""))))
                    if len(backends) > 1:
                        for q in backends:
                            wanted[(q["metadata"]["name"], target)] = (group, q["metadata"]["name"],
                                                                       p["nodePort"] == target)
        for group, selector, port, role in EXTRA_UIS:
            if group in groups:
                for q in pods:
                    if matches(q, selector):
                        wanted[(q["metadata"]["name"], port)] = (group, "%s: %s" % (role, q["metadata"]["name"]),
                                                                 False)
        ips = {q["metadata"]["name"]: q["status"].get("podIP") for q in pods}
        existing = {s["metadata"]["name"]: s for s in svcs if POD_UI_LABEL in s["metadata"].get("labels", {})}
        used = {int(s["metadata"].get("annotations", {}).get("lab-health/proxy-port", 0)) for s in existing.values()}
        for (pod, port), (group, label, host_bound) in sorted(wanted.items()):
            name = "ui-%s-%d" % (pod, port)
            s = existing.pop(name, None)
            if s is None:
                proxy_port = None
                if host_bound:
                    proxy_port = min(set(range(PROXY_BASE, PROXY_BASE + 1000)) - used)
                    used.add(proxy_port)
                rc, out, err = sh(["kubectl", "-n", NS, "create", "-o", "json", "-f", "-"],
                                  stdin=json.dumps(pod_ui_service(pod, port, group, label, proxy_port)))
                if rc != 0:
                    groups[group].append(("%s: %s" % (label, err.strip()[:60]), ""))
                    continue
                s = json.loads(out)
            proxy_port = s["metadata"].get("annotations", {}).get("lab-health/proxy-port")
            if proxy_port and ips.get(pod):
                ensure_proxy(int(proxy_port), ips[pod], port)
            groups[group].append((label, "http://%s:%d/" % (host, s["spec"]["ports"][0]["nodePort"])))
        for name in existing:
            sh(["kubectl", "-n", NS, "delete", "svc", name, "--wait=false"])
    except Exception as e:
        groups["services unavailable: %s" % str(e)[:80]] = []
    return sorted(groups.items())


COLORS = {"ok": "#2e7d32", "warn": "#ef6c00", "crit": "#c62828"}


def canary_status(hist):
    if not hist:
        return "pending"
    last = hist[-1]
    return "crit" if not last["ok"] else "warn" if last["ms"] > CANARY_SLOW_MS else "ok"


def render(host):
    with lock:
        s = json.loads(json.dumps(state))
        cans = collections.OrderedDict((n, list(h)) for n, h in canaries.items() if n in active_canaries)
    e = html.escape
    counts = collections.Counter(r["status"] for r in s["checks"])
    can_states = collections.Counter(canary_status(h) for h in cans.values())
    tiles = "".join(
        "<div class='tile' style='border-color:%s'><b style='color:%s'>%d</b><br>%s</div>" % (COLORS[k], COLORS[k], n, label)
        for k, n, label in (("crit", counts["crit"] + can_states["crit"], "critical"),
                            ("warn", counts["warn"] + can_states["warn"], "warnings"),
                            ("ok", counts["ok"] + can_states["ok"], "ok")))
    can_rows = ""
    for name, hist in cans.items():
        st = canary_status(hist)
        last = hist[-1] if hist else {"ms": 0, "detail": "first run in progress", "at": ""}
        strip = "".join("<span class='cell' title='%s %s' style='background:%s'></span>" % (
            e(h["at"][11:19]), e(h["detail"]), COLORS["ok"] if h["ok"] else COLORS["crit"]) for h in hist)
        avail = "%d/%d" % (sum(h["ok"] for h in hist), len(hist)) if hist else "-"
        can_rows += ("<tr><td>%s</td><td style='color:%s;font-weight:bold'>%s</td><td>%s</td><td>%s</td>"
                     "<td>%s</td><td class='strip'>%s</td></tr>" % (
                         e(name), COLORS.get(st, "#777"), st.upper(), "%.1f s" % (last["ms"] / 1000.0) if hist else "",
                         avail, e(last["detail"]), strip))
    def item(n, u):
        return "<a href='%s' target='_blank'>%s</a>" % (e(u), e(n)) if u else "<span>%s</span>" % e(n)
    links = "".join(
        "<span>%s</span>" % e(g) if not entries else
        "<a class='link' href='%s' target='_blank'>%s</a>" % (e(entries[0][1]), e(g)) if len(entries) == 1 else
        "<details class='link'><summary>%s &#9662;</summary><div class='menu'>%s</div></details>"
        % (e(g), "".join(item(n, u) for n, u in entries))
        for g, entries in service_links(host))
    rows = "".join(
        "<tr><td>%s</td><td>%s</td><td style='color:%s;font-weight:bold'>%s</td><td>%s</td></tr>" % (
            e(r["group"]), e(r["name"]), COLORS[r["status"]], r["status"].upper(), e(r["detail"]))
        for r in sorted(s["checks"], key=lambda r: ({"crit": 0, "warn": 1, "ok": 2}[r["status"]], r["group"], r["name"])))
    return ("<html><head><title>lab-health %s</title><meta http-equiv='refresh' content='30'><style>"
            "body{font-family:sans-serif;margin:2em;color:#222}h3{margin-top:1.6em}"
            "td,th{padding:4px 10px;border-bottom:1px solid #ddd;text-align:left;vertical-align:top}"
            ".tile{display:inline-block;border:2px solid;border-radius:8px;padding:8px 18px;margin-right:10px;"
            "text-align:center}.tile b{font-size:1.8em}.cell{display:inline-block;width:6px;height:14px;"
            "margin-right:1px}.strip{white-space:nowrap}.link{display:inline-block;margin:0 10px 8px 0;"
            "padding:6px 12px;border:1px solid #1565c0;border-radius:6px;color:#1565c0;text-decoration:none;vertical-align:top}"
            "details.link{position:relative}details.link summary{cursor:pointer;list-style:none}"
            "details.link .menu{position:absolute;z-index:1;left:-1px;top:100%%;background:#fff;"
            "border:1px solid #1565c0;border-radius:6px;padding:4px 0;white-space:nowrap}"
            "details.link .menu a,details.link .menu span{display:block;padding:4px 12px;color:#1565c0;"
            "text-decoration:none}details.link .menu a:hover{background:#e3f2fd}"
            "</style></head><body><h2>lab-health: %s</h2><div>%s</div>"
            "<h3>Service web UIs</h3><div>%s</div>"
            "<h3>Canary queries (every %ds; last hour)</h3><table><tr><th>Engine</th><th>Status</th>"
            "<th>Latency</th><th>OK</th><th>Last result</th><th>History</th></tr>%s</table>"
            "<h3>Checks (every %ds; last run %s)</h3><p><a href='/api/status'>JSON</a> · "
            "<a href='/logs/bundle?since=1h'>all logs, last hour (tar.gz)</a> · logs for one pod: "
            "<code>/logs?pod=hue-0&amp;tail=200</code></p>"
            "<table><tr><th>Group</th><th>Check</th><th>Status</th><th>Detail</th></tr>%s</table></body></html>"
            % (NS, NS, tiles, links, CANARY_INTERVAL, can_rows, INTERVAL, s["finished"] or "pending",
               rows or "<tr><td colspan=4>first run in progress</td></tr>"))


def log_bundle(since):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for p in kjson("get", "pods")["items"]:
            for c in p["spec"]["containers"]:
                rc, out, err = kubectl("logs", p["metadata"]["name"], "-c", c["name"], "--since=" + since, timeout=120)
                data = (out if rc == 0 else err).encode()
                info = tarfile.TarInfo("%s/%s/%s.log" % (NS, p["metadata"]["name"], c["name"]))
                info.size, info.mtime = len(data), time.time()
                tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


class Handler(BaseHTTPRequestHandler):
    def send(self, code, body, ctype="text/plain; charset=utf-8", extra=None):
        body = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def authorized(self):
        if not AUTH_PASSWORD:
            return False
        h = self.headers.get("Authorization", "")
        if not h.startswith("Basic "):
            return False
        try:
            user, _, pw = base64.b64decode(h[6:]).decode().partition(":")
        except Exception:
            return False
        return hmac.compare_digest(user, AUTH_USER) and hmac.compare_digest(pw, AUTH_PASSWORD)

    def do_GET(self):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        valid = lambda v, rx: v if re.fullmatch(rx, v or "") else None
        if u.path == "/healthz":
            return self.send(200, "ok")
        if not self.authorized():
            return self.send(401, "authentication required" if AUTH_PASSWORD else "LAB_HEALTH_PASSWORD is not set",
                             extra={"WWW-Authenticate": 'Basic realm="lab-health"'})
        if u.path == "/":
            host = (self.headers.get("Host") or "localhost").rsplit(":", 1)[0]
            return self.send(200, render(host), "text/html; charset=utf-8")
        if u.path == "/api/status":
            with lock:
                return self.send(200, json.dumps(dict(state, canaries={n: list(h) for n, h in canaries.items()
                                                                       if n in active_canaries}),
                                                 indent=1), "application/json")
        if u.path == "/logs":
            pod = valid(q.get("pod"), r"[a-z0-9][a-z0-9.\-]{0,252}")
            if not pod:
                return self.send(400, "pod= is required")
            args = ["logs", pod, "--tail=" + (valid(q.get("tail"), r"\d{1,6}") or "200")]
            if valid(q.get("container"), r"[a-z0-9\-]{1,63}"):
                args += ["-c", q["container"]]
            if valid(q.get("since"), r"\d{1,5}[smh]"):
                args += ["--since=" + q["since"]]
            rc, out, err = kubectl(*args, timeout=120)
            return self.send(200 if rc == 0 else 404, out if rc == 0 else err)
        if u.path == "/logs/bundle":
            since = valid(q.get("since"), r"\d{1,5}[smh]") or "1h"
            return self.send(200, log_bundle(since), "application/gzip",
                             {"Content-Disposition": "attachment; filename=%s-logs-%s.tar.gz" % (NS, since)})
        self.send(404, "not found")

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    threading.Thread(target=canary_loop, daemon=True).start()

    def ui_loop():
        while True:
            service_links("localhost")
            time.sleep(60)
    threading.Thread(target=ui_loop, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
