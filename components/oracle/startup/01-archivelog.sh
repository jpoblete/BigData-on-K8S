#!/bin/bash
# Runs on every database start (/opt/oracle/scripts/startup). Keeps ARCHIVELOG on with one day of recovery:
# RMAN takes a compressed full backup daily and deletes backups and archived redo older than that. Without the
# purge, archived redo alone fills the volume at ~0.6 GB/day even when the database is idle.
mode=$(echo "SELECT log_mode FROM v\$database;" | sqlplus -s / as sysdba | tr -d '[:space:]')
if [[ "${mode}" == *NOARCHIVELOG* ]]; then
  echo "Switching the database to ARCHIVELOG"
  sqlplus -s / as sysdba <<'SQL'
SHUTDOWN IMMEDIATE
STARTUP MOUNT
ALTER DATABASE ARCHIVELOG;
ALTER DATABASE OPEN;
ALTER PLUGGABLE DATABASE ALL OPEN;
SQL
fi

mkdir -p /opt/oracle/oradata/backup
rman target / <<'RMAN' >/dev/null
CONFIGURE RETENTION POLICY TO RECOVERY WINDOW OF 1 DAYS;
CONFIGURE CONTROLFILE AUTOBACKUP ON;
CONFIGURE CONTROLFILE AUTOBACKUP FORMAT FOR DEVICE TYPE DISK TO '/opt/oracle/oradata/backup/cf_%F';
CONFIGURE CHANNEL DEVICE TYPE DISK FORMAT '/opt/oracle/oradata/backup/%U';
CONFIGURE DEVICE TYPE DISK BACKUP TYPE TO COMPRESSED BACKUPSET;
RMAN

# The loop has no .sh suffix so runUserScripts doesn't run it in the foreground.
pgrep -f oracle-backup-loop >/dev/null || \
  nohup setsid bash /opt/oracle/scripts/startup/oracle-backup-loop >/dev/null 2>&1 &
