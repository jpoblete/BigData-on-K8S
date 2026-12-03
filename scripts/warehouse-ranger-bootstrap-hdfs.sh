#!/usr/bin/env bash
# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
# Idempotent: Ranger HDFS service warehouse_hdfs (the NameNode's RangerHdfsAuthorizer target) and the lab policies.
# HDFS POSIX permissions still apply where no policy matches (xasecure.add-hadoop-authorization=true).
set -euo pipefail
NS="${1:-warehouse}"

kubectl exec -i -n "${NS}" ranger-0 -c ranger -- env NS="${NS}" python3 - <<'PY'
import json, urllib.request, urllib.error, base64, os, sys

props = {}
for path in os.popen("ls /opt/ranger/ranger-*/install.properties 2>/dev/null").read().split():
    for line in open(path):
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        props[k] = v

auth = base64.b64encode(("admin:" + props["rangerAdmin_password"]).encode()).decode()
base = "http://127.0.0.1:6080/service"
ns = os.environ["NS"]
realm = ns.upper() + ".LAB"
service = ns + "_hdfs"
nn = "hadoop-namenode-0.hadoop-namenode-headless.%s.svc.cluster.local" % ns


def req(method, path, body=None, timeout=60):
    data = None if body is None else json.dumps(body).encode()
    r = urllib.request.Request(base + path, data=data, method=method)
    r.add_header("Authorization", "Basic " + auth)
    r.add_header("Content-Type", "application/json")
    r.add_header("Accept", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            raw = resp.read().decode()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        e.body = e.read().decode()
        if method != "GET":
            print("Ranger API error %s %s: %s" % (method, path, e.body[:500]), file=sys.stderr)
        raise


def exists(path):
    # Missing objects come back as 404, or as 400 DATA_NOT_FOUND from the xusers API.
    try:
        return req("GET", path)
    except urllib.error.HTTPError as e:
        if e.code == 404 or "DATA_NOT_FOUND" in e.body:
            return None
        raise


# The NameNode downloads policies as hdfs/<host> over SPNEGO; Ranger checks the short name against these lists.
download_users = {"policy.download.auth.users": "hdfs", "tag.download.auth.users": "hdfs"}

found = exists("/public/v2/api/service/name/" + service)
if found:
    configs = found.get("configs", {})
    if all(configs.get(k) == v for k, v in download_users.items()):
        print("%s already exists" % service)
    else:
        configs.update(download_users)
        found["configs"] = configs
        try:
            req("PUT", "/public/v2/api/service/%s?forceSave=true" % found["id"], found, timeout=240)
        except (TimeoutError, OSError):
            pass
        print("updated %s download users" % service)
else:
    body = {
        "isEnabled": True,
        "name": service,
        "type": "hdfs",
        "configs": {
            "username": "hdfs",
            "password": "unused",
            "fs.default.name": "hdfs://nameservice:8020",
            "hadoop.security.authentication": "kerberos",
            "hadoop.security.authorization": "true",
            "dfs.namenode.kerberos.principal": "hdfs/%s@%s" % (nn, realm),
            "dfs.datanode.kerberos.principal": "hdfs/_HOST@%s" % realm,
            "hadoop.rpc.protection": "authentication",
            **download_users,
        },
        "description": "%s HDFS (matches ranger-hdfs-security.xml on the NameNode)" % ns,
    }
    # Ranger Admin (no Kerberos) can hang testing the Kerberized NameNode while it saves; the service still lands.
    try:
        req("POST", "/public/v2/api/service?forceSave=true", body, timeout=240)
    except (TimeoutError, OSError):
        if not exists("/public/v2/api/service/name/" + service):
            raise
    print("created %s" % service)

# Ranger rejects policies that name unknown users.
for user in ("doris", "trino", "spark"):
    if not exists("/xusers/users/userName/" + user):
        req("POST", "/xusers/secure/users", {
            "name": user, "firstName": user, "password": "Unused-" + base64.b16encode(os.urandom(8)).decode(),
            "userRoleList": ["ROLE_USER"], "status": 1, "isVisible": 1,
        })
        print("created Ranger user %s" % user)

policies = [
    {
        "name": "warehouse external - doris",
        "description": "Doris, Trino, and Spark read and write Hive and Iceberg tables in any external database, including default.",
        "resources": {"path": {"values": ["/warehouse/tablespace/external/hive"], "isRecursive": True}},
        "users": ["doris", "trino", "spark"],
    },
]
for p in policies:
    body = {
        "service": service,
        "name": p["name"],
        "description": p["description"],
        "isEnabled": True,
        "isAuditEnabled": True,
        "resources": p["resources"],
        "policyItems": [{
            "users": p["users"],
            "accesses": [{"type": t, "isAllowed": True} for t in ("read", "write", "execute")],
        }],
    }
    found = exists("/public/v2/api/service/%s/policy/%s" % (service, urllib.request.quote(p["name"])))
    if found:
        req("PUT", "/public/v2/api/policy/%s" % found["id"], dict(found, **body))
        print("updated policy %r" % p["name"])
    else:
        req("POST", "/public/v2/api/policy", body)
        print("created policy %r" % p["name"])
PY
