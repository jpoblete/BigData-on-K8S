# Hue: what works beyond the editors

> Usage Notice: This project is not meant for commercial use without permission and proper credit.
> Author: j.martinez.poblete@gmail.com

Every profile runs Hue 4.12 (`gethue/hue`; `warehouse` uses the custom `hue-trino` image). Editors are covered in the
profile guides; this page covers the rest of Hue. Tested on `warehouse` on 2026-12-03 as `admin`. Where each engine's
query history lives: [Tracking queries from Hue](hue-query-tracking.md).

## Works

| Feature | Where | Notes |
|---------|-------|-------|
| File browser | Left menu, Files | Browse, upload, and download HDFS over WebHDFS as `hue/<host>`. |
| Table browser | Left menu, Tables | Databases, columns, sample rows, and stats from the metastore. |
| Saved queries | Editor, Save | Stored in Hue's MySQL database; listed under Documents. |
| Parameterized queries | `${name=default}` in a statement | Hue shows an input field per variable. |
| Query history | Editor, Query History | Per user and per editor. |
| Result charts | Chart icon on a result grid | Bar, pie, line, scatter, map; drawn in the browser. |
| Link sharing | Document, Share | Read or write access for any logged-in user (`enable_link_sharing`, default on). |
| Gists | Editor, Share as gist | A read-only link to one SQL snippet (`enable_gist`, default on). |
| SQL dashboards (beta) | Left menu, Dashboard | Turned on with `[dashboard] has_sql_enabled=true` on `warehouse`. |
| Table importer | Left menu, Importer | Creates a table from a CSV file in HDFS or uploaded from your computer. |
| Doris editor login | Editor, Doris (`warehouse`) | No password prompt: a local patch to Hue's SQLAlchemy connector reads the Doris password for the Hue user from Secret `hue-doris-passwords`. Recheck it when the Hue image changes. [Details](doris-evaluation.md#hue-editor). |

File browser, table browser, query execution, saved queries, history, link sharing, gists, and the dashboard
page were verified through the API (below). In the browser, the `${city=Madrid}` input field appears for
parameterized queries, and result charts (Bars on `SELECT city, count(*) c FROM demo.hue_import GROUP BY city`)
render. A SQL dashboard with a bar widget on `default.clickstream` (`country`) works. The importer is not
verified yet.

Dashboard caveats (Hue 4.12 on Hive 4):

- The table picker lists only the `default` database (hardcoded in `notebook/dashboard_api.py`). For other
  databases, create a view: `CREATE VIEW default.clickstream AS SELECT * FROM demo.clickstream`.
- Facet widgets send `SELECT col, COUNT(*) ... GROUP BY col LIMIT 100`. When `col` is the third or later
  table column (e.g. `city` in `demo.hue_import`), Hive's CBO crashes with
  `ArrayIndexOutOfBoundsException: Index 2 out of bounds for length 2` in `Sort.getSortExps` during
  `applyPostJoinOrderingTransform` ([HIVE-30312](https://issues.apache.org/jira/browse/HIVE-30312)). The same
  query with `ORDER BY` works; pick another column or table.

Hue's Hive editor also needs `TEMPUDFADMIN` on `[global]`; without it, queries fail with
`user [admin] does not have [TEMPUDFADMIN] privilege on [global]`. `scripts/warehouse-ranger-bootstrap-hive.sh`
creates an `all - global` policy for `admin`, `hive`, and `hue`.

With the Ranger Hive authorizer on HiveServer2, the Ranger 2.4 plugin must tolerate Hive 4's empty action type
on `USE <db>`, which Hue sends before each query; otherwise every Hive query from Hue fails with
`NullPointerException ... "objectActionType" is null`. The `jpoblete73/hive-ranger:4-nightly` image is patched
([`docker/hive-ranger`](../docker/hive-ranger)).

## Doesn't work here

- **Scheduling.** Hue's scheduler builds Oozie coordinators, and Oozie needs YARN, which this lab doesn't run
  (`oozie` is blacklisted). Hue 4.12 also has a Celery-beat alternative (`[desktop][[task_server]] beat_enabled`), but
  it only accepts schedules made in the Oozie editor and hardcodes an every-minute cron
  (`desktop/lib/scheduler/lib/beat.py`). It would also need Redis and Celery worker and beat processes. Not deployed.
  Schedule SQL outside Hue: [Scheduling (instead of Oozie)](warehouse-profile.md#scheduling-instead-of-oozie).
- **Importer from a database.** The importer's RDBMS source runs Sqoop jobs. Use Trino, Spark JDBC, or Doris JDBC
  catalogs instead: [Database ↔ lake copies](warehouse-profile.md#database--lake-copies-instead-of-sqoop).
- **Search dashboards** need Solr (`search` is blacklisted).
- **HBase, Pig, ZooKeeper, Security (Sentry)** apps: no backing services (blacklisted).

## Testing through the API

Saving, sharing, gists, history, file upload, and query execution were tested with Hue's REST API from inside the
Hue pod. Log in with a session, then send the CSRF token:

```python
s = requests.Session()
s.get("http://localhost:8888/hue/accounts/login")
s.post("http://localhost:8888/hue/accounts/login", headers={"Referer": "http://localhost:8888"},
       data={"username": "admin", "password": pw, "csrfmiddlewaretoken": s.cookies["csrftoken"]})
s.headers.update({"X-CSRFToken": s.cookies["csrftoken"], "Referer": "http://localhost:8888"})
s.post(".../api/v1/editor/execute/hive", data={"statement": "SELECT 1"})          # -> history_uuid
s.post(".../filebrowser/upload/file?dest=/user/admin", files={"hdfs_file": ("a.csv", data)})
s.post(".../desktop/api2/gist/create", data={"statement": "SELECT 1", "doc_type": "hive"})
s.post(".../desktop/api2/doc/share/link", data={"uuid": json.dumps(uuid), "perm": json.dumps("read")})
```

The `admin` password: `./hiveCtl.sh get passwd warehouse hue-admin`.
