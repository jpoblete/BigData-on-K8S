#!/usr/bin/env bash
# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
# Idempotent: Ranger Hive service <namespace>_hive (HS2's RangerHiveAuthorizer target) and the lab policies, for
# secure and warehouse. Users not named in a policy are denied in HiveServer2 (Trino, Impala, Spark, and Doris don't
# go through it).
set -euo pipefail
NS="${1:?usage: $0 <namespace>}"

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
service = ns + "_hive"
hs2 = "hiveserver2-0.hiveserver2-headless.%s.svc.cluster.local" % ns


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
    try:
        return req("GET", path)
    except urllib.error.HTTPError as e:
        if e.code == 404 or "DATA_NOT_FOUND" in e.body:
            return None
        raise


# HS2 downloads policies as hive/<host> over SPNEGO; Ranger checks the short name against these lists.
download_users = {"policy.download.auth.users": "hive", "tag.download.auth.users": "hive"}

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
        "type": "hive",
        "configs": {
            "username": "hive",
            "password": "unused",
            "jdbc.driverClassName": "org.apache.hive.jdbc.HiveDriver",
            "jdbc.url": "jdbc:hive2://%s:10000/;principal=hive/%s@%s" % (hs2, hs2, realm),
            **download_users,
        },
        "description": "%s Hive (matches ranger-hive-security.xml on HiveServer2)" % ns,
    }
    # Ranger Admin can hang testing the Kerberized HS2 connection while it saves; the service still lands.
    try:
        req("POST", "/public/v2/api/service?forceSave=true", body, timeout=240)
    except (TimeoutError, OSError):
        if not exists("/public/v2/api/service/name/" + service):
            raise
    print("created %s" % service)

# Ranger rejects policies that name unknown users; admin is Ranger's own admin user.
for user in ("hive", "hue"):
    if not exists("/xusers/users/userName/" + user):
        req("POST", "/xusers/secure/users", {
            "name": user, "firstName": user, "password": "Unused-" + base64.b16encode(os.urandom(8)).decode(),
            "userRoleList": ["ROLE_USER"], "status": 1, "isVisible": 1,
        })
        print("created Ranger user %s" % user)

# Ranger creates these default "all" policies with the service; one policy per resource set, so the lab users
# are added to them rather than to separate policies.
lab_users = ["admin", "hive", "hue"]
hive_accesses = ["select", "update", "create", "drop", "alter", "index", "lock", "all", "read", "write", "refresh"]
policies = {
    "all - database, table, column": hive_accesses,
    "all - database, udf": hive_accesses,
    "all - url": ["read", "write"],
    "all - global": ["tempudfadmin"],
}
for name, accesses in policies.items():
    found = exists("/public/v2/api/service/%s/policy/%s" % (service, urllib.request.quote(name)))
    if not found and name == "all - global":
        # Not a default policy in this Ranger; Hue's editor needs TEMPUDFADMIN on [global].
        found = req("POST", "/public/v2/api/policy", {
            "service": service, "name": name, "isEnabled": True,
            "resources": {"global": {"values": ["*"]}}, "policyItems": [],
        })
    if not found:
        print("Warning: default policy %r not found in %s" % (name, service), file=sys.stderr)
        continue
    items = [i for i in found.get("policyItems", []) if sorted(i.get("users", [])) != sorted(lab_users)]
    items.append({
        "users": lab_users,
        "accesses": [{"type": t, "isAllowed": True} for t in accesses],
        "delegateAdmin": True,
    })
    found["policyItems"] = items
    req("PUT", "/public/v2/api/policy/%s" % found["id"], found)
    print("policy %r: full access for %s" % (name, ", ".join(lab_users)))
PY
