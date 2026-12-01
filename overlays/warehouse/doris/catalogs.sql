-- Usage Notice: This project is not meant for commercial use without permission and proper credit.
-- Author: j.martinez.poblete@gmail.com
-- Doris external catalogs over the Kerberized warehouse metastore and HDFS HA (nameservice).
-- Doris rejects an HA nameservice with fewer than 2 NameNodes, so nn2 repeats the single NameNode (nn1).
-- Applied by hiveCtl (start warehouse doris) as doris_admin; external catalogs hold no data, so drop and recreate.
DROP CATALOG IF EXISTS hive;
CREATE CATALOG hive PROPERTIES (
  'type' = 'hms',
  -- Pod FQDNs, not Service hivemetastore: _HOST expands to the URI host, and only hive/<pod fqdn> principals exist.
  'hive.metastore.uris' = 'thrift://hivemetastore-0.hivemetastore-headless.warehouse.svc.cluster.local:9083,thrift://hivemetastore-1.hivemetastore-headless.warehouse.svc.cluster.local:9083',
  'hive.metastore.sasl.enabled' = 'true',
  'hive.metastore.kerberos.principal' = 'hive/_HOST@WAREHOUSE.LAB',
  -- HDFS /tmp is hive-owned 700, so INSERT stages under the doris home instead of /tmp/.doris_staging.
  'hive.staging_dir' = '/user/doris/.doris_staging',
  'hadoop.security.authentication' = 'kerberos',
  'hadoop.kerberos.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hadoop.kerberos.keytab' = '/etc/keytab/doris.keytab',
  'fs.defaultFS' = 'hdfs://nameservice',
  'dfs.nameservices' = 'nameservice',
  'dfs.ha.namenodes.nameservice' = 'nn1,nn2',
  'dfs.namenode.rpc-address.nameservice.nn1' = 'hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local:8020',
  'dfs.namenode.rpc-address.nameservice.nn2' = 'hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local:8020',
  'dfs.client.failover.proxy.provider.nameservice' = 'org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider',
  'dfs.namenode.kerberos.principal' = 'hdfs/hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'dfs.data.transfer.protection' = 'authentication'
);

-- Iceberg REST catalog (SIMPLE auth: the metastore trusts x-actor-username, so it needs no keytab).
-- Data files are still on Kerberized HDFS.
DROP CATALOG IF EXISTS iceberg;
CREATE CATALOG iceberg PROPERTIES (
  'type' = 'iceberg',
  'iceberg.catalog.type' = 'rest',
  'uri' = 'http://hivemetastore.warehouse.svc.cluster.local:9001/iceberg',
  'header.x-actor-username' = 'doris',
  -- Doris 4 reads REST-catalog storage settings only from the hdfs.authentication.* names.
  'fs.hdfs.support' = 'true',
  'hdfs.authentication.type' = 'kerberos',
  'hdfs.authentication.kerberos.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hdfs.authentication.kerberos.keytab' = '/etc/keytab/doris.keytab',
  'hadoop.security.authentication' = 'kerberos',
  'hadoop.kerberos.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hadoop.kerberos.keytab' = '/etc/keytab/doris.keytab',
  'fs.defaultFS' = 'hdfs://nameservice',
  'dfs.nameservices' = 'nameservice',
  'dfs.ha.namenodes.nameservice' = 'nn1,nn2',
  'dfs.namenode.rpc-address.nameservice.nn1' = 'hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local:8020',
  'dfs.namenode.rpc-address.nameservice.nn2' = 'hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local:8020',
  'dfs.client.failover.proxy.provider.nameservice' = 'org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider',
  'dfs.namenode.kerberos.principal' = 'hdfs/hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'dfs.data.transfer.protection' = 'authentication'
);

-- Role for the per-user Doris accounts (HIVECTL_DORIS_USERS) used from Hue: read/write on Doris tables and Hive
-- tables, read-only on Iceberg. Hive writes reach HMS and HDFS as the doris principal, not as the Doris user.
CREATE ROLE IF NOT EXISTS doris_rw;
GRANT SELECT_PRIV, LOAD_PRIV, ALTER_PRIV, CREATE_PRIV, DROP_PRIV, SHOW_VIEW_PRIV ON internal.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, LOAD_PRIV, ALTER_PRIV, CREATE_PRIV, DROP_PRIV, SHOW_VIEW_PRIV ON hive.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, SHOW_VIEW_PRIV ON iceberg.*.* TO ROLE 'doris_rw';
