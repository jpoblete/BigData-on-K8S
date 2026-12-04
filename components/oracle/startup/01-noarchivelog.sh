#!/bin/bash
# Runs on every database start (/opt/oracle/scripts/startup). The image creates the database in ARCHIVELOG
# mode and never purges archived redo, which fills the 20Gi volume at ~0.6 GB/day even when idle.
# The lab needs neither point-in-time recovery nor log-based CDC, so switch to NOARCHIVELOG once.
mode=$(echo "SELECT log_mode FROM v\$database;" | sqlplus -s / as sysdba | tr -d '[:space:]')
case "${mode}" in
  *NOARCHIVELOG*) ;;
  *ARCHIVELOG*)
    echo "Switching the database to NOARCHIVELOG"
    sqlplus -s / as sysdba <<'SQL'
SHUTDOWN IMMEDIATE
STARTUP MOUNT
ALTER DATABASE NOARCHIVELOG;
ALTER DATABASE OPEN;
ALTER PLUGGABLE DATABASE ALL OPEN;
SQL
    ;;
esac
# Archived logs are useless without ARCHIVELOG mode.
find /opt/oracle/oradata/dbconfig -name 'arch*.dbf' -delete 2>/dev/null || true
