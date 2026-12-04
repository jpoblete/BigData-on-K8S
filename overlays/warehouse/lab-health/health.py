# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
"""Lab health supervisor: report-only checks for the warehouse namespace, served on :8080.

/            HTML summary
/api/status  JSON of the last run
/logs        ?pod=&container=&tail=200&since=1h  (plain text from kubectl logs)
/logs/bundle ?since=1h  (tar.gz with every container's logs)
"""
import base64, datetime as dt, html, io, json, os, re, socket, struct, subprocess, tarfile, threading, time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

NS = os.environ.get("NAMESPACE", "warehouse")
REALM = os.environ.get("REALM", "WAREHOUSE.LAB")
INTERVAL = int(os.environ.get("INTERVAL_SECONDS", "300"))
SVC = lambda name: "%s.%s.svc.cluster.local" % (name, NS)

TCP_CHECKS = [
    ("kdc", SVC("krb5kdc"), 88), ("zookeeper", SVC("zookeeper"), 2181),
    ("namenode-rpc", SVC("hadoop-namenode"), 8020), ("mysql", SVC("mysql"), 3306),
    ("postgres", SVC("postgres"), 5432), ("oracle", SVC("oracle"), 1521), ("cassandra", SVC("cassandra"), 9042),
    ("metastore-0", "hivemetastore-0." + SVC("hivemetastore-headless"), 9083),
    ("metastore-1", "hivemetastore-1." + SVC("hivemetastore-headless"), 9083),
    ("hiveserver2", SVC("hiveserver2"), 10000), ("impala", SVC("impala"), 21050),
    ("spark-thrift", SVC("spark-thrift"), 10000), ("doris-fe", SVC("doris-fe-service"), 9030),
    ("ranger", SVC("ranger"), 6080),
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
SKIP_LOG_PODS = re.compile(r"-exec-\d+$|^lab-health-")  # short-lived Spark executors, and this pod during rollouts

state = {"started": None, "finished": None, "checks": [], "running": False}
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
        for cs in st.get("containerStatuses", []):
            waiting = cs.get("state", {}).get("waiting", {}).get("reason")
            last = cs.get("lastState", {}).get("terminated", {})
            if waiting:
                check(results, "pods", name, "crit", "%s: %s" % (cs["name"], waiting))
            elif not cs.get("ready"):
                check(results, "pods", name, "warn", "%s not ready" % cs["name"])
            elif last and parse_ts(last.get("finishedAt", "1970-01-01T00:00:00Z")) > now() - dt.timedelta(hours=24):
                check(results, "pods", name, "warn", "%s restarted %s ago (%s, exit %s)" % (
                    cs["name"], ago(parse_ts(last["finishedAt"])), last.get("reason"), last.get("exitCode")))
    if not any(r["group"] == "pods" for r in results):
        check(results, "pods", "all", "ok", "%d pods running and ready" % len(pods))


def check_endpoints(results):
    for name, host, port in TCP_CHECKS:
        try:
            socket.create_connection((host, port), timeout=5).close()
            check(results, "endpoints", name, "ok", "%s:%d" % (host.split(".")[0], port))
        except OSError as e:
            check(results, "endpoints", name, "crit", "%s:%d %s" % (host, port, e))
    for name, url, ok in HTTP_CHECKS:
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
    keytabs = {}
    for secret in ("kerberos-keytabs", "doris-keytab"):
        try:
            s = kjson("get", "secret", secret, "--show-managed-fields")
        except Exception as e:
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


def check_hdfs(results):
    script = ('export KRB5CCNAME=/tmp/krb5cc_labhealth; '
              'kinit -kt /home/hadoop/host-service.keytab hdfs/$(hostname -f)@%s && '
              '/opt/hadoop/bin/hdfs dfsadmin -safemode get && /opt/hadoop/bin/hdfs dfsadmin -report '
              '| grep -E "Live datanodes|Missing blocks|corrupt replicas|DFS Used%%" | head -5'
              % REALM)
    rc, out, err = kubectl("exec", "hadoop-namenode-0", "-c", "hadoop-namenode", "--", "bash", "-c", script, timeout=120)
    if rc:
        check(results, "hdfs", "report", "crit", (err or out).strip()[-200:])
        return
    get = lambda k: (re.search(k + r"\s*[:=]?\s*(\S+)", out) or [None, "?"])[1]
    live = (re.search(r"Live datanodes \((\d+)\)", out) or [None, "?"])[1]
    safemode = "ON" in out.split("\n")[0]
    missing, corrupt = get("Missing blocks"), get("Blocks with corrupt replicas")
    used = get("DFS Used%")
    status = "crit" if safemode or missing not in ("0", "?") else ("warn" if live != "3" else "ok")
    check(results, "hdfs", "namenode", status, "safemode %s, live datanodes %s, missing blocks %s, corrupt %s, used %s"
          % ("ON" if safemode else "off", live, missing, corrupt, used))


def check_disks(results, pods):
    for p in pods:
        name = p["metadata"]["name"]
        claims = {v["name"] for v in p["spec"].get("volumes", []) if v.get("persistentVolumeClaim")}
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
                     (check_hdfs, (results,)), (check_disks, (results, pods)), (check_logs, (results, pods))):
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


COLORS = {"ok": "#2e7d32", "warn": "#ef6c00", "crit": "#c62828"}


def render():
    with lock:
        s = json.loads(json.dumps(state))
    rows = "".join(
        "<tr><td>%s</td><td>%s</td><td style='color:%s;font-weight:bold'>%s</td><td>%s</td></tr>" % (
            html.escape(r["group"]), html.escape(r["name"]), COLORS[r["status"]], r["status"].upper(),
            html.escape(r["detail"]))
        for r in sorted(s["checks"], key=lambda r: ({"crit": 0, "warn": 1, "ok": 2}[r["status"]], r["group"], r["name"])))
    return ("<html><head><title>lab-health %s</title><meta http-equiv='refresh' content='60'>"
            "<style>body{font-family:sans-serif;margin:2em}td,th{padding:4px 10px;border-bottom:1px solid #ddd;"
            "text-align:left;vertical-align:top}</style></head><body><h2>lab-health: %s</h2>"
            "<p>Last run %s (every %ds). <a href='/api/status'>JSON</a> · <a href='/logs/bundle?since=1h'>"
            "all logs, last hour (tar.gz)</a> · logs for one pod: <code>/logs?pod=hue-0&amp;tail=200</code></p>"
            "<table><tr><th>Group</th><th>Check</th><th>Status</th><th>Detail</th></tr>%s</table></body></html>"
            % (NS, NS, s["finished"] or "pending", INTERVAL, rows or "<tr><td colspan=4>first run in progress</td></tr>"))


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

    def do_GET(self):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        valid = lambda v, rx: v if re.fullmatch(rx, v or "") else None
        if u.path == "/":
            return self.send(200, render(), "text/html; charset=utf-8")
        if u.path == "/api/status":
            with lock:
                return self.send(200, json.dumps(state, indent=1), "application/json")
        if u.path == "/healthz":
            return self.send(200, "ok")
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
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
