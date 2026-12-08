#!/bin/bash
# Usage Notice: This project is not meant for commercial use without permission and proper credit.
# Author: j.martinez.poblete@gmail.com
#
# This script should live at the root of the project
# Assumptions:
# * K8S cluster is available
# * User has permissions to create/delete:
#   + StatefulSets
#   + Services
#   + ConfigMaps
#   + PersistentVolumes
#   + Pods
#
#
# Variables
#
set -o pipefail
HIVECTL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HIVECTL_BIN_DIR="${HIVECTL_BIN_DIR:-${HIVECTL_ROOT}/.bin}"
PATH="${HIVECTL_BIN_DIR}:${PATH}"
HIVECTL_LOCAL_PATH_STORAGE_URL="${HIVECTL_LOCAL_PATH_STORAGE_URL:-https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml}"
HIVECTL_KUSTOMIZE_INSTALL_URL="${HIVECTL_KUSTOMIZE_INSTALL_URL:-https://raw.githubusercontent.com/kubernetes-sigs/kustomize/master/hack/install_kustomize.sh}"
HIVE_STORAGE_CLASS_NAME="${HIVE_STORAGE_CLASS_NAME:-bigdata-storage}"
HIVECTL_LOG_DIR="${HIVECTL_LOG_DIR:-${HIVECTL_ROOT}/.hivectl/logs}"
HIVECTL_LOG_KEEP="${HIVECTL_LOG_KEEP:-30}"
HIVECTL_LOG=""
#
# Helpers
#
# Write console output plus an xtrace of every command (function:line) to a per-run log.
# ERR traps cannot be used: bash suppresses them for the `cmd || return 1` idiom used throughout.
# The trace holds expanded secrets, so the log is created mode 600 under the git-ignored .hivectl/.
function initRunLog(){
   case "${1:-}" in
      ""|__*|help|available|status|list|get) return 0 ;;
   esac
   mkdir -p "${HIVECTL_LOG_DIR}" 2>/dev/null || return 0
   HIVECTL_LOG="${HIVECTL_LOG_DIR}/hiveCtl-$(date +%Y%m%d-%H%M%S)-$(printf '%s' "$*" | tr -c 'A-Za-z0-9_-' '_').log"
   ( umask 077; : > "${HIVECTL_LOG}" ) || { HIVECTL_LOG=""; return 0; }
   ls -1t "${HIVECTL_LOG_DIR}"/hiveCtl-*.log 2>/dev/null | tail -n +"$((HIVECTL_LOG_KEEP + 1))" | xargs -r rm -f
   exec 19>>"${HIVECTL_LOG}"
   echo "### hiveCtl $* | pid $$ | $(date '+%F %T %Z') | $(git -C "${HIVECTL_ROOT}" rev-parse --short HEAD 2>/dev/null)" >&19
   exec > >(tee -a "${HIVECTL_LOG}") 2>&1
   BASH_XTRACEFD=19
   PS4='+ [${SECONDS}s] ${FUNCNAME[0]:-main}():${LINENO} '
   set -x
   trap 'reportRunFailure $?' EXIT
}
# On a non-zero exit, show the function call path that led to the last failed command.
function reportRunFailure(){
   { set +x; } 2>/dev/null
   local rc="$1"
   [ "${rc}" = "0" ] && return 0
   [ -n "${HIVECTL_LOG}" ] || return 0
   {
      echo ""
      echo "hiveCtl: FAILED (exit ${rc}). Last traced commands (function():line):"
      grep -E '^\++ \[[0-9]+s\] ' "${HIVECTL_LOG}" | grep -v 'reportRunFailure' | tail -n 25 | sed 's/^/   /'
      echo "hiveCtl: full trace: ${HIVECTL_LOG}"
   } >&2
}
# Print command usage and supported actions.
function help(){
   echo "Usage:  hiveCtl [available|start|stop|status|restart|backup|restore|cleanup|disk|resync-keytabs] <overlay> [<component>]"
   echo "        hiveCtl available"
   echo "        hiveCtl start   <overlay>"
   echo "        hiveCtl stop    <overlay>"
   echo "        hiveCtl restart <overlay>"
   echo "        hiveCtl restart <overlay> <component>"
   echo "        hiveCtl start   <overlay> <component>"
   echo "        hiveCtl stop    <overlay> <component>"
   echo "        hiveCtl backup  <overlay> [<backup-dir>]"
   echo "        hiveCtl restore <overlay> <backup-dir>"
   echo "  secure backup also writes mysql-ranger.sql when Ranger Admin has been started (policy DB)."
   echo "        hiveCtl cleanup <overlay>"
   echo "        hiveCtl disk   (delete HDFS query logs, then prune container images if /var is low)"
   echo "        hiveCtl grow <namespace> <pvc> <size>   (grow a volume on block storage, e.g. 30Gi)"
   echo "        hiveCtl resync-keytabs <overlay>   (secure: refresh Secret kerberos-keytabs from KDC PVC)"
   echo "        hiveCtl list passwd [<overlay>]    (password aliases; with overlay, keys present in hive-credentials)"
   echo "        hiveCtl get passwd <overlay> <alias>   (print one password from hive-credentials)"
   echo "        hiveCtl get passwd <alias>             (same; overlay defaults to secure, or HIVECTL_PASSWD_OVERLAY)"
   echo "        hiveCtl query <overlay> <queryId>   (SQL, user, timings, Tez/LLAP ids, errors, sys.query_history)"
   echo "          HIVECTL_QUERY_LLAP_DETAIL=0 lists LLAP task attempts without their log lines"
   echo "          also takes Impala ids (1b4138221c508f22:7e847f3600000000: profile + impalad logs)"
   echo "          and Trino ids (20261121_195608_00000_f335r: stats, stages, tasks, operators + logs)"
   echo "        hiveCtl status   (active components, ready/total pod counts, web UI NodePort when exposed)"
   echo ""
   echo "Hue (standalone|mini|llap|secure|warehouse): port-forward (standalone=8885, mini=8886, llap=8887, secure=8888, warehouse=8889)"
   echo "  (kubectl port-forward in background unless the port already works, e.g. kind/llap-cluster.yaml)"
   echo "  While hue-0 is Ready, a background monitor restarts port-forward every minute if localhost stops responding"
   echo "  Disable forward: HIVECTL_HUE_PORT_FORWARD=0   Override port: HIVECTL_HUE_LOCAL_PORT=<port>"
   echo "  Disable monitor: HIVECTL_HUE_PORT_FORWARD_MONITOR=0   Interval: HIVECTL_HUE_PORT_FORWARD_MONITOR_INTERVAL=60"
   echo "Ranger Admin (secure): after 'start secure ranger', hiveCtl tries http://localhost:6080/login.jsp"
   echo "  Same port-forward + monitor pattern as Hue. Disable: HIVECTL_RANGER_PORT_FORWARD=0"
   echo "  Port: HIVECTL_RANGER_LOCAL_PORT=6080   Monitor: HIVECTL_RANGER_PORT_FORWARD_MONITOR=0"
   echo "  Login: admin + password from: kubectl get secret hive-credentials -n secure -o jsonpath='{.data.ranger-admin-password}' | base64 -d; echo"
   echo "LLAP daemon UI: http://localhost:15002 (llap), :31512 (secure), :31502 (warehouse) after start llapdaemon (pod llapdaemon-0)"
   echo "  Disable: HIVECTL_LLAP_DAEMON_PORT_FORWARD=0   Port: HIVECTL_LLAP_DAEMON_LOCAL_PORT (must equal the LLAP web port)"
   echo "HiveServer2 (standalone|mini|llap|secure|warehouse): port-forward thrift/http/webui (base+0/+1/+2):"
   echo "  standalone 11000-11002 · mini 11100-11102 · llap 11200-11202 · secure 11300-11302 · warehouse 11400-11402"
   echo "  Disable: HIVECTL_HS2_PORT_FORWARD=0   Override bases: HIVECTL_HS2_LOCAL_PORT_BASE=<port>"
   echo "Profile secure: llap-shaped Hive (2 HMS, 2 HS2, 2 LLAP) + KDC, NN + 3 DNs, ZK, Hue (./hiveCtl.sh start secure)"
   echo "Ranger (secure, warehouse): part of start; leave out with HIVECTL_SECURE_RANGER=0 / HIVECTL_WAREHOUSE_RANGER=0"
   echo "  NodePort 30681 (secure), 30680 (warehouse). Browser URL: HIVECTL_RANGER_EXTERNAL_URL (default http://127.0.0.1:6080)"
   echo "  Ranger Admin image: jpoblete73/ranger:2.4.0 (arm64 + amd64). Override: RANGER_ADMIN_IMAGE=<image>"
   echo "Ranger Hive plugin on HiveServer2 (secure, warehouse): on with Ranger; image jpoblete73/hive-ranger:4-nightly"
   echo "  Starting Ranger creates <profile>_hive + lab policies (admin, hive, hue). Plain HS2: HIVECTL_SECURE_RANGER_HS2=0 / HIVECTL_WAREHOUSE_RANGER_HS2=0"
   echo "Hive SYS schema: after HiveServer2 is Ready, hiveCtl runs schematool -initSchema -dbType hive once on one HS2 pod"
   echo "  (standalone: hive-0 container hiveserver2). JDBC URL is that pod's BEELINE_URL. metaDbType mysql (mini|llap|secure) or derby (standalone)."
   echo "  Skips when database sys already exists. Disable: HIVECTL_HIVE_SYS_SCHEMA=0"
   echo "  Retries: HIVECTL_HIVE_SYS_SCHEMA_ATTEMPTS=6  HIVECTL_HIVE_SYS_SCHEMA_RETRY_SEC=10"
   echo "Disk: before start/restore, hiveCtl checks Kind /var on all nodes (mini, llap, secure, standalone)"
   echo "  Prune when use exceeds threshold: HIVECTL_DISK_MAX_USE_PERCENT=90 (HIVECTL_DISK_CHECK=0 to skip)"
   echo "Storage: every PVC uses StorageClass ${HIVE_STORAGE_CLASS_NAME} (Retain). Before start/restore hiveCtl creates it when"
   echo "  missing: on the cluster's network block storage (EBS, GCE PD, Azure Disk, ...; expandable) if there is one,"
   echo "  else on rancher.io/local-path (${HIVECTL_LOCAL_PATH_STORAGE_URL}; sizes not enforced)."
   echo "  Force a backend: HIVECTL_STORAGE_BACKEND=block|local   Class name: HIVE_STORAGE_CLASS_NAME=<name>"
   echo "  Skip the check: HIVECTL_STORAGE_CHECK=0   Grow a volume: hiveCtl grow <namespace> <pvc> <size>"
   echo "Host tools: kubectl (required); kustomize auto-installed to ${HIVECTL_BIN_DIR} when missing (HIVECTL_KUSTOMIZE_INSTALL=0 to disable)"
   echo "  Pin version: HIVECTL_KUSTOMIZE_VERSION=5.4.3   Install URL: HIVECTL_KUSTOMIZE_INSTALL_URL"
}
# Print the names of the objects kubectl get selects, nothing when there are none.
# A failed API call isn't read as "none": after three attempts its error is shown and the status is 2.
function kubectlNames(){
   local attempt=1
   local errors=""

   until errors="$(kubectl get "$@" -o name --ignore-not-found 2>&1 >&3)"; do
      if [ "${attempt}" -ge 3 ]; then
         echo "${errors}" >&2
         return 2
      fi
      attempt=$((attempt + 1))
      sleep 2
   done 3>&1
}
# Return 0 when the Kubernetes namespace exists, 1 when it doesn't, 2 when Kubernetes can't be queried.
function namespaceExists(){
   local namespace="$1"
   local names=""

   names="$(kubectlNames namespace "${namespace}")" || return 2
   [ -n "${names}" ]
}
# Require a namespace before running namespace-scoped operations.
function requireNamespace(){
   local namespace="$1"

   namespaceExists "${namespace}"
   case $? in
      0) return 0 ;;
      1) echo "Namespace '${namespace}' does not exist" ;;
   esac
   return 1
}
# Create the namespace when it doesn't exist yet.
function ensureNamespace(){
   local namespace="$1"

   namespaceExists "${namespace}"
   case $? in
      0) return 0 ;;
      1) kubectl create namespace "${namespace}" --save-config >/dev/null ;;
      *) return 1 ;;
   esac
}
# Generate a local password for Kubernetes Secrets.
function generatePassword(){
   if command -v uuidgen >/dev/null 2>&1; then
      uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]'
   else
      date "+%s%N"
   fi
}
# Ranger UI/DB passwords must include upper, lower, and digit (see setup.sh validatePassword).
function generateRangerPassword(){
   local suffix=""
   suffix="$(generatePassword)"
   printf 'Ra%s' "${suffix:0:29}"
}
function rangerPasswordMeetsPolicy(){
   local password="$1"
   [ "${#password}" -ge 8 ] || return 1
   [[ "${password}" =~ [A-Z] ]] || return 1
   [[ "${password}" =~ [a-z] ]] || return 1
   [[ "${password}" =~ [0-9] ]] || return 1
   case "${password}" in *[\`\'\"]* ) return 1 ;; esac
   return 0
}
# Create the namespace-local Secret used by bootstrap scripts when absent.
function ensureSecrets(){
   local namespace="$1"
   local root_password=""
   local hive_password=""
   local hadoop_password=""
   local mysql_root_password=""
   local hive_metastore_password=""
   local beeline_password=""
   local hue_mysql_password=""
   local hue_secret_key=""
   local hue_admin_password=""
   local admin_password=""
   local krb5_master_password=""
   local krb5_kadmin_password=""
   local names=""

   ensureNamespace "${namespace}" || return 1
   names="$(kubectlNames secret hive-credentials -n "${namespace}")" || return 1
   if [ -n "${names}" ]; then
      return 0
   fi

   root_password="$(generatePassword)"
   hive_password="$(generatePassword)"
   hadoop_password="$(generatePassword)"
   mysql_root_password="$(generatePassword)"
   hive_metastore_password="$(generatePassword)"
   beeline_password="${hive_password}"
   hue_mysql_password="$(generatePassword)"
   hue_secret_key="$(generatePassword)"
   admin_password="admin"
   hue_admin_password="$(generatePassword)"
   krb5_master_password="$(generatePassword)"
   krb5_kadmin_password="$(generatePassword)"

   # Existing mini PVCs were initialized with the historical lab passwords.
   # Preserve compatibility so adding Secrets does not break a running metastore.
   if [ "${namespace}" = "mini" ]; then
      names="$(kubectlNames pvc mysql-mysql-0 -n "${namespace}")" || return 1
      if [ -n "${names}" ]; then
         root_password="cloudera"
         hive_password="hive"
         hadoop_password="hadoop"
         mysql_root_password="mysql"
         hive_metastore_password="hive"
         beeline_password="hive"
      fi
   fi

   if [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; then
      kubectl create secret generic hive-credentials -n "${namespace}" \
         --from-literal=root-password="${root_password}" \
         --from-literal=hive-password="${hive_password}" \
         --from-literal=hadoop-password="${hadoop_password}" \
         --from-literal=mysql-root-password="${mysql_root_password}" \
         --from-literal=hive-metastore-password="${hive_metastore_password}" \
         --from-literal=beeline-password="${beeline_password}" \
         --from-literal=hue-mysql-password="${hue_mysql_password}" \
         --from-literal=hue-secret-key="${hue_secret_key}" \
         --from-literal=hue-admin-password="${hue_admin_password}" \
         --from-literal=admin-password="${admin_password}" \
         --from-literal=krb5-master-password="${krb5_master_password}" \
         --from-literal=krb5-kadmin-password="${krb5_kadmin_password}" >/dev/null
   else
      kubectl create secret generic hive-credentials -n "${namespace}" \
         --from-literal=root-password="${root_password}" \
         --from-literal=hive-password="${hive_password}" \
         --from-literal=hadoop-password="${hadoop_password}" \
         --from-literal=mysql-root-password="${mysql_root_password}" \
         --from-literal=hive-metastore-password="${hive_metastore_password}" \
         --from-literal=beeline-password="${beeline_password}" \
         --from-literal=hue-mysql-password="${hue_mysql_password}" \
         --from-literal=hue-secret-key="${hue_secret_key}" \
         --from-literal=hue-admin-password="${hue_admin_password}" \
         --from-literal=admin-password="${admin_password}" >/dev/null
   fi
}
# Add MIT KDC credentials to an existing secure secret (clusters created before krb5kdc).
function ensureKrb5Secrets(){
   local namespace="$1"
   local krb5_master_password=""
   local krb5_kadmin_password=""
   local existing=""

   case "${namespace}" in secure|warehouse) ;; *) return 0 ;; esac
   ensureSecrets "${namespace}" || return 1
   existing="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.krb5-master-password}' 2>/dev/null)" || return 1
   if [ -n "${existing}" ]; then
      return 0
   fi
   krb5_master_password="$(generatePassword)"
   krb5_kadmin_password="$(generatePassword)"
   kubectl patch secret hive-credentials -n "${namespace}" --type merge \
      -p "{\"stringData\":{\"krb5-master-password\":\"${krb5_master_password}\",\"krb5-kadmin-password\":\"${krb5_kadmin_password}\"}}" >/dev/null
}
# Wait until the KDC pod has written lab keytabs to its PVC.
function waitForLabKeytabs(){
   local namespace="$1"
   local attempt=0

   while [ "${attempt}" -lt 60 ]; do
      if kubectl exec -n "${namespace}" krb5kdc-0 -- test -f /var/lib/krb5kdc/keytabs/.lab-keytabs-hadoop-hive-admin 2>/dev/null; then
         return 0
      fi
      attempt=$((attempt + 1))
      sleep 5
   done
   echo "Timed out waiting for lab keytabs on krb5kdc in namespace '${namespace}'"
   return 1
}
# Warehouse database passwords for the Trino catalogs (MySQL, Postgres, Oracle) and the database admins.
function ensureWarehouseDatabaseSecrets(){
   local namespace="$1"
   local key=""
   local patch=""

   [ "${namespace}" = "warehouse" ] || return 0
   ensureSecrets "${namespace}" || return 1
   for key in mysql-trino-password postgres-password postgres-trino-password oracle-password oracle-trino-password; do
      if [ -z "$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath="{.data.${key}}" 2>/dev/null)" ]; then
         # Oracle requires upper case, lower case, and a digit.
         patch="${patch:+${patch},}\"${key}\":\"$(generateRangerPassword)\""
      fi
   done
   [ -n "${patch}" ] || return 0
   kubectl patch secret hive-credentials -n "${namespace}" --type merge -p "{\"stringData\":{${patch}}}" >/dev/null
}
# Apply the bigdata schema and trino user for a warehouse Trino database (idempotent).
function applyWarehouseDatabaseSchema(){
   local namespace="$1"
   local service="$2"
   local script="./components/${service}/setup/apply-bigdata-schema.sh"

   [ "${namespace}" = "warehouse" ] && [ -f "${script}" ] || return 0
   echo "Applying ${service} bigdata schema and trino user ..."
   NS="${namespace}" POD="${service}-0" bash "${script}"
}
# trino Cassandra DC (docs/cassandra-trino-two-dc-design.md): internal CA, server and Trino client
# certificates, and the Trino role password. Existing Secrets are kept.
function ensureCassandraTrinoSecrets(){
   local namespace="$1"
   local realm=""
   local tmpdir=""
   local pod="cassandra-trino-tls-gen"
   local server_ks_pw=""
   local server_ts_pw=""
   local client_ks_pw=""
   local client_ts_pw=""
   local domain="${namespace}.svc.cluster.local"

   if kubectl get secret cassandra-trino-tls trino-cassandra-tls trino-cassandra-client-tls cassandra-trino-role \
      -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi
   if ! command -v openssl >/dev/null 2>&1; then
      echo "openssl is required to create the cassandra-trino certificates"
      return 1
   fi
   echo "Provisioning cassandra-trino certificates and Trino role Secrets ..."
   realm="$(echo "${namespace}" | tr '[:lower:]' '[:upper:]').LAB"
   server_ks_pw="$(generatePassword)"
   server_ts_pw="$(generatePassword)"
   client_ks_pw="$(generatePassword)"
   client_ts_pw="$(generatePassword)"
   tmpdir="$(mktemp -d)"
   trap 'rm -rf "${tmpdir}"' RETURN
   (
      cd "${tmpdir}" || exit 1
      openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 3650 -subj "/CN=${namespace}-internal-ca" 2>/dev/null &&
      openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=cassandra-trino" 2>/dev/null &&
      printf 'subjectAltName=DNS:cassandra-trino,DNS:cassandra-trino-headless.%s,DNS:cassandra-trino-0.cassandra-trino-headless.%s\n' \
         "${domain}" "${domain}" > server.ext &&
      openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 825 -extfile server.ext 2>/dev/null &&
      openssl req -newkey rsa:2048 -nodes -keyout client.key -out client.csr -subj "/CN=trino-client" 2>/dev/null &&
      openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out client.crt -days 825 2>/dev/null &&
      openssl pkcs12 -export -in server.crt -inkey server.key -name cassandra-trino -out server.p12 -passout "pass:${server_ks_pw}" &&
      openssl pkcs12 -export -in client.crt -inkey client.key -name trino-client -out client.p12 -passout "pass:${client_ks_pw}"
   ) || return 1

   # Java keystores are built with the keytool of the Cassandra image.
   kubectl run "${pod}" -n "${namespace}" --image=jpoblete73/cassandra-kerberos:4.1.12 --restart=Never \
      --command -- sleep 600 >/dev/null || return 1
   kubectl wait --for=condition=Ready "pod/${pod}" -n "${namespace}" --timeout=300s >/dev/null || return 1
   local file=""
   for file in ca.crt server.p12 client.p12; do
      kubectl cp "${tmpdir}/${file}" "${namespace}/${pod}:/tmp/${file}" >/dev/null || return 1
   done
   # shellcheck disable=SC2016
   kubectl exec "${pod}" -n "${namespace}" -- env SKP="${server_ks_pw}" STP="${server_ts_pw}" CKP="${client_ks_pw}" CTP="${client_ts_pw}" sh -c '
      cd /tmp &&
      keytool -importkeystore -noprompt -srckeystore server.p12 -srcstoretype PKCS12 -srcstorepass "$SKP" -destkeystore server-keystore.jks -deststoretype JKS -deststorepass "$SKP" >/dev/null 2>&1 &&
      keytool -importcert -noprompt -alias ca -file ca.crt -keystore server-truststore.jks -storetype JKS -storepass "$STP" >/dev/null 2>&1 &&
      keytool -importkeystore -noprompt -srckeystore client.p12 -srcstoretype PKCS12 -srcstorepass "$CKP" -destkeystore client-keystore.jks -deststoretype JKS -deststorepass "$CKP" >/dev/null 2>&1 &&
      keytool -importcert -noprompt -alias ca -file ca.crt -keystore client-truststore.jks -storetype JKS -storepass "$CTP" >/dev/null 2>&1' || return 1
   for file in server-keystore.jks server-truststore.jks client-keystore.jks client-truststore.jks; do
      kubectl cp "${namespace}/${pod}:/tmp/${file}" "${tmpdir}/${file}" >/dev/null || return 1
   done
   kubectl delete pod "${pod}" -n "${namespace}" --now >/dev/null

   kubectl create secret generic cassandra-trino-tls -n "${namespace}" \
      --from-file=keystore.jks="${tmpdir}/server-keystore.jks" --from-literal=keystore.password="${server_ks_pw}" \
      --from-file=truststore.jks="${tmpdir}/server-truststore.jks" --from-literal=truststore.password="${server_ts_pw}" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null || return 1
   kubectl create secret generic trino-cassandra-tls -n "${namespace}" \
      --from-file=keystore.jks="${tmpdir}/client-keystore.jks" --from-literal=keystore.password="${client_ks_pw}" \
      --from-file=truststore.jks="${tmpdir}/client-truststore.jks" --from-literal=truststore.password="${client_ts_pw}" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null || return 1
   kubectl create secret generic trino-cassandra-client-tls -n "${namespace}" \
      --from-file=ca.crt="${tmpdir}/ca.crt" --from-file=client.crt="${tmpdir}/client.crt" --from-file=client.key="${tmpdir}/client.key" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null || return 1
   if ! kubectl get secret cassandra-trino-role -n "${namespace}" >/dev/null 2>&1; then
      kubectl create secret generic cassandra-trino-role -n "${namespace}" \
         --from-literal=username="trino@${realm}" --from-literal=password="$(generatePassword)" >/dev/null || return 1
   fi
}
# Add the trino DC to every replicated keyspace, stream existing data, then create the
# Trino superuser role. Idempotent.
# Replication is changed over GSSAPI on cassandra-0: that node's role manager rejects
# PASSWORD. The role itself is created on cassandra-trino, whose PasswordAuthenticator
# accepts it. Password login reads system_auth at LOCAL_QUORUM, so the rebuild has to
# finish first or the trino DC has no local replica to read.
function ensureCassandraTrinoRole(){
   local namespace="$1"
   local result=""

   secret_value(){ kubectl get secret "$1" -n "${namespace}" -o jsonpath="{.data.${2//./\\.}}" | base64 -d; }
   local principal="cassandra/cassandra-0.cassandra-headless.${namespace}.svc.cluster.local@$(echo "${namespace}" | tr '[:lower:]' '[:upper:]').LAB"
   # The startup ticket in cassandra-0 expires after a day; kinit from the pod keytab first.
   # shellcheck disable=SC2016
   result="$(kubectl exec -i cassandra-0 -n "${namespace}" -c cassandra -- \
      sh -c "kinit -kt /etc/cassandra/keytab/cassandra-0.keytab ${principal} && exec python3 -" <<'PY'
import socket, sys, time
from cassandra import ConsistencyLevel
from cassandra.auth import AuthProvider, SaslAuthenticator
from cassandra.cluster import Cluster, ExecutionProfile, EXEC_PROFILE_DEFAULT

class FqdnGssapiProvider(AuthProvider):
    def new_authenticator(self, host):
        return SaslAuthenticator(socket.getfqdn(host), "cassandra", mechanism="GSSAPI", qop="auth")

profile = ExecutionProfile(consistency_level=ConsistencyLevel.LOCAL_ONE)
contact = socket.getfqdn("cassandra-0.cassandra-headless")
last = None
for attempt in range(12):
    try:
        cluster = Cluster([contact], port=9042, auth_provider=FqdnGssapiProvider(),
                          execution_profiles={EXEC_PROFILE_DEFAULT: profile},
                          connect_timeout=30, control_connection_timeout=30)
        s = cluster.connect()
        altered = False
        for ks, repl in s.execute("SELECT keyspace_name, replication FROM system_schema.keyspaces"):
            cls = repl.get("class", "")
            if cls.endswith("LocalStrategy") or cls.endswith("EverywhereStrategy") or "trino" in repl:
                continue
            new = {k: v for k, v in repl.items() if k != "class"}
            if cls.endswith("SimpleStrategy"):
                new = {"warehouse": new.pop("replication_factor", "3")}
            new["trino"] = "1"
            s.execute('ALTER KEYSPACE "%s" WITH replication = %s' % (ks, {"class": "NetworkTopologyStrategy", **new}))
            altered = True
        print("REBUILD" if altered else "OK")
        cluster.shutdown()
        break
    except Exception as exc:
        last = exc
        time.sleep(10)
else:
    print("cannot add the trino DC to keyspaces via cassandra-0: %s" % last, file=sys.stderr)
    raise SystemExit(1)
PY
)" || return 1
   if [ "${result##*$'\n'}" = "REBUILD" ]; then
      echo "Streaming existing Cassandra data into the trino DC (nodetool rebuild) ..."
      kubectl exec cassandra-trino-0 -n "${namespace}" -c cassandra -- nodetool rebuild -- warehouse || return 1
   fi
   # shellcheck disable=SC2016
   kubectl exec -i cassandra-trino-0 -n "${namespace}" -c cassandra -- \
      env CA="$(secret_value trino-cassandra-client-tls ca.crt)" CRT="$(secret_value trino-cassandra-client-tls client.crt)" \
          KEY="$(secret_value trino-cassandra-client-tls client.key)" \
          ROLE="$(secret_value cassandra-trino-role username)" ROLE_PW="$(secret_value cassandra-trino-role password)" \
      python3 - <<'PY' || return 1
import os, socket, ssl, sys, tempfile, time
from cassandra.auth import PlainTextAuthProvider
from cassandra.cluster import Cluster

d = tempfile.mkdtemp()
for name in ("CA", "CRT", "KEY"):
    with open(os.path.join(d, name), "w") as fh:
        fh.write(os.environ[name])
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.load_verify_locations(os.path.join(d, "CA"))
ctx.load_cert_chain(os.path.join(d, "CRT"), os.path.join(d, "KEY"))
host = socket.gethostbyname(socket.gethostname())
role, role_pw = os.environ["ROLE"], os.environ["ROLE_PW"]

def connect(user, password):
    return Cluster([host], ssl_context=ctx, auth_provider=PlainTextAuthProvider(user, password),
                   connect_timeout=30, control_connection_timeout=30).connect()

last = None
for attempt in range(12):
    try:
        try:
            s = connect(role, role_pw)
            # A role cannot change its own superuser flag. CREATE already set it.
            s.execute("ALTER ROLE %s WITH LOGIN = true AND PASSWORD = %s", (role, role_pw))
        except Exception:
            s = connect("cassandra", "cassandra")
            s.execute("CREATE ROLE IF NOT EXISTS %s WITH SUPERUSER = true AND LOGIN = true AND PASSWORD = %s", (role, role_pw))
            s.execute("ALTER ROLE %s WITH LOGIN = true AND PASSWORD = %s", (role, role_pw))
        s.cluster.shutdown()
        break
    except Exception as exc:
        last = exc
        time.sleep(10)
else:
    print("cannot create the trino role on cassandra-trino: %s" % last, file=sys.stderr)
    raise SystemExit(1)
PY
   echo "Cassandra trino DC ready (role $(secret_value cassandra-trino-role username))"
}
# Copy lab keytabs from the KDC PVC into Secret kerberos-keytabs for pod mounts.
function ensureKerberosKeytabSecret(){
   local namespace="$1"
   local tmpdir=""
   local keytab_list=""
   local keytab_file=""
   local create_args=()

   case "${namespace}" in secure|warehouse) ;; *) return 0 ;; esac
   if kubectl get secret kerberos-keytabs -n "${namespace}" >/dev/null 2>&1; then
      if [ -n "$(kubectl get secret kerberos-keytabs -n "${namespace}" -o jsonpath='{.data.hadoop-namenode-0\.keytab}' 2>/dev/null)" ] \
         && [ -z "${HIVECTL_KRB5_RESYNC_KEYTABS:-}" ]; then
         return 0
      fi
   fi
   waitForReady "${namespace}" "krb5kdc" >/dev/null || return 1
   waitForLabKeytabs "${namespace}" || return 1
   if ! kubectl exec -n "${namespace}" krb5kdc-0 -- test -f /var/lib/krb5kdc/keytabs/.lab-host-keytabs-v3 2>/dev/null; then
      echo "Waiting for host keytabs on krb5kdc (.lab-host-keytabs-v3) ..."
      local attempt=0
      while [ "${attempt}" -lt 60 ]; do
         if kubectl exec -n "${namespace}" krb5kdc-0 -- test -f /var/lib/krb5kdc/keytabs/.lab-host-keytabs-v3 2>/dev/null; then
            break
         fi
         attempt=$((attempt + 1))
         sleep 5
      done
      kubectl exec -n "${namespace}" krb5kdc-0 -- test -f /var/lib/krb5kdc/keytabs/.lab-host-keytabs-v3 2>/dev/null || return 1
   fi
   tmpdir="$(mktemp -d)"
   trap 'rm -rf "${tmpdir}"' RETURN
   keytab_list="$(kubectl exec -n "${namespace}" krb5kdc-0 -- sh -c 'ls -1 /var/lib/krb5kdc/keytabs/*.keytab' 2>/dev/null)" || return 1
   for keytab_file in ${keytab_list}; do
      kubectl exec -n "${namespace}" krb5kdc-0 -- cat "${keytab_file}" > "${tmpdir}/$(basename "${keytab_file}")" || return 1
      create_args+=(--from-file="$(basename "${keytab_file}")=${tmpdir}/$(basename "${keytab_file}")")
   done
   kubectl create secret generic kerberos-keytabs -n "${namespace}" \
      "${create_args[@]}" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null || return 1
}
# Impala principals: per-pod impala/<pod fqdn> from the host list (added to a KDC provisioned
# before Impala existed), plus the shared client-facing impala/impala.<ns>.svc.cluster.local in
# every impalad keytab so clients can reach any coordinator through Service impala. The shared
# key is exported with -norandkey; a plain ktadd would re-key it and invalidate the other keytabs.
function ensureImpalaKeytabs(){
   local namespace="$1"
   local attempt=0
   local realm=""
   local svc_principal=""
   local keytab_dir="/var/lib/krb5kdc/keytabs"
   local i=""

   realm="$(echo "${namespace}" | tr '[:lower:]' '[:upper:]').LAB"
   svc_principal="impala/impala.${namespace}.svc.cluster.local@${realm}"
   waitForReady "${namespace}" "krb5kdc" >/dev/null || return 1
   if kubectl exec -n "${namespace}" krb5kdc-0 -- sh -c "for i in 0 1 2; do klist -kt ${keytab_dir}/impalad-\$i.keytab 2>/dev/null | grep -q '${svc_principal}' || exit 1; done" 2>/dev/null \
      && [ -n "$(kubectl get secret kerberos-keytabs -n "${namespace}" -o jsonpath='{.data.impalad-0\.keytab}' 2>/dev/null)" ]; then
      return 0
   fi
   if ! kubectl exec -n "${namespace}" krb5kdc-0 -- test -f "${keytab_dir}/impalad-0.keytab" 2>/dev/null; then
      echo "Adding Impala principals to the ${namespace} KDC ..."
      applyOverlayKustomize "./overlays/${namespace}/krb5kdc/" >/dev/null || return 1
      waitForReady "${namespace}" "krb5kdc" >/dev/null || return 1
      until kubectl exec -n "${namespace}" krb5kdc-0 -- grep -q '|impalad-0$' /config/secure-lab-hosts.list 2>/dev/null; do
         attempt=$((attempt + 1))
         if [ "${attempt}" -ge 60 ]; then
            echo "krb5kdc-0 did not pick up the Impala hosts in /config/secure-lab-hosts.list"
            return 1
         fi
         sleep 5
      done
      kubectl exec -n "${namespace}" krb5kdc-0 -- env KRB5_REALM="${realm}" \
         bash /config/provision-host-keytabs.sh >/dev/null || return 1
   fi
   echo "Adding ${svc_principal} to the impalad keytabs ..."
   kubectl exec -n "${namespace}" krb5kdc-0 -- kadmin.local -q "addprinc -randkey ${svc_principal}" >/dev/null 2>&1 || true
   for i in 0 1 2; do
      kubectl exec -n "${namespace}" krb5kdc-0 -- kadmin.local -q "ktadd -norandkey -k ${keytab_dir}/impalad-${i}.keytab ${svc_principal}" >/dev/null || return 1
   done
   HIVECTL_KRB5_RESYNC_KEYTABS=1 ensureKerberosKeytabSecret "${namespace}"
}
# Spark principals (spark/<pod fqdn> for spark-client-0 and spark-history-0, hive/<pod fqdn> for the
# Thrift Server spark-thrift-0) from the host list,
# added to a KDC provisioned before Spark existed.
function ensureSparkKeytabs(){
   local namespace="$1"
   local attempt=0
   local realm=""
   local pod=""
   local missing=0

   realm="$(echo "${namespace}" | tr '[:lower:]' '[:upper:]').LAB"
   for pod in spark-client-0 spark-history-0 spark-thrift-0; do
      if [ -z "$(kubectl get secret kerberos-keytabs -n "${namespace}" -o jsonpath="{.data.${pod}\.keytab}" 2>/dev/null)" ]; then
         missing=1
      fi
   done
   [ "${missing}" = "1" ] || return 0
   waitForReady "${namespace}" "krb5kdc" >/dev/null || return 1
   if ! kubectl exec -n "${namespace}" krb5kdc-0 -- test -f /var/lib/krb5kdc/keytabs/spark-thrift-0.keytab 2>/dev/null; then
      echo "Adding Spark principals to the ${namespace} KDC ..."
      applyOverlayKustomize "./overlays/${namespace}/krb5kdc/" >/dev/null || return 1
      until kubectl exec -n "${namespace}" krb5kdc-0 -- grep -q '|spark-thrift-0$' /config/secure-lab-hosts.list 2>/dev/null; do
         attempt=$((attempt + 1))
         if [ "${attempt}" -ge 60 ]; then
            echo "krb5kdc-0 did not pick up the Spark hosts in /config/secure-lab-hosts.list"
            return 1
         fi
         sleep 5
      done
      kubectl exec -n "${namespace}" krb5kdc-0 -- env KRB5_REALM="${realm}" \
         bash /config/provision-host-keytabs.sh >/dev/null || return 1
   fi
   HIVECTL_KRB5_RESYNC_KEYTABS=1 ensureKerberosKeytabSecret "${namespace}"
}
# HDFS paths for Spark: event logs (sticky, world-writable) and the spark user's home. Spark writes event logs
# with mode 770 as the submitting user (hive for the Thrift Server), so the History Server (spark) needs the
# default ACL to read them; Spark's chmod only touches the ACL mask, which stays rwx.
function ensureSparkHdfsDirs(){
   local namespace="$1"

   # shellcheck disable=SC2016
   kubectl exec hadoop-namenode-0 -c hadoop-namenode -n "${namespace}" -- bash -c '
      export KRB5CCNAME=/tmp/krb5cc_spark_setup
      kinit -kt /home/hadoop/host-service.keytab "hdfs/$(hostname -f)@${KRB5_REALM}" || exit 1
      hdfs dfs -mkdir -p /spark-history /user/spark &&
      hdfs dfs -chown spark:supergroup /spark-history /user/spark &&
      hdfs dfs -chmod 1777 /spark-history &&
      hdfs dfs -setfacl -m default:user:spark:r-x,default:mask::rwx /spark-history
      rc=$?
      kdestroy >/dev/null 2>&1
      exit ${rc}
   ' || { echo "Cannot create the Spark HDFS directories in ${namespace}" >&2; return 1; }
}
# Doris passwords in hive-credentials (root, the doris_admin operator user, and one doris-user-<name>-password per
# HIVECTL_DORIS_USERS entry) plus the kubernetes.io/basic-auth Secret doris-admin that the DorisCluster
# authSecret points at.
function dorisUsers(){
   echo "${HIVECTL_DORIS_USERS:-admin hue}"
}
function ensureDorisSecrets(){
   local namespace="$1"
   local key=""
   local user=""
   local patch=""
   local args=""
   local keys="doris-root-password doris-admin-password"

   ensureSecrets "${namespace}" || return 1
   for user in $(dorisUsers); do
      keys="${keys} doris-user-${user}-password"
   done
   for key in ${keys}; do
      if [ -z "$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath="{.data.${key}}" 2>/dev/null)" ]; then
         patch="${patch:+${patch},}\"${key}\":\"$(generatePassword)\""
      fi
   done
   if [ -n "${patch}" ]; then
      kubectl patch secret hive-credentials -n "${namespace}" --type merge -p "{\"stringData\":{${patch}}}" >/dev/null || return 1
   fi
   kubectl create secret generic doris-admin -n "${namespace}" --type=kubernetes.io/basic-auth \
      --from-literal=username=doris_admin \
      --from-literal=password="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.doris-admin-password}' | base64 -d)" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
   # Hue mounts this (key = Hue username) so its Doris editor logs in without prompting.
   args=""
   for user in $(dorisUsers); do
      args="${args} --from-literal=${user}=$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath="{.data.doris-user-${user}-password}" | base64 -d)"
   done
   # shellcheck disable=SC2086
   kubectl create secret generic hue-doris-passwords -n "${namespace}" ${args} \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}
# Shared Doris principal doris/doris.<ns>.svc.cluster.local in Secret doris-keytab (key doris.keytab). FE and
# every BE mount the same Secret, so one host-independent principal replaces per-pod keytabs.
function ensureDorisKeytab(){
   local namespace="$1"
   local realm=""
   local principal=""
   local keytab="/var/lib/krb5kdc/keytabs/doris.keytab"
   local tmpdir=""

   if [ -n "$(kubectl get secret doris-keytab -n "${namespace}" -o jsonpath='{.data.doris\.keytab}' 2>/dev/null)" ]; then
      return 0
   fi
   realm="$(echo "${namespace}" | tr '[:lower:]' '[:upper:]').LAB"
   principal="doris/doris.${namespace}.svc.cluster.local@${realm}"
   waitForReady "${namespace}" "krb5kdc" >/dev/null || return 1
   echo "Adding ${principal} (Secret doris-keytab) ..."
   kubectl exec -n "${namespace}" krb5kdc-0 -- kadmin.local -q "addprinc -randkey ${principal}" >/dev/null 2>&1 || true
   if ! kubectl exec -n "${namespace}" krb5kdc-0 -- test -f "${keytab}" 2>/dev/null; then
      kubectl exec -n "${namespace}" krb5kdc-0 -- kadmin.local -q "ktadd -k ${keytab} ${principal}" >/dev/null || return 1
   fi
   tmpdir="$(mktemp -d)"
   trap 'rm -rf "${tmpdir}"' RETURN
   kubectl exec -n "${namespace}" krb5kdc-0 -- cat "${keytab}" > "${tmpdir}/doris.keytab" || return 1
   kubectl create secret generic doris-keytab -n "${namespace}" --from-file=doris.keytab="${tmpdir}/doris.keytab" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}
# SPNEGO keytab for Ranger Admin: Kerberized plugins (HDFS NameNode, HiveServer2) download policies from the
# /secure/ endpoint, which requires Kerberos auth on Ranger Admin.
function ensureRangerSpnegoKeytab(){
   local namespace="$1"
   local realm=""
   local principals=""
   local p=""
   local keytab="/var/lib/krb5kdc/keytabs/ranger-spnego.keytab"
   local tmpdir=""

   if [ -n "$(kubectl get secret ranger-spnego-keytab -n "${namespace}" -o jsonpath='{.data.spnego\.keytab}' 2>/dev/null)" ]; then
      return 0
   fi
   realm="$(echo "${namespace}" | tr '[:lower:]' '[:upper:]').LAB"
   principals="HTTP/ranger.${namespace}.svc.cluster.local@${realm} HTTP/ranger-0.ranger-headless.${namespace}.svc.cluster.local@${realm}"
   waitForReady "${namespace}" "krb5kdc" >/dev/null || return 1
   echo "Adding Ranger SPNEGO principals (Secret ranger-spnego-keytab) ..."
   for p in ${principals}; do
      kubectl exec -n "${namespace}" krb5kdc-0 -- kadmin.local -q "addprinc -randkey ${p}" >/dev/null 2>&1 || true
   done
   if ! kubectl exec -n "${namespace}" krb5kdc-0 -- test -f "${keytab}" 2>/dev/null; then
      kubectl exec -n "${namespace}" krb5kdc-0 -- kadmin.local -q "ktadd -k ${keytab} ${principals}" >/dev/null || return 1
   fi
   tmpdir="$(mktemp -d)"
   trap 'rm -rf "${tmpdir}"' RETURN
   kubectl exec -n "${namespace}" krb5kdc-0 -- cat "${keytab}" > "${tmpdir}/spnego.keytab" || return 1
   kubectl create secret generic ranger-spnego-keytab -n "${namespace}" --from-file=spnego.keytab="${tmpdir}/spnego.keytab" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}
# Ranger HDFS service warehouse_hdfs, download users, and lab policies (idempotent). Warns instead of failing:
# without policies the NameNode falls back to POSIX permissions.
function ensureWarehouseRangerHdfsBootstrap(){
   local namespace="$1"

   echo "Applying Ranger HDFS bootstrap (warehouse_hdfs) ..."
   bash "${HIVECTL_ROOT}/scripts/warehouse-ranger-bootstrap-hdfs.sh" "${namespace}" \
      || echo "Warning: Ranger HDFS bootstrap failed; rerun scripts/warehouse-ranger-bootstrap-hdfs.sh ${namespace}"
   ensureRangerHiveBootstrap "${namespace}"
}
# Ranger Hive service <namespace>_hive and lab policies (idempotent), before HiveServer2 starts with the plugin.
function ensureRangerHiveBootstrap(){
   local namespace="$1"

   echo "Applying Ranger Hive bootstrap (${namespace}_hive) ..."
   bash "${HIVECTL_ROOT}/scripts/ranger-bootstrap-hive.sh" "${namespace}" \
      || echo "Warning: Ranger Hive bootstrap failed; HS2 denies everything until it runs: scripts/ranger-bootstrap-hive.sh ${namespace}"
}
# Run SQL from stdin against the Doris FE (MySQL protocol, port 9030) from a throwaway mysql client pod.
function dorisSql(){
   local namespace="$1"
   local user="$2"
   local password="$3"

   kubectl run "doris-sql-$$-${RANDOM}" -n "${namespace}" --rm -i --quiet --restart=Never --image=mysql:8.4 \
      --env="MYSQL_PWD=${password}" --command -- \
      mysql -h "doris-fe-service.${namespace}.svc.cluster.local" -P 9030 -u "${user}" --batch 2>&1 | grep -v "^pod .* deleted"
   return "${PIPESTATUS[0]}"
}
# First boot: the operator needs root without a password. Create doris_admin, set the root password, then point
# the DorisCluster authSecret at doris-admin. Catalogs, the doris_rw role, and the users are applied on every start.
function ensureDorisBootstrap(){
   local namespace="$1"
   local root_pw=""
   local admin_pw=""
   local user=""
   local user_pw=""
   local users_sql=""
   local catalogs_sql=""
   local db=""
   local db_pw=""

   root_pw="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.doris-root-password}' | base64 -d)"
   admin_pw="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.doris-admin-password}' | base64 -d)"
   if ! echo "SELECT 1;" | dorisSql "${namespace}" doris_admin "${admin_pw}" >/dev/null; then
      echo "Creating the Doris doris_admin user and setting the root password ..."
      dorisSql "${namespace}" root "" <<SQL || return 1
CREATE USER IF NOT EXISTS 'doris_admin'@'%' IDENTIFIED BY '${admin_pw}';
GRANT ADMIN_PRIV ON *.*.* TO 'doris_admin'@'%';
SET PASSWORD FOR 'root'@'%' = PASSWORD('${root_pw}');
SQL
   fi
   kubectl label secret doris-admin -n "${namespace}" doris-bootstrapped=true --overwrite >/dev/null || return 1
   kubectl patch doriscluster doris -n "${namespace}" --type merge -p '{"spec":{"authSecret":"doris-admin"}}' >/dev/null || return 1
   echo "Creating the Doris hive, iceberg, mysql, postgres, and oracle catalogs and the doris_rw role ..."
   catalogs_sql="$(kubectl get configmap doris-catalogs -n "${namespace}" -o jsonpath='{.data.catalogs\.sql}')" || return 1
   for db in mysql postgres oracle; do
      db_pw="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath="{.data.${db}-trino-password}" | base64 -d)"
      catalogs_sql="${catalogs_sql//@${db^^}_TRINO_PASSWORD@/${db_pw}}"
   done
   printf '%s\n' "${catalogs_sql}" | dorisSql "${namespace}" doris_admin "${admin_pw}" || return 1
   for user in $(dorisUsers); do
      user_pw="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath="{.data.doris-user-${user}-password}" | base64 -d)"
      users_sql="${users_sql}CREATE USER IF NOT EXISTS '${user}'@'%' IDENTIFIED BY '${user_pw}';
ALTER USER '${user}'@'%' IDENTIFIED BY '${user_pw}';
GRANT 'doris_rw' TO '${user}'@'%';
"
   done
   echo "Creating the Doris users: $(dorisUsers) (passwords: ./hiveCtl.sh get passwd ${namespace} doris-user-<name>) ..."
   printf '%s' "${users_sql}" | dorisSql "${namespace}" doris_admin "${admin_pw}"
}
# HDFS paths for Doris: the Hive database doris_lab (the metastore creates database paths as the client, doris,
# which cannot write the hive-owned external warehouse root) and /user/doris for INSERT staging.
function ensureDorisHdfsDirs(){
   local namespace="$1"

   # shellcheck disable=SC2016
   kubectl exec hadoop-namenode-0 -c hadoop-namenode -n "${namespace}" -- bash -c '
      export KRB5CCNAME=/tmp/krb5cc_doris_setup
      kinit -kt /home/hadoop/host-service.keytab "hdfs/$(hostname -f)@${KRB5_REALM}" || exit 1
      hdfs dfs -mkdir -p /warehouse/tablespace/external/hive/doris_lab.db /user/doris &&
      hdfs dfs -chown doris:supergroup /warehouse/tablespace/external/hive/doris_lab.db /user/doris
      rc=$?
      kdestroy >/dev/null 2>&1
      exit ${rc}
   ' || { echo "Cannot create the Doris HDFS directories in ${namespace}" >&2; return 1; }
}
# Wait for the operator-created FE and BE StatefulSets (they appear shortly after the DorisCluster).
function waitForDoris(){
   local namespace="$1"
   local sts=""
   local attempt=0

   for sts in doris-fe doris-be; do
      until kubectl get statefulset "${sts}" -n "${namespace}" >/dev/null 2>&1; do
         attempt=$((attempt + 1))
         if [ "${attempt}" -ge 60 ]; then
            echo "The Doris operator did not create StatefulSet ${sts}"
            return 1
         fi
         sleep 5
      done
      kubectl rollout status "statefulset/${sts}" -n "${namespace}" --timeout=900s || return 1
   done
}
# Doris: operator (cluster-scoped, namespace doris, server-side apply for the large CRD), then the DorisCluster.
function startDoris(){
   local namespace="$1"
   local operator_dir="./overlays/${namespace}/doris/operator"

   ensureDorisSecrets "${namespace}" || return 1
   ensureDorisKeytab "${namespace}" || return 1
   ensureDorisHdfsDirs "${namespace}" || return 1
   echo "Applying the Doris Operator ..."
   kubectl apply --server-side --force-conflicts -f "${operator_dir}/crds.yaml" >/dev/null || return 1
   kubectl apply --server-side --force-conflicts -f "${operator_dir}/operator.yaml" >/dev/null || return 1
   kubectl rollout status deployment/doris-operator -n doris --timeout=300s || return 1
   echo "Starting Overlay: ${namespace}_doris (1 FE + 3 BE) ..."
   applyOverlayKustomize "./overlays/${namespace}/doris/" || return 1
   # Restart on existing FE metadata: root already has a password, so the operator needs doris_admin now.
   if [ "$(kubectl get secret doris-admin -n "${namespace}" -o jsonpath='{.metadata.labels.doris-bootstrapped}')" = "true" ]; then
      kubectl patch doriscluster doris -n "${namespace}" --type merge -p '{"spec":{"authSecret":"doris-admin"}}' >/dev/null || return 1
   fi
   waitForDoris "${namespace}" || return 1
   ensureDorisBootstrap "${namespace}"
}
# Delete the DorisCluster (PVCs stay); the operator keeps running for the next start.
function stopDoris(){
   local namespace="$1"

   echo "Stopping Overlay: ${namespace}_doris ..."
   kubectl delete doriscluster doris -n "${namespace}" --ignore-not-found --wait=false || return 1
   waitForStopped "${namespace}" "doris"
}
# Add admin-password to an existing secret (clusters created before the admin OS user).
function ensureAdminSecrets(){
   local namespace="$1"
   local admin_password=""
   local existing=""

   ensureSecrets "${namespace}" || return 1
   existing="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.admin-password}' 2>/dev/null)" || return 1
   if [ -n "${existing}" ]; then
      return 0
   fi
   kubectl patch secret hive-credentials -n "${namespace}" --type merge \
      -p '{"stringData":{"admin-password":"admin"}}' >/dev/null
}
# Add Hue credentials to an existing llap secret (for clusters created before Hue).
function ensureHueSecrets(){
   local namespace="$1"
   local hue_mysql_password=""
   local hue_secret_key=""
   local existing=""

   case "${namespace}" in standalone|mini|llap|secure|warehouse) ;; *) return 0 ;; esac
   ensureSecrets "${namespace}" || return 1
   # Hue's init container sets the Django admin login to this value on every start.
   existing="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.hue-admin-password}' 2>/dev/null)" || return 1
   if [ -z "${existing}" ]; then
      kubectl patch secret hive-credentials -n "${namespace}" --type merge \
         -p "{\"stringData\":{\"hue-admin-password\":\"$(generatePassword)\"}}" >/dev/null || return 1
   fi
   existing="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.hue-mysql-password}' 2>/dev/null)" || return 1
   if [ -n "${existing}" ]; then
      return 0
   fi
   hue_mysql_password="$(generatePassword)"
   hue_secret_key="$(generatePassword)"
   kubectl patch secret hive-credentials -n "${namespace}" --type merge \
      -p "{\"stringData\":{\"hue-mysql-password\":\"${hue_mysql_password}\",\"hue-secret-key\":\"${hue_secret_key}\"}}" >/dev/null
}
# Basic-auth password for the lab-health page (user admin).
function ensureLabHealthSecret(){
   local namespace="$1"
   local existing=""

   ensureSecrets "${namespace}" || return 1
   existing="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.lab-health-password}' 2>/dev/null)" || return 1
   [ -n "${existing}" ] && return 0
   kubectl patch secret hive-credentials -n "${namespace}" --type merge \
      -p "{\"stringData\":{\"lab-health-password\":\"$(generatePassword)\"}}" >/dev/null
}
# Ranger Admin DB + UI passwords (secure profile, opt-in component).
function ensureRangerSecrets(){
   local namespace="$1"
   local ranger_db_password=""
   local ranger_admin_password=""
   local existing=""

   [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ] || return 0
   ensureSecrets "${namespace}" || return 1
   existing="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.ranger-db-password}' 2>/dev/null)" || return 1
   if [ -z "${existing}" ]; then
      ranger_db_password="$(generatePassword)"
      ranger_admin_password="$(generateRangerPassword)"
      kubectl patch secret hive-credentials -n "${namespace}" --type merge \
         -p "{\"stringData\":{\"ranger-db-password\":\"${ranger_db_password}\",\"ranger-admin-password\":\"${ranger_admin_password}\"}}" >/dev/null
      return 0
   fi
   ranger_admin_password="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.ranger-admin-password}' 2>/dev/null | base64 -d 2>/dev/null)"
   if rangerPasswordMeetsPolicy "${ranger_admin_password}"; then
      return 0
   fi
   ranger_admin_password="$(generateRangerPassword)"
   echo "Updating ranger-admin-password in hive-credentials (Ranger requires upper+lower+digit)."
   kubectl patch secret hive-credentials -n "${namespace}" --type merge \
      -p "{\"stringData\":{\"ranger-admin-password\":\"${ranger_admin_password}\"}}" >/dev/null
}
# Drop Ranger schema and allow setup.sh to run again (HIVECTL_RANGER_REINIT=1).
function reinitRangerDatabase(){
   local namespace="$1"

   [ "${namespace}" = "secure" ] || return 0
   if ! kubectl get svc mysql -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi
   echo "Reinitializing Ranger MySQL database (HIVECTL_RANGER_REINIT=1) ..."
   kubectl exec -n "${namespace}" mysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS ranger; CREATE DATABASE ranger CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"' || return 1
   if kubectl get pod ranger-0 -n "${namespace}" >/dev/null 2>&1; then
      kubectl exec -n "${namespace}" ranger-0 -c ranger -- rm -f /opt/ranger/.setupDone 2>/dev/null || true
   fi
}
# Wait for ranger-mysql-init Job after first apply.
function waitForRangerMysqlInit(){
   local namespace="$1"

   [ "${namespace}" = "secure" ] || return 0
   if ! kubectl get job ranger-mysql-init -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi
   kubectl wait --for=condition=complete job/ranger-mysql-init -n "${namespace}" --timeout=300s
}
# Restore namespace credentials from a backup when present. MySQL creates its users on first boot and
# the metastore dump doesn't include them, so once MySQL has a volume the current credentials are kept.
function restoreSecrets(){
   local namespace="$1"
   local backup_dir="$2"
   local secret_file="${backup_dir}/hive-credentials.secret.json"
   local names=""

   if [ ! -f "${secret_file}" ]; then
      ensureSecrets "${namespace}"
      return $?
   fi
   ensureNamespace "${namespace}" || return 1
   names="$(kubectlNames pvc mysql-mysql-0 -n "${namespace}")" || return 1
   if [ -n "${names}" ]; then
      ensureSecrets "${namespace}" || return 1
      if ! kubectl get secret hive-credentials -n "${namespace}" -o json \
         | python3 -c 'import json, sys; sys.exit(json.load(sys.stdin)["data"] != json.load(open(sys.argv[1]))["data"])' "${secret_file}"; then
         echo "Keeping the current credentials of '${namespace}': its MySQL users were created with them, and the dump doesn't include users"
      fi
      return 0
   fi
   python3 -c 'import json, sys
obj = json.load(open(sys.argv[1]))
obj["metadata"].pop("namespace", None)
print(json.dumps(obj))
' "${secret_file}" | kubectl apply -n "${namespace}" -f - >/dev/null
}
# List overlay/component pairs discovered from Kustomize files.
function overlays(){
   #
   # Available Overlays
   #
   find ./overlays -name kustomization.yaml -type f -print | awk -F/ 'NF >= 4 {print $3"_"$4}' | sort
}
# First NodePort in ns whose Service targets container port want_port (9870 = NN UI, llapWebPort = LLAP web).
function firstServiceNodePortForTargetPort(){
   local namespace="$1"
   local want_port="$2"

   kubectl get svc -n "${namespace}" -o json 2>/dev/null \
      | python3 -c '
import json, sys
want = sys.argv[1]
data = json.load(sys.stdin)
for svc in data.get("items", []):
    for p in (svc.get("spec") or {}).get("ports") or []:
        tp = p.get("targetPort")
        if tp is None:
            continue
        if str(tp) != str(want):
            continue
        np = p.get("nodePort")
        if np:
            print(np)
            sys.exit(0)
sys.exit(1)
' "${want_port}" 2>/dev/null || true
}
# Optional NodePort for a browser-facing port (Hue, Ranger, HS2 Web UI, LLAP UI, NameNode HDFS UI).
# Empty when ClusterIP-only, headless, or the Service is missing.
function overlayWebUiNodePort(){
   local namespace="$1"
   local service="$2"
   local np=""

   case "${service}" in
      hue)
         np="$(kubectl get svc hue -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null)"
         ;;
      ranger)
         np="$(kubectl get svc ranger -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null)"
         ;;
      lab-health)
         np="$(kubectl get svc lab-health -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null)"
         ;;
      trino)
         # Trino coordinator UI (NodePort 30080, served by the coordinator; reachable via the bastion)
         np="$(kubectl get svc trino -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null)"
         ;;
      doris)
         # Doris FE web UI (NodePort 30830)
         np="$(kubectl get svc doris-fe-service -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http-port")].nodePort}' 2>/dev/null)"
         ;;
      spark)
         # Spark History Server UI (secure 31180, warehouse 31181)
         np="$(kubectl get svc spark-history -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null)"
         ;;
      hive)
         # standalone profile: Service hiveserver2 (all-in-one StatefulSet app=hive)
         np="$(kubectl get svc hiveserver2 -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="webui")].nodePort}' 2>/dev/null)"
         ;;
      hiveserver2)
         # mini|llap|secure: HS2 NodePorts are on Service hiveserver2 (renamed from hivemetastore)
         np="$(kubectl get svc hiveserver2 -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="webui")].nodePort}' 2>/dev/null)"
         ;;
      llapdaemon)
         np="$(kubectl get svc llapdaemon -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="web")].nodePort}' 2>/dev/null)"
         if [ -z "${np}" ]; then
            np="$(firstServiceNodePortForTargetPort "${namespace}" "$(llapWebPort "${namespace}")")"
         fi
         ;;
      hadoop-namenode)
         # HDFS NameNode UI (9870): dedicated NodePort Service hadoop-namenode-ui (nameservice stays headless for RPC)
         np="$(kubectl get svc hadoop-namenode-ui -n "${namespace}" -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null)"
         if [ -z "${np}" ]; then
            np="$(firstServiceNodePortForTargetPort "${namespace}" 9870)"
         fi
         ;;
   esac
   printf '%s' "${np}"
}
# Print a title centred in a line of '=' (default 71 columns).
function banner(){
   local title=" $1 "
   local width="${2:-71}"
   local left=$(( (width - ${#title}) / 2 ))
   local right=$(( width - ${#title} - left ))
   [ "${left}" -gt 0 ] || left=0
   [ "${right}" -gt 0 ] || right=0
   printf '%s%s%s\n' "$(printf '%*s' "${left}" '' | tr ' ' '=')" "${title}" "$(printf '%*s' "${right}" '' | tr ' ' '=')"
}
# Align tab-separated columns (last column left as is).
function alignColumns(){
   awk -F '\t' '{ row[NR] = $0; for (i = 1; i < NF; i++) if (length($i) > w[i]) w[i] = length($i) }
      END { for (n = 1; n <= NR; n++) { k = split(row[n], f, "\t"); line = ""
               for (i = 1; i < k; i++) line = line sprintf("%-" w[i] "s  ", f[i])
               print line f[k] } }'
}
function maxLineWidth(){
   printf '%s\n' "$1" | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }'
}
# Human-readable run state for one overlay workload (StatefulSet or Deployment name = service).
function overlayComponentState(){
   local namespace="$1"
   local service="$2"
   local ready=""
   local desired=""
   local not_ready_pods=""

   # Workloads named like the component (cassandra, hue, ...) match by name. Multi-StatefulSet components are
   # summed: trino-coordinator + trino-worker (app=trino), doris-fe + doris-be (labelled by the Doris operator).
   local counts=""
   local selector=""
   local sts_fmt='{range .items[*]}{.spec.replicas} {.status.readyReplicas}{"\n"}{end}'
   if kubectl get statefulset "${service}" -n "${namespace}" >/dev/null 2>&1; then
      counts="$(kubectl get statefulset "${service}" -n "${namespace}" -o jsonpath='{.spec.replicas} {.status.readyReplicas}' 2>/dev/null)"
   else
      for selector in "app=${service}" "app.doris.ownerreference/name=${service}"; do
         counts="$(kubectl get statefulset -n "${namespace}" -l "${selector}" -o jsonpath="${sts_fmt}" 2>/dev/null)"
         [ -n "${counts}" ] && break
      done
   fi
   if [ -n "${counts}" ]; then
      read -r desired ready <<< "$(printf '%s\n' "${counts}" | awk '{ d += $1; r += $2 } END { print d + 0, r + 0 }')"
   elif kubectl get deployment "${service}" -n "${namespace}" >/dev/null 2>&1; then
      desired="$(kubectl get deployment "${service}" -n "${namespace}" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
      ready="$(kubectl get deployment "${service}" -n "${namespace}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
   else
      echo "deployed (workload missing)"
      return 1
   fi

   ready="${ready:-0}"
   desired="${desired:-0}"

   if [ "${desired}" -eq 0 ]; then
      echo "stopped (0/0)"
      return 1
   fi
   if [ "${ready}" -ge "${desired}" ]; then
      echo "running (${ready}/${desired})"
      return 0
   fi

   not_ready_pods="$(kubectl get pods -n "${namespace}" -l "app=${service}" --field-selector=status.phase!=Running --no-headers 2>/dev/null \
      | awk '$3 ~ /CrashLoopBackOff|Error|Failed|ImagePullBackOff/ {print $3}' | head -1)"
   if [ -n "${not_ready_pods}" ]; then
      echo "failed (${ready}/${desired}, ${not_ready_pods})"
      return 1
   fi
   echo "not ready (${ready}/${desired})"
   return 1
}
# List overlays that currently have an active StatefulSet or Deployment.
function activeOverlays(){
   #
   # Each Overlay lives in it's own Namespace of the same name
   #
   local arg="${1:-}"
   local target=""
   local active_list=""
   local namespace=""
   local service=""
   local state=""
   local status=0
   local ui_np=""
   local ports=""
   local ports_namespace=""
   local namespace_ports=""

   for target in $(overlays); do
       overlayActive "${target}"
       case $? in
          0) active_list="${active_list}${target}"$'\n' ;;
          2)
             status=1
             break
             ;;
       esac
   done

   if [ -n "${arg}" ]; then
      local rows=""
      rows="$( { printf "%s\t%s\t%s\t%s\n" "COMPONENT" "STATE" "CONSOLE" "SERVICE PORTS (port[:NodePort])"
      while IFS= read -r target; do
         [ -n "${target}" ] || continue
         namespace="${target%_*}"
         service="${target#*_}"
         if [ "${namespace}" != "${ports_namespace}" ]; then
            ports_namespace="${namespace}"
            namespace_ports="$(namespaceServicePorts "${namespace}")"
         fi
         state="$(overlayComponentState "${namespace}" "${service}")" || true
         ui_np="$(overlayWebUiNodePort "${namespace}" "${service}")"
         ports="$(printf '%s\n' "${namespace_ports}" | awk -v c="${service}" '
            $1 == c { split($2, a, ":"); p = a[1]
                      if (!(p in v)) { o[++n] = p; v[p] = $2 } else if ($2 ~ /:/) v[p] = $2 }
            END { for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? " " : ""), v[o[i]] }')"
         printf "%s\t%s\t%s\t%s\n" "${target}" "${state:-unknown}" "${ui_np:--}" "${ports:--}"
      done <<< "${active_list}"; } | alignColumns)"
      echo ""
      banner "Service consoles  port mappings" "$(maxLineWidth "${rows}")"
      echo ""
      printf '%s\n' "${rows}"
      return "${status}"
   fi
   printf "%s" "${active_list}"
   return "${status}"
}
# One "<component> <port>[:<nodePort>]" line per Service port in a namespace. The component is the Service's app
# label (Doris: its operator label), else the Service name without -headless/-service/-internal.
function namespaceServicePorts(){
   local namespace="$1"

   # shellcheck disable=SC2016
   kubectl get svc -n "${namespace}" -o go-template='{{range .items}}{{$c := ""}}{{with .metadata.labels}}{{$c = or (index . "app") (index . "app.doris.ownerreference/name") ""}}{{end}}{{$c}}{{range .spec.ports}} {{.port}}{{with .nodePort}}:{{.}}{{end}}{{end}}{{"\n"}}{{end}}' 2>/dev/null \
      | paste -d ' ' <(kubectl get svc -n "${namespace}" -o name 2>/dev/null | sed 's|^service/||') - \
      | awk '{
           name = $1; c = $2
           if ($2 ~ /^[0-9]/) { c = name; sub(/-(headless|service|internal)$/, "", c); start = 2 } else start = 3
           for (i = start; i <= NF; i++) print c, $i
        }'
}
# Return success when the requested overlay exists in the project.
function overlayExists(){
   #
   # Checks whether the requested overlay exists exactly.
   #
   local target="$1"

   overlays | awk -v target="${target}" '$0 == target {found=1} END {exit !found}'
}
# Return 0 when the requested overlay has a StatefulSet, 1 when it doesn't, 2 when Kubernetes can't be queried.
function overlayActive(){
   local target="$1"
   local names=""

   local namespace="${target%_*}"
   local service="${target#*_}"

   # The Doris operator labels its StatefulSets with app.doris.ownerreference/name, not app=doris.
   if [ "${service}" = "doris" ]; then
      kubectl get doriscluster doris -n "${namespace}" >/dev/null 2>&1
      return $?
   fi
   names="$(kubectlNames statefulsets -n "${namespace}" --selector="app=${service}")" || return 2
   if [ -n "${names}" ]; then
      return 0
   fi
   names="$(kubectlNames deployments -n "${namespace}" --selector="app=${service}")" || return 2
   [ -n "${names}" ]
}
# Apply NameNode and three DataNodes together (NameNode startup waits for live DNs).
function startSecureHadoop(){
   local namespace="${1:-secure}"
   local nn_path="./overlays/${namespace}/hadoop-namenode/"
   local dn_path="./overlays/${namespace}/hadoop-datanode/"

   ensureSecrets "${namespace}" || return 1
   ensureAdminSecrets "${namespace}" || return 1
   ensureKerberosKeytabSecret "${namespace}" || return 1
   echo "Starting Overlay: ${namespace}_hadoop (namenode + 3 datanodes) ..."
   applyOverlayKustomize "${nn_path}" || return 1
   applyOverlayKustomize "${dn_path}" || return 1
   waitForReady "${namespace}" "hadoop-datanode" || return 1
   waitForReady "${namespace}" "hadoop-namenode" || return 1
}
function stopSecureHadoop(){
   local namespace="${1:-secure}"
   local resources=""
   local resource=""

   echo "Stopping Overlay: ${namespace}_hadoop (datanodes + namenode) ..."
   for app in hadoop-datanode hadoop-namenode; do
      resources="$(kubectlNames sts,deploy,pods,cm,svc -n "${namespace}" --selector="app=${app}")" || return 1
      for resource in ${resources}; do
         kubectl delete "${resource}" -n "${namespace}" --wait=false --ignore-not-found || return 1
      done
      waitForStopped "${namespace}" "${app}"
   done
}
function profileHasHue(){
   case "${1:-}" in
      standalone|mini|llap|secure|warehouse) return 0 ;;
      *) return 1 ;;
   esac
}
function hueDefaultLocalPort(){
   case "${1:-}" in
      standalone) echo 8885 ;;
      mini) echo 8886 ;;
      llap) echo 8887 ;;
      secure) echo 8888 ;;
      warehouse) echo 8889 ;;
      *) echo 8888 ;;
   esac
}
function hueDefaultNodePort(){
   case "${1:-}" in
      standalone) echo 30886 ;;
      mini) echo 30887 ;;
      llap) echo 30888 ;;
      secure) echo 30889 ;;
      warehouse) echo 30890 ;;
      *) echo "" ;;
   esac
}
# Wait until every replica of a component StatefulSet or Deployment reports Ready.
function waitForReady(){
   local namespace="$1"
   local service="$2"

   local rollout_timeout="600s"
   if [ "${service}" = "hadoop-namenode" ] || [ "${service}" = "ranger" ]; then
      rollout_timeout="1200s"
   fi
   if kubectl get statefulset "${service}" -n "${namespace}" >/dev/null 2>&1; then
      kubectl rollout status "statefulset/${service}" -n "${namespace}" --timeout="${rollout_timeout}"
   elif kubectl get deployment "${service}" -n "${namespace}" >/dev/null 2>&1; then
      kubectl rollout status "deployment/${service}" -n "${namespace}" --timeout=600s
   else
      # Components whose workloads are named differently (trino -> trino-coordinator, trino-worker)
      local workload=""
      local workloads=""
      workloads="$(kubectlNames statefulsets,deployments -n "${namespace}" --selector="app=${service}")" || return 1
      if [ -z "${workloads}" ]; then
         echo "No StatefulSet or Deployment for '${service}' in namespace '${namespace}'"
         return 1
      fi
      for workload in ${workloads}; do
         kubectl rollout status "${workload}" -n "${namespace}" --timeout="${rollout_timeout}" || return 1
      done
   fi
}
# Wait until none of the objects selected by the kubectl get arguments exist.
function waitForDeleted(){
   local timeout="$1"
   local deadline=$((SECONDS + timeout))
   local remaining=""
   shift

   while remaining="$(kubectlNames "$@")"; do
      if [ -z "${remaining}" ]; then
         return 0
      fi
      if [ "${SECONDS}" -ge "${deadline}" ]; then
         echo "Timed out after ${timeout}s waiting for the deletion of: $(echo "${remaining}" | paste -sd' ' -)"
         return 1
      fi
      sleep 2
   done
   return 1
}
# Wait until a component StatefulSet and all of its pods are deleted.
function waitForStopped(){
   local namespace="$1"
   local service="$2"

   waitForDeleted 180 statefulsets,deployments,pods -n "${namespace}" --selector="app=${service}"
}
# secure HS2: Ranger Hive authorizer by default (needs Ranger); HIVECTL_SECURE_RANGER_HS2=0 for plain HS2.
function secureHiveserver2OverlayPath(){
   if [ "${HIVECTL_SECURE_RANGER:-1}" = "1" ] && [ "${HIVECTL_SECURE_RANGER_HS2:-1}" = "1" ]; then
      echo "./overlays/secure/hiveserver2-ranger/"
   else
      echo "./overlays/secure/hiveserver2/"
   fi
}
# warehouse HS2: Ranger Hive authorizer by default (needs Ranger); HIVECTL_WAREHOUSE_RANGER_HS2=0 for plain HS2.
function warehouseHiveserver2OverlayPath(){
   if [ "${HIVECTL_WAREHOUSE_RANGER:-1}" = "1" ] && [ "${HIVECTL_WAREHOUSE_RANGER_HS2:-1}" = "1" ]; then
      echo "./overlays/warehouse/hiveserver2-ranger/"
   else
      echo "./overlays/warehouse/hiveserver2/"
   fi
}
function applyOverlayKustomize(){
   local overlay_path="$1"
   local manifest=""

   manifest="$(kustomize build "${overlay_path}" --load-restrictor LoadRestrictionsNone)" || return 1
   if [[ "${overlay_path}" == */ranger/ ]] || [[ "${overlay_path}" == */ranger ]]; then
      if [ -n "${RANGER_ADMIN_IMAGE:-}" ]; then
         manifest="$(printf '%s\n' "${manifest}" | sed "s|image: jpoblete73/ranger:2.4.0|image: ${RANGER_ADMIN_IMAGE}|g")"
      fi
      if [ -n "${HIVECTL_RANGER_EXTERNAL_URL:-}" ]; then
         manifest="$(printf '%s\n' "${manifest}" | sed "s|http://127.0.0.1:6080|${HIVECTL_RANGER_EXTERNAL_URL}|g")"
      fi
   fi
   manifest="$(portableManifestRewrite "${manifest}")"
   printf '%s\n' "${manifest}" | kubectl apply -f -
}
# Copies of HDFS blocks and Cassandra rows (warehouse DC). Local-path volumes live on one node's disk, so they
# need 3; network block storage is already redundant and follows its pod to another node, so 2 is enough to stay
# up while one pod restarts. HIVECTL_REPLICATION overrides.
function labReplication(){
   local provisioner=""

   if [ -n "${HIVECTL_REPLICATION:-}" ]; then
      echo "${HIVECTL_REPLICATION}"
      return
   fi
   provisioner="$(kubectl get storageclass "${HIVE_STORAGE_CLASS_NAME}" -o jsonpath='{.provisioner}' 2>/dev/null)"
   if [ -n "${provisioner}" ] && [ "${provisioner}" != "rancher.io/local-path" ]; then
      echo 2
   else
      echo 3
   fi
}
# Set dfs.replication in every hdfs-site.xml of a rendered manifest (replacing it, or adding it after
# <configuration> where the file relies on Hadoop's default of 3), and the KS_RF env (Cassandra keyspaces).
function rewriteReplication(){
   python3 -c '
import re, sys
rf = sys.argv[1]
lines = sys.stdin.read().split("\n")
out, i = [], 0
while i < len(lines):
    line = lines[i]
    m = re.match(r"^(\s*)hdfs-site\.xml: \|", line)
    if not m:
        out.append(line)
        i += 1
        continue
    indent = len(m.group(1))
    j = i + 1
    while j < len(lines) and (not lines[j].strip() or len(lines[j]) - len(lines[j].lstrip()) > indent):
        j += 1
    block = "\n".join(lines[i:j])
    if "<name>dfs.replication</name>" in block:
        block = re.sub(r"(<name>dfs\.replication</name>\s*<value>)[^<]*(</value>)", r"\g<1>" + rf + r"\g<2>", block)
    else:
        block = re.sub(r"^(\s*)(<configuration>)\s*$",
                       lambda c: "%s%s\n%s   <property><name>dfs.replication</name><value>%s</value></property>"
                       % (c.group(1), c.group(2), c.group(1), rf), block, count=1, flags=re.M)
    out.append(block)
    i = j
text = "\n".join(out)
text = re.sub(r"(- name: KS_RF\n\s+value: )\"?\d+\"?", r"\g<1>" + chr(34) + rf + chr(34), text)
sys.stdout.write(text)
' "$1"
}
# Per-cluster portability (kind desktop vs EC2/Cloudera K8S). Only rewrites when the
# variable is set, so defaults (kind + local images + bigdata-storage) are unchanged.
#   HIVE_STORAGE_CLASS_NAME  -> PVC/StatefulSet storageClassName (cluster's own class)
#   HIVE_IMAGE_REGISTRY      -> prefix for hive-on-k8s/* images (e.g. registry.example.com/hive)
#   labReplication != 3      -> dfs.replication and Cassandra KS_RF (block storage)
function portableManifestRewrite(){
   local manifest="$1"
   local default_sc="bigdata-storage"
   local rf=""

   if [ -n "${HIVE_STORAGE_CLASS_NAME:-}" ] && [ "${HIVE_STORAGE_CLASS_NAME}" != "${default_sc}" ]; then
      manifest="$(printf '%s\n' "${manifest}" | sed "s|storageClassName: ${default_sc}|storageClassName: ${HIVE_STORAGE_CLASS_NAME}|g")"
   fi
   if [ -n "${HIVE_IMAGE_REGISTRY:-}" ]; then
      manifest="$(printf '%s\n' "${manifest}" | sed "s|image: hive-on-k8s/|image: ${HIVE_IMAGE_REGISTRY%/}/|g")"
   fi
   rf="$(labReplication)"
   if [ "${rf}" != "3" ]; then
      manifest="$(printf '%s\n' "${manifest}" | rewriteReplication "${rf}")" || return 1
   fi
   printf '%s\n' "${manifest}"
}
# Start one overlay/component and wait for its pod readiness.
function startOverlay(){
   #
   # Expects an argument: overlay_<component>
   # Ex: mini_hadoop mini_hivemetastore, mini_hiveserver2, etc
   #
   local target="$1"
   local overlay_path="./overlays/${target//_//}/"
   local namespace="${target%_*}"
   local service="${target#*_}"

   if [ "${target}" = "secure_hiveserver2" ]; then
      overlay_path="$(secureHiveserver2OverlayPath)"
   fi
   if [ "${target}" = "warehouse_hiveserver2" ]; then
      overlay_path="$(warehouseHiveserver2OverlayPath)"
   fi

   ensureDeployPrerequisitesOnce || return 1

   if [ "${target}" = "warehouse_llapdaemon" ]; then
      warnIfNoLlapNodes
   fi
   if [ "${target}" = "warehouse_cassandra" ]; then
      ensureWarehouseCassandraKindImage || return 1
   fi
   if [ "${namespace}" = "warehouse" ]; then
      case "${service}" in
         mysql|postgres|oracle|trino) ensureWarehouseDatabaseSecrets "${namespace}" || return 1 ;;
      esac
      case "${service}" in
         cassandra-trino|trino) ensureCassandraTrinoSecrets "${namespace}" || return 1 ;;
      esac
   fi

   if [ "${target}" = "secure_hadoop-namenode" ] || [ "${target}" = "warehouse_hadoop-namenode" ]; then
      overlayActive "${target}"
      case $? in
         0)
            echo "Overlay: ${namespace}_hadoop is already ACTIVE, try stopping/restarting it"
            # NameNode may exist without DataNodes (partial earlier start); apply the DataNode overlay if missing.
            if ! kubectl get statefulset hadoop-datanode -n "${namespace}" >/dev/null 2>&1; then
               echo "Hadoop NameNode is active but DataNodes are missing; applying DataNode overlay ..."
               applyOverlayKustomize "./overlays/${namespace}/hadoop-datanode/" || return 1
            fi
            waitForReady "${namespace}" "hadoop-datanode" || return 1
            waitForReady "${namespace}" "hadoop-namenode" || return 1
            ;;
         1) startSecureHadoop "${namespace}" || return 1 ;;
         *) return 1 ;;
      esac
      return 0
   fi
   if [ "${target}" = "secure_hadoop-datanode" ] || [ "${target}" = "warehouse_hadoop-datanode" ]; then
      echo "Overlay: ${namespace}_hadoop-datanode is started with ${namespace}_hadoop-namenode (use: hiveCtl start ${namespace} hadoop-namenode)"
      return 0
   fi
   if [ "${target}" = "warehouse_doris" ]; then
      startDoris "${namespace}"
      return $?
   fi

   overlayActive "${target}"
   case $? in
      0)
         echo "Overlay: ${target} is already ACTIVE, try stopping/restarting it"
         ensureSecrets "${namespace}" || return 1
         ensureAdminSecrets "${namespace}" || return 1
         if [ "${namespace}" = "secure" ] && [ "${service}" = "krb5kdc" ]; then
            ensureKrb5Secrets "${namespace}" || return 1
         fi
         if profileHasHue "${namespace}" && [ "${service}" = "hue" ]; then
            ensureHueSecrets "${namespace}" || return 1
         fi
         if [ "${service}" = "lab-health" ]; then
            ensureLabHealthSecret "${namespace}" || return 1
            # Stateless: re-apply so health.py changes reach every running profile.
            applyOverlayKustomize "${overlay_path}" || return 1
         fi
         if { [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; } && [ "${service}" = "ranger" ]; then
            ensureRangerSecrets "${namespace}" || return 1
            if [ "${HIVECTL_RANGER_REINIT:-0}" = "1" ]; then
               reinitRangerDatabase "${namespace}" || return 1
            fi
            ensureRangerSpnegoKeytab "${namespace}" || return 1
         fi
         if { [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; } && [ "${service}" = "impala" ]; then
            ensureImpalaKeytabs "${namespace}" || return 1
         fi
         waitForReady "${namespace}" "${service}" || return 1
         if [ "${namespace}" = "secure" ] && [ "${service}" = "krb5kdc" ]; then
            ensureKerberosKeytabSecret "${namespace}" || return 1
         fi
         ;;
      1)
         if overlayExists "${target}"; then
            echo "Starting Overlay: ${target} ..."
            ensureSecrets "${namespace}" || return 1
            ensureAdminSecrets "${namespace}" || return 1
            if [ "${namespace}" = "secure" ] && [ "${service}" = "krb5kdc" ]; then
               ensureKrb5Secrets "${namespace}" || return 1
            fi
            if [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; then
               case "${service}" in
                  krb5kdc)
                     ;;
                  hadoop-namenode|hadoop-datanode|hivemetastore|hiveserver2|llapdaemon|zookeeper|cassandra|hue|trino)
                     ensureKerberosKeytabSecret "${namespace}" || return 1
                     ;;
                  impala)
                     ensureKerberosKeytabSecret "${namespace}" || return 1
                     ensureImpalaKeytabs "${namespace}" || return 1
                     ;;
                  spark)
                     ensureKerberosKeytabSecret "${namespace}" || return 1
                     ensureSparkKeytabs "${namespace}" || return 1
                     ensureSparkHdfsDirs "${namespace}" || return 1
                     ;;
               esac
            fi
            if profileHasHue "${namespace}" && [ "${service}" = "hue" ]; then
               ensureHueSecrets "${namespace}" || return 1
            fi
            if [ "${service}" = "lab-health" ]; then
               ensureLabHealthSecret "${namespace}" || return 1
            fi
            if { [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; } && [ "${service}" = "ranger" ]; then
               ensureRangerSecrets "${namespace}" || return 1
               if [ "${HIVECTL_RANGER_REINIT:-0}" = "1" ]; then
                  reinitRangerDatabase "${namespace}" || return 1
               fi
               ensureRangerSpnegoKeytab "${namespace}" || return 1
            fi
            applyOverlayKustomize "${overlay_path}" || return 1
            if { [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; } && [ "${service}" = "ranger" ]; then
               waitForRangerMysqlInit "${namespace}" || return 1
            fi
            waitForReady "${namespace}" "${service}" || return 1
            if [ "${namespace}" = "secure" ] && [ "${service}" = "krb5kdc" ]; then
               ensureKerberosKeytabSecret "${namespace}" || return 1
            fi
            if [ "${target}" = "warehouse_ranger" ]; then
               ensureWarehouseRangerHdfsBootstrap "${namespace}"
            fi
            if [ "${target}" = "secure_ranger" ]; then
               ensureRangerHiveBootstrap "${namespace}"
            fi
         else
            echo "Overlay: ${target} DOES NOT EXIST"
         fi
         ;;
      *)
         return 1
         ;;
   esac

   if [ "${namespace}" = "warehouse" ]; then
      case "${service}" in
         cassandra-trino) ensureCassandraTrinoRole "${namespace}" || return 1 ;;
         mysql|postgres|oracle) applyWarehouseDatabaseSchema "${namespace}" "${service}" || return 1 ;;
      esac
   fi
   if profileHasHue "${namespace}" && [ "${service}" = "hue" ]; then
      ensureHuePortForward "${namespace}" || true
   fi
   if [ "${namespace}" = "secure" ] && [ "${service}" = "ranger" ]; then
      ensureRangerPortForward "${namespace}" || true
   fi
   if hs2OverlayServiceStarted "${namespace}" "${service}"; then
      ensureHs2PortForward "${namespace}" || true
      ensureHiveSysSchema "${namespace}" || return 1
   fi
   if [ "${service}" = "llapdaemon" ]; then
      case "${namespace}" in llap|secure) ensureLlapDaemonPortForward "${namespace}" || true ;; esac
   fi
}
# Stop one overlay/component while preserving PVCs.
function stopOverlay(){
   #
   # Expects an argument: overlay_<component>
   # Ex: mini_hivemetastore, mini_hiveserver2, etc
   #
   local target="$1"
   local namespace="${target%_*}"
   local service="${target#*_}"
   local resources=""
   local resource=""

   if [ "${target}" = "secure_hadoop-datanode" ] || [ "${target}" = "warehouse_hadoop-datanode" ]; then
      echo "Overlay: ${namespace}_hadoop-datanode stops with ${namespace}_hadoop-namenode (use: hiveCtl stop ${namespace} hadoop-namenode)"
      return 0
   fi
   if [ "${target}" = "secure_hadoop-namenode" ] || [ "${target}" = "warehouse_hadoop-namenode" ]; then
      stopSecureHadoop "${namespace}"
      return $?
   fi
   if [ "${target}" = "warehouse_doris" ]; then
      stopDoris "${namespace}"
      return $?
   fi

   overlayActive "${target}"
   case $? in
      0) ;;
      1)
         echo "Overlay: ${target} is already STOPPED or DOES NOT EXIST"
         return 0
         ;;
      *)
         return 1
         ;;
   esac

   echo "Stopping Overlay: ${target} ..."
   if profileHasHue "${namespace}" && [ "${service}" = "hue" ]; then
      stopHuePortForward "${namespace}"
   fi
   if hs2OverlayServiceStarted "${namespace}" "${service}"; then
      stopHs2PortForward "${namespace}"
   fi
   if [ "${service}" = "llapdaemon" ]; then
      case "${namespace}" in llap|secure) stopLlapDaemonPortForward "${namespace}" ;; esac
   fi
   if [ "${service}" = "ranger" ]; then
      stopRangerPortForward "${namespace}"
      kubectl delete job ranger-mysql-init -n "${namespace}" --ignore-not-found --wait=false || return 1
   fi
   if [ "${service}" = "lab-health" ]; then
      # Per-pod web UI Services that lab-health created at runtime.
      kubectl delete svc -l lab-health/pod-ui=true -n "${namespace}" --ignore-not-found --wait=false || return 1
   fi
   resources="$(kubectlNames sts,deploy,pods,cm,svc -n "${namespace}" --selector="app=${service}")" || return 1
   # Not forced: each pod gets its termination grace period to shut its services down cleanly
   for resource in ${resources}; do
      kubectl delete "${resource}" -n "${namespace}" --wait=false --ignore-not-found || return 1
   done
   waitForStopped "${namespace}" "${service}"
}
# State under repo .hivectl/ (port-forward pid for Hue).
function hiveCtlStateDir(){
   local root=""
   root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
   echo "${HIVECTL_STATE_DIR:-${root}/.hivectl}"
}
function huePortForwardPidFile(){
   local namespace="${1:-llap}"
   echo "$(hiveCtlStateDir)/${namespace}-hue-portforward.pid"
}
function huePortForwardMonitorPidFile(){
   local namespace="${1:-llap}"
   echo "$(hiveCtlStateDir)/${namespace}-hue-portforward-monitor.pid"
}
function hueLocalPort(){
   local namespace="${1:-}"

   if [ -n "${HIVECTL_HUE_LOCAL_PORT:-}" ]; then
      echo "${HIVECTL_HUE_LOCAL_PORT}"
      return 0
   fi
   if [ -n "${namespace}" ]; then
      hueDefaultLocalPort "${namespace}"
      return 0
   fi
   echo 8888
}
function hueLocalPortConflictMessage(){
   local namespace="$1"
   local port="$2"
   local other=""
   local pidfile=""
   local other_port=""

   for other in standalone mini llap secure warehouse; do
      [ "${other}" = "${namespace}" ] && continue
      pidfile="$(huePortForwardPidFile "${other}")"
      [ -f "${pidfile}" ] || continue
      other_port="$(hueLocalPort "${other}")"
      if [ "${other_port}" = "${port}" ]; then
         echo "Hue port-forward for '${other}' already uses localhost:${port}; set HIVECTL_HUE_LOCAL_PORT for '${namespace}'."
         return 0
      fi
   done
   return 1
}
function huePortForwardDisabled(){
   case "${HIVECTL_HUE_PORT_FORWARD:-auto}" in
      0|false|no|off|disable|disabled) return 0 ;;
      *) return 1 ;;
   esac
}
function huePortForwardMonitorDisabled(){
   case "${HIVECTL_HUE_PORT_FORWARD_MONITOR:-1}" in
      0|false|no|off|disable|disabled) return 0 ;;
      *) return 1 ;;
   esac
}
# True when hue-0 exists and its Ready condition is True.
function huePodRunningAndReady(){
   local namespace="${1:-${HIVECTL_HUE_NAMESPACE:-llap}}"
   local phase=""
   local ready=""

   phase="$(kubectl get pod hue-0 -n "${namespace}" -o jsonpath='{.status.phase}' 2>/dev/null)" || return 1
   [ "${phase}" = "Running" ] || return 1
   ready="$(kubectl get pod hue-0 -n "${namespace}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" || return 1
   [ "${ready}" = "True" ] || return 1
}
# True when Hue responds on localhost (kind mapping or port-forward).
function hueLocalUrlReachable(){
   local port="$1"
   local code=""
   local attempt=0

   [ -n "${port}" ] || return 1
   command -v curl >/dev/null 2>&1 || return 1
   while [ "${attempt}" -lt 3 ]; do
      code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/hue/accounts/login" --connect-timeout 3 --max-time 8 2>/dev/null || echo 000)"
      case "${code}" in
         200|301|302|303|401|403|404) return 0 ;;
      esac
      attempt=$((attempt + 1))
      sleep 1
   done
   return 1
}
function huePortForwardProcessAlive(){
   local namespace="$1"
   local pidfile=""
   local pid=""

   pidfile="$(huePortForwardPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 1
   pid="$(cat "${pidfile}")"
   [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null
}
function stopHuePortForwardMonitor(){
   local namespace="${1:-llap}"
   local pidfile=""
   local pid=""

   pidfile="$(huePortForwardMonitorPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 0
   pid="$(cat "${pidfile}")"
   if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
   fi
   rm -f "${pidfile}"
}
# Start kubectl port-forward to svc/hue (replaces a stale forward when localhost is down).
function startHuePortForwardProcess(){
   local namespace="${1:-${HIVECTL_HUE_NAMESPACE:-llap}}"
   local port=""
   local pidfile=""
   local pid=""

   port="$(hueLocalPort "${namespace}")"
   pidfile="$(huePortForwardPidFile "${namespace}")"
   mkdir -p "$(hiveCtlStateDir)"

   if hueLocalPortConflictMessage "${namespace}" "${port}" >/dev/null; then
      hueLocalPortConflictMessage "${namespace}" "${port}" >&2
      return 1
   fi

   if huePortForwardProcessAlive "${namespace}"; then
      if hueLocalUrlReachable "${port}"; then
         return 0
      fi
      pid="$(cat "${pidfile}")"
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
      rm -f "${pidfile}"
   fi

   nohup kubectl port-forward "svc/hue" -n "${namespace}" "${port}:8888" >/dev/null 2>&1 &
   pid=$!
   echo "${pid}" > "${pidfile}"
   sleep 1
   if kill -0 "${pid}" 2>/dev/null; then
      return 0
   fi
   rm -f "${pidfile}"
   return 1
}
# Internal loop: invoked via hiveCtl __hue-portforward-monitor (nohup background).
function huePortForwardMonitorLoop(){
   local namespace="${HIVECTL_HUE_NAMESPACE:-llap}"
   local interval=""
   local port=""

   interval="${HIVECTL_HUE_PORT_FORWARD_MONITOR_INTERVAL:-60}"
   while true; do
      sleep "${interval}"
      if huePortForwardDisabled; then
         exit 0
      fi
      if huePortForwardMonitorDisabled; then
         exit 0
      fi
      if ! kubectl get svc hue -n "${namespace}" >/dev/null 2>&1; then
         continue
      fi
      if ! huePodRunningAndReady "${namespace}"; then
         continue
      fi
      port="$(hueLocalPort "${namespace}")"
      if huePortForwardProcessAlive "${namespace}" && hueLocalUrlReachable "${port}"; then
         continue
      fi
      if huePortForwardProcessAlive "${namespace}" && ! hueLocalUrlReachable "${port}"; then
         sleep 5
         if hueLocalUrlReachable "${port}"; then
            continue
         fi
      fi
      echo "[hiveCtl] Hue http://127.0.0.1:${port}/ unreachable while hue-0 is Ready; restarting port-forward" >&2
      if startHuePortForwardProcess "${namespace}"; then
         echo "[hiveCtl] Hue port-forward restarted (pid $(cat "$(huePortForwardPidFile "${namespace}")" 2>/dev/null))" >&2
      else
         echo "[hiveCtl] Warning: could not restart Hue port-forward to localhost:${port}" >&2
      fi
   done
}
function startHuePortForwardMonitor(){
   local namespace="${1:-llap}"
   local monitor_pidfile=""
   local logfile=""
   local hivectl=""
   local pid=""

   if huePortForwardDisabled || huePortForwardMonitorDisabled; then
      return 0
   fi
   if ! kubectl get svc hue -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi

   monitor_pidfile="$(huePortForwardMonitorPidFile "${namespace}")"
   if [ -f "${monitor_pidfile}" ]; then
      pid="$(cat "${monitor_pidfile}")"
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
         return 0
      fi
      rm -f "${monitor_pidfile}"
   fi

   mkdir -p "$(hiveCtlStateDir)"
   logfile="$(hiveCtlStateDir)/${namespace}-hue-portforward-monitor.log"
   hivectl="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
   nohup env HIVECTL_STATE_DIR="$(hiveCtlStateDir)" \
      HIVECTL_HUE_NAMESPACE="${namespace}" \
      HIVECTL_HUE_LOCAL_PORT="$(hueLocalPort "${namespace}")" \
      HIVECTL_HUE_PORT_FORWARD="${HIVECTL_HUE_PORT_FORWARD:-auto}" \
      HIVECTL_HUE_PORT_FORWARD_MONITOR="${HIVECTL_HUE_PORT_FORWARD_MONITOR:-1}" \
      HIVECTL_HUE_PORT_FORWARD_MONITOR_INTERVAL="${HIVECTL_HUE_PORT_FORWARD_MONITOR_INTERVAL:-60}" \
      bash "${hivectl}" __hue-portforward-monitor >>"${logfile}" 2>&1 &
   pid=$!
   echo "${pid}" > "${monitor_pidfile}"
}
# Stop background kubectl port-forward and its monitor.
function stopHuePortForward(){
   local namespace="${1:-llap}"
   local pidfile=""
   local pid=""

   stopHuePortForwardMonitor "${namespace}"
   pidfile="$(huePortForwardPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 0
   pid="$(cat "${pidfile}")"
   if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
   fi
   rm -f "${pidfile}"
}
function printHueLoginHint(){
   echo "Hue login (${1}): user admin, password: ./hiveCtl.sh get passwd ${1} hue-admin"
}
# Expose Hue on localhost after hue is up (skipped when HIVECTL_HUE_PORT_FORWARD=0).
function ensureHuePortForward(){
   local namespace="${1:-llap}"
   local port=""
   local pidfile=""
   local pid=""

   if huePortForwardDisabled; then
      stopHuePortForward "${namespace}"
      echo "Hue port-forward disabled (HIVECTL_HUE_PORT_FORWARD=${HIVECTL_HUE_PORT_FORWARD})"
      kubectl get svc hue -n "${namespace}" >/dev/null 2>&1 && printHueLoginHint "${namespace}"
      return 0
   fi

   if ! kubectl get svc hue -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi
   printHueLoginHint "${namespace}"

   port="$(hueLocalPort "${namespace}")"
   pidfile="$(huePortForwardPidFile "${namespace}")"
   mkdir -p "$(hiveCtlStateDir)"

   if hueLocalPortConflictMessage "${namespace}" "${port}" >/dev/null; then
      hueLocalPortConflictMessage "${namespace}" "${port}" >&2
      return 1
   fi

   if huePortForwardProcessAlive "${namespace}" && hueLocalUrlReachable "${port}"; then
      pid="$(cat "${pidfile}")"
      np="$(hueDefaultNodePort "${namespace}")"
      if [ -n "${np}" ]; then
         echo "Hue UI (${namespace}): http://127.0.0.1:${port}/hue/accounts/login (port-forward pid ${pid}; NodePort ${np})"
      else
         echo "Hue UI (${namespace}): http://127.0.0.1:${port}/hue/accounts/login (port-forward pid ${pid})"
      fi
      startHuePortForwardMonitor "${namespace}" || true
      return 0
   fi

   if startHuePortForwardProcess "${namespace}"; then
      pid="$(cat "${pidfile}")"
      np="$(hueDefaultNodePort "${namespace}")"
      if [ -n "${np}" ]; then
         echo "Hue UI (${namespace}): http://127.0.0.1:${port}/hue/accounts/login (hiveCtl port-forward pid ${pid}; NodePort ${np}; stops on './hiveCtl.sh stop ${namespace} hue')"
      else
         echo "Hue UI (${namespace}): http://127.0.0.1:${port}/hue/accounts/login (hiveCtl port-forward pid ${pid}; stops on './hiveCtl.sh stop ${namespace} hue')"
      fi
      startHuePortForwardMonitor "${namespace}" || true
      return 0
   fi
   echo "Warning: could not bind localhost:${port} for Hue. Try: kubectl port-forward svc/hue -n ${namespace} ${port}:8888" >&2
   startHuePortForwardMonitor "${namespace}" || true
   return 1
}
function profileHasHs2Service(){
   case "${1:-}" in
      standalone|mini|llap|secure) return 0 ;;
      *) return 1 ;;
   esac
}
function hs2LocalPortBase(){
   local namespace="${1:-}"

   if [ -n "${HIVECTL_HS2_LOCAL_PORT_BASE:-}" ]; then
      echo "${HIVECTL_HS2_LOCAL_PORT_BASE}"
      return 0
   fi
   case "${namespace}" in
      standalone) echo 11000 ;;
      mini) echo 11100 ;;
      llap) echo 11200 ;;
      secure) echo 11300 ;;
      warehouse) echo 11400 ;;
      *) echo 11000 ;;
   esac
}
function hs2LocalPort(){
   local namespace="$1"
   local which="$2"
   local base=""

   base="$(hs2LocalPortBase "${namespace}")"
   case "${which}" in
      binary|0) echo $((base + 0)) ;;
      http|1) echo $((base + 1)) ;;
      webui|2) echo $((base + 2)) ;;
      *) echo "${base}" ;;
   esac
}
function hs2DefaultNodePort(){
   local namespace="$1"
   local which="$2"
   local base=""

   case "${namespace}" in
      standalone) base=31000 ;;
      mini) base=31010 ;;
      llap) base=31020 ;;
      secure) base=31030 ;;
      warehouse) base=31040 ;;
      *) base=31000 ;;
   esac
   case "${which}" in
      binary|0) echo $((base + 0)) ;;
      http|1) echo $((base + 1)) ;;
      webui|2) echo $((base + 2)) ;;
      *) echo "${base}" ;;
   esac
}
# HS2 / LLAP web UI container ports equal their NodePorts: Hive's HttpServer picks the handler from the
# Host header port, so a NodePort that differs from the container port answers "No handler found".
function hs2WebUiPort(){
   hs2DefaultNodePort "$1" webui
}
function llapWebPort(){
   case "${1:-}" in
      secure) echo 31512 ;;
      warehouse) echo 31502 ;;
      *) echo 15002 ;;
   esac
}
function hs2PortForwardPidFile(){
   local namespace="${1:-mini}"
   echo "$(hiveCtlStateDir)/${namespace}-hs2-portforward.pid"
}
function hs2WebUiProxyPidFile(){
   local namespace="${1:-mini}"
   echo "$(hiveCtlStateDir)/${namespace}-hs2-webui-proxy.pid"
}
function hs2WebUiUpstreamPidFile(){
   local namespace="${1:-mini}"
   echo "$(hiveCtlStateDir)/${namespace}-hs2-webui-upstream-pf.pid"
}
# Loopback-only kubectl target for HS2 Web UI (the proxy rewrites Host to the container web port).
function hs2WebUiUpstreamPort(){
   case "${1:-}" in
      standalone) echo 40000 ;;
      mini) echo 40100 ;;
      llap) echo 40200 ;;
      secure) echo 40300 ;;
      *) echo 40100 ;;
   esac
}
function hs2WebUiProxyScript(){
   echo "${HIVECTL_ROOT}/scripts/hs2-webui-proxy.py"
}
function hs2PortForwardDisabled(){
   case "${HIVECTL_HS2_PORT_FORWARD:-auto}" in
      0|false|no|off|disable|disabled) return 0 ;;
      *) return 1 ;;
   esac
}
function hs2PortForwardProcessAlive(){
   local namespace="$1"
   local pidfile=""
   local pid=""

   pidfile="$(hs2PortForwardPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 1
   pid="$(cat "${pidfile}")"
   [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null
}
function hs2LocalPortConflictMessage(){
   local namespace="$1"
   local other=""
   local pidfile=""
   local p=""
   local op=""
   local ports=""
   local oports=""

   ports="$(hs2LocalPort "${namespace}" binary) $(hs2LocalPort "${namespace}" http) $(hs2LocalPort "${namespace}" webui)"
   for other in standalone mini llap secure warehouse; do
      [ "${other}" = "${namespace}" ] && continue
      pidfile="$(hs2PortForwardPidFile "${other}")"
      [ -f "${pidfile}" ] || continue
      oports="$(hs2LocalPort "${other}" binary) $(hs2LocalPort "${other}" http) $(hs2LocalPort "${other}" webui)"
      for p in ${ports}; do
         for op in ${oports}; do
            if [ "${p}" = "${op}" ]; then
               echo "HS2 port-forward for '${other}' already uses localhost:${p}; set HIVECTL_HS2_LOCAL_PORT_BASE for '${namespace}'."
               return 0
            fi
         done
      done
   done
   return 1
}
function stopHs2PortForward(){
   local namespace="${1:-mini}"
   local pidfile=""
   local pid=""

   pidfile="$(hs2WebUiProxyPidFile "${namespace}")"
   if [ -f "${pidfile}" ]; then
      pid="$(cat "${pidfile}")"
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
         kill "${pid}" 2>/dev/null || true
         wait "${pid}" 2>/dev/null || true
      fi
      rm -f "${pidfile}"
   fi
   pidfile="$(hs2WebUiUpstreamPidFile "${namespace}")"
   if [ -f "${pidfile}" ]; then
      pid="$(cat "${pidfile}")"
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
         kill "${pid}" 2>/dev/null || true
         wait "${pid}" 2>/dev/null || true
      fi
      rm -f "${pidfile}"
   fi
   pidfile="$(hs2PortForwardPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 0
   pid="$(cat "${pidfile}")"
   if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
   fi
   rm -f "${pidfile}"
}
function startHs2PortForwardProcess(){
   local namespace="$1"
   local pidfile=""
   local proxy_pidfile=""
   local pid=""
   local proxy_pid=""
   local lb=""
   local lh=""
   local lw=""
   local upstream=""
   local proxy_script=""

   lb="$(hs2LocalPort "${namespace}" binary)"
   lh="$(hs2LocalPort "${namespace}" http)"
   lw="$(hs2LocalPort "${namespace}" webui)"
   upstream="$(hs2WebUiUpstreamPort "${namespace}")"
   pidfile="$(hs2PortForwardPidFile "${namespace}")"
   proxy_pidfile="$(hs2WebUiProxyPidFile "${namespace}")"
   proxy_script="$(hs2WebUiProxyScript)"

   if hs2LocalPortConflictMessage "${namespace}" >/dev/null; then
      hs2LocalPortConflictMessage "${namespace}" >&2
      return 1
   fi

   if hs2PortForwardProcessAlive "${namespace}"; then
      stopHs2PortForward "${namespace}"
   fi

   if [ ! -f "${proxy_script}" ]; then
      echo "Missing ${proxy_script} (HS2 Web UI proxy)" >&2
      return 1
   fi

   nohup kubectl port-forward --address 127.0.0.1 "svc/hiveserver2" -n "${namespace}" \
      "${lb}:10000" "${lh}:10001" >/dev/null 2>&1 &
   pid=$!
   echo "${pid}" > "${pidfile}"
   sleep 1
   if ! kill -0 "${pid}" 2>/dev/null; then
      rm -f "${pidfile}"
      return 1
   fi
   nohup kubectl port-forward --address 127.0.0.1 "svc/hiveserver2" -n "${namespace}" \
      "${upstream}:$(hs2WebUiPort "${namespace}")" >/dev/null 2>&1 &
   pid=$!
   echo "${pid}" > "$(hs2WebUiUpstreamPidFile "${namespace}")"
   sleep 1
   if ! kill -0 "${pid}" 2>/dev/null; then
      stopHs2PortForward "${namespace}"
      return 1
   fi

   nohup python3 "${proxy_script}" --listen-port "${lw}" --upstream-port "${upstream}" --hs2-web-port "$(hs2WebUiPort "${namespace}")" >/dev/null 2>&1 &
   proxy_pid=$!
   echo "${proxy_pid}" > "${proxy_pidfile}"
   sleep 1
   kill -0 "${proxy_pid}" 2>/dev/null
}
function ensureHs2PortForward(){
   local namespace="${1:-mini}"
   local pidfile=""
   local pid=""
   local lb=""
   local lh=""
   local lw=""
   local nb=""
   local nh=""
   local nw=""

   if hs2PortForwardDisabled; then
      stopHs2PortForward "${namespace}"
      echo "HiveServer2 port-forward disabled (HIVECTL_HS2_PORT_FORWARD=${HIVECTL_HS2_PORT_FORWARD})"
      return 0
   fi

   profileHasHs2Service "${namespace}" || return 0
   if ! kubectl get svc hiveserver2 -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi

   lb="$(hs2LocalPort "${namespace}" binary)"
   lh="$(hs2LocalPort "${namespace}" http)"
   lw="$(hs2LocalPort "${namespace}" webui)"
   pidfile="$(hs2PortForwardPidFile "${namespace}")"
   mkdir -p "$(hiveCtlStateDir)"

   if hs2LocalPortConflictMessage "${namespace}" >/dev/null; then
      hs2LocalPortConflictMessage "${namespace}" >&2
      return 1
   fi

   nb="$(hs2DefaultNodePort "${namespace}" binary)"
   nh="$(hs2DefaultNodePort "${namespace}" http)"
   nw="$(hs2DefaultNodePort "${namespace}" webui)"

   if hs2PortForwardProcessAlive "${namespace}"; then
      pid="$(cat "${pidfile}")"
      echo "HiveServer2 (${namespace}): jdbc/beeline localhost:${lb} · http ${lh} · webui http://127.0.0.1:${lw}/ (pf pid ${pid}; NodePorts ${nb}/${nh}/${nw})"
      return 0
   fi

   if startHs2PortForwardProcess "${namespace}"; then
      local proxy_pid=""
      pid="$(cat "${pidfile}")"
      proxy_pid="$(cat "$(hs2WebUiProxyPidFile "${namespace}")" 2>/dev/null)"
      echo "HiveServer2 (${namespace}): jdbc/beeline localhost:${lb} · http ${lh} · webui http://127.0.0.1:${lw}/ (proxy pid ${proxy_pid:-?}; pf pid ${pid}; NodePorts ${nb}/${nh}/${nw})"
      return 0
   fi
   echo "Warning: could not bind HS2 localhost ports ${lb}/${lh}/${lw}. Try: kubectl port-forward svc/hiveserver2 -n ${namespace} ${lb}:10000 ${lh}:10001 ${lw}:$(hs2WebUiPort "${namespace}")" >&2
   return 1
}
function ensureHs2PortForwardsForActiveProfiles(){
   local ns=""

   for ns in standalone mini llap secure warehouse; do
      profileHasHs2Service "${ns}" || continue
      kubectl get namespace "${ns}" >/dev/null 2>&1 || continue
      kubectl get svc hiveserver2 -n "${ns}" >/dev/null 2>&1 || continue
      ensureHs2PortForward "${ns}" || true
   done
}
function hs2OverlayServiceStarted(){
   local namespace="$1"
   local service="$2"

   case "${namespace}" in
      standalone)
         [ "${service}" = "hive" ] && return 0
         ;;
      mini|llap|secure|warehouse)
         [ "${service}" = "hiveserver2" ] && return 0
         ;;
   esac
   return 1
}
# True when automatic schematool -initSchema -dbType hive should be skipped.
function hiveSysSchemaDisabled(){
   case "${HIVECTL_HIVE_SYS_SCHEMA:-auto}" in
      0|false|no|off|disable|disabled) return 0 ;;
      *) return 1 ;;
   esac
}
# Return 0 when schematool output means the Hive SYS schema is already present.
function hiveSysSchemaAlreadyInitialized(){
   local log="$1"

   printf '%s\n' "${log}" | grep -Eiq \
      "already initialized|database '?sys'? already exists|duplicate entry 'sys'|table 'sys\\.version' already exists"
}
# Return 0 when the Hive sys database is already recorded.
# MySQL: hive.DBS. Derby: warehouse directory, because embedded Derby stays locked by the Metastore JVM.
# Return 1 when the schema is absent or the check cannot be run (caller may still try schematool).
function hiveSysSchemaPresent(){
   local namespace="$1"
   local meta_db="$2"
   local count=""

   case "${meta_db}" in
      mysql)
         kubectl get pod mysql-0 -n "${namespace}" >/dev/null 2>&1 || return 1
         count="$(kubectl exec mysql-0 -n "${namespace}" -- \
            sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "SELECT COUNT(*) FROM hive.DBS WHERE LOWER(NAME)='"'"'sys'"'"'"' 2>/dev/null)" || return 1
         count="${count//[[:space:]]/}"
         [ -n "${count}" ] && [ "${count}" -ge 1 ]
         ;;
      derby)
         kubectl get pod hive-0 -n "${namespace}" >/dev/null 2>&1 || return 1
         kubectl exec hive-0 -n "${namespace}" -c hiveserver2 -- \
            bash -c 'test -d /opt/hive/data/warehouse/sys.db || test -d /opt/hive/data/warehouse/SYS.db'
         ;;
      *)
         return 1
         ;;
   esac
}
# Run schematool -initSchema -dbType hive on one Ready HS2 pod. Retries while ZK/Kerberos JDBC comes up.
function hiveSysSchemaInitOnPod(){
   local namespace="$1"
   local pod="$2"
   local meta_db="$3"
   local kerberos="$4"
   shift 4
   local attempt=1
   local max_attempts="${HIVECTL_HIVE_SYS_SCHEMA_ATTEMPTS:-6}"
   local delay="${HIVECTL_HIVE_SYS_SCHEMA_RETRY_SEC:-10}"
   local log=""
   local status=0
   local remote=""

   remote="$(cat <<'EOS'
set -eu
url="${BEELINE_URL:-}"
if [ -z "${url}" ]; then
  echo "BEELINE_URL is empty on this HiveServer2 pod" >&2
  exit 1
fi
cat > /tmp/hive-sys-schema-init.sh << 'EOF'
#!/bin/bash
set -eu
if [ "${HIVE_SYS_KERBEROS:-0}" = "1" ]; then
  fqdn="$(hostname -f)"
  realm="${KRB5_REALM:-SECURE.LAB}"
  [ -f /home/hive/host-service.keytab ] || { echo "missing /home/hive/host-service.keytab" >&2; exit 1; }
  kinit -kt /home/hive/host-service.keytab "hive/${fqdn}@${realm}"
fi
url="${BEELINE_URL:?BEELINE_URL is empty}"
# HS2 startup renames hive-beeline-*-standalone.jar so Jetty will not unpack it.
# The fat jar Main-Class is BeeLine, so hadoop jar must not use it as the job jar.
# HiveSchemaTool is only inside it: put it on HADOOP_CLASSPATH and let schematool
# launch via hive-cli (no Main-Class), which honors the HiveSchemaTool class name.
export USE_DEPRECATED_CLI=true
shopt -s nullglob
off_jars=("${HIVE_HOME:-/opt/hive}/lib"/hive-beeline-*-standalone.jar.off-hs2-webui)
if [ "${#off_jars[@]}" -eq 0 ]; then
  # docker/hive-ranger moves the fat jar to beeline-client at image build.
  off_jars=("${HIVE_HOME:-/opt/hive}/beeline-client"/hive-beeline-*-standalone.jar)
fi
if [ "${#off_jars[@]}" -gt 0 ]; then
  export HADOOP_CLASSPATH="${off_jars[0]}${HADOOP_CLASSPATH:+:${HADOOP_CLASSPATH}}"
fi
schematool="${HIVE_HOME:-/opt/hive}/bin/schematool"
quoted_url="$(printf '%q' "${url}")"
if command -v script >/dev/null 2>&1; then
  # kubectl exec has no pty; HiveSchemaTool still initializes JLine.
  script -q -e -c "${schematool} -initSchema -dbType hive -metaDbType ${HIVE_SYS_META_DB:?} -url ${quoted_url}" /dev/null
else
  "${schematool}" -initSchema -dbType hive -metaDbType "${HIVE_SYS_META_DB:?}" -url "${url}"
fi
EOF
chmod 755 /tmp/hive-sys-schema-init.sh
chown hive:hive /tmp/hive-sys-schema-init.sh
su -s /bin/bash hive -c "BEELINE_URL=$(printf '%q' "${url}") HIVE_HOME=$(printf '%q' "${HIVE_HOME:-/opt/hive}") HIVE_SYS_META_DB=$(printf '%q' "${HIVE_SYS_META_DB}") HIVE_SYS_KERBEROS=$(printf '%q' "${HIVE_SYS_KERBEROS:-0}") KRB5_REALM=$(printf '%q' "${KRB5_REALM:-SECURE.LAB}") /tmp/hive-sys-schema-init.sh"
EOS
)"

   while [ "${attempt}" -le "${max_attempts}" ]; do
      log="$(kubectl exec -n "${namespace}" "${pod}" "$@" -- \
         env HIVE_SYS_META_DB="${meta_db}" HIVE_SYS_KERBEROS="${kerberos}" \
         bash -c "${remote}" 2>&1)" && status=0 || status=$?
      printf '%s\n' "${log}"
      if [ "${status}" -eq 0 ]; then
         return 0
      fi
      if hiveSysSchemaAlreadyInitialized "${log}"; then
         return 0
      fi
      if hiveSysSchemaPresent "${namespace}" "${meta_db}"; then
         echo "Hive SYS schema is present in the metastore (${namespace}); treating init as done"
         return 0
      fi
      if [ "${attempt}" -ge "${max_attempts}" ]; then
         echo "Hive SYS schema init failed after ${max_attempts} attempts on ${namespace}/${pod}" >&2
         return 1
      fi
      echo "Hive SYS schema init attempt ${attempt}/${max_attempts} failed on ${namespace}/${pod}; retrying in ${delay}s (HiveServer2 JDBC may still be registering)"
      attempt=$((attempt + 1))
      sleep "${delay}"
   done
   return 1
}
# Initialize the Hive SYS schema once HiveServer2 is Ready. Idempotent when sys already exists.
function ensureHiveSysSchema(){
   local namespace="$1"
   local meta_db="mysql"
   local pod=""
   local kerberos=0
   local container_args=()

   if hiveSysSchemaDisabled; then
      echo "Hive SYS schema init disabled (HIVECTL_HIVE_SYS_SCHEMA=${HIVECTL_HIVE_SYS_SCHEMA})"
      return 0
   fi

   case "${namespace}" in
      standalone)
         meta_db="derby"
         pod="hive-0"
         container_args=(-c hiveserver2)
         ;;
      mini|llap|secure|warehouse)
         meta_db="mysql"
         pod="hiveserver2-0"
         { [ "${namespace}" = "secure" ] || [ "${namespace}" = "warehouse" ]; } && kerberos=1
         ;;
      *)
         echo "Hive SYS schema init: no handler for namespace '${namespace}'; skipping"
         return 0
         ;;
   esac

   if hiveSysSchemaPresent "${namespace}" "${meta_db}"; then
      echo "Hive SYS schema already initialized (${namespace}); skipping schematool -initSchema"
      return 0
   fi

   echo "Initializing Hive SYS schema on ${namespace}/${pod} (metaDbType=${meta_db}, JDBC URL from pod BEELINE_URL) ..."
   hiveSysSchemaInitOnPod "${namespace}" "${pod}" "${meta_db}" "${kerberos}" "${container_args[@]}"
}
function rangerPortForwardPidFile(){
   local namespace="${1:-secure}"
   echo "$(hiveCtlStateDir)/${namespace}-ranger-portforward.pid"
}
function rangerPortForwardMonitorPidFile(){
   local namespace="${1:-secure}"
   echo "$(hiveCtlStateDir)/${namespace}-ranger-portforward-monitor.pid"
}
function rangerLocalPort(){
   echo "${HIVECTL_RANGER_LOCAL_PORT:-6080}"
}
function rangerPortForwardDisabled(){
   case "${HIVECTL_RANGER_PORT_FORWARD:-auto}" in
      0|false|no|off|disable|disabled) return 0 ;;
      *) return 1 ;;
   esac
}
function rangerPortForwardMonitorDisabled(){
   case "${HIVECTL_RANGER_PORT_FORWARD_MONITOR:-1}" in
      0|false|no|off|disable|disabled) return 0 ;;
      *) return 1 ;;
   esac
}
function rangerPodRunningAndReady(){
   local namespace="${1:-secure}"
   local phase=""
   local ready=""

   phase="$(kubectl get pod ranger-0 -n "${namespace}" -o jsonpath='{.status.phase}' 2>/dev/null)" || return 1
   [ "${phase}" = "Running" ] || return 1
   ready="$(kubectl get pod ranger-0 -n "${namespace}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" || return 1
   [ "${ready}" = "True" ] || return 1
}
function rangerLocalUrlReachable(){
   local port="$1"
   local code=""

   [ -n "${port}" ] || return 1
   command -v curl >/dev/null 2>&1 || return 1
   code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/login.jsp" --connect-timeout 2 2>/dev/null || echo 000)"
   case "${code}" in
      200|301|302|303|401|403|404) return 0 ;;
      *) return 1 ;;
   esac
}
function stopRangerPortForwardMonitor(){
   local namespace="${1:-secure}"
   local pidfile=""
   local pid=""

   pidfile="$(rangerPortForwardMonitorPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 0
   pid="$(cat "${pidfile}")"
   if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
   fi
   rm -f "${pidfile}"
}
function startRangerPortForwardProcess(){
   local namespace="${1:-secure}"
   local port=""
   local pidfile=""
   local pid=""

   port="$(rangerLocalPort)"
   pidfile="$(rangerPortForwardPidFile "${namespace}")"
   mkdir -p "$(hiveCtlStateDir)"

   if [ -f "${pidfile}" ]; then
      pid="$(cat "${pidfile}")"
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
         if rangerLocalUrlReachable "${port}"; then
            return 0
         fi
         kill "${pid}" 2>/dev/null || true
         wait "${pid}" 2>/dev/null || true
      fi
      rm -f "${pidfile}"
   fi

   nohup kubectl port-forward "svc/ranger" -n "${namespace}" "${port}:6080" >/dev/null 2>&1 &
   pid=$!
   echo "${pid}" > "${pidfile}"
   sleep 1
   if kill -0 "${pid}" 2>/dev/null; then
      return 0
   fi
   rm -f "${pidfile}"
   return 1
}
function rangerPortForwardMonitorLoop(){
   local namespace="${HIVECTL_RANGER_NAMESPACE:-secure}"
   local interval=""
   local port=""

   interval="${HIVECTL_RANGER_PORT_FORWARD_MONITOR_INTERVAL:-60}"
   while true; do
      sleep "${interval}"
      if rangerPortForwardDisabled; then
         exit 0
      fi
      if rangerPortForwardMonitorDisabled; then
         exit 0
      fi
      if ! kubectl get svc ranger -n "${namespace}" >/dev/null 2>&1; then
         continue
      fi
      if ! rangerPodRunningAndReady "${namespace}"; then
         continue
      fi
      port="$(rangerLocalPort)"
      if rangerLocalUrlReachable "${port}"; then
         continue
      fi
      echo "[hiveCtl] Ranger http://127.0.0.1:${port}/login.jsp unreachable while ranger-0 is Ready; restarting port-forward" >&2
      if startRangerPortForwardProcess "${namespace}"; then
         echo "[hiveCtl] Ranger port-forward restarted (pid $(cat "$(rangerPortForwardPidFile "${namespace}")" 2>/dev/null))" >&2
      else
         echo "[hiveCtl] Warning: could not restart Ranger port-forward to localhost:${port}" >&2
      fi
   done
}
function startRangerPortForwardMonitor(){
   local namespace="${1:-secure}"
   local monitor_pidfile=""
   local logfile=""
   local hivectl=""
   local pid=""

   if rangerPortForwardDisabled || rangerPortForwardMonitorDisabled; then
      return 0
   fi
   if ! kubectl get svc ranger -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi

   monitor_pidfile="$(rangerPortForwardMonitorPidFile "${namespace}")"
   if [ -f "${monitor_pidfile}" ]; then
      pid="$(cat "${monitor_pidfile}")"
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
         return 0
      fi
      rm -f "${monitor_pidfile}"
   fi

   mkdir -p "$(hiveCtlStateDir)"
   logfile="$(hiveCtlStateDir)/${namespace}-ranger-portforward-monitor.log"
   hivectl="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
   nohup env HIVECTL_STATE_DIR="$(hiveCtlStateDir)" \
      HIVECTL_RANGER_NAMESPACE="${namespace}" \
      HIVECTL_RANGER_LOCAL_PORT="$(rangerLocalPort)" \
      HIVECTL_RANGER_PORT_FORWARD="${HIVECTL_RANGER_PORT_FORWARD:-auto}" \
      HIVECTL_RANGER_PORT_FORWARD_MONITOR="${HIVECTL_RANGER_PORT_FORWARD_MONITOR:-1}" \
      HIVECTL_RANGER_PORT_FORWARD_MONITOR_INTERVAL="${HIVECTL_RANGER_PORT_FORWARD_MONITOR_INTERVAL:-60}" \
      bash "${hivectl}" __ranger-portforward-monitor >>"${logfile}" 2>&1 &
   pid=$!
   echo "${pid}" > "${monitor_pidfile}"
}
function stopRangerPortForward(){
   local namespace="${1:-secure}"
   local pidfile=""
   local pid=""

   stopRangerPortForwardMonitor "${namespace}"
   pidfile="$(rangerPortForwardPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 0
   pid="$(cat "${pidfile}")"
   if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
   fi
   rm -f "${pidfile}"
}
function rangerAdminPasswordHint(){
   local namespace="${1:-secure}"
   echo "Ranger login user: admin   password: kubectl get secret hive-credentials -n ${namespace} -o jsonpath='{.data.ranger-admin-password}' | base64 -d; echo"
}
function ensureRangerPortForward(){
   local namespace="${1:-secure}"
   local port=""
   local pidfile=""
   local pid=""

   if rangerPortForwardDisabled; then
      stopRangerPortForward "${namespace}"
      echo "Ranger port-forward disabled (HIVECTL_RANGER_PORT_FORWARD=${HIVECTL_RANGER_PORT_FORWARD})"
      return 0
   fi

   if ! kubectl get svc ranger -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi

   port="$(rangerLocalPort)"
   pidfile="$(rangerPortForwardPidFile "${namespace}")"
   mkdir -p "$(hiveCtlStateDir)"

   if rangerLocalUrlReachable "${port}"; then
      if [ -f "${pidfile}" ]; then
         pid="$(cat "${pidfile}")"
         if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
            echo "Ranger Admin (${namespace}): http://localhost:${port}/login.jsp (port-forward pid ${pid})"
         else
            echo "Ranger Admin (${namespace}): http://localhost:${port}/login.jsp (already reachable; not starting port-forward)"
         fi
      else
         echo "Ranger Admin (${namespace}): http://localhost:${port}/login.jsp (already reachable; not starting port-forward)"
      fi
      rangerAdminPasswordHint "${namespace}"
      startRangerPortForwardMonitor "${namespace}" || true
      return 0
   fi

   if startRangerPortForwardProcess "${namespace}"; then
      pid="$(cat "${pidfile}")"
      echo "Ranger Admin (${namespace}): http://localhost:${port}/login.jsp (hiveCtl port-forward pid ${pid}; stops on './hiveCtl.sh stop ${namespace} ranger')"
      rangerAdminPasswordHint "${namespace}"
      startRangerPortForwardMonitor "${namespace}" || true
      return 0
   fi
   echo "Warning: could not bind localhost:${port} for Ranger. Try: kubectl port-forward svc/ranger -n ${namespace} ${port}:6080" >&2
   rangerAdminPasswordHint "${namespace}"
   startRangerPortForwardMonitor "${namespace}" || true
   return 1
}
function llapDaemonPortForwardPidFile(){
   local namespace="${1:-llap}"
   echo "$(hiveCtlStateDir)/${namespace}-llap-daemon-portforward.pid"
}
# Same number as the container web port so the Host header matches (see llapWebPort).
function llapDaemonLocalPort(){
   echo "${HIVECTL_LLAP_DAEMON_LOCAL_PORT:-$(llapWebPort "${1:-}")}"
}
function stopLlapDaemonPortForward(){
   local namespace="${1:-llap}"
   local pidfile=""
   local pid=""

   pidfile="$(llapDaemonPortForwardPidFile "${namespace}")"
   [ -f "${pidfile}" ] || return 0
   pid="$(cat "${pidfile}")"
   if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
   fi
   rm -f "${pidfile}"
}
# Expose llapdaemon-0 web UI on localhost:<llapWebPort> (HIVECTL_LLAP_DAEMON_PORT_FORWARD=0 to disable).
function ensureLlapDaemonPortForward(){
   local namespace="${1:-llap}"
   local port=""
   local mode=""
   local pidfile=""
   local pid=""
   local code=""

   mode="${HIVECTL_LLAP_DAEMON_PORT_FORWARD:-auto}"
   case "${mode}" in
      0|false|no|off|disable|disabled)
         echo "LLAP daemon UI port-forward disabled (HIVECTL_LLAP_DAEMON_PORT_FORWARD=${mode})"
         return 0
         ;;
   esac

   if ! kubectl get pod llapdaemon-0 -n "${namespace}" >/dev/null 2>&1; then
      return 0
   fi

   port="$(llapDaemonLocalPort "${namespace}")"
   pidfile="$(llapDaemonPortForwardPidFile "${namespace}")"
   mkdir -p "$(hiveCtlStateDir)"

   if [ -f "${pidfile}" ]; then
      pid="$(cat "${pidfile}")"
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
         echo "LLAP daemon UI (${namespace}): http://localhost:${port}/ (llapdaemon-0 port-forward pid ${pid})"
         return 0
      fi
      rm -f "${pidfile}"
   fi

   if command -v curl >/dev/null 2>&1; then
      code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/" --connect-timeout 2 2>/dev/null || echo 000)"
      case "${code}" in
         200|301|302|303|401|403|404)
            echo "LLAP daemon UI: http://localhost:${port}/ (already reachable; not starting port-forward)"
            return 0
            ;;
      esac
   fi

   if command -v lsof >/dev/null 2>&1 && lsof -iTCP:"${port}" -sTCP:LISTEN -t >/dev/null 2>&1; then
      echo "LLAP daemon UI: http://localhost:${port}/ (port ${port} in use — manual port-forward?)"
      return 0
   fi

   nohup kubectl port-forward "pod/llapdaemon-0" -n "${namespace}" "${port}:$(llapWebPort "${namespace}")" >/dev/null 2>&1 &
   pid=$!
   echo "${pid}" > "${pidfile}"
   sleep 1
   if kill -0 "${pid}" 2>/dev/null; then
      echo "LLAP daemon UI (${namespace}): http://localhost:${port}/ (llapdaemon-0; pid ${pid}; stops on './hiveCtl.sh stop ${namespace} llapdaemon' or 'stop ${namespace}')"
      return 0
   fi
   rm -f "${pidfile}"
   echo "Warning: could not bind localhost:${port} for LLAP daemon UI. Try: kubectl port-forward pod/llapdaemon-0 -n ${namespace} ${port}:$(llapWebPort "${namespace}")" >&2
   return 1
}
# Summarize node CPU arch for llap (Hive pods auto-tune hive.llap.io.enabled at bootstrap).
function llapNodeArchSummary(){
   local archs=""

   archs="$(kubectl get nodes -l node-role.kubernetes.io/llap -o jsonpath='{range .items[*]}{.status.nodeInfo.architecture}{" "}{end}' 2>/dev/null | xargs echo)"
   if [ -z "${archs}" ]; then
      archs="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.architecture}{" "}{end}' 2>/dev/null | xargs echo)"
   fi
   if [ -n "${archs}" ]; then
      echo "LLAP worker node architecture(s): ${archs} (hive.llap.io.enabled is set per pod via hadoop checknative in staging.sh)"
   fi
}
# Percent of /var used on a Kind node container (empty when unknown).
function kindNodeVarUsePercent(){
   local node="$1"

   docker exec "${node}" df -P /var 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}'
}
function pruneKindNodeImages(){
   local node="$1"

   docker exec "${node}" crictl rmi --prune 2>/dev/null
}
# Kind cluster name for "kind load" (Docker Desktop cluster is often "desktop", not "kind").
function kindClusterName(){
   local name="${HIVECTL_KIND_CLUSTER_NAME:-${KIND_CLUSTER:-}}"
   local node=""
   local clusters=""

   if [ -n "${name}" ]; then
      printf '%s\n' "${name}"
      return 0
   fi
   if command -v kind >/dev/null 2>&1; then
      clusters="$(kind get clusters 2>/dev/null || true)"
      if [ "$(printf '%s\n' "${clusters}" | sed '/^$/d' | wc -l | tr -d ' ')" = "1" ]; then
         printf '%s\n' "${clusters}" | sed '/^$/d' | head -1
         return 0
      fi
   fi
   node="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)" || return 1
   case "${node}" in
      *-control-plane)
         printf '%s\n' "${node%-control-plane}"
         return 0
         ;;
   esac
   return 1
}
# Copy a locally built image into every Kind node (avoids docker.io pull for custom tags).
function ensureKindLocalImage(){
   local image="$1"
   local cluster=""

   case "${HIVECTL_KIND_LOAD:-1}" in
      0|false|no|off|disable|disabled) return 0 ;;
   esac
   command -v docker >/dev/null 2>&1 || return 0
   command -v kind >/dev/null 2>&1 || return 0
   if ! docker image inspect "${image}" >/dev/null 2>&1; then
      echo "hiveCtl: local Docker image not found: ${image}" >&2
      echo "hiveCtl: build it first, or push it to a registry the cluster can pull from." >&2
      return 1
   fi
   cluster="$(kindClusterName)" || {
      echo "hiveCtl: skip kind load for ${image} (Kind cluster name unknown; set HIVECTL_KIND_CLUSTER_NAME)" >&2
      return 0
   }
   echo "hiveCtl: kind load docker-image ${image} --name ${cluster}"
   kind load docker-image "${image}" --name "${cluster}" || return 1
}
# LLAP daemons schedule onto nodes labeled node-role.kubernetes.io/llap (EC2/Cloudera: label worker nodes first).
# Warn (do not block) when no labeled node exists, so a missing label is visible instead of silently Pending.
function warnIfNoLlapNodes(){
   local count=""
   count="$(kubectl get nodes -l node-role.kubernetes.io/llap --no-headers 2>/dev/null | wc -l | tr -d ' ')"
   if [ "${count:-0}" = "0" ]; then
      # Label every non-control-plane node as an LLAP worker so llapdaemon pods can schedule.
      echo "No node labeled node-role.kubernetes.io/llap; labeling worker nodes."
      kubectl get nodes --no-headers 2>/dev/null \
         | awk '$3 !~ /control-plane/ {print $1}' \
         | while read -r node; do
              kubectl label node "${node}" node-role.kubernetes.io/llap= --overwrite >/dev/null 2>&1 \
                 && echo "  labeled ${node}"
           done
   fi
}
# Warehouse Cassandra image (4.1.12 + Instaclustr Kerberos authenticator); built from docker/cassandra-kerberos.
function ensureWarehouseCassandraKindImage(){
   ensureKindLocalImage "${HIVE_CASSANDRA_IMAGE:-hive-on-k8s/cassandra-kerberos:4.1.12}"
}
function reportKindNodeDisk(){
   local node="$1"
   local use=""

   use="$(kindNodeVarUsePercent "${node}")"
   [ -n "${use}" ] || return 1
   echo "${node} /var ${use}% used"
}
# Download the standalone kustomize CLI into HIVECTL_BIN_DIR when it is not on PATH.
function installLocalKustomize(){
   local bin="${HIVECTL_BIN_DIR}/kustomize"
   local version="${HIVECTL_KUSTOMIZE_VERSION:-}"
   local install_args=()

   mkdir -p "${HIVECTL_BIN_DIR}" || return 1
   if [ -x "${bin}" ]; then
      return 0
   fi
   case "${HIVECTL_KUSTOMIZE_INSTALL:-1}" in
      0|false|no|off|disable|disabled)
         echo "hiveCtl: kustomize is not on PATH and HIVECTL_KUSTOMIZE_INSTALL=0" >&2
         return 1
         ;;
   esac
   if ! command -v curl >/dev/null 2>&1; then
      echo "hiveCtl: curl is required to download kustomize into ${HIVECTL_BIN_DIR}" >&2
      return 1
   fi
   echo "hiveCtl: kustomize not found — installing into ${HIVECTL_BIN_DIR} ..."
   if [ -n "${version}" ]; then
      install_args=( "${version}" "${HIVECTL_BIN_DIR}" )
   else
      install_args=( "${HIVECTL_BIN_DIR}" )
   fi
   curl -sL "${HIVECTL_KUSTOMIZE_INSTALL_URL}" | bash -s -- "${install_args[@]}" || return 1
   chmod +x "${bin}" 2>/dev/null || true
   if [ ! -x "${bin}" ]; then
      echo "hiveCtl: kustomize install did not create executable ${bin}" >&2
      return 1
   fi
   echo "hiveCtl: kustomize ready ($("${bin}" version -s 2>/dev/null || "${bin}" version 2>/dev/null | head -1))"
}
# Require kubectl and the standalone kustomize CLI before building overlays.
function requireHostDeployTools(){
   if ! command -v kubectl >/dev/null 2>&1; then
      echo "hiveCtl: kubectl is not on PATH (required)" >&2
      return 1
   fi
   if command -v kustomize >/dev/null 2>&1; then
      return 0
   fi
   installLocalKustomize || return 1
   command -v kustomize >/dev/null 2>&1
}
function requireHostDeployToolsOnce(){
   [ "${HIVECTL_HOST_TOOLS_CHECKED:-0}" = "1" ] && return 0
   HIVECTL_HOST_TOOLS_CHECKED=1
   requireHostDeployTools
}
# Network block-storage CSI provisioners whose volumes reattach to any node (in the same zone) and can grow.
HIVECTL_BLOCK_PROVISIONERS="ebs.csi.aws.com pd.csi.storage.gke.io disk.csi.azure.com cinder.csi.openstack.org csi.vsphere.vmware.com driver.longhorn.io rbd.csi.ceph.com"
# Print the provisioner and parameters (JSON) of the cluster's network block-storage class, preferring the
# default class; nothing when the cluster has none.
function clusterBlockStorageClass(){
   kubectl get storageclass -o json 2>/dev/null | python3 -c 'import json, sys
known = sys.argv[1].split()
items = [i for i in json.load(sys.stdin)["items"] if i.get("provisioner") in known]
items.sort(key=lambda i: i["metadata"].get("annotations", {}).get("storageclass.kubernetes.io/is-default-class") != "true")
if items:
    print(items[0]["provisioner"])
    print(json.dumps(items[0].get("parameters", {})))' "${HIVECTL_BLOCK_PROVISIONERS}"
}
# Create the lab StorageClass. Every PVC in the repo uses it, so its backend is chosen here, per cluster:
# network block storage when the cluster has it (HIVECTL_STORAGE_BACKEND=block), else the Rancher local-path
# provisioner (local). Always Retain; block storage also allows growing volumes (hiveCtl grow).
function applyHiveStorageClass(){
   local sc="${HIVE_STORAGE_CLASS_NAME}"
   local backend="${HIVECTL_STORAGE_BACKEND:-auto}"
   local block=""
   local provisioner=""
   local parameters=""

   if [ "${backend}" != "local" ]; then
      block="$(clusterBlockStorageClass)"
   fi
   if [ -n "${block}" ]; then
      provisioner="$(printf '%s\n' "${block}" | sed -n 1p)"
      parameters="$(printf '%s\n' "${block}" | sed -n 2p)"
      echo "hiveCtl: creating StorageClass '${sc}' on ${provisioner} (Retain, expandable)"
      kubectl apply -f - <<EOF
{"apiVersion": "storage.k8s.io/v1", "kind": "StorageClass", "metadata": {"name": "${sc}"},
 "provisioner": "${provisioner}", "parameters": ${parameters:-null},
 "reclaimPolicy": "Retain", "allowVolumeExpansion": true, "volumeBindingMode": "WaitForFirstConsumer"}
EOF
      return
   fi
   if [ "${backend}" = "block" ]; then
      echo "hiveCtl: HIVECTL_STORAGE_BACKEND=block but the cluster has no network block-storage class" >&2
      return 1
   fi
   if ! kubectl get deployment local-path-provisioner -n local-path-storage >/dev/null 2>&1; then
      echo "hiveCtl: installing local-path-provisioner ..."
      kubectl apply -f "${HIVECTL_LOCAL_PATH_STORAGE_URL}" || return 1
   fi
   kubectl rollout status deployment/local-path-provisioner -n local-path-storage --timeout=180s >/dev/null || {
      echo "hiveCtl: local-path-provisioner deployment did not become ready" >&2
      return 1
   }
   echo "hiveCtl: creating StorageClass '${sc}' on rancher.io/local-path (Retain; sizes are not enforced)"
   kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${sc}
provisioner: rancher.io/local-path
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Retain
EOF
}
# Ensure the lab StorageClass exists with reclaimPolicy Retain (any provisioner).
function ensureHiveStorageClass(){
   local sc="${HIVE_STORAGE_CLASS_NAME}"
   local reclaim=""

   case "${HIVECTL_STORAGE_CHECK:-1}" in
      0|false|no|off|disable|disabled) return 0 ;;
   esac

   if ! kubectl get storageclass >/dev/null 2>&1; then
      echo "hiveCtl: kubectl cluster not reachable (cannot verify StorageClass ${sc})" >&2
      return 1
   fi
   if ! kubectl get storageclass "${sc}" >/dev/null 2>&1; then
      applyHiveStorageClass || return 1
   fi
   reclaim="$(kubectl get storageclass "${sc}" -o jsonpath='{.reclaimPolicy}' 2>/dev/null)"
   if [ "${reclaim}" != "Retain" ]; then
      echo "hiveCtl: StorageClass '${sc}' has reclaimPolicy '${reclaim}'; the lab requires Retain (delete the class, then retry)" >&2
      return 1
   fi
}
# Grow a PVC (block-storage classes with allowVolumeExpansion). local-path ignores sizes, so there it only
# relabels the request.
function growVolume(){
   local namespace="$1"
   local pvc="$2"
   local size="$3"
   local sc=""

   if [ -z "${namespace}" ] || [ -z "${pvc}" ] || [ -z "${size}" ]; then
      echo "Usage: hiveCtl grow <namespace> <pvc> <size>   (e.g. hiveCtl grow warehouse oracle-data-oracle-0 30Gi)" >&2
      return 1
   fi
   sc="$(kubectl get pvc "${pvc}" -n "${namespace}" -o jsonpath='{.spec.storageClassName}')" || return 1
   if [ "$(kubectl get storageclass "${sc}" -o jsonpath='{.provisioner}' 2>/dev/null)" = "rancher.io/local-path" ]; then
      echo "hiveCtl: ${pvc} is on local-path (${sc}); sizes are not enforced there, nothing to grow" >&2
      return 1
   fi
   if [ "$(kubectl get storageclass "${sc}" -o jsonpath='{.allowVolumeExpansion}' 2>/dev/null)" != "true" ]; then
      echo "hiveCtl: StorageClass '${sc}' does not allow volume expansion" >&2
      return 1
   fi
   kubectl patch pvc "${pvc}" -n "${namespace}" -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"${size}\"}}}}" || return 1
   echo "hiveCtl: requested ${size} for ${namespace}/${pvc}; the filesystem grows online within a minute or two"
}
function ensureHiveStorageClassOnce(){
   [ "${HIVECTL_STORAGE_CHECKED:-0}" = "1" ] && return 0
   HIVECTL_STORAGE_CHECKED=1
   ensureHiveStorageClass
}
# Prune unused containerd images on Kind nodes when /var is nearly full (avoids ImagePullBackOff).
function ensureClusterDiskSpace(){
   local max_use=""
   local node=""
   local use=""
   local use_after=""

   case "${HIVECTL_DISK_CHECK:-1}" in
      0|false|no|off|disable|disabled) return 0 ;;
   esac
   command -v docker >/dev/null 2>&1 || return 0
   kubectl get nodes >/dev/null 2>&1 || return 0

   max_use="${HIVECTL_DISK_MAX_USE_PERCENT:-90}"

   while read -r node; do
      [ -n "${node}" ] || continue
      docker inspect "${node}" >/dev/null 2>&1 || continue
      use="$(kindNodeVarUsePercent "${node}")"
      [ -n "${use}" ] || continue
      if [ "${use}" -lt "${max_use}" ]; then
         continue
      fi
      echo "hiveCtl: ${node} /var is ${use}% full (threshold ${max_use}%) — pruning unused container images ..."
      pruneKindNodeImages "${node}"
      use_after="$(kindNodeVarUsePercent "${node}")"
      if [ -n "${use_after}" ]; then
         echo "hiveCtl: ${node} /var now ${use_after}% used"
      fi
      if [ -n "${use_after}" ] && [ "${use_after}" -ge 98 ]; then
         echo "Warning: ${node} still critically full (${use_after}%). Try: ./hiveCtl.sh disk   or increase Docker Desktop disk." >&2
      fi
   done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
}
function ensureClusterDiskSpaceOnce(){
   [ "${HIVECTL_DISK_CHECKED:-0}" = "1" ] && return 0
   HIVECTL_DISK_CHECKED=1
   ensureClusterDiskSpace
}
function ensureDeployPrerequisitesOnce(){
   requireHostDeployToolsOnce || return 1
   ensureClusterDiskSpaceOnce
   ensureHiveStorageClassOnce || return 1
}
# Delete every synced query log on HDFS (/user/hive/logs) and the local caches that would upload them again.
function pruneHdfsQueryLogs(){
   local namespace=""
   local pod=""
   local hive_pod=""

   for namespace in llap secure mini; do
      kubectl get namespace "${namespace}" >/dev/null 2>&1 || continue
      pod="$(hdfsBackupPod "${namespace}")"
      if ! kubectl get pod "${pod}" -n "${namespace}" >/dev/null 2>&1; then
         echo "hiveCtl: ${namespace} has no ${pod}; skipping HDFS log prune"
         continue
      fi
      echo "hiveCtl: deleting /user/hive/logs in ${namespace} ..."
      if [ "${namespace}" = "secure" ]; then
         kubectl exec "${pod}" -n "${namespace}" -- bash -lc '
            realm="${KRB5_REALM:-SECURE.LAB}"
            host="$(hostname -f)"
            sudo -u hadoop kinit -kt /home/hadoop/host-service.keytab "hdfs/${host}@${realm}" || exit 1
            err="$(hdfs dfs -test -e /user/hive/logs 2>&1)" || {
               if printf "%s" "${err}" | grep -q "Connection refused\\|Could not connect\\|StandbyException"; then
                  printf "%s\n" "${err}" >&2
                  exit 1
               fi
               echo "no /user/hive/logs"
               exit 0
            }
            hdfs dfs -rm -r -skipTrash /user/hive/logs
         ' || echo "hiveCtl: HDFS log prune failed in ${namespace}" >&2
      else
         kubectl exec "${pod}" -n "${namespace}" -- bash -lc '
            err="$(hdfs dfs -test -e /user/hive/logs 2>&1)" || {
               if printf "%s" "${err}" | grep -q "Connection refused\\|Could not connect\\|StandbyException"; then
                  printf "%s\n" "${err}" >&2
                  exit 1
               fi
               echo "no /user/hive/logs"
               exit 0
            }
            hdfs dfs -rm -r -skipTrash /user/hive/logs
         ' || echo "hiveCtl: HDFS log prune failed in ${namespace}" >&2
      fi
      while read -r hive_pod; do
         [ -n "${hive_pod}" ] || continue
         kubectl exec "${hive_pod}" -n "${namespace}" -- bash -lc 'rm -rf /opt/hive/log/tez /opt/hive/log/llap' >/dev/null 2>&1 || true
      done < <(kubectl get pods -n "${namespace}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -E '^(hiveserver2-|llapdaemon-|hivemetastore-)' || true)
   done
}
function showClusterDisk(){
   local node=""
   local any=0

   command -v docker >/dev/null 2>&1 || { echo "docker not available"; return 1; }
   kubectl get nodes >/dev/null 2>&1 || { echo "kubectl cluster not reachable"; return 1; }
   echo "hiveCtl: Kind node disk before HDFS log prune"
   while read -r node; do
      [ -n "${node}" ] || continue
      docker inspect "${node}" >/dev/null 2>&1 || continue
      reportKindNodeDisk "${node}" && any=1
   done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
   [ "${any}" -eq 1 ] || echo "No Kind node containers matched cluster node names"
   pruneHdfsQueryLogs
   echo "hiveCtl: Kind node disk after HDFS log prune"
   any=0
   while read -r node; do
      [ -n "${node}" ] || continue
      docker inspect "${node}" >/dev/null 2>&1 || continue
      reportKindNodeDisk "${node}" && any=1
   done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
   ensureClusterDiskSpace
}
# Start all components in dependency order.
function startStack(){
   local namespace="$1"
   local component=""
   local components=()

   ensureDeployPrerequisitesOnce || return 1

   case "${namespace}" in
      standalone)
         ensureHueSecrets "${namespace}" || return 1
         ensureAdminSecrets "${namespace}" || return 1
         components=(mysql hive hue lab-health)
         ;;
      mini)
         ensureHueSecrets "${namespace}" || return 1
         ensureAdminSecrets "${namespace}" || return 1
         components=(hadoop mysql hivemetastore hiveserver2 hue lab-health)
         ;;
      llap)
         ensureHueSecrets "${namespace}" || return 1
         ensureAdminSecrets "${namespace}" || return 1
         llapNodeArchSummary
         components=(hadoop mysql zookeeper hivemetastore llapdaemon hiveserver2 hue lab-health)
         ;;
      secure)
         ensureKrb5Secrets "${namespace}" || return 1
         ensureHueSecrets "${namespace}" || return 1
         ensureAdminSecrets "${namespace}" || return 1
         llapNodeArchSummary
         components=(krb5kdc hadoop-namenode mysql)
         if [ "${HIVECTL_SECURE_RANGER:-1}" = "1" ]; then
            components+=(ranger)
         fi
         components+=(zookeeper hivemetastore llapdaemon hiveserver2 impala spark hue lab-health)
         ;;
      warehouse)
         # Startup order: KDC -> ZooKeeper/Hadoop -> Cassandra ring + trino DC -> MySQL/Postgres/Oracle -> Ranger -> HMS -> LLAP -> HS2 -> Impala -> Trino -> Doris -> Spark -> Hue
         ensureKrb5Secrets "${namespace}" || return 1
         ensureHueSecrets "${namespace}" || return 1
         ensureAdminSecrets "${namespace}" || return 1
         components=(krb5kdc zookeeper hadoop-namenode cassandra cassandra-trino mysql postgres oracle)
         if [ "${HIVECTL_WAREHOUSE_RANGER:-1}" = "1" ]; then
            components+=(ranger)
         fi
         components+=(hivemetastore llapdaemon hiveserver2 impala trino)
         if [ "${HIVECTL_WAREHOUSE_DORIS:-1}" = "1" ]; then
            components+=(doris)
         fi
         components+=(spark hue lab-health)
         ;;
      *)
         components=(hadoop mysql hivemetastore hiveserver2)
         ;;
   esac

   for component in "${components[@]}"; do
      startOverlay "${namespace}_${component}" || return 1
   done
   ensureProfileUiPortForwards "${namespace}" >/dev/null || true
}
# Refresh Hue port-forwards for every profile that still has hue-0 (avoids stale single-port 8888).
function ensureHuePortForwardsForActiveProfiles(){
   local ns=""

   for ns in standalone mini llap secure warehouse; do
      profileHasHue "${ns}" || continue
      kubectl get namespace "${ns}" >/dev/null 2>&1 || continue
      kubectl get svc hue -n "${ns}" >/dev/null 2>&1 || continue
      ensureHuePortForward "${ns}" || true
   done
}
# Start or refresh localhost port-forwards for Hue / Ranger after full stack or restore.
function ensureProfileUiPortForwards(){
   local namespace="$1"

   if [ "${namespace}" = "secure" ]; then
      if kubectl get svc ranger -n "${namespace}" >/dev/null 2>&1; then
         ensureRangerPortForward "${namespace}" || true
      fi
   fi
   ensureHuePortForwardsForActiveProfiles
   ensureHs2PortForwardsForActiveProfiles
}
# Stop all components in reverse dependency order.
function stopStack(){
   local namespace="$1"
   local component=""
   local components=()

   requireNamespace "${namespace}" || return 1

   case "${namespace}" in
      standalone)
         components=(lab-health hue hive mysql)
         ;;
      mini)
         components=(lab-health hue hiveserver2 hivemetastore mysql hadoop)
         ;;
      llap)
         components=(lab-health hue hiveserver2 llapdaemon hivemetastore zookeeper mysql hadoop)
         ;;
      secure)
         components=(lab-health hue spark impala hiveserver2 llapdaemon hivemetastore zookeeper)
         overlayActive "secure_ranger"
         if [ $? -eq 0 ]; then
            components+=(ranger)
         fi
         components+=(mysql hadoop-namenode krb5kdc)
         ;;
      warehouse)
         # Reverse of startStack: Hue -> Spark -> Doris -> Trino -> Impala -> HS2 -> LLAP -> HMS -> Ranger -> Oracle/Postgres/MySQL -> Cassandra -> Hadoop/ZK -> KDC
         components=(lab-health hue spark)
         if overlayActive "warehouse_doris"; then
            components+=(doris)
         fi
         components+=(trino impala hiveserver2 llapdaemon hivemetastore)
         overlayActive "warehouse_ranger"
         if [ $? -eq 0 ]; then
            components+=(ranger)
         fi
         components+=(oracle postgres mysql cassandra-trino cassandra hadoop-namenode zookeeper krb5kdc)
         ;;
      *)
         components=(hiveserver2 hivemetastore mysql hadoop)
         ;;
   esac

   for component in "${components[@]}"; do
      stopOverlay "${namespace}_${component}" || return 1
   done
}
# Ensure a required component is active and Ready.
function ensureOverlayReady(){
   local namespace="$1"
   local service="$2"
   local target="${namespace}_${service}"

   overlayActive "${target}"
   case $? in
      0) waitForReady "${namespace}" "${service}" ;;
      1)
         echo "Overlay: ${target} must be active"
         return 1
         ;;
      *) return 1 ;;
   esac
}
# Stop Hive writer services and report which ones were stopped.
function stopHiveWriters(){
   local namespace="$1"
   local stopped_hms_var="$2"
   local stopped_hs2_var="$3"
   local hms_was_stopped=0
   local hs2_was_stopped=0

   overlayActive "${namespace}_hiveserver2"
   case $? in
      0)
         stopOverlay "${namespace}_hiveserver2" || return 1
         hs2_was_stopped=1
         ;;
      2) return 1 ;;
   esac
   overlayActive "${namespace}_hivemetastore"
   case $? in
      0)
         stopOverlay "${namespace}_hivemetastore" || return 1
         hms_was_stopped=1
         ;;
      2) return 1 ;;
   esac

   printf -v "${stopped_hms_var}" "%s" "${hms_was_stopped}"
   printf -v "${stopped_hs2_var}" "%s" "${hs2_was_stopped}"
}
# Restart Hive writer services that were stopped earlier.
function restartHiveWriters(){
   local namespace="$1"
   local stopped_hms="$2"
   local stopped_hs2="$3"
   local status=0

   if [ "${stopped_hms}" = "1" ]; then
      startOverlay "${namespace}_hivemetastore" || status=1
   fi
   if [ "${stopped_hs2}" = "1" ]; then
      startOverlay "${namespace}_hiveserver2" || status=1
   fi

   return "${status}"
}
# Create a temporary pod that mounts standalone data PVCs for offline backup/restore.
function createStandaloneDataHelper(){
   local namespace="$1"

   cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: standalone-data-helper
  namespace: ${namespace}
spec:
  serviceAccountName: hive
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: helper
      image: apache/hive:4.2.0
      command: ["/bin/bash", "-lc", "sleep infinity"]
      volumeMounts:
        - name: derby
          mountPath: /opt/hive/derby
        - name: warehouse
          mountPath: /opt/hive/data/warehouse
        - name: logs
          mountPath: /opt/hive/log
  volumes:
    - name: derby
      persistentVolumeClaim:
        claimName: pvc-derby
    - name: warehouse
      persistentVolumeClaim:
        claimName: pvc-warehouse
    - name: logs
      persistentVolumeClaim:
        claimName: pvc-logs
EOF
   kubectl wait --for=condition=Ready pod/standalone-data-helper -n "${namespace}" --timeout=180s
}
# Delete the temporary standalone data helper pod.
function deleteStandaloneDataHelper(){
   local namespace="$1"

   kubectl delete pod standalone-data-helper -n "${namespace}" --ignore-not-found --force
}
# Restore standalone Derby, warehouse, and log PVC contents.
function restoreStandaloneStack(){
   local namespace="$1"
   local backup_dir="$2"
   local was_active=0
   local names=""
   local status=0

   if [ -z "${backup_dir}" ]; then
      echo "Restore requires a backup directory"
      return 1
   fi
   if [ ! -f "${backup_dir}/standalone-hive.tgz" ]; then
      echo "Backup directory must contain standalone-hive.tgz"
      return 1
   fi

   ensureDeployPrerequisitesOnce || return 1

   restoreSecrets "${namespace}" "${backup_dir}" || return 1
   echo "Restoring standalone backup from: ${backup_dir}"

   # The data helper mounts the overlay's PVCs, which only exist once the overlay has been started
   names="$(kubectlNames pvc pvc-derby -n "${namespace}")" || return 1
   if [ -z "${names}" ]; then
      startOverlay "${namespace}_hive" || return 1
   fi
   overlayActive "${namespace}_hive"
   case $? in
      0)
         stopOverlay "${namespace}_hive" || return 1
         was_active=1
         ;;
      2) return 1 ;;
   esac

   createStandaloneDataHelper "${namespace}" || status=1
   if [ "${status}" -eq 0 ]; then
      kubectl cp "${backup_dir}/standalone-hive.tgz" "${namespace}/standalone-data-helper:/tmp/standalone-hive.tgz" || status=1
   fi
   if [ "${status}" -eq 0 ]; then
      kubectl exec standalone-data-helper -n "${namespace}" -- bash -lc '
         find /opt/hive/derby -mindepth 1 -exec rm -rf {} +
         find /opt/hive/data/warehouse -mindepth 1 -exec rm -rf {} +
         find /opt/hive/log -mindepth 1 -exec rm -rf {} +
         tar -C /opt/hive -xzf /tmp/standalone-hive.tgz
         chown -R 1000:1000 /opt/hive/derby /opt/hive/data/warehouse /opt/hive/log 2>/dev/null || true
      ' || status=1
   fi

   deleteStandaloneDataHelper "${namespace}" || status=1

   if [ "${was_active}" = "1" ]; then
      startOverlay "${namespace}_hive" || status=1
   fi

   if [ "${status}" -eq 0 ]; then
      echo "Standalone restore complete: ${backup_dir}"
   else
      echo "Standalone restore failed: ${backup_dir}"
   fi
   return "${status}"
}
# List existing backup directories for an overlay (./backups/<overlay>-YYYYMMDD-HHMMSS),
# newest first, so the user can decide whether a new backup is needed.
function listBackupsForOverlay(){
   local namespace="$1"
   local dir=""
   local found=0

   echo "Available previous backups for '${namespace}':"
   for dir in $(ls -1d ./backups/"${namespace}"-*/ 2>/dev/null | sort -r); do
      dir="${dir%/}"
      local files=""
      files="$(ls -1 "${dir}" 2>/dev/null | tr '\n' ' ')"
      echo "  - ${dir}  [${files% }]"
      found=1
   done
   if [ "${found}" -eq 0 ]; then
      echo "  (none found under ./backups/)"
   fi
   echo
}

# Destructively remove standalone data PVC/PV bindings after optional backup.
function cleanupStandaloneStack(){
   local namespace="$1"
   local answer=""
   local confirm=""
   local status=0

   requireNamespace "${namespace}" || return 1

   cat <<EOF
WARNING: cleanup will delete standalone PVCs for namespace '${namespace}'.

Typical PVCs:
  - pvc-derby
  - pvc-warehouse
  - pvc-logs
  - mysql-mysql-0 (Hue DB when Hue is enabled)

Cleanup removes every PVC in the namespace and every PV bound to it.
Block-storage (CSI) volumes are deleted with their PVs; local-path data is wiped from the nodes.

If these PVCs/PVs are cleared, standalone Derby metastore, warehouse, and logs can be lost.
EOF

   listBackupsForOverlay "${namespace}"
   read -r -p "Create a backup before cleanup? [Y/n] " answer
   case "${answer}" in
      ""|y|Y|yes|YES)
         backupStack "${namespace}" || return 1
         ;;
      n|N|no|NO)
         echo "Skipping backup."
         ;;
      *)
         echo "Invalid answer. Aborting cleanup."
         return 1
         ;;
   esac

   echo
   read -r -p "Type '${namespace}' to confirm PVC/PV cleanup: " confirm
   if [ "${confirm}" != "${namespace}" ]; then
      echo "Confirmation did not match. Aborting cleanup."
      return 1
   fi

   stopStack "${namespace}" || return 1

   deleteNamespaceStorageAndLocalPath "${namespace}" || status=1

   echo "Deleting namespace '${namespace}' ..."
   kubectl delete namespace "${namespace}" --ignore-not-found || status=1
   waitForDeleted 300 "namespace/${namespace}" || status=1

   if [ "${status}" -eq 0 ]; then
      echo "Standalone cleanup complete. Run './hiveCtl.sh start ${namespace}' to recreate the namespace and empty PVCs."
   else
      echo "Standalone cleanup finished with errors. Inspect PVC/PV state before restarting."
   fi
   return "${status}"
}
# Pod used for offline HDFS backup/restore (mini/llap vs secure NameNode).
function hdfsBackupPod(){
   case "${1:-}" in
      secure) echo "hadoop-namenode-0" ;;
      *) echo "hadoop-0" ;;
   esac
}
# Restore HDFS paths from an archive inside the HDFS admin pod.
function hdfsRestoreFromArchive(){
   local namespace="$1"
   local pod
   pod="$(hdfsBackupPod "${namespace}")"

   if [ "${namespace}" = "secure" ]; then
      # shellcheck disable=SC2016
      kubectl exec "${pod}" -n "${namespace}" -- bash -lc '
         realm="${KRB5_REALM:-SECURE.LAB}"
         host="$(hostname -f)"
         sudo -u hadoop kinit -kt /home/hadoop/host-service.keytab "hdfs/${host}@${realm}" || exit 1
         rm -rf /tmp/hdfs-restore
         mkdir -p /tmp/hdfs-restore
         tar -C /tmp/hdfs-restore -xzf /tmp/hdfs-backup.tgz
         for path in /opt /tmp /user /users /warehouse; do
            hdfs dfs -rm -r -skipTrash "${path}" >/dev/null 2>&1 || true
         done
         for path in /tmp/hdfs-restore/hdfs-backup/*; do
            hdfs dfs -put "${path}" /
         done
         hdfs dfs -mkdir -p /tmp/hive /user/hive /user/admin /warehouse/tablespace/managed/hive /warehouse/tablespace/external/hive
         hdfs dfs -chmod 777 / /tmp
         hdfs dfs -chmod -R 777 /tmp/hive
         hdfs dfs -chown -R hive:supergroup /tmp/hive /user/hive /warehouse /opt || true
         hdfs dfs -chown admin:supergroup /user/admin 2>/dev/null || true
      '
   else
      # shellcheck disable=SC2016
      kubectl exec "${pod}" -n "${namespace}" -- bash -lc '
         rm -rf /tmp/hdfs-restore
         mkdir -p /tmp/hdfs-restore
         tar -C /tmp/hdfs-restore -xzf /tmp/hdfs-backup.tgz
         for path in /opt /tmp /user /users /warehouse; do
            hdfs dfs -rm -r -skipTrash "${path}" >/dev/null 2>&1 || true
         done
         for path in /tmp/hdfs-restore/hdfs-backup/*; do
            hdfs dfs -put "${path}" /
         done
         hdfs dfs -mkdir -p /tmp/hive /user/hive /user/admin /warehouse/tablespace/managed/hive /warehouse/tablespace/external/hive
         hdfs dfs -chmod 777 / /tmp
         hdfs dfs -chmod -R 777 /tmp/hive
         hdfs dfs -chown -R hive:supergroup /tmp/hive /user/hive /warehouse /opt || true
         hdfs dfs -chown admin:supergroup /user/admin 2>/dev/null || true
      '
   fi
}
# Clusters without Kind/docker: remove the namespace's local-path dirs with a short-lived pod on each node.
function cleanupLocalPathDirsWithPods(){
   local namespace="$1"
   local base=""
   local node=""
   local pod=""

   kubectl get namespace local-path-storage >/dev/null 2>&1 || return 0
   base="$(kubectl get configmap local-path-config -n local-path-storage -o jsonpath='{.data.config\.json}' 2>/dev/null \
      | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin)["nodePathMap"][0]["paths"][0])
except Exception:
    print("/opt/local-path-provisioner")')"
   echo "Removing local-path data for namespace '${namespace}' under ${base} on every node ..."
   for node in $(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}'); do
      pod="local-path-clean-$(printf '%s' "${node}" | cksum | cut -d' ' -f1)"
      cat <<EOF | kubectl apply -f - >/dev/null || continue
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: local-path-storage
spec:
  nodeName: ${node}
  restartPolicy: Never
  automountServiceAccountToken: false
  tolerations:
    - operator: Exists
  containers:
    - name: clean
      image: $(pvcHelperImage)
      command: ["sh", "-c", "for d in /base/pvc-*_${namespace}_*; do [ -d \"\$d\" ] || continue; echo \"${node}: removed \$d (\$(du -sh \"\$d\" | cut -f1))\"; rm -rf \"\$d\"; done"]
      securityContext:
        runAsUser: 0
      volumeMounts:
        - name: base
          mountPath: /base
  volumes:
    - name: base
      hostPath:
        path: ${base}
        type: DirectoryOrCreate
EOF
   done
   for node in $(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}'); do
      pod="local-path-clean-$(printf '%s' "${node}" | cksum | cut -d' ' -f1)"
      kubectl wait --for=jsonpath='{.status.phase}'=Succeeded "pod/${pod}" -n local-path-storage --timeout=180s >/dev/null 2>&1
      kubectl logs "${pod}" -n local-path-storage 2>/dev/null | sed "s|/base/|${base}/|"
      kubectl delete pod "${pod}" -n local-path-storage --now --ignore-not-found >/dev/null
   done
}
# Delete orphaned local-path-provisioner dirs on Kind nodes (Retain PVs leave data on disk).
function cleanupLocalPathProvisionerDirs(){
   local namespace="$1"
   local node=""
   local line=""
   local path=""
   local size=""

   [ -n "${namespace}" ] || return 0
   if ! command -v docker >/dev/null 2>&1; then
      cleanupLocalPathDirsWithPods "${namespace}"
      return 0
   fi
   if ! kubectl get nodes >/dev/null 2>&1; then
      echo "kubectl cannot list nodes; skipping stale local-path-provisioner cleanup"
      return 0
   fi

   echo "Removing stale local-path-provisioner data for namespace '${namespace}' on Kind nodes ..."
   while IFS= read -r node; do
      [ -n "${node}" ] || continue
      docker inspect "${node}" >/dev/null 2>&1 || continue
      while IFS= read -r line; do
         [ -n "${line}" ] || continue
         path="${line#*|}"
         size="${line%%|*}"
         echo "  ${node}: removed ${path} (${size})"
      done < <(
         docker exec "${node}" bash -lc "
            shopt -s nullglob
            for d in /var/local-path-provisioner/pvc-*_${namespace}_*; do
               [ -d \"\${d}\" ] || continue
               sz=\$(du -sh \"\${d}\" 2>/dev/null | awk '{print \$1}')
               echo \"\${sz}|\${d}\"
               rm -rf \"\${d}\"
            done
         " 2>/dev/null || true
      )
   done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)

   return 0
}
# Typical PVC names per profile (cleanup also removes any other PVCs still in the namespace).
function stackCleanupPvcsExpected(){
   case "${1:-}" in
      secure|warehouse)
         echo "mysql-mysql-0 pvc-hdfs-nn datanode-data-hadoop-datanode-0 datanode-data-hadoop-datanode-1 datanode-data-hadoop-datanode-2 krb5kdc-data-krb5kdc-0"
         ;;
      mini|llap)
         echo "mysql-mysql-0 pvc-hdfs"
         ;;
      standalone)
         echo "pvc-derby pvc-warehouse pvc-logs"
         ;;
      *)
         echo "mysql-mysql-0 pvc-hdfs"
         ;;
   esac
}
function pvcNamesInNamespace(){
   local namespace="$1"

   kubectl get pvc -n "${namespace}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null
}
function pvNamesForNamespace(){
   local namespace="$1"

   kubectl get pv -o custom-columns=NAME:.metadata.name,NS:.spec.claimRef.namespace --no-headers 2>/dev/null \
      | awk -v ns="${namespace}" '$2 == ns { print $1 }'
}
# Delete every PVC in the namespace, every PV bound to it, and local-path dirs on Kind nodes.
function deleteNamespaceStorageAndLocalPath(){
   local namespace="$1"
   local status=0
   local pvc_list=""
   local pv_names=""
   local pv=""
   local pvc=""
   local wait_args=()

   pvc_list="$(pvcNamesInNamespace "${namespace}")"
   pv_names="$(pvNamesForNamespace "${namespace}")"

   # Retain keeps a block-storage disk (e.g. EBS) after its PV object is gone, still billed. Cleanup means
   # discard, so switch those PVs to Delete and let the CSI driver remove the disk when the PVC goes.
   local block_pvs=""
   block_pvs="$(kubectl get pv -o jsonpath='{range .items[?(@.spec.csi)]}{.metadata.name} {.spec.claimRef.namespace}{"\n"}{end}' 2>/dev/null \
      | awk -v ns="${namespace}" '$2 == ns {print $1}')"
   while IFS= read -r pv; do
      [ -n "${pv}" ] || continue
      kubectl patch pv "${pv}" -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null || status=1
      pv_names="$(printf '%s\n' "${pv_names}" | grep -vx "${pv}")"
   done <<< "${block_pvs}"

   if [ -n "${pvc_list// /}" ]; then
      echo "Deleting PVCs in namespace '${namespace}' ..."
      # shellcheck disable=SC2086
      kubectl delete pvc ${pvc_list} -n "${namespace}" --ignore-not-found || status=1
   else
      echo "No PVCs remain in namespace '${namespace}'."
   fi

   if [ -n "${pv_names}" ]; then
      echo "Deleting PV objects bound to namespace '${namespace}' ..."
      while IFS= read -r pv; do
         [ -n "${pv}" ] || continue
         kubectl delete pv "${pv}" --ignore-not-found || status=1
      done <<< "${pv_names}"
   fi

   wait_args=()
   for pvc in ${pvc_list}; do
      wait_args+=( "pvc/${pvc}" )
   done
   if [ "${#wait_args[@]}" -gt 0 ]; then
      waitForDeleted 180 "${wait_args[@]}" -n "${namespace}" || status=1
   fi

   cleanupLocalPathProvisionerDirs "${namespace}" || true
   return "${status}"
}
# Return 0 when MySQL in the namespace contains the given database.
function mysqlDatabaseExists(){
   local namespace="$1"
   local db="$2"

   kubectl exec mysql-0 -n "${namespace}" -- \
      sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "SHOW DATABASES"' 2>/dev/null \
      | grep -qx "${db}"
}
# Stop Ranger Admin during backup/restore so the policy database is quiescent (secure only).
function stopRangerIfActive(){
   local namespace="$1"
   local stopped_var="$2"
   local stopped=0

   printf -v "${stopped_var}" "0"
   [ "${namespace}" = "secure" ] || return 0
   overlayActive "secure_ranger"
   case $? in
      0)
         stopOverlay "secure_ranger" || return 1
         stopped=1
         ;;
      1|2) ;;
   esac
   printf -v "${stopped_var}" "${stopped}"
   return 0
}
# Start Ranger Admin after backup/restore when it was stopped for MySQL consistency.
function startRangerIfStopped(){
   local namespace="$1"
   local was_stopped="$2"

   [ "${was_stopped}" = "1" ] || return 0
   [ "${namespace}" = "secure" ] || return 0
   startOverlay "secure_ranger" || return 1
}
# Create ranger DB/user on mysql-0 before importing mysql-ranger.sql (fresh PVC after cleanup).
function ensureRangerMysqlForRestore(){
   local namespace="$1"
   local backup_dir="$2"
   local ranger_db_pw=""

   [ "${namespace}" = "secure" ] || return 0
   [ -f "${backup_dir}/mysql-ranger.sql" ] || return 0
   ensureSecrets "${namespace}" || return 1
   ranger_db_pw="$(kubectl get secret hive-credentials -n "${namespace}" -o jsonpath='{.data.ranger-db-password}' 2>/dev/null | base64 -d 2>/dev/null)" || true
   if [ -z "${ranger_db_pw}" ]; then
      echo "Cannot restore Ranger policies: ranger-db-password missing in hive-credentials"
      return 1
   fi
   echo "Ensuring Ranger MySQL database/user before policy restore ..."
   # shellcheck disable=SC2016
   kubectl exec mysql-0 -n "${namespace}" -- \
      env RANGER_DB_PASSWORD="${ranger_db_pw}" \
      sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" <<EOF
CREATE DATABASE IF NOT EXISTS ranger CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '\''rangeradmin'\''@'\''%'\'' IDENTIFIED WITH mysql_native_password BY '\''${RANGER_DB_PASSWORD}'\'';
ALTER USER '\''rangeradmin'\''@'\''%'\'' IDENTIFIED WITH mysql_native_password BY '\''${RANGER_DB_PASSWORD}'\'';
GRANT ALL PRIVILEGES ON ranger.* TO '\''rangeradmin'\''@'\''%'\'';
FLUSH PRIVILEGES;
EOF' || return 1
}
# Restore Ranger policies from mysql-ranger.sql when present in the backup directory.
function restoreRangerDatabase(){
   local namespace="$1"
   local backup_dir="$2"

   [ "${namespace}" = "secure" ] || return 0
   if [ ! -f "${backup_dir}/mysql-ranger.sql" ]; then
      echo "No mysql-ranger.sql in backup (Ranger policies were not included)"
      return 0
   fi
   ensureRangerMysqlForRestore "${namespace}" "${backup_dir}" || return 1
   echo "Restoring MySQL ranger database (Ranger policies and services) ..."
   # shellcheck disable=SC2016
   kubectl exec -i mysql-0 -n "${namespace}" -- \
      sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' \
      < "${backup_dir}/mysql-ranger.sql" || return 1
}
# Full-namespace backup: every Secret, the workload/Service/ConfigMap manifests, the replica count of each
# StatefulSet/Deployment, and the file contents of every bound PVC (copied while the workloads are scaled
# to zero, so databases, the KDC, Cassandra and Oracle are captured consistently).
function pvcHelperImage(){
   echo "${HIVECTL_PVC_HELPER_IMAGE:-busybox:1.36}"
}
function pvcHelperPodName(){
   echo "pvc-helper-$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
}
# Start a root pod that mounts one PVC at /data. affinity is an optional "key=value" node label the
# scheduler should prefer, so a new volume is provisioned where the original one lived.
function createPvcHelper(){
   local namespace="$1"
   local pvc="$2"
   local affinity="${3:-}"
   local pod=""
   local affinity_yaml=""

   pod="$(pvcHelperPodName "${pvc}")"
   if [ -n "${affinity}" ]; then
      affinity_yaml="  affinity:
    nodeAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100
          preference:
            matchExpressions:
              - key: ${affinity%%=*}
                operator: In
                values: [\"${affinity#*=}\"]"
   fi
   cat <<EOF | kubectl apply -f - >/dev/null || return 1
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${namespace}
  labels:
    app: pvc-helper
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
${affinity_yaml}
  containers:
    - name: helper
      image: $(pvcHelperImage)
      command: ["sh", "-c", "sleep 86400"]
      securityContext:
        runAsUser: 0
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: ${pvc}
EOF
   kubectl wait --for=condition=Ready "pod/${pod}" -n "${namespace}" --timeout=600s >/dev/null
}
function deletePvcHelper(){
   kubectl delete pod "$(pvcHelperPodName "$2")" -n "$1" --ignore-not-found --now >/dev/null
}
# Print "kind/name replicas" for every StatefulSet and Deployment in the namespace.
function namespaceWorkloads(){
   kubectl get statefulsets,deployments -n "$1" -o json \
   | python3 -c 'import json, sys
for o in json.load(sys.stdin)["items"]:
    print("%s/%s %s" % (o["kind"].lower(), o["metadata"]["name"], o["spec"].get("replicas", 1)))'
}
# Scale every workload to zero and wait until no pod still mounts a PVC.
function quiesceNamespaceWorkloads(){
   local namespace="$1"
   local workload=""
   local deadline=$((SECONDS + 900))

   for workload in $(kubectl get statefulsets,deployments -n "${namespace}" -o name); do
      kubectl scale "${workload}" -n "${namespace}" --replicas=0 >/dev/null || return 1
   done
   echo "Waiting for pods in '${namespace}' to stop ..."
   while kubectl get pods -n "${namespace}" -o json | python3 -c 'import json, sys
busy = [p for p in json.load(sys.stdin)["items"]
        if p["metadata"].get("labels", {}).get("app") != "pvc-helper"
        and p["status"].get("phase") not in ("Succeeded", "Failed")
        and any("persistentVolumeClaim" in v for v in p["spec"].get("volumes", []))]
sys.exit(0 if busy else 1)'; do
      if [ "${SECONDS}" -ge "${deadline}" ]; then
         echo "Timed out waiting for pods in '${namespace}' to stop"
         return 1
      fi
      sleep 5
   done
}
# Scale workloads listed in a "kind/name replicas" file back to their recorded count, then wait for them.
function scaleNamespaceWorkloads(){
   local namespace="$1"
   local workloads_file="$2"
   local workload=""
   local replicas=""
   local status=0

   while read -r workload replicas; do
      [ -n "${workload}" ] || continue
      kubectl get "${workload}" -n "${namespace}" >/dev/null 2>&1 || continue
      kubectl scale "${workload}" -n "${namespace}" --replicas="${replicas}" >/dev/null || status=1
   done < "${workloads_file}"
   while read -r workload replicas; do
      [ -n "${workload}" ] && [ "${replicas}" != "0" ] || continue
      kubectl get "${workload}" -n "${namespace}" >/dev/null 2>&1 || continue
      kubectl rollout status "${workload}" -n "${namespace}" --timeout=1200s || status=1
   done < "${workloads_file}"
   return "${status}"
}
# Strip cluster-assigned fields so exported objects can be re-created in a new namespace.
function portableObjectList(){
   python3 -c 'import json, sys
drop_annotations = ("kubectl.kubernetes.io/last-applied-configuration", "deployment.kubernetes.io/revision")
items = []
for o in json.load(sys.stdin)["items"]:
    m = o["metadata"]
    kind = o["kind"]
    if m.get("ownerReferences") or m.get("labels", {}).get("app") == "pvc-helper":
        continue
    if kind == "ConfigMap" and m["name"] == "kube-root-ca.crt":
        continue
    if kind == "ServiceAccount" and m["name"] == "default":
        continue
    if kind == "Secret" and o.get("type") in ("kubernetes.io/service-account-token", "helm.sh/release.v1"):
        continue
    meta = {"name": m["name"], "namespace": m["namespace"]}
    for field in ("labels", "annotations"):
        values = {k: v for k, v in m.get(field, {}).items() if k not in drop_annotations}
        if values:
            meta[field] = values
    o["metadata"] = meta
    o.pop("status", None)
    if kind == "Service":
        o["spec"].pop("clusterIPs", None)
        if o["spec"].get("clusterIP") != "None":
            o["spec"].pop("clusterIP", None)
    if kind == "ServiceAccount":
        o.pop("secrets", None)
    items.append(o)
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}, indent=1))'
}
# Print "name storageClass size accessMode nodeLabel=value" for every bound PVC in the namespace.
function namespacePvcInventory(){
   local namespace="$1"

   python3 -c 'import json, subprocess, sys
ns = sys.argv[1]
pvcs = json.loads(subprocess.check_output(["kubectl", "get", "pvc", "-n", ns, "-o", "json"]))["items"]
pvs = {p["metadata"]["name"]: p for p in json.loads(subprocess.check_output(["kubectl", "get", "pv", "-o", "json"]))["items"]}
for c in pvcs:
    if c.get("status", {}).get("phase") != "Bound":
        continue
    affinity = "-"
    terms = pvs.get(c["spec"].get("volumeName"), {}).get("spec", {}).get("nodeAffinity", {}).get("required", {}).get("nodeSelectorTerms", [])
    for term in terms:
        for expr in term.get("matchExpressions", []):
            if expr.get("operator") == "In" and expr.get("values"):
                affinity = "%s=%s" % (expr["key"], expr["values"][0])
                break
    print(c["metadata"]["name"], c["spec"].get("storageClassName") or "-",
          c["status"].get("capacity", {}).get("storage") or c["spec"]["resources"]["requests"]["storage"],
          c["spec"]["accessModes"][0], affinity)' "${namespace}"
}
function backupStack(){
   local namespace="$1"
   local backup_dir="${2:-}"
   local pvc=""
   local status=0

   if [ -z "${backup_dir}" ]; then
      backup_dir="./backups/${namespace}-$(date +%Y%m%d-%H%M%S)"
   fi

   requireNamespace "${namespace}" || return 1
   ensureDeployPrerequisitesOnce || return 1

   mkdir -p "${backup_dir}/pvc" || return 1
   chmod 700 "${backup_dir}" || return 1
   echo "Creating backup in: ${backup_dir}"

   kubectl get secrets -n "${namespace}" -o json | portableObjectList > "${backup_dir}/secrets.json" || return 1
   kubectl get statefulsets,deployments,services,configmaps,serviceaccounts,roles,rolebindings -n "${namespace}" -o json \
      | portableObjectList > "${backup_dir}/manifests.json" || return 1
   namespaceWorkloads "${namespace}" > "${backup_dir}/workloads.txt" || return 1
   activeOverlays | awk -v ns="${namespace}" -F_ '$1 == ns' | sort -u > "${backup_dir}/overlays.txt" || return 1
   namespacePvcInventory "${namespace}" > "${backup_dir}/pvcs.txt" || return 1

   quiesceNamespaceWorkloads "${namespace}" || status=1

   if [ "${status}" -eq 0 ]; then
      while read -r pvc _; do
         [ -n "${pvc}" ] || continue
         echo "Backing up PVC ${pvc} ..."
         if ! createPvcHelper "${namespace}" "${pvc}" \
            || ! kubectl exec "$(pvcHelperPodName "${pvc}")" -n "${namespace}" -- \
                 tar --numeric-owner -C /data -czf - . > "${backup_dir}/pvc/${pvc}.tgz"; then
            echo "Failed to back up PVC ${pvc}"
            status=1
         fi
         deletePvcHelper "${namespace}" "${pvc}"
         [ "${status}" -eq 0 ] || break
      done < "${backup_dir}/pvcs.txt"
   fi

   echo "Starting workloads in '${namespace}' again ..."
   scaleNamespaceWorkloads "${namespace}" "${backup_dir}/workloads.txt" || status=1
   ensureProfileUiPortForwards "${namespace}" || true

   if [ "${status}" -eq 0 ]; then
      echo "Backup complete: ${backup_dir}"
   else
      echo "Backup failed: ${backup_dir}"
   fi
   return "${status}"
}
# StorageClass for a re-created PVC: a StatefulSet volume uses its volumeClaimTemplate's class (none means
# the cluster default), other PVCs their recorded class. HIVE_STORAGE_CLASS_NAME replaces the repo default.
function pvcRestoreStorageClass(){
   python3 -c 'import json, sys
backup_dir, pvc, recorded, default_sc, override = sys.argv[1:6]
sc = recorded
for o in json.load(open(backup_dir + "/manifests.json"))["items"]:
    if o["kind"] != "StatefulSet":
        continue
    for t in o["spec"].get("volumeClaimTemplates", []):
        prefix = "%s-%s-" % (t["metadata"]["name"], o["metadata"]["name"])
        if pvc.startswith(prefix) and pvc[len(prefix):].isdigit():
            sc = t["spec"].get("storageClassName") or "-"
if sc in (default_sc, "hive-on-k8s-local-path"):
    sc = override or default_sc
print(sc)' "$1" "$2" "$3" "bigdata-storage" "${HIVE_STORAGE_CLASS_NAME:-}"
}
# Restore a full-namespace backup: Secrets, PVC contents, then the stack, every overlay and object that was
# running, and the recorded replica counts. Works on a live namespace, after cleanup, or on a new cluster.
function restoreFullStack(){
   local namespace="$1"
   local backup_dir="$2"
   local pvc=""
   local storage_class=""
   local size=""
   local access_mode=""
   local affinity=""
   local target=""
   local status=0

   ensureDeployPrerequisitesOnce || return 1
   ensureNamespace "${namespace}" || return 1
   echo "Restoring backup from: ${backup_dir}"

   quiesceNamespaceWorkloads "${namespace}" || return 1

   echo "Restoring Secrets ..."
   kubectl apply -f "${backup_dir}/secrets.json" >/dev/null || return 1

   while read -r pvc storage_class size access_mode affinity; do
      [ -n "${pvc}" ] || continue
      if [ ! -f "${backup_dir}/pvc/${pvc}.tgz" ]; then
         echo "Missing ${backup_dir}/pvc/${pvc}.tgz"
         return 1
      fi
      if ! kubectl get pvc "${pvc}" -n "${namespace}" >/dev/null 2>&1; then
         storage_class="$(pvcRestoreStorageClass "${backup_dir}" "${pvc}" "${storage_class}")"
         cat <<EOF | kubectl apply -f - >/dev/null || return 1
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc}
  namespace: ${namespace}
spec:
  accessModes: ["${access_mode}"]
$( [ "${storage_class}" != "-" ] && echo "  storageClassName: ${storage_class}" )
  resources:
    requests:
      storage: ${size}
EOF
      fi
      echo "Restoring PVC ${pvc} ..."
      [ "${affinity}" = "-" ] && affinity=""
      if ! createPvcHelper "${namespace}" "${pvc}" "${affinity}" \
         || ! kubectl exec -i "$(pvcHelperPodName "${pvc}")" -n "${namespace}" -- \
              sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} + && tar --numeric-owner -C /data -xzpf -' \
              < "${backup_dir}/pvc/${pvc}.tgz"; then
         echo "Failed to restore PVC ${pvc}"
         status=1
      fi
      deletePvcHelper "${namespace}" "${pvc}"
      [ "${status}" -eq 0 ] || return 1
   done < "${backup_dir}/pvcs.txt"

   # The backed-up manifests are what was running, including image overrides given at start time
   # (RANGER_ADMIN_IMAGE, HIVE_IMAGE_REGISTRY, ...) and objects applied outside an overlay.
   echo "Re-creating workloads, Services and ConfigMaps from the backup ..."
   kubectl apply -f "${backup_dir}/manifests.json" >/dev/null || status=1
   # Workloads that weren't running at backup time stay stopped.
   for target in $(kubectl get statefulsets,deployments -n "${namespace}" -o name); do
      grep -q "^${target/.apps/} " "${backup_dir}/workloads.txt" \
         || kubectl scale "${target}" -n "${namespace}" --replicas=0 >/dev/null || status=1
   done
   scaleNamespaceWorkloads "${namespace}" "${backup_dir}/workloads.txt" || status=1
   ensureProfileUiPortForwards "${namespace}" || true

   if [ "${status}" -eq 0 ]; then
      echo "Restore complete: ${backup_dir}"
   else
      echo "Restore failed: ${backup_dir}"
   fi
   return "${status}"
}
function restoreStack(){
   local namespace="$1"
   local backup_dir="$2"

   if [ -z "${backup_dir}" ] || [ ! -d "${backup_dir}" ]; then
      echo "Restore requires a backup directory"
      return 1
   fi
   if [ -f "${backup_dir}/pvcs.txt" ]; then
      restoreFullStack "${namespace}" "${backup_dir}"
   elif [ -f "${backup_dir}/standalone-hive.tgz" ]; then
      restoreStandaloneStack "${namespace}" "${backup_dir}"
   else
      restoreLegacyStack "${namespace}" "${backup_dir}"
   fi
}
# Restore an older backup (mysql-hive.sql + hdfs-backup.tgz, from before full-namespace backups).
function restoreLegacyStack(){
   local namespace="$1"
   local backup_dir="$2"
   local stopped_hms=0
   local stopped_hs2=0
   local stopped_ranger=0
   local started_storage=0
   local component=""
   local status=0

   if [ ! -f "${backup_dir}/mysql-hive.sql" ] || [ ! -f "${backup_dir}/hdfs-backup.tgz" ]; then
      echo "Backup directory must contain mysql-hive.sql and hdfs-backup.tgz"
      return 1
   fi

   ensureDeployPrerequisitesOnce || return 1

   restoreSecrets "${namespace}" "${backup_dir}" || return 1

   echo "Restoring backup from: ${backup_dir}"
   stopHiveWriters "${namespace}" stopped_hms stopped_hs2 || return 1
   stopRangerIfActive "${namespace}" stopped_ranger || return 1

   # Storage that isn't running is started now and the rest of the stack after the restore,
   # so on a fresh namespace the Metastore never creates an empty schema first
   local storage_components=()
   case "${namespace}" in
      secure) storage_components=(krb5kdc hadoop-namenode mysql) ;;
      *) storage_components=(hadoop mysql) ;;
   esac
   for component in "${storage_components[@]}"; do
      overlayActive "${namespace}_${component}"
      case $? in
         0)
            if [ "${component}" = "hadoop-namenode" ]; then
               waitForReady "${namespace}" "hadoop-datanode" || status=1
            fi
            waitForReady "${namespace}" "${component}" || status=1
            ;;
         1)
            startOverlay "${namespace}_${component}" || status=1
            started_storage=1
            ;;
         *) status=1 ;;
      esac
   done

   if [ "${status}" -eq 0 ]; then
      echo "Restoring MySQL metastore database ..."
      # shellcheck disable=SC2016
      kubectl exec -i mysql-0 -n "${namespace}" -- \
         sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' \
         < "${backup_dir}/mysql-hive.sql" || status=1
   fi

   if [ "${status}" -eq 0 ]; then
      restoreRangerDatabase "${namespace}" "${backup_dir}" || status=1
   fi

   if [ "${status}" -eq 0 ]; then
      echo "Restoring HDFS data ..."
      local hdfs_pod
      hdfs_pod="$(hdfsBackupPod "${namespace}")"
      kubectl cp "${backup_dir}/hdfs-backup.tgz" "${namespace}/${hdfs_pod}:/tmp/hdfs-backup.tgz" || status=1
   fi

   if [ "${status}" -eq 0 ]; then
      hdfsRestoreFromArchive "${namespace}" || status=1
   fi

   if [ "${started_storage}" = "0" ]; then
      startRangerIfStopped "${namespace}" "${stopped_ranger}" || status=1
      restartHiveWriters "${namespace}" "${stopped_hms}" "${stopped_hs2}" || status=1
   elif [ "${status}" -eq 0 ]; then
      startStack "${namespace}" || status=1
      startRangerIfStopped "${namespace}" "${stopped_ranger}" || status=1
   fi

   ensureProfileUiPortForwards "${namespace}" || true
   if [ "${status}" -eq 0 ]; then
      echo "Restore complete: ${backup_dir}"
   else
      echo "Restore failed: ${backup_dir}"
   fi
   return "${status}"
}
# Destructively remove stack data PVC/PV bindings after optional backup.
function cleanupStack(){
   local namespace="$1"
   local answer=""
   local confirm=""
   local status=0
   local expected_pvcs=""
   local actual_pvcs=""

   if [ "${namespace}" = "standalone" ]; then
      cleanupStandaloneStack "${namespace}"
      return $?
   fi

   requireNamespace "${namespace}" || return 1

   expected_pvcs="$(stackCleanupPvcsExpected "${namespace}")"
   actual_pvcs="$(pvcNamesInNamespace "${namespace}")"

   cat <<EOF
WARNING: cleanup will delete PVCs for namespace '${namespace}'.

Typical PVCs for this profile:
$(for pvc in ${expected_pvcs}; do echo "  - ${pvc}"; done)

Cleanup removes every PVC still in the namespace and every PV bound to it.
Block-storage (CSI) volumes are deleted with their PVs; local-path data is wiped from the nodes.
$(if [ -n "${actual_pvcs// /}" ] && [ "${actual_pvcs}" != "${expected_pvcs}" ]; then
     echo "PVCs currently present: ${actual_pvcs}"
   fi)

If these PVCs/PVs are cleared, Hive metastore and HDFS data can be lost.
EOF

   listBackupsForOverlay "${namespace}"
   read -r -p "Create a backup before cleanup? [Y/n] " answer
   case "${answer}" in
      ""|y|Y|yes|YES)
         backupStack "${namespace}" || return 1
         ;;
      n|N|no|NO)
         echo "Skipping backup."
         ;;
      *)
         echo "Invalid answer. Aborting cleanup."
         return 1
         ;;
   esac

   echo
   read -r -p "Type '${namespace}' to confirm PVC/PV cleanup: " confirm
   if [ "${confirm}" != "${namespace}" ]; then
      echo "Confirmation did not match. Aborting cleanup."
      return 1
   fi

   stopStack "${namespace}" || return 1

   deleteNamespaceStorageAndLocalPath "${namespace}" || status=1

   echo "Deleting namespace '${namespace}' ..."
   kubectl delete namespace "${namespace}" --ignore-not-found || status=1
   waitForDeleted 300 "namespace/${namespace}" || status=1

   if [ "${status}" -eq 0 ]; then
      echo "Cleanup complete. Run './hiveCtl.sh start ${namespace}' to recreate the namespace and empty PVCs."
   else
      echo "Cleanup finished with errors. Inspect PVC/PV state before restarting."
   fi
   return "${status}"
}

# Overlays that use hive-credentials (namespace name = overlay name).
function passwdOverlayName(){
   case "${1:-}" in
      mini|llap|secure|standalone|warehouse) echo "${1}" ;;
      *) return 1 ;;
   esac
}
# Secret data key for a passwd alias (empty if unknown).
function passwdSecretKeyForAlias(){
   case "${1:-}" in
      mysql-root) echo "mysql-root-password" ;;
      hive-mysql) echo "hive-metastore-password" ;;
      hue-mysql) echo "hue-mysql-password" ;;
      hue-admin) echo "hue-admin-password" ;;
      hue-secret-key) echo "hue-secret-key" ;;
      ranger-admin) echo "ranger-admin-password" ;;
      ranger-db) echo "ranger-db-password" ;;
      krb5-master) echo "krb5-master-password" ;;
      krb5-kadmin) echo "krb5-kadmin-password" ;;
      root) echo "root-password" ;;
      hive) echo "hive-password" ;;
      hadoop) echo "hadoop-password" ;;
      beeline) echo "beeline-password" ;;
      admin) echo "admin-password" ;;
      doris-root) echo "doris-root-password" ;;
      doris-admin) echo "doris-admin-password" ;;
      lab-health) echo "lab-health-password" ;;
      doris-user-*) echo "${1}-password" ;;
      *) return 1 ;;
   esac
}
# What a passwd alias is used for.
function passwdDescForAlias(){
   case "${1:-}" in
      mysql-root) echo "MySQL root" ;;
      hive-mysql) echo "MySQL user for the Hive metastore schema" ;;
      hue-admin) echo "Hue UI login (user admin)" ;;
      hue-mysql) echo "MySQL user for the Hue database" ;;
      hue-secret-key) echo "Hue Django secret key (not a login)" ;;
      ranger-admin) echo "Ranger UI login (user admin)" ;;
      ranger-db) echo "MySQL user rangeradmin (Ranger schema)" ;;
      krb5-master) echo "Kerberos KDC database master key" ;;
      krb5-kadmin) echo "Kerberos kadmin principal" ;;
      root) echo "Linux root in the Hadoop pods" ;;
      hive) echo "Linux/JDBC user hive" ;;
      hadoop) echo "Linux user hadoop in the Hadoop pods" ;;
      beeline) echo "Beeline JDBC login (same as hive)" ;;
      admin) echo "Linux/HDFS superuser admin (not Hue or Ranger)" ;;
      lab-health) echo "lab-health status page login (user admin)" ;;
      doris-root) echo "Doris root" ;;
      doris-admin) echo "Doris admin" ;;
      doris-user-*) echo "Doris user ${1#doris-user-}" ;;
      *) echo "-" ;;
   esac
}
# passwd aliases applicable to an overlay profile (may not exist in Secret until ensure* runs).
function passwdAliasesForOverlay(){
   local overlay="$1"
   case "${overlay}" in
      secure|warehouse)
         echo "mysql-root hive-mysql hue-admin hue-mysql hue-secret-key ranger-admin ranger-db krb5-master krb5-kadmin root hive hadoop beeline admin lab-health"
         if [ "${overlay}" = "warehouse" ]; then
            echo "doris-root doris-admin $(dorisUsers | sed 's/[^ ]*/doris-user-&/g')"
         fi
         ;;
      standalone|llap|mini)
         echo "mysql-root hive-mysql hue-admin hue-mysql hue-secret-key root hive hadoop beeline admin lab-health"
         ;;
      *)
         return 1
         ;;
   esac
}
function listPasswd(){
   local overlay="${1:-}"
   local alias=""
   local key=""
   local desc=""
   local present=""

   if [ -z "${overlay}" ]; then
      echo "Password aliases (hive-credentials Secret; namespace = overlay name):"
      echo ""
      printf "%-16s %-28s %s\n" "ALIAS" "SECRET_KEY" "DESCRIPTION"
      printf "%-16s %-28s %s\n" "-----" "----------" "-----------"
      for alias in mysql-root hive-mysql hue-admin hue-mysql hue-secret-key ranger-admin ranger-db krb5-master \
                   krb5-kadmin root hive hadoop beeline admin lab-health doris-root doris-admin; do
         printf "%-16s %-28s %s\n" "${alias}" "$(passwdSecretKeyForAlias "${alias}")" "$(passwdDescForAlias "${alias}")"
      done
      echo ""
      echo "Profiles:"
      echo "  secure, warehouse: mysql-root hive-mysql hue-admin hue-mysql hue-secret-key ranger-admin ranger-db krb5-master krb5-kadmin root hive hadoop beeline admin"
      echo "  standalone, mini, llap: mysql-root hive-mysql hue-admin hue-mysql hue-secret-key root hive hadoop beeline admin"
      echo ""
      echo "List keys present in a cluster:  hiveCtl list passwd <overlay>"
      return 0
   fi

   passwdOverlayName "${overlay}" >/dev/null || {
      echo "Unknown overlay '${overlay}' (use mini, llap, secure, standalone, or warehouse)"
      return 1
   }
   requireNamespace "${overlay}" || return 1
   if ! kubectl get secret hive-credentials -n "${overlay}" >/dev/null 2>&1; then
      echo "Secret hive-credentials not found in namespace '${overlay}' (start the overlay first)"
      return 1
   fi

   echo "Password aliases in hive-credentials (namespace ${overlay}):"
   printf "%-16s %-28s %-10s %s\n" "ALIAS" "SECRET_KEY" "IN_SECRET" "USED FOR"
   for alias in $(passwdAliasesForOverlay "${overlay}"); do
      key="$(passwdSecretKeyForAlias "${alias}")" || continue
      present="$(kubectl get secret hive-credentials -n "${overlay}" -o "jsonpath={.data.${key}}" 2>/dev/null)"
      if [ -n "${present}" ]; then
         present="yes"
      else
         present="no"
      fi
      printf "%-16s %-28s %-10s %s\n" "${alias}" "${key}" "${present}" "$(passwdDescForAlias "${alias}")"
   done
}
# After the first successful start in a namespace, print every password once for the admin to save.
# The annotation on hive-credentials marks them shown; cleanup deletes the namespace, so a redeploy prints again.
function showPasswordsOnce(){
   local overlay="$1"
   local shown=""
   local alias=""
   local key=""
   local value=""

   passwdAliasesForOverlay "${overlay}" >/dev/null 2>&1 || return 0
   kubectl get secret hive-credentials -n "${overlay}" >/dev/null 2>&1 || return 0
   shown="$(kubectl get secret hive-credentials -n "${overlay}" \
      -o jsonpath='{.metadata.annotations.hivectl/passwords-shown}' 2>/dev/null)"
   [ -n "${shown}" ] && return 0

   local rows=""
   rows="$(printf "%-16s %-28s %-34s %s\n" "ALIAS" "SECRET_KEY" "VALUE" "USED FOR"
   for alias in $(passwdAliasesForOverlay "${overlay}"); do
      key="$(passwdSecretKeyForAlias "${alias}")" || continue
      value="$(kubectl get secret hive-credentials -n "${overlay}" -o "jsonpath={.data.${key}}" 2>/dev/null | base64 -d 2>/dev/null)"
      [ -n "${value}" ] || continue
      printf "%-16s %-28s %-34s %s\n" "${alias}" "${key}" "${value}" "$(passwdDescForAlias "${alias}")"
   done)"
   echo ""
   banner "Passwords for namespace ${overlay} (shown once)" "$(maxLineWidth "${rows}")"
   printf '%s\n' "${rows}"
   echo ""
   echo "To retrieve specific passwords, use: hiveCtl.sh get passwd ${overlay} <alias>"
   echo ""
   kubectl annotate secret hive-credentials -n "${overlay}" --overwrite \
      "hivectl/passwords-shown=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null 2>&1 || true
}
function getPasswd(){
   local overlay=""
   local alias=""
   local key=""
   local value=""

   if passwdOverlayName "${1:-}" >/dev/null 2>&1; then
      overlay="${1}"
      alias="${2:-}"
   else
      overlay="${HIVECTL_PASSWD_OVERLAY:-secure}"
      alias="${1:-}"
   fi

   if [ -z "${alias}" ]; then
      echo "Usage: hiveCtl get passwd [<overlay>] <alias>   (hiveCtl list passwd for aliases)"
      return 1
   fi
   passwdOverlayName "${overlay}" >/dev/null || {
      echo "Unknown overlay '${overlay}'"
      return 1
   }
   key="$(passwdSecretKeyForAlias "${alias}")" || {
      echo "Unknown password alias '${alias}' (try: hiveCtl list passwd)"
      return 1
   }
   requireNamespace "${overlay}" || return 1
   if ! kubectl get secret hive-credentials -n "${overlay}" >/dev/null 2>&1; then
      echo "Secret hive-credentials not found in namespace '${overlay}'"
      return 1
   fi
   value="$(kubectl get secret hive-credentials -n "${overlay}" -o "jsonpath={.data.${key}}" 2>/dev/null | base64 -d 2>/dev/null)"
   if [ -z "${value}" ]; then
      echo "Key '${key}' (${alias}) is not set in hive-credentials (namespace ${overlay})"
      return 1
   fi
   printf '%s\n' "${value}"
}

# Annotate an Impala text profile (stdin): flagged lines start with "!! " and end with "<<< reason".
IMPALA_PROFILE_PY="$(cat <<'PY'
import html, re, sys

UNIT_NS = {"h": 3.6e12, "m": 6e10, "s": 1e9, "ms": 1e6, "us": 1e3, "ns": 1}

def dur_ns(text):
    parts = re.findall(r"(\d+(?:\.\d+)?)(ms|us|ns|h|m|s)", text)
    return sum(float(v) * UNIT_NS[u] for v, u in parts) if parts else None

def count(text):
    m = re.match(r"^([\d.]+)([KMB]?)$", text.strip())
    return float(m.group(1)) * {"": 1, "K": 1e3, "M": 1e6, "B": 1e9}[m.group(2)] if m else None

in_summary = False
for line in html.unescape(sys.stdin.read()).splitlines():
    s = line.strip()
    why = None
    if s.startswith("Query Status:") and s != "Query Status: OK":
        why = "query did not succeed"
    elif s.startswith("WARNING:"):
        why = "planner warning"
    elif s.startswith("Tables Missing Stats:"):
        why = "planner has no stats: COMPUTE STATS " + s.split(":", 1)[1].split(",")[0].strip()
    elif s.startswith("Tables With Corrupt Table Stats:"):
        why = "corrupt table stats: run COMPUTE STATS again"
    elif s.startswith("Errors:") and s != "Errors:":
        why = "query errors"
    elif s.startswith("Admission result:") and "Admitted immediately" not in s:
        why = "query was queued by admission control"
    m = re.match(r"- (ScratchBytesWritten|SpilledPartitions|SpilledRuns): (.+)$", s)
    if m and not re.match(r"^0(\.0+)?( B)?( \(0\))?$", m.group(2)):
        why = "spilled to disk (operator memory limit too low)"
    m = re.match(r"- Completed admission: \S+ \((\S+)\)", s)
    if m and (dur_ns(m.group(1)) or 0) > 1e9:
        why = "waited %s in the admission queue" % m.group(1)
    if s.startswith("ExecSummary:"):
        in_summary = True
    elif in_summary:
        if not s or not (re.match(r"^[A-Z0-9]+:", s) or s.startswith("Operator") or set(s) == {"-"}):
            in_summary = False
        elif re.match(r"^[A-Z0-9]+:", s):
            # Operator, #Hosts, #Inst, Avg Time, Max Time, #Rows, Est. #Rows, Peak Mem, Est. Peak Mem, Detail
            cols = re.split(r"\s{2,}", s)
            notes = []
            if len(cols) >= 5:
                avg, top = dur_ns(cols[3]), dur_ns(cols[4])
                if avg and top and top >= 1e9 and top > 5 * avg:
                    notes.append("skew: max time %.0fx the average" % (top / avg))
            if len(cols) >= 7:
                rows, est = count(cols[5]), count(cols[6])
                if rows and est and max(rows, est) >= 1e4 and max(rows / est, est / rows) > 10:
                    notes.append("row estimate off %.0fx (stale or missing stats)" % max(rows / est, est / rows))
            if notes:
                why = ", ".join(notes)
    print("!! " + line + "   <<< " + why if why else "   " + line)
PY
)"

# Render Trino's /v1/query/<id> JSON (stdin): summary, SQL, failure, stages, tasks, operators.
TRINO_QUERY_PY="$(cat <<'PY'
import json, re, statistics, sys

q = json.load(sys.stdin)
qs = q.get("queryStats", {})
sess = q.get("session", {})

def ms(v):
    m = re.match(r"^([\d.]+)(ns|us|ms|s|m|h|d)$", str(v or ""))
    return float(m.group(1)) * {"ns": 1e-6, "us": 1e-3, "ms": 1, "s": 1e3, "m": 6e4, "h": 3.6e6, "d": 8.64e7}[m.group(2)] if m else 0.0

def nbytes(v):
    m = re.match(r"^([\d.]+)(B|kB|MB|GB|TB|PB)$", str(v or ""))
    return float(m.group(1)) * {"B": 1, "kB": 1024, "MB": 1024**2, "GB": 1024**3, "TB": 1024**4, "PB": 1024**5}[m.group(2)] if m else 0.0

def human(n):
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return ("%.0f %s" if unit == "B" else "%.2f %s") % (n, unit)
        n /= 1024.0

def out(text, why=None):
    print("!! " + text + "   <<< " + why if why else "   " + text)

def section(title):
    print("")
    print("--- %s ---" % title)

state = q.get("state", "?")
section("summary")
out("state:          %s" % state, None if state == "FINISHED" else "query did not finish successfully")
out("user:           %s   source: %s" % (sess.get("user"), sess.get("source") or sess.get("userAgent")))
out("catalog/schema: %s.%s   query type: %s   retry policy: %s" % (sess.get("catalog") or "-", sess.get("schema") or "-", q.get("queryType"), q.get("retryPolicy")))
out("resource group: %s" % ".".join(q.get("resourceGroupId") or []))
out("created:        %s   execution start: %s   end: %s" % (qs.get("createTime"), qs.get("executionStartTime"), qs.get("endTime")))
for key, label, limit, why in (
        ("elapsedTime", "elapsed", None, None),
        ("queuedTime", "queued", 1000, "waited in the resource group queue"),
        ("resourceWaitingTime", "waiting for resources", 1000, "waited for workers/resources before starting"),
        ("dispatchingTime", "dispatching", None, None),
        ("analysisTime", "analysis", None, None),
        ("planningTime", "planning", None, None),
        ("executionTime", "execution", None, None),
        ("totalCpuTime", "total CPU", None, None),
        ("totalScheduledTime", "total scheduled", None, None),
        ("totalBlockedTime", "total blocked", None, None)):
    v = qs.get(key)
    out("%-15s %s" % (label + ":", v), why if limit and ms(v) > limit else None)
out("memory:         peak user %s   peak total %s   peak per task %s" % (
    human(nbytes(qs.get("peakUserMemoryReservation"))), human(nbytes(qs.get("peakTotalMemoryReservation"))), human(nbytes(qs.get("peakTaskTotalMemory")))))
out("input:          %s rows, %s physical (%s processed)" % (
    qs.get("processedInputPositions"), human(nbytes(qs.get("physicalInputDataSize"))), human(nbytes(qs.get("processedInputDataSize")))))
out("output:         %s rows, %s   written: %s rows, %s" % (
    qs.get("outputPositions"), human(nbytes(qs.get("outputDataSize"))), qs.get("writtenPositions"), human(nbytes(qs.get("physicalWrittenDataSize")))))
spilled = nbytes(qs.get("spilledDataSize"))
out("spilled:        %s" % human(spilled), "spilled to disk (query.max-memory-per-node too low for this query)" if spilled else None)
failed = qs.get("failedTasks") or 0
out("tasks:          %s total, %s failed   drivers: %s" % (qs.get("totalTasks"), failed, qs.get("totalDrivers")), "%d task(s) failed" % failed if failed else None)
tables = ["%s.%s.%s" % (t.get("catalog"), t.get("schema"), t.get("table")) for t in q.get("referencedTables") or []]
out("tables:         %s" % (", ".join(tables) or "-"))

section("SQL")
for line in (q.get("query") or "").splitlines():
    out(line)

failure = q.get("failureInfo")
warnings = q.get("warnings") or []
if failure or q.get("errorCode") or warnings:
    section("failure / warnings")
    if q.get("errorCode"):
        out("error code: %s" % json.dumps(q["errorCode"]), "query failed")
    while failure:
        out("%s: %s" % (failure.get("type"), failure.get("message")), "failure")
        for frame in (failure.get("stack") or [])[:12]:
            out("    at " + frame)
        failure = failure.get("cause")
    for w in warnings:
        out("%s: %s" % ((w.get("warningCode") or {}).get("name"), w.get("message")), "warning")

def plan_tree(node, depth=0):
    if not isinstance(node, dict):
        return
    details = node.get("descriptor") or {}
    extra = ", ".join("%s=%s" % (k, v) for k, v in details.items() if v not in ("", None))[:200]
    out("    " + "  " * depth + "%s%s" % (node.get("name"), " [" + extra + "]" if extra else ""))
    for child in node.get("children") or []:
        plan_tree(child, depth + 1)

stages = (q.get("stages") or {}).get("stages") or []
for st in stages:
    ss = st.get("stageStats", {})
    tasks = st.get("tasks") or []
    section("stage %s  %s%s" % (st.get("stageId"), st.get("state"), "  (coordinator only)" if st.get("coordinatorOnly") else ""))
    out("tasks %s   cpu %s   scheduled %s   blocked %s   input %s rows / %s   output %s rows   peak user mem %s   full GC %s" % (
        len(tasks), ss.get("totalCpuTime"), ss.get("totalScheduledTime"), ss.get("totalBlockedTime"),
        ss.get("processedInputPositions"), human(nbytes(ss.get("processedInputDataSize"))), ss.get("outputPositions"),
        human(nbytes(ss.get("peakUserMemoryReservation"))), (ss.get("gcInfo") or {}).get("totalFullGcSec", "-")),
        None if st.get("state") in ("FINISHED", "RUNNING", "FLUSHING", "PENDING") else "stage did not finish")
    try:
        plan = json.loads((st.get("plan") or {}).get("jsonRepresentation") or "null")
    except ValueError:
        plan = None
    if plan:
        out("  plan:")
        plan_tree(plan)
    if tasks:
        cpus = [ms(t.get("stats", {}).get("totalCpuTime")) for t in tasks]
        median = statistics.median(cpus) if cpus else 0
        out("  %-36s %-22s %-9s %9s %9s %9s %9s %10s %10s %10s %8s" % (
            "TASK", "NODE", "STATE", "ELAPSED", "QUEUED", "CPU", "BLOCKED", "IN_ROWS", "OUT_ROWS", "PEAK_MEM", "FULL_GC"))
        for t, cpu in zip(tasks, cpus):
            ts, s = t.get("taskStatus", {}), t.get("stats", {})
            node = re.sub(r"^https?://([^:/]+).*$", r"\1", ts.get("self", ""))
            notes = []
            if ts.get("state") in ("FAILED", "ABORTED", "CANCELED"):
                notes.append("task %s" % ts.get("state"))
            if ms(s.get("fullGcTime")) > 1000:
                notes.append("full GC %s" % s.get("fullGcTime"))
            if cpu > 1000 and median and cpu > 5 * median:
                notes.append("long task: CPU %.0fx the stage median (data skew)" % (cpu / median))
            if nbytes(s.get("spilledDataSize")):
                notes.append("spilled %s" % human(nbytes(s.get("spilledDataSize"))))
            out("  %-36s %-22s %-9s %9s %9s %9s %9s %10s %10s %10s %8s" % (
                ts.get("taskId"), node, ts.get("state"), s.get("elapsedTime"), s.get("queuedTime"), s.get("totalCpuTime"),
                s.get("totalBlockedTime"), s.get("processedInputPositions"), s.get("outputPositions"),
                human(nbytes(s.get("peakUserMemoryReservation"))), s.get("fullGcTime")), ", ".join(notes) or None)
    ops = ss.get("operatorSummaries") or []
    if ops:
        out("  %-4s %-30s %-6s %8s %12s %12s %10s %10s %10s %10s" % (
            "PIPE", "OPERATOR", "NODE", "DRIVERS", "IN_ROWS", "OUT_ROWS", "WALL", "CPU", "BLOCKED", "PEAK_MEM"))
        for op in ops:
            wall = sum(ms(op.get(k)) for k in ("addInputWall", "getOutputWall", "finishWall"))
            cpu = sum(ms(op.get(k)) for k in ("addInputCpu", "getOutputCpu", "finishCpu"))
            blocked = ms(op.get("blockedWall"))
            notes = []
            drivers = op.get("totalDrivers") or 1
            # Source operators (exchanges, merges, local sources) always wait on upstream stages.
            optype = op.get("operatorType") or ""
            if not (optype.endswith("SourceOperator") or optype in ("ExchangeOperator", "MergeOperator")) \
                    and blocked / drivers > 1000 and blocked > wall:
                notes.append("blocked %.0f ms per driver (waiting on memory or downstream)" % (blocked / drivers))
            if nbytes(op.get("spilledDataSize")):
                notes.append("spilled %s" % human(nbytes(op.get("spilledDataSize"))))
            out("  %-4s %-30s %-6s %8s %12s %12s %10s %10s %10s %10s" % (
                op.get("pipelineId"), op.get("operatorType"), op.get("planNodeId"), op.get("totalDrivers"),
                op.get("inputPositions"), op.get("outputPositions"), "%.0fms" % wall, "%.0fms" % cpu, "%.0fms" % blocked,
                human(nbytes(op.get("peakUserMemoryReservation")))), ", ".join(notes) or None)
PY
)"

# Impala: profile from the coordinator's web UI (any impalad; reached through the API server proxy,
# the image has no curl), archived-profile location when it has aged out, and impalad log lines.
function impalaQueryReport(){
   local namespace="$1"
   local qid="$2"
   local pods=() pod profile="" coordinator="" prefix hits

   if ! [[ "${qid}" =~ ^[0-9a-f]{16}:[0-9a-f]{16}$ ]]; then
      echo "Invalid Impala query id '${qid}' (expected e.g. 1b4138221c508f22:7e847f3600000000)" >&2
      return 1
   fi
   requireNamespace "${namespace}" || return 1
   mapfile -t pods < <(kubectl get pods -n "${namespace}" -o name 2>/dev/null | sed -n 's#^pod/\(impalad-[0-9]*\)$#\1#p')
   if [ "${#pods[@]}" -eq 0 ]; then
      echo "No impalad pods in namespace '${namespace}'" >&2
      return 1
   fi

   echo "=== Impala query ${qid} in namespace ${namespace} ==="
   for pod in "${pods[@]}"; do
      profile="$(kubectl get --raw "/api/v1/namespaces/${namespace}/pods/${pod}:25000/proxy/query_profile_plain_text?query_id=${qid}" 2>/dev/null)"
      if [[ "${profile}" == "Query (id="* ]]; then
         coordinator="${pod}"
         break
      fi
   done

   echo ""
   if [ -n "${coordinator}" ]; then
      echo "--- profile (coordinator ${coordinator}) ---"
      printf '%s\n' "${profile}" | python3 -c "${IMPALA_PROFILE_PY}"
   else
      echo "--- profile ---"
      echo "  Not in the in-memory query log of ${pods[*]} (each coordinator keeps its last 200 queries)."
      for pod in "${pods[@]}"; do
         kubectl exec -n "${namespace}" "${pod}" -- env QID="${qid}" bash -c '
            for f in /opt/impala/logs/profiles/impala_profile_log_*; do
               while IFS= read -r line; do
                  case "${line}" in *" ${QID} "*) echo "  archived on '"${pod}"': ${f} (compressed thrift; decode with impala-profile-tool)"; break 2 ;; esac
               done < "${f}"
            done' 2>/dev/null
      done
   fi

   # Fragment instance ids share the query id up to the last 8 hex digits.
   prefix="${qid:0:25}"
   for pod in "${pods[@]}"; do
      hits="$(kubectl logs -n "${namespace}" "${pod}" 2>/dev/null | grep -F -- "${prefix}")"
      echo ""
      echo "--- impalad log ${pod} ---"
      if [ -z "${hits}" ]; then
         echo "   (no lines for this query)"
         continue
      fi
      printf '%s\n' "${hits}" | cut -c1-400 | awk '
         /^[WEF][0-9]{4} / { lvl = substr($0, 1, 1); print "!! " $0 "   <<< " (lvl == "W" ? "WARNING" : lvl == "E" ? "ERROR" : "FATAL"); next }
         { print "   " $0 }'
   done
}

# Trino: the coordinator's query record (/v1/query/<id>: stats, stages, tasks, operators) and the
# coordinator/worker log lines that mention the query.
function trinoQueryReport(){
   local namespace="$1"
   local qid="$2"
   local pods=() pod coordinator="" response code hits

   if ! [[ "${qid}" =~ ^[0-9]{8}_[0-9]{6}_[0-9]{5}_[a-z0-9]{5}$ ]]; then
      echo "Invalid Trino query id '${qid}' (expected e.g. 20261121_195608_00000_f335r)" >&2
      return 1
   fi
   requireNamespace "${namespace}" || return 1
   mapfile -t pods < <(kubectl get pods -n "${namespace}" -o name 2>/dev/null | sed -n 's#^pod/\(trino-\(coordinator\|worker\)-[0-9]*\)$#\1#p')
   for pod in "${pods[@]}"; do
      [[ "${pod}" == trino-coordinator-* ]] && coordinator="${pod}" && break
   done
   if [ -z "${coordinator}" ]; then
      echo "No Trino coordinator pod in namespace '${namespace}'" >&2
      return 1
   fi

   echo "=== Trino query ${qid} in namespace ${namespace} (coordinator ${coordinator}) ==="
   response="$(kubectl exec -n "${namespace}" "${coordinator}" -- \
      curl -s -w '\n%{http_code}' -H 'X-Trino-User: hivectl' "http://localhost:8080/v1/query/${qid}" 2>/dev/null)"
   code="${response##*$'\n'}"
   if [ "${code}" = "200" ]; then
      printf '%s\n' "${response%$'\n'*}" | python3 -c "${TRINO_QUERY_PY}"
   else
      echo ""
      echo "--- query record ---"
      echo "   Not in the coordinator's query history (HTTP ${code:-none}). Finished queries are kept for"
      echo "   query.min-expire-age (15m) and up to query.max-history (100); older ones only remain in the logs below."
   fi

   for pod in "${pods[@]}"; do
      hits="$(kubectl logs -n "${namespace}" "${pod}" 2>/dev/null | grep -F -- "${qid}")"
      echo ""
      echo "--- Trino log ${pod} ---"
      if [ -z "${hits}" ]; then
         echo "   (no lines for this query)"
         continue
      fi
      printf '%s\n' "${hits}" | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-400 | awk '
         /[[:space:]](WARN|ERROR)[[:space:]]/ { print "!! " $0 "   <<< " ($0 ~ /[[:space:]]ERROR[[:space:]]/ ? "ERROR" : "WARNING"); next }
         { print "   " $0 }'
   done
}

# Print everything known about one query id (Hive, Impala or Trino, picked from the id format),
# then repeat every line flagged "!!" as a summary.
function queryDetails(){
   local report
   case "$2" in
      hive_*) report=queryDetailsReport ;;
      [0-9a-f]*:[0-9a-f]*) report=impalaQueryReport ;;
      [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]_*) report=trinoQueryReport ;;
      *)
         echo "Unrecognized query id '$2'. Expected one of:" >&2
         echo "  Hive    hive_20261120223332_90da32a4-3da3-40d7-965e-524f74325733" >&2
         echo "  Impala  1b4138221c508f22:7e847f3600000000" >&2
         echo "  Trino   20261121_195608_00000_f335r" >&2
         return 1
         ;;
   esac
   "${report}" "$@" | awk '
      function commas(x,   s, r) {
         s = sprintf("%d", x); r = ""
         while (length(s) > 3) { r = "," substr(s, length(s) - 2) r; s = substr(s, 1, length(s) - 3) }
         return s r
      }
      function sorted(list, x,   k, y, t, cnt) {
         cnt = split(list, x, " ")
         for (k = 2; k <= cnt; k++) { t = x[k] + 0; for (y = k - 1; y > 0 && x[y] + 0 > t; y--) x[y + 1] = x[y]; x[y + 1] = t }
         return cnt
      }
      function work(v,   o, cnt, k, t, seen, d, w, types, nt, label) {
         cnt = split(opsv[v], o, " ")
         for (k = 1; k <= cnt; k++) seen[o[k]]++
         nt = split("TS MAPJOIN MERGEJOIN JOIN FIL PTF GBY LIM UNION FS", types, " ")
         split("scan|map join|merge join|shuffle join|filter|window function|group by|limit|union|write result", label, "|")
         w = ""
         for (k = 1; k <= nt; k++) {
            t = types[k]
            if (!(t in seen)) continue
            d = label[k]
            if (t == "TS") {
               d = d " " (tblv[v] != "" ? tblv[v] : "table")
               if (files[v] != "") d = d " (" files[v] " files)"
            }
            if ((t == "PTF" || t == "GBY" || t == "MAPJOIN") && seen[t] > 1) d = d " x" seen[t]
            w = w (w == "" ? "" : ", ") d
         }
         return (w == "") ? "shuffle / sort only" : w
      }
      function runtime(v,   x, cnt) {
         cnt = sorted(runs[v], x)
         if (cnt == 0) return "-"
         if (cnt == 1) return commas(x[1]) " ms"
         if (cnt == 2) return commas(x[1]) " and " commas(x[2]) " ms"
         return commas(x[1]) "-" commas(x[cnt]) " ms (median " commas(x[int((cnt + 1) / 2)]) ")"
      }
      /^@@OPS / {
         split(substr($0, 7), f, "\t")
         if (f[1] != "" && !(f[1] in opsv)) { opsv[f[1]] = f[2]; tblv[f[1]] = f[3] }
         next
      }
      { out[++nout] = $0 }
      /^=== Query hive_/ { hive = 1 }
      /^--- / { sec = (index($0, "LLAP containers per vertex") ? "c" : "") }
      /Query Execution Summary/ { sec = "q" }
      /Task Execution Summary/ { sec = "t" }
      /LLAP IO Summary|FileSystem Counters Summary/ { sec = "" }
      sec == "q" && /^ +[A-Z][A-Za-z ()]+ +[0-9.]+s$/ {
         name = $0; sub(/ +[0-9.]+s$/, "", name); sub(/^ +/, "", name)
         qn[++nq] = name; qd[nq] = $NF
      }
      sec == "t" && /^ +(Map|Reducer|Union|Merge) [0-9]+ / {
         v = $1 " " $2
         if (!(v in tin)) tv[++nt] = v
         tin[v] = $(NF - 1); tout[v] = $NF
      }
      sec == "c" {
         l = $0; sub(/^(!!)? +/, "", l); split(l, g, " +")
         if (g[1] ~ /^(Map|Reducer|Union|Merge)$/) {
            v = g[1] " " g[2]
            if (!(v in ntask)) cv[++ncv] = v
            ntask[v]++
            if (g[8] ~ /^[0-9]+$/) runs[v] = runs[v] " " g[8]
         }
      }
      /^ +INPUT_FILES_/ { k = $1; sub(/:$/, "", k); sub(/^INPUT_FILES_/, "", k); gsub(/_/, " ", k); files[k] = $2 }
      /Tez session was closed/ { reopened = 1 }
      /^ *!!/ {
         line = $0; sub(/^ *!! */, "", line)
         if (line in seen) next
         seen[line] = 1
         # Keep the "<<<" explanation when shortening long lines.
         if (length(line) > 300) {
            k = index(line, "   <<< ")
            line = (k > 0) ? substr(line, 1, 180) " ..." substr(line, k) : substr(line, 1, 300)
         }
         p[++n] = line
      }
      END {
         if (hive && (nq > 0 || nt > 0 || ncv > 0)) {
            print "--- executive summary ---"
            if (nq > 0) {
               split("Compile Query|Prepare Plan|Get Query Coordinator (AM)|Submit Plan|Start DAG|Run DAG", sn, "|")
               split("Parsing, metastore lookups and the cost-based optimizer|Serializing the plan and building the DAG|Getting a Tez session (AM) from the pool|Sending the DAG to the Tez AM|The AM schedules the first tasks|The actual work on the LLAP daemons", se, "|")
               for (k = 1; k <= 6; k++) explain[sn[k]] = se[k]
               if (reopened) explain["Submit Plan"] = explain["Submit Plan"] "; includes reopening the dead Tez session (see problems)"
               total = 0
               for (k = 1; k <= nq; k++) total += qd[k] + 0
               printf "  The query took %.2f s across these steps (from the Query Execution Summary):\n", total
               printf "  %-28s %7s  %s\n", "STEP", "TIME", "WHAT IT MEANS"
               for (k = 1; k <= nq; k++) printf "  %-28s %7s  %s\n", qn[k], qd[k], explain[qn[k]]
               print ""
            }
            if (nt == 0) for (k = 1; k <= ncv; k++) { tv[k] = cv[k]; nt = ncv }
            print "  In Tez, the query plan is a graph of steps called vertices; each vertex runs as one or more"
            print "  tasks. Read the vertices from top to bottom:"
            printf "  %-11s %5s  %-44s %-22s %s\n", "VERTEX", "TASKS", "WORK", "ROWS IN -> OUT", "RUN TIME"
            slow = ""; slowms = -1
            for (k = 1; k <= nt; k++) {
               v = tv[k]
               rows = (v in tin) ? tin[v] " -> " tout[v] : "-"
               printf "  %-11s %5s  %-44s %-22s %s\n", v, (v in ntask) ? ntask[v] : "-", work(v), rows, runtime(v)
               cnt = sorted(runs[v], x)
               if (cnt > 0 && x[cnt] + 0 > slowms) { slowms = x[cnt] + 0; slow = v; slowtasks = ntask[v] }
            }
            if (slow != "") printf "  Slowest vertex: %s (%s ms, %d task%s).\n", slow, commas(slowms), slowtasks, (slowtasks == 1 ? "" : "s")
            print ""
         }
         for (k = 1; k <= nout; k++) print out[k]
         print ""
         print "--- potential problems ---"
         if (n == 0) print "  (none found)"
         for (i = 1; i <= n; i++) print "  " p[i]
      }'
   return "${PIPESTATUS[0]}"
}
# HS2 log lines (SQL, user, session, timings, errors), Tez application/DAG ids and their cached
# exports, LLAP task attempts with their log lines, and sys.query_history.
function queryDetailsReport(){
   local namespace="$1"
   local qid="$2"
   local pods=() llap_pods=() container_args=() pod remote

   if ! [[ "${qid}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
      echo "Invalid query id '${qid}' (expected e.g. hive_20261120223332_90da32a4-3da3-40d7-965e-524f74325733)" >&2
      return 1
   fi
   requireNamespace "${namespace}" || return 1

   case "${namespace}" in
      standalone) pods=(hive-0); container_args=(-c hiveserver2) ;;
      *) mapfile -t pods < <(kubectl get pods -n "${namespace}" -o name 2>/dev/null | sed -n 's#^pod/\(hiveserver2-[0-9]*\)$#\1#p') ;;
   esac
   mapfile -t llap_pods < <(kubectl get pods -n "${namespace}" -o name 2>/dev/null | sed -n 's#^pod/\(llapdaemon-[0-9]*\)$#\1#p')
   if [ "${#pods[@]}" -eq 0 ]; then
      echo "No HiveServer2 pods in namespace '${namespace}'" >&2
      return 1
   fi

   remote="$(cat <<'EOS'
log_dir="${HIVE_HOME:-/opt/hive}/log"
shopt -s nullglob
logs=("${log_dir}"/hiveserver2*.log*)
[ "${#logs[@]}" -gt 0 ] || { echo "  (no hiveserver2 logs under ${log_dir})"; exit 0; }
hits="$(grep -h -F -- "${QID}" "${logs[@]}" 2>/dev/null)"
[ -n "${hits}" ] || { echo "  (query id not found in ${#logs[@]} log file(s))"; exit 0; }
ts_re='^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:,]+ '
# Benign WARNs Hive/Tez log on every DAG; also silenced at the source in hive-log4j2.properties.
benign_re='Skip adding .tez.application.tags. to dagConf|No Tez VCore size specified by hive.tez.cpu.vcores|Not configured with appender named: CLA|HiveConf of name .* does not exist'
stamped="$(printf '%s\n' "${hits}" | grep -E "${ts_re}")"
echo "  log lines:      $(printf '%s\n' "${hits}" | wc -l | tr -d ' ')"
echo "  first seen:     $(printf '%s\n' "${stamped}" | head -1 | cut -c1-23)"
echo "  last seen:      $(printf '%s\n' "${stamped}" | tail -1 | cut -c1-23)"
sess="$(printf '%s\n' "${hits}" | grep -oE 'sessionId=[0-9a-f-]+|SessionHandle \[[0-9a-f-]+\]' | sort -u | head -5)"
[ -n "${sess}" ] && printf '  session:        %s\n' ${sess}
# Lines of the thread that logged <start marker> for this query, up to its end marker.
# Untimestamped continuation lines (multi-line SQL, stack traces) are kept with the line before.
thread_block(){
   awk -v q="${QID}" -v start="$1" -v stop="$2" -v ts="${ts_re}" '
      !on && index($0, start "(queryId=" q ")") {
         on = 1; t = $0; sub(/^[^[]*\[/, "", t); sub(/\].*$/, "", t); t = "[" t "]"
      }
      on && $0 ~ ts { keep = index($0, t) > 0 }
      on && keep { print }
      on && keep && index($0, q) && $0 ~ stop { exit }
   ' "${logs[@]}" 2>/dev/null
}
compile_lines="$(thread_block "Compiling command" "Completed compiling command|FAILED:")"
exec_lines="$(thread_block "Executing command" "Completed executing command|FAILED:|Failed to execute")"
threads="$(printf '%s\n%s\n' "${compile_lines}" "${exec_lines}" | grep -E "${ts_re}" | grep -oE '\[[^]]*Thread-[0-9]+\]' | sed -E 's/^\[([0-9a-f-]{36} )?//; s/\]$//' | sort -u)"
[ -n "${threads}" ] && printf '%s\n' "${threads}" | sed 's/^/  thread:         /'
echo "  --- SQL ---"
printf '%s\n' "${compile_lines}" | awk -v ts="${ts_re}" '
   /Compiling command\(queryId=/ { sub(/^.*Compiling command\(queryId=[^)]*\): */, ""); print; on = 1; next }
   on && $0 ~ ts { exit }
   on { print }' | sed 's/^/  /'
echo "  --- lifecycle ---"
printf '%s\n%s\n' "${compile_lines}" "${exec_lines}" | grep -E "${ts_re}" \
   | grep -E 'Compiling command|Completed compiling|Executing command|Completed executing|Starting task|Launching Job|Re-execution decision|FAILED:' \
   | sed -E 's/(command\(queryId=[^)]*\)): .*/\1/' | cut -c1-300 | sed 's/^/  /'
echo "  --- Tez session / DAG execution ---"
tez="$(printf '%s\n' "${exec_lines}" | grep -E "${ts_re}" | grep -E 'TezSessionPoolManager: Choosing|Session is already open|Tez session was closed|Opening new Tez Session|Shutting down Tez Session|Session re-established|Submitting dag to TezSession|Running vertex:|Status: |LogToFileFunction: ' \
   | sed -E 's/^([0-9T:,-]+) +[A-Z]+ +\[[^]]*\] [^:]+: /\1  /; s/dagName=.*/dagName=.../; s/LocalResources: .*//; s/ : TaskScheduler=.*//' | cut -c1-300 | awk '!seen[$0]++')"
# Potential problems are prefixed "!! " and explained after "<<<"; queryDetails repeats them at the end.
[ -n "${tez}" ] && printf '%s\n' "${tez}" | sed -E 's/^/  /
   s/^  (.*Tez session was closed.*)$/!! \1   <<< pooled Tez session was dead and had to be reopened (adds latency)/
   s/^  (.*Status: (Failed|Killed).*)$/!! \1   <<< DAG did not succeed/' \
   || echo "  (no Tez DAG: fetch task / metadata-only query)"
summary="$(printf '%s\n' "${exec_lines}" | sed -nE 's/^[0-9T:,-]+ +INFO +\[[^]]*\] SessionState: ?//p' \
   | awk '/^Query Execution Summary/ { on = 1 } on { print }' | grep -v '^Status: ')"
if [ -n "${summary}" ]; then
   echo "  --- execution summary and counters ---"
   printf '%s\n' "${summary}" | sed -E 's/^/  /
      s/^  ( *(NUM_FAILED_SHUFFLE_INPUTS|DESERIALIZE_ERRORS|ADDITIONAL_SPILL_COUNT|SHUFFLE_BYTES_TO_DISK|NUM_FAILED_TASKS|NUM_KILLED_TASKS|NUM_SPECULATIONS|BAD_ID|CONNECTION|IO_ERROR|WRONG_LENGTH|WRONG_MAP|WRONG_REDUCE): [1-9][0-9]*)$/!! \1   <<< non-zero/'
fi
apps="$(printf '%s\n' "${exec_lines}" | grep -oE 'dag_[0-9]+_[0-9]+_[0-9]+' | sort -u)"
# The execution thread also logs the Tez session it reused or replaced; the DAG names the real one.
if [ -n "${apps}" ]; then
   apps="$(printf '%s\n' ${apps} | sed -E 's/^dag_([0-9]+_[0-9]+)_[0-9]+$/application_\1/' | sort -u; printf '%s\n' ${apps})"
else
   apps="$(printf '%s\n' "${exec_lines}" | grep -oE 'application_[0-9]+_[0-9]+' | sort -u)"
fi
echo "  --- Tez application / DAG ids ---"
[ -n "${apps}" ] && printf '  %s\n' ${apps} || echo "  (none: fetch task / metadata-only query)"
for app in $(printf '%s\n' "${apps}" | grep '^application_'); do
   f="${log_dir}/tez/${app}.log"
   [ -f "${f}" ] && echo "  cached Tez export: ${f} ($(wc -l < "${f}" | tr -d ' ') lines)"
done
echo "  --- warnings / errors ---"
err="$(printf '%s\n%s\n' "${compile_lines}" "${exec_lines}" | grep -vE "${benign_re}" | awk -v ts="${ts_re}" '
   $0 ~ ts { on = ($0 ~ / (WARN|ERROR|FATAL) |FAILED:/); if (on && !seen[$0]++) print; next }
   on && NF { print }' | head -200)"
[ -n "${err}" ] && printf '%s\n' "${err}" | cut -c1-400 | sed -E 's/^/!! /
   s/(No Stats for ([^@ ]+)@([^, ]+),.*)$/\1   <<< planner has no column stats: ANALYZE TABLE \2.\3 COMPUTE STATISTICS FOR COLUMNS/' \
   || echo "  (none)"
EOS
)"

   echo "=== Query ${qid} in namespace ${namespace} ==="
   for pod in "${pods[@]}"; do
      echo ""
      echo "--- HiveServer2 ${pod} ---"
      kubectl exec -n "${namespace}" "${pod}" "${container_args[@]}" -- env QID="${qid}" bash -c "${remote}" 2>&1
   done

   # Per LLAP daemon: lines naming the query, plus every line of this DAG's task attempts
   # (thread names carry the attempt id, e.g. "TezTR-... (1795294749265_0001_1_01_000000_0)").
   local llap_remote
   llap_remote="$(cat <<'EOS'
shopt -s nullglob
logs=("${HIVE_HOME:-/opt/hive}"/log/llapdaemon*.log*)
qlines="$(grep -a -h -F -- "${QID}" "${logs[@]}" 2>/dev/null | tr -d '\000')"
[ -n "${qlines}" ] || exit 0
printf '%s\n' "${qlines}" | grep '^Event=FRAGMENT_' | sed 's/^/@@FRAG /'
app="$(printf '%s\n' "${qlines}" | grep -m1 -oE 'ApplicationId=application_[0-9]+_[0-9]+' | sed 's/.*application_//')"
dag="$(printf '%s\n' "${qlines}" | grep -m1 -oE 'DagId=[0-9]+' | sed 's/DagId=//')"
[ -n "${app}" ] && [ -n "${dag}" ] || exit 0
prefix="${app}_${dag}_"
grep -a -h -F -- "${prefix}" "${logs[@]}" 2>/dev/null | tr -d '\000' | grep -v '^Event=' \
   | grep -E '^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T' \
   | awk -v p="${prefix}" -v detail="${LLAP_DETAIL:-1}" '
      function flush(x) {
         if (rep[x] > 0) body[x] = body[x] "    " lastts[x] "  ... " rep[x] " more line(s) like the one above\n"
         rep[x] = 0; lastk[x] = ""
      }
      {
         a = ""
         if (match($0, "[0-9]+_[0-9]+_[0-9]+_[0-9][0-9]_[0-9]+_[0-9]+")) a = substr($0, RSTART, RLENGTH)
         if (a == "" || index(a, p) != 1) next
         line = $0
         lvl = $2; ts = substr($1, 12)
         sub(/^[^]]*\] /, "", line)
         if (lvl == "DEBUG") {
            if (line !~ /<\/PERFLOG/) next
            m = line; sub(/.*method=/, "", m); sub(/ .*/, "", m)
            d = line; sub(/.*duration=/, "", d); sub(/ .*/, "", d)
            line = "PerfLogger: " m " " d " ms"
         }
         tag = (lvl == "INFO" || lvl == "DEBUG") ? "" : lvl " "
         if (!(a in seen)) { seen[a] = 1; order[++n] = a }
         why = ""
         if (lvl == "WARN" || lvl == "ERROR" || lvl == "FATAL") why = lvl
         if (line ~ /Exception|Throwable/) why = "exception"
         if (line ~ /endReason=/ && line !~ /endReason=SUCCESS/) why = "task attempt did not succeed"
         if (line ~ /[Pp]reempt(ing|ed) / || line ~ /Kill(ing)? (task|fragment)/) why = "preemption / kill"
         if (line ~ /[Ff]etch(er)? fail|Failed to fetch|failed to fetch|retrying fetch/) why = "shuffle fetch failure"
         if (line ~ /Final Counters for/) {
            n_bad = split("NUM_FAILED_SHUFFLE_INPUTS ADDITIONAL_SPILL_COUNT SHUFFLE_BYTES_TO_DISK DESERIALIZE_ERRORS", bad, " ")
            for (b = 1; b <= n_bad; b++) if (match(line, bad[b] "=[1-9][0-9]*")) why = why (why == "" ? "" : ", ") substr(line, RSTART, RLENGTH)
         }
         if (line ~ /Final Counters for/) {
            o = line; ops[a] = ""
            while (match(o, /RECORDS_OUT_OPERATOR_[A-Z]+_[0-9]+=/)) {
               t = substr(o, RSTART + 21, RLENGTH - 21); sub(/_[0-9]+=$/, "", t)
               ops[a] = ops[a] " " t; o = substr(o, RSTART + RLENGTH)
            }
         }
         if (line ~ /Initialized MRInput: /) { t = line; sub(/.*Initialized MRInput: /, "", t); sub(/ ->.*/, "", t); tbl[a] = t }
         txt = (line ~ /Final Counters for/) ? line : substr(line, 1, 260)
         if (why != "") {
            problems[a] = problems[a] "!! attempt_" a "  " ts "  " why "\n"
            if (detail != "0") { flush(a); body[a] = body[a] "  !! " ts "  " tag txt "   <<< " why "\n" }
         } else if (detail != "0") {
            # Lines that differ only in their numbers collapse into the first one plus a count.
            k = tag line; gsub(/[0-9]+/, "#", k)
            if (k == lastk[a]) { rep[a]++; lastts[a] = ts }
            else { flush(a); lastk[a] = k; body[a] = body[a] "    " ts "  " tag txt "\n" }
         }
         if (line ~ /ExecutionTime for Container:/) { c = line; sub(/.*Container: /, "", c); sub(/=.*/, "", c); cont[a] = c }
         if (line ~ /vertexName: /) { v = line; sub(/.*vertexName: /, "", v); vert[a] = v }
         if ($0 ~ /\[Task-Executor-[0-9]+ /) { e = $0; sub(/^[^[]*\[/, "", e); sub(/ .*/, "", e); exe[a] = e }
      }
      END {
         for (i = 1; i <= n; i++) {
            a = order[i]
            flush(a)
            printf "@@OPS %s\t%s\t%s\n", vert[a], ops[a], tbl[a]
            retry = (a ~ /_[1-9][0-9]*$/) ? "   <<< retry attempt" : ""
            printf "%s attempt_%s  %s  %s  %s%s\n%s", (retry != "" ? "!!" : " "), a, (vert[a] != "" ? vert[a] : "?"), (cont[a] != "" ? cont[a] : "?"), exe[a], retry, body[a]
            if (detail == "0") printf "%s", problems[a]
         }
      }'
EOS
)"
   local llap_out="" fragments=""
   for pod in "${llap_pods[@]}"; do
      echo ""
      echo "--- LLAP ${pod} ---"
      llap_out="$(kubectl exec -n "${namespace}" "${pod}" -- env QID="${qid}" LLAP_DETAIL="${HIVECTL_QUERY_LLAP_DETAIL:-1}" bash -c "${llap_remote}" 2>&1)"
      if [ -z "${llap_out}" ]; then
         echo "  (query id not found)"
         continue
      fi
      fragments="${fragments}$(printf '%s\n' "${llap_out}" | sed -n 's/^@@FRAG //p')"$'\n'
      echo "  fragments: $(printf '%s\n' "${llap_out}" | grep -c '^@@FRAG Event=FRAGMENT_END')"
      # QueryTracker logs a fake ERROR ("Ignore this") once per query.
      printf '%s\n' "${llap_out}" | grep -v '^@@FRAG ' | grep -v 'QueryTracker: Ignore this'
   done

   if [ -n "${fragments//[[:space:]]/}" ]; then
      echo ""
      echo "--- LLAP containers per vertex ---"
      # Join FRAGMENT_START (SubmitTime) and FRAGMENT_END (StartTime, EndTime, executor, result) on ContainerId.
      printf '%s\n' "${fragments}" | awk -F', ' '
         /^Event=FRAGMENT_/ {
            delete f
            for (i = 1; i <= NF; i++) { k = $i; sub(/=.*/, "", k); v = $i; sub(/^[^=]*=/, "", v); f[k] = v }
            c = f["ContainerId"]
            if (!(c in vertex)) order[++n] = c
            vertex[c] = f["VertexName"]; task[c] = f["TaskId"] "." f["TaskAttemptId"]
            host[c] = f["HostName"]; sub(/\..*/, "", host[c])
            if (f["Event"] == "FRAGMENT_START") submit[c] = f["SubmitTime"]
            else { start[c] = f["StartTime"]; end[c] = f["EndTime"]; thread[c] = f["ThreadName"]
                   result[c] = (f["Succeeded"] == "true") ? "SUCCEEDED" : "FAILED" }
         }
         function median(list,   k, x, y, t, cnt) {
            cnt = split(list, x, " ")
            for (k = 2; k <= cnt; k++) { t = x[k] + 0; for (y = k - 1; y > 0 && x[y] + 0 > t; y--) x[y + 1] = x[y]; x[y + 1] = t }
            return (cnt > 0) ? x[int((cnt + 1) / 2)] + 0 : 0
         }
         END {
            printf "   %-10s %-6s %-34s %-13s %-16s %8s %8s  %s\n", "VERTEX", "TASK", "CONTAINER", "LLAP", "EXECUTOR", "QUEUE_MS", "RUN_MS", "RESULT"
            all = ""
            for (i = 1; i <= n; i++) {
               c = order[i]
               if (start[c] != "" && end[c] != "") {
                  all = all " " (end[c] - start[c])
                  vruns[vertex[c]] = vruns[vertex[c]] " " (end[c] - start[c]); vcount[vertex[c]]++
               }
            }
            overall = median(all)
            for (i = 1; i <= n; i++) {
               c = order[i]
               q = (submit[c] != "" && start[c] != "") ? start[c] - submit[c] : "-"
               r = (start[c] != "" && end[c] != "") ? end[c] - start[c] : "-"
               res = (result[c] != "" ? result[c] : "RUNNING")
               why = ""
               if (res != "SUCCEEDED") why = "not succeeded"
               if (q != "-" && q + 0 > 1000) why = why (why == "" ? "" : ", ") "queued " q " ms (executors busy)"
               if (task[c] !~ /\.0$/) why = why (why == "" ? "" : ", ") "retry attempt"
               if (r != "-" && r + 0 > 1000) {
                  vm = median(vruns[vertex[c]])
                  if (vcount[vertex[c]] > 1 && vm > 0 && r + 0 > 5 * vm)
                     why = why (why == "" ? "" : ", ") sprintf("long task: %.0fx the %s median %d ms (data skew)", r / vm, vertex[c], vm)
                  else if (vcount[vertex[c]] == 1 && overall > 0 && r + 0 > 5 * overall)
                     why = why (why == "" ? "" : ", ") sprintf("heavy stage: one task did all of %s (%.0fx the median task); no parallelism", vertex[c], r / overall)
               }
               printf "%s\t%s %-10s %-6s %-34s %-13s %-16s %8s %8s  %s%s\n", vertex[c] "\t" (submit[c] != "" ? submit[c] : start[c]), (why != "" ? "!!" : "  "), vertex[c], task[c], c, host[c], (thread[c] != "" ? thread[c] : "-"), q, r, res, (why != "" ? "   <<< " why : "")
            }
         }' | { IFS= read -r header; printf '%s\n' "${header}"; sort -t $'\t' -k1,1 -k2,2n | cut -f3-; }
   fi

   echo ""
   echo "--- sys.query_history (${pods[0]}) ---"
   kubectl exec -n "${namespace}" "${pods[0]}" "${container_args[@]}" -- env QID="${qid}" bash -c '
      if [ -f /home/hive/host-service.keytab ]; then
         kinit -kt /home/hive/host-service.keytab "hive/$(hostname -f)@${KRB5_REALM:-SECURE.LAB}" 2>/dev/null
      fi
      # Split the id so this lookup does not add matching lines to the HiveServer2 logs.
      half=$(( ${#QID} / 2 ))
      sql="SELECT * FROM sys.query_history WHERE query_id = concat('"'"'${QID:0:${half}}'"'"', '"'"'${QID:${half}}'"'"')"
      printf "%s;\n" "${sql}" > /tmp/hivectl-query-history.sql
      cmd="${HIVE_HOME:-/opt/hive}/bin/beeline -u $(printf "%q" "${BEELINE_URL:?BEELINE_URL is empty}") --silent=true --showHeader=true --outputformat=vertical -f /tmp/hivectl-query-history.sql"
      # kubectl exec has no pty; BeeLine cannot build its JLine terminal without one.
      out="$(timeout 120 script -q -e -c "${cmd}" /dev/null 2>&1 | tr -d "\r" | sed -E "s/\x1b\[[?0-9;]*[a-zA-Z]//g; s/^>[.]*//" \
         | grep -vE "^(SLF4J|WARNING|Picked up)|^[0-9]{2}/[0-9]{2}/[0-9]{2} [0-9:]+ \[|^SELECT \* FROM sys.query_history|^[[:space:]>.]*$")"
      if printf "%s\n" "${out}" | grep -q "Table not found .query_history"; then
         echo "  (table missing: set hive.query.history.enabled=true in HiveServer2 hive-site.xml and restart HS2)"
      elif [ -z "${out}" ] || printf "%s\n" "${out}" | grep -q "No rows selected"; then
         echo "  (no row yet: a query is recorded when its operation is closed (Hue keeps result handles open until the"
         echo "   session/tab closes), then flushed every hive.query.history.flush.interval.seconds or batch.size queries)"
      else
         printf "%s\n" "${out}" | sed "s/^/  /"
      fi' 2>&1 \
      || echo "  (sys.query_history unavailable: needs Hive 4.1+ with hive.query.history.enabled=true)"
   echo ""
   echo "Older logs are archived on HDFS under \${HIVE_LOG_HDFS_BASE} (see samples/logging/README.md)."
}

# Dispatch CLI actions to the appropriate helper.
main(){
   case "${1:-}" in
        __hue-portforward-monitor)
          huePortForwardMonitorLoop
          ;;
        __ranger-portforward-monitor)
          rangerPortForwardMonitorLoop
          ;;
        available)
          overlays
          ;;
        start)
          [[ -z "${2:-}" ]] && help && exit 1
          if [ -z "${3:-}" ]; then
             startStack "$2" || exit 1
          else
             startOverlay "$2_$3" || exit 1
          fi
          showPasswordsOnce "$2"
          activeOverlays show
          ;;
        stop)
          [[ -z "${2:-}" ]] && help && exit 1
          if [ -z "${3:-}" ]; then
             stopStack "$2"
          else
             stopOverlay  "$2_$3"
          fi
          ;;
        status)
          activeOverlays show
          ;;
        disk)
          showClusterDisk
          ;;
        grow)
          growVolume "${2:-}" "${3:-}" "${4:-}"
          ;;
        resync-keytabs)
          [[ -z "${2:-}" ]] && help && exit 1
          HIVECTL_KRB5_RESYNC_KEYTABS=1 ensureKerberosKeytabSecret "$2" || exit 1
          echo "Updated Secret kerberos-keytabs in namespace '${2}'."
          if [ "$2" = "secure" ]; then
             echo "Restarting Hadoop + Hive so pods remount v3 keytabs (FQDN + pod short name) ..."
             stopOverlay "secure_hiveserver2" || true
             stopOverlay "secure_hivemetastore" || true
             stopSecureHadoop || exit 1
             startSecureHadoop || exit 1
             startOverlay "secure_hivemetastore" || exit 1
             startOverlay "secure_hiveserver2" || exit 1
          else
             echo "Restart Kerberos-enabled pods in '${2}' to remount keytabs."
          fi
          ;;
        restart)
          [[ -z "${2:-}" ]] && help && exit 1
          if [ -z "${3:-}" ]; then
             stopStack "$2" && startStack "$2"
          else
             stopOverlay "$2_$3" && startOverlay "$2_$3"
          fi
          ;;
        backup)
          [[ -z "${2:-}" ]] && help && exit 1
          backupStack "$2" "${3:-}"
          ;;
        restore)
          [[ -z "${2:-}" || -z "${3:-}" ]] && help && exit 1
          restoreStack "$2" "$3"
          ;;
        cleanup)
          [[ -z "${2:-}" ]] && help && exit 1
          cleanupStack "$2"
          ;;
        query)
          [[ -z "${2:-}" || -z "${3:-}" ]] && help && exit 1
          queryDetails "$2" "$3"
          ;;
        list)
          case "${2:-}" in
             passwd) listPasswd "${3:-}" ;;
             *) help && exit 1 ;;
          esac
          ;;
        get)
          case "${2:-}" in
             passwd) getPasswd "${3:-}" "${4:-}" ;;
             *) help && exit 1 ;;
          esac
          ;;
        *)
          help
          ;;
esac
}

initRunLog "$@"
main "$@"
