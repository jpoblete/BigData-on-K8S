# Upstream issues found in this lab

Bugs in open source components that came up while testing this lab and were filed upstream. Each entry links
to the page with the full details and workaround. When a fixed build is picked up, move the entry to "Fixed"
and remove the workaround.

## Open

| JIRA | Component | Summary | Workaround | Details |
|------|-----------|---------|------------|---------|
| [HIVE-30312](https://issues.apache.org/jira/browse/HIVE-30312) | Hive 4.3.0-SNAPSHOT, CBO | `GROUP BY` on the third or later column with `LIMIT` and no `ORDER BY` fails with `ArrayIndexOutOfBoundsException` in `Sort.getSortExps` (hit by Hue dashboard facet widgets). | Add `ORDER BY`, or group by another column. | [Hue](hue.md) |
| [HIVE-30340](https://issues.apache.org/jira/browse/HIVE-30340) | Hive 4.3.0-SNAPSHOT, HiveServer2 | Each `sys.query_history` flush leaks a `QueryState` (`IcebergRepository.prepareConfForWrite()`), so HiveServer2 heap grows until it is OOM-killed. | `hive.query.history.flush.interval.seconds=900`. | [Tracking queries from Hue](hue-query-tracking.md#hive-4-query-history-the-open-source-replacement) |

## Fixed

None yet.
