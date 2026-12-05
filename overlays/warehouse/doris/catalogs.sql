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
  -- Without these the Iceberg HiveCatalog under the hms catalog opens a non-SASL connection (TTransportException).
  'hive.metastore.authentication.type' = 'kerberos',
  'hive.metastore.client.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hive.metastore.client.keytab' = '/etc/keytab/doris.keytab',
  -- HDFS /tmp is hive-owned 700, so INSERT stages under the doris home instead of /tmp/.doris_staging.
  'hive.staging_dir' = '/user/doris/.doris_staging',
  'hadoop.security.authentication' = 'kerberos',
  'hadoop.kerberos.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hadoop.kerberos.keytab' = '/etc/keytab/doris.keytab',
  'fs.defaultFS' = 'hdfs://nameservice',
  'dfs.nameservices' = 'nameservice',
  'dfs.ha.namenodes.nameservice' = 'nn1,nn2',
  'dfs.namenode.rpc-address.nameservice.nn1' = 'hadoop-namenode.warehouse.svc.cluster.local:8020',
  'dfs.namenode.rpc-address.nameservice.nn2' = 'hadoop-namenode.warehouse.svc.cluster.local:8020',
  'dfs.client.failover.proxy.provider.nameservice' = 'org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider',
  'dfs.namenode.kerberos.principal' = 'hdfs/hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'dfs.data.transfer.protection' = 'authentication'
);

-- Iceberg through the metastore (like Trino's iceberg catalog). The REST catalog (:9001) lists namespaces, but
-- Doris 4.1.5 then reads HDFS without Kerberos (Client cannot authenticate via:[TOKEN, KERBEROS]).
-- Doris's metastore client works with Hive 4 (no get_table call).
DROP CATALOG IF EXISTS iceberg;
CREATE CATALOG iceberg PROPERTIES (
  'type' = 'iceberg',
  'iceberg.catalog.type' = 'hms',
  'hive.metastore.uris' = 'thrift://hivemetastore-0.hivemetastore-headless.warehouse.svc.cluster.local:9083,thrift://hivemetastore-1.hivemetastore-headless.warehouse.svc.cluster.local:9083',
  'hive.metastore.sasl.enabled' = 'true',
  'hive.metastore.kerberos.principal' = 'hive/_HOST@WAREHOUSE.LAB',
  'hive.metastore.authentication.type' = 'kerberos',
  'hive.metastore.client.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hive.metastore.client.keytab' = '/etc/keytab/doris.keytab',
  'hadoop.security.authentication' = 'kerberos',
  'hadoop.kerberos.principal' = 'doris/doris.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'hadoop.kerberos.keytab' = '/etc/keytab/doris.keytab',
  'fs.defaultFS' = 'hdfs://nameservice',
  'dfs.nameservices' = 'nameservice',
  'dfs.ha.namenodes.nameservice' = 'nn1,nn2',
  'dfs.namenode.rpc-address.nameservice.nn1' = 'hadoop-namenode.warehouse.svc.cluster.local:8020',
  'dfs.namenode.rpc-address.nameservice.nn2' = 'hadoop-namenode.warehouse.svc.cluster.local:8020',
  'dfs.client.failover.proxy.provider.nameservice' = 'org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider',
  'dfs.namenode.kerberos.principal' = 'hdfs/hadoop-namenode-0.hadoop-namenode-headless.warehouse.svc.cluster.local@WAREHOUSE.LAB',
  'dfs.data.transfer.protection' = 'authentication'
);

-- JDBC catalogs with Trino's database users. hiveCtl replaces the @...@ password placeholders from hive-credentials;
-- Doris downloads the drivers from Maven Central. Doris has no Cassandra catalog.
DROP CATALOG IF EXISTS mysql;
CREATE CATALOG mysql PROPERTIES (
  'type' = 'jdbc',
  'user' = 'trino',
  'password' = '@MYSQL_TRINO_PASSWORD@',
  'jdbc_url' = 'jdbc:mysql://mysql.warehouse.svc.cluster.local:3306',
  'driver_url' = 'https://repo1.maven.org/maven2/com/mysql/mysql-connector-j/8.4.0/mysql-connector-j-8.4.0.jar',
  'driver_class' = 'com.mysql.cj.jdbc.Driver'
);

DROP CATALOG IF EXISTS postgres;
CREATE CATALOG postgres PROPERTIES (
  'type' = 'jdbc',
  'user' = 'trino',
  'password' = '@POSTGRES_TRINO_PASSWORD@',
  'jdbc_url' = 'jdbc:postgresql://postgres.warehouse.svc.cluster.local:5432/bigdata',
  'driver_url' = 'https://repo1.maven.org/maven2/org/postgresql/postgresql/42.7.4/postgresql-42.7.4.jar',
  'driver_class' = 'org.postgresql.Driver'
);

DROP CATALOG IF EXISTS oracle;
CREATE CATALOG oracle PROPERTIES (
  'type' = 'jdbc',
  'user' = 'trino',
  'password' = '@ORACLE_TRINO_PASSWORD@',
  'jdbc_url' = 'jdbc:oracle:thin:@oracle.warehouse.svc.cluster.local:1521/FREEPDB1',
  'driver_url' = 'https://repo1.maven.org/maven2/com/oracle/database/jdbc/ojdbc8/23.6.0.24.10/ojdbc8-23.6.0.24.10.jar',
  'driver_class' = 'oracle.jdbc.driver.OracleDriver',
  'lower_case_meta_names' = 'true'
);

-- Role for the per-user Doris accounts (HIVECTL_DORIS_USERS) used from Hue: read/write on Doris, Hive, and Iceberg
-- tables. Hive and Iceberg writes reach HMS and HDFS as the doris principal, not as the Doris user.
CREATE ROLE IF NOT EXISTS doris_rw;
GRANT SELECT_PRIV, LOAD_PRIV, ALTER_PRIV, CREATE_PRIV, DROP_PRIV, SHOW_VIEW_PRIV ON internal.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, LOAD_PRIV, ALTER_PRIV, CREATE_PRIV, DROP_PRIV, SHOW_VIEW_PRIV ON hive.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, LOAD_PRIV, ALTER_PRIV, CREATE_PRIV, DROP_PRIV, SHOW_VIEW_PRIV ON iceberg.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, SHOW_VIEW_PRIV ON mysql.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, SHOW_VIEW_PRIV ON postgres.*.* TO ROLE 'doris_rw';
GRANT SELECT_PRIV, SHOW_VIEW_PRIV ON oracle.*.* TO ROLE 'doris_rw';
