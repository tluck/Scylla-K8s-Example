#!/usr/bin/env bash

# set -e intentionally left off — many kubectl calls rely on `|| true`.
set -o pipefail
trap 'rc=$?; printf "* * * %s failed at line %d (exit %d)\n" "${BASH_SOURCE[0]##*/}" "${LINENO}" "$rc" >&2' ERR

date

if [[ ! -e init.conf ]]; then
  printf "* * * Error: init.conf not found in %s — run from the repo root\n" "$PWD" >&2
  exit 1
else
  source init.conf || { printf "* * * Error: sourcing init.conf\n" >&2; exit 1; }
  dbRepository=${dbRepository:-docker.io/scylladb/scylla}  # older init.conf files have no dbRepository
fi

options=${1:-""}
[[ ${options} == '-c' ]] && clusterOnly=true || clusterOnly=false
if [[ ${options} == '-d' || ${options} == '-x' ]]; then

  printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
  # deletes CRDs, deployments, pods - but leaves PVCs, configmaps, secrets and services and service accounts (unless using -x)
  if [[ ${helmEnabled} == true ]]; then
    helm uninstall scylla          --namespace ${clusterNamespace} || true
    helm uninstall scylla-manager  --namespace ${scyllaManagerNamespace} || true
  else
    kubectl -n ${clusterNamespace}       delete --ignore-not-found scyllaCluster/${clusterName} || true
    kubectl -n ${scyllaManagerNamespace} delete --ignore-not-found deployment/scylla-manager || true
    kubectl -n ${scyllaManagerNamespace} delete --ignore-not-found scyllaCluster/scylla-manager || true
    # kubectl -n ${scyllaManagerNamespace} delete -f ${clusterNamespace}.ScyllaManager.yaml
  fi
    kubectl -n ${clusterNamespace} delete --ignore-not-found -f ${clusterNamespace}-${clusterName}.ScyllaDBMonitoring.yaml || true
    kubectl -n ${clusterNamespace} delete --ignore-not-found Prometheus/prometheus || true
    kubectl -n ${clusterNamespace} delete --ignore-not-found secret/${clusterName}-server-certs || true
    kubectl -n ${clusterNamespace} delete --ignore-not-found secret/${clusterName}-client-certs || true
    kubectl -n ${scyllaManagerNamespace} delete --ignore-not-found secret/scylla-manager-certs || true
    kubectl -n ${scyllaManagerNamespace} delete --ignore-not-found secret/${clusterName}-client-certs || true
    kubectl -n ${clusterNamespace} delete --ignore-not-found secret/${clusterName}-agent-config-secret || true
    # the issuer secret lives in the cert-manager namespace (created below), not the cluster namespace
    kubectl -n cert-manager        delete --ignore-not-found secret/${clusterName}-server-issuer-secret || true

  # remove the rest of the resources such PCVs, PVs and namespaces
  if [[ ${options} == '-x' ]]; then
    kubectl -n ${clusterNamespace} delete --ignore-not-found Certificate/${clusterName}-server-certs || true
    kubectl -n ${clusterNamespace} delete --ignore-not-found Certificate/${clusterName}-client-certs || true
    # kubectl                        delete ClusterIssuer/${clusterName}-client-issuer || true
    kubectl                        delete --ignore-not-found ClusterIssuer/${clusterName}-server-issuer || true

    # Without these guards, `kubectl <verb> $(get -o name)` errors with
    # "resource(s) were provided, but no name was specified" when nothing matches.
    items=$(kubectl -n ${clusterNamespace} get ScyllaDBManagerTask -o name 2>/dev/null) || true
    [[ -n "${items}" ]] && kubectl -n ${clusterNamespace} patch ${items} -p '{"metadata":{"finalizers":[]}}' --type=merge || true

    items=$(kubectl -n ${clusterNamespace} get ScyllaDBManagerClusterRegistration -o name 2>/dev/null) || true
    [[ -n "${items}" ]] && kubectl -n ${clusterNamespace} patch ${items} -p '{"metadata":{"finalizers":[]}}' --type=merge || true

    items=$(kubectl -n ${scyllaManagerNamespace} get ScyllaDBManagerClusterRegistration -o name 2>/dev/null) || true
    [[ -n "${items}" ]] && kubectl -n ${scyllaManagerNamespace} patch ${items} -p '{"metadata":{"finalizers":[]}}' --type=merge || true

    items=$(kubectl -n ${clusterNamespace} get pvc -o name 2>/dev/null | grep ${clusterName} | grep -v scylla-manager | grep -v prometheus) || true
    [[ -n "${items}" ]] && kubectl -n ${clusterNamespace} delete ${items} || true

    items=$(kubectl -n ${clusterNamespace} get pvc -o name 2>/dev/null | grep prometheus) || true
    [[ -n "${items}" ]] && kubectl -n ${clusterNamespace} delete ${items} || true

    items=$(kubectl -n ${scyllaManagerNamespace} get pvc -o name 2>/dev/null | grep manager) || true
    [[ -n "${items}" ]] && kubectl -n ${scyllaManagerNamespace} delete ${items} || true

    items=$(kubectl get pv -o json 2>/dev/null | jq -r --arg ns ${clusterNamespace} '.items[] | select(.spec.storageClassName=="scylladb-local-xfs" and .spec.claimRef.namespace == $ns) | .metadata.name') || true
    [[ -n "${items}" ]] && kubectl delete pv ${items} || true

    items=$(kubectl get pv -o json 2>/dev/null | jq -r --arg ns ${scyllaManagerNamespace} '.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name') || true
    [[ -n "${items}" ]] && kubectl delete pv ${items} || true

    items=$(kubectl get pv -o json 2>/dev/null | jq -r --arg ns ${clusterNamespace} '.items[] | select(.spec.claimRef.namespace == $ns ) | .metadata.name') || true
    [[ -n "${items}" ]] && kubectl delete pv ${items} || true

    kubectl delete ns ${clusterNamespace} --ignore-not-found
    kubectl delete ns ${scyllaManagerNamespace} --ignore-not-found
  fi
  exit 0
fi 

# deploy

# cert-manager ClusterIssuer used for any operator-external certs. Defaulted here so the
# mTLS-without-customCerts path (client/manager Certificates below) still has a valid
# issuerRef; the customCerts block reassigns the same value.
issuerName="${clusterName}-server-issuer"

printf "Using context: ${context}\n"
printf "Detected platform: ${cloudProvider}\n"
if ! kubectl get sc -o name | grep -q xfs; then
    printf "\n* * * Error - Missing storage class - run setupK8s.bash\n" >&2
    exit 1
fi

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Installing the Scylla Cluster using ${dbRepository}:${dbVersion}\n"
printf "Cluster namespace: ${clusterNamespace}, name: ${clusterName}, datacenter: ${dataCenterName}\n"

[[ $( kubectl get ns ${clusterNamespace} 2>/dev/null ) ]] || kubectl create ns ${clusterNamespace}

# Both manager-agent secrets are mounted with subPath, which never receives
# updates from Kubernetes - changed content only reaches a running agent after
# the pod restarts. Hash them before and after writing so we know to roll the
# racks. Prints nothing when the secret does not exist yet.
secret_hash() {
  local data
  data=$( kubectl -n "$1" get secret "$2" -o jsonpath='{.data}' 2>/dev/null )
  [[ -z ${data} ]] && return 0
  printf '%s' "${data}" | shasum | awk '{print $1}'
}
gcsSecretBefore=""; gcsSecretAfter=""
agentSecretBefore=""; agentSecretAfter=""

# create a secret to define the backup location
bak="#BAK "
gcs="#GCS "
azure="#"
# set developerMode to true for docker-desktop (not actually using XFS)
[[ ${cloudProvider} == "docker" ]] && cloud="#CLOUD " || cloud=""
if [[ ${cloudProvider} == "docker" || ${developerMode} == true ]]; then
  developerMode=true
  dev=""
  prod="#PROD "
  printf "Developer mode is enabled\n"
else
  developerMode=false
  dev="#DEV "
  prod=""
fi
seaweedfs="#"
awss3="#"
if [[ $seaweedfsEnabled == true ]]; then
  seaweedfs=""
else
  awss3=""
fi
if [[ ${cloudProvider} == "oke" && ${backupEnabled} == true && ${seaweedfsEnabled} != true ]]; then
  printf "* * * Error: OKE backups require seaweedfsEnabled=true\n" >&2
  printf "* * *        OCI Object Storage is not a supported ScyllaDB Manager S3 provider\n" >&2
  exit 1
fi
# GKE and backup to GCS
# -s not -e: a zero-byte key file left behind by a failed `gcloud ... keys create`
# would otherwise select the GCS path and mount empty credentials, which fails at
# backup time with a confusing "403: Provided scope(s) are not authorized"
if [[ ${cloudProvider} == "gke" && ! -s gcs-service-account.json ]]; then
  [[ -e gcs-service-account.json ]] && state="is empty" || state="is missing"
  printf "* * * Warning - gcs-service-account.json %s - falling back to S3 for backups\n" "${state}" >&2
  printf "* * *           run makeK8s_GKE/createServiceAccount.bash to back up to GCS\n" >&2
fi
# Rack placement follows each provider's topology labels, independently from
# backup configuration. OKE places its three racks in fault domains within a
# single availability domain, matching the OKE provisioning flow.
topologyKey="topology.kubernetes.io/zone"
case "${cloudProvider}" in
  gke)
    zoneA="${gcpRegion}-a"; zoneB="${gcpRegion}-b"; zoneC="${gcpRegion}-c"
    ;;
  aks)
    zoneA="${azRegion}-1"; zoneB="${azRegion}-2"; zoneC="${azRegion}-3"
    ;;
  oke)
    topologyKey="oci.oraclecloud.com/fault-domain"
    zoneA="FAULT-DOMAIN-1"; zoneB="FAULT-DOMAIN-2"; zoneC="FAULT-DOMAIN-3"
    ;;
  *)
    zoneA="${awsRegion}a"; zoneB="${awsRegion}b"; zoneC="${awsRegion}c"
    ;;
esac
if [[ ${singleZone} == true && ${cloudProvider} != "oke" ]]; then
  ZONE1="${zoneA}"; ZONE2="${zoneA}"; ZONE3="${zoneA}"
else
  ZONE1="${zoneA}"; ZONE2="${zoneB}"; ZONE3="${zoneC}"
fi

if [[ ${backupEnabled} == true && ${cloudProvider} == "gke" && -s gcs-service-account.json ]]; then
  gcs=""
  useS3="#"
  awss3="#"
  seaweedfs="#"
  gcsSecretBefore=$( secret_hash ${clusterNamespace} gcs-service-account )
  # create|apply rather than delete|create: deleting first leaves a window where
  # a pod scheduled in the gap fails to mount with CreateContainerConfigError
  kubectl -n ${clusterNamespace} create secret generic gcs-service-account \
    --from-file=gcs-service-account.json=gcs-service-account.json \
    --dry-run=client -o yaml | kubectl -n ${clusterNamespace} apply --server-side --force-conflicts -f -
  gcsSecretAfter=$( secret_hash ${clusterNamespace} gcs-service-account )
else
  useS3=""
  gcs="#"
fi
backupLocation="s3:${s3BucketName}"
# AKS and backup to Azure Blob - the account key is read at deploy time and
# lives only in the agent config secret
if [[ ${backupEnabled} == true && ${cloudProvider} == "aks" && ${seaweedfsEnabled} != true ]]; then
  azStorageKey=$( az storage account keys list -n ${azStorageAccount} --query '[0].value' -o tsv 2>/dev/null )
  if [[ -z ${azStorageKey} ]]; then
    printf "* * * Error: cannot read the key for storage account %s\n" "${azStorageAccount}" >&2
    printf "* * *        run makeK8s_AKS/createStorageAccount.bash (and az login) first\n" >&2
    exit 1
  fi
  azure=""
  useS3="#"
  awss3="#"
  seaweedfs="#"
  backupLocation="azure:${azBlobContainer}"
fi

# not used with IAM
#eval $(cat ~/.aws/credentials|grep access|sed -e 's/ //g' -e 's/aws_access_key_id/export AWS_ACCESS_KEY_ID/' -e 's/aws_secret_access_key/export AWS_SECRET_ACCESS_KEY/')

if [[ ${backupEnabled} == true ]]; then
  if [[ ${useS3} == '' || ${seaweedfs} == '' || ${azure} == '' ]]; then
    bak=""
  else
    bak="#"
  fi
  printf "Backup is enabled - Creating a secret to define the backup location\n"
  agentSecretBefore=$( secret_hash ${clusterNamespace} ${clusterName}-agent-config-secret )
  # no delete first - apply --server-side is idempotent on its own, and deleting
  # leaves a window where a pod scheduled in the gap cannot mount the secret
  kubectl -n ${clusterNamespace} apply --server-side --force-conflicts -f - <<EOF
  apiVersion: v1
  kind: Secret
  metadata:
    name: ${clusterName}-agent-config-secret
  type: Opaque
  data:
    scylla-manager-agent.yaml: $(echo -n \
  ${useS3}"s3:
    ${seaweedfs}access_key_id: ${seaweedfsAccessKey}
    ${seaweedfs}secret_access_key: ${seaweedfsSecretKey}
    ${seaweedfs}# SeaweedFS is not a provider the agent knows ("unknown provider: SeaweedFS"); Minio is the
    ${seaweedfs}# documented ScyllaDB Manager provider for a generic path-style S3 server, which SeaweedFS is
    ${seaweedfs}provider: Minio
    ${seaweedfs}endpoint: http://seaweedfs-s3.seaweedfs:8333
    ${seaweedfs}no_check_bucket: true
    ${awss3}#access_key_id: ${AWS_ACCESS_KEY_ID:-""}
    ${awss3}#secret_access_key: ${AWS_SECRET_ACCESS_KEY:-""}
    ${awss3}provider: AWS
    ${awss3}endpoint: https://s3.${awsRegion}.amazonaws.com
    ${awss3}region: ${awsRegion}
  ${gcs}gcs:
  ${gcs}  service_account_file: /etc/scylla-manager-agent/gcs-service-account.json
  ${azure}azure:
  ${azure}  account: ${azStorageAccount}
  ${azure}  key: ${azStorageKey}
  " | base64 | tr -d '\n')
EOF
  agentSecretAfter=$( secret_hash ${clusterNamespace} ${clusterName}-agent-config-secret )
fi # end of backupEnabled

if [[ ${customCerts} == true ]]; then
  printf "Using custom certificates for Scylla nodes\n"
  ## method to create proper certs with a subject.
  issuerName="${clusterName}-server-issuer"
  issuer=$( kubectl -n ${clusterNamespace} get ClusterIssuer/${issuerName} 2>/dev/null )
  if [[ -n "${issuer}" ]]; then
    printf "%s\n" "ClusterIssuer/${issuerName} already exists"
  else
    printf "Creating a cert-manager to generate server certificates for Scylla ...\n"
  # Create an issuer from the CA secret
    # use the cert-manager generated certs for the Issuer
    if [[ ${dataCenterName} == 'dc1' ]]; then
      [[ ! -e tls/server ]] && mkdir -p tls/server
      kubectl -n cert-manager get secret cert-manager-webhook-ca -o jsonpath="{.data['ca\.crt']}"  | base64 -d > tls/server/ca.crt
      kubectl -n cert-manager get secret cert-manager-webhook-ca -o jsonpath="{.data['tls\.crt']}" | base64 -d > tls/server/tls.crt
      kubectl -n cert-manager get secret cert-manager-webhook-ca -o jsonpath="{.data['tls\.key']}" | base64 -d > tls/server/tls.key
    fi
    kubectl -n cert-manager delete secret ${issuerName}-secret > /dev/null 2>&1 || true
    kubectl -n cert-manager create secret generic ${issuerName}-secret \
      --from-file=tls.crt=tls/server/tls.crt \
      --from-file=tls.key=tls/server/tls.key \
      --from-file=ca.crt=tls/server/ca.crt \
      -o yaml --dry-run=client | kubectl apply -f -
cat <<EOF | kubectl apply -f - #> /dev/null 2>&1
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: ${issuerName}
  # namespace: ${clusterNamespace}
spec:
  ca:
    secretName: ${issuerName}-secret #cert-manager-webhook-ca #ca-key-pair
EOF
  printf "Waiting for Issuer to become ready...\n"
  if ! kubectl wait --for=condition=Ready "ClusterIssuer/${issuerName}" -n "${clusterNamespace}" --timeout=120s; then
      printf "%s\n" "* * * Error - Timed out waiting for Cert Issuer to become ready"
      exit 1
  fi
  printf "... Done.\n"
  fi # end of else

  printf "Creating the server certificates: ${clusterName}-server-certs with issuer: ${issuerName}\n"
  # make certs for Scylla using the new cert-manager
  # note: the first DNS name is the commonName for role mapping, the rest are SANs
  issuerName="${clusterName}-server-issuer"
  kubectl -n ${clusterNamespace} delete Certificate ${clusterName}-server-certs > /dev/null 2>&1 || true
  dataCenterName1="dc1"
  dataCenterName2="dc2"
  kubectl -n ${clusterNamespace} apply --server-side -f=- <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${clusterName}-server-certs
spec:
  secretName: ${clusterName}-server-certs # Secret where the certificate will be stored.
  duration: 2160h # Validity period (90 days).
  renewBefore: 360h # Renew before expiry (15 days).
  commonName: ${authSuperuserName:-scylla}
  dnsNames:
    - "${authSuperuserName:-scylla}"
    - admin
    - scylla-client.${clusterNamespace}.svc
    - scylla-client-headless.${clusterNamespace}.svc
    - ${clusterName}-${dataCenterName1}-rack1-0.${clusterNamespace}.svc
    - ${clusterName}-${dataCenterName1}-rack2-0.${clusterNamespace}.svc
    - ${clusterName}-${dataCenterName1}-rack3-0.${clusterNamespace}.svc
    - ${clusterName}-${dataCenterName2}-rack1-0.${clusterNamespace}.svc
    - ${clusterName}-${dataCenterName2}-rack2-0.${clusterNamespace}.svc
    - ${clusterName}-${dataCenterName2}-rack3-0.${clusterNamespace}.svc
  issuerRef:
    name: ${issuerName}
    kind: ClusterIssuer
    group: cert-manager.io
  usages:
    - "digital signature"    # Required for TLS handshake
    - "key encipherment"     # Required for key exchange
    - "server auth"
    - "client auth"
EOF
fi # end of customCerts

# scylla.yaml toggles ("" = line active, "# " = commented out). enableAuth turns authentication/authorization
# on; mTLS picks certificate auth instead of username/password and needs enableTLS.
if [[ ${enableAuth} != true ]]; then
  auth="# "
  passAuth="# "
  certAuth="# "
  [[ ${mTLS} == true ]] && printf "WARNING: mTLS=true requires enableAuth=true - mTLS certificate auth is not configured\n"
  printf "Authentication is disabled\n"
elif [[ ${mTLS} == true ]] ; then
  auth=""
  passAuth="# "
  certAuth=""
  printf "Authentication is enabled - Using mTLS certificate authentication for Scylla\n"
  [[ ${enableTLS} == true ]] || printf "WARNING: mTLS=true requires enableTLS=true - client certificates cannot be checked without TLS\n"
else
  auth=""
  passAuth=""
  certAuth="# "
  printf "Authentication is enabled - Using username/password authentication for Scylla\n"
fi
[[ ${enableAlternator} == true ]] && alt=""|| alt="#ALT "; 
# create a configMap to define Scylla options
kubectl -n ${clusterNamespace} delete configmap ${clusterName}-config > /dev/null 2>&1 || true
[[ ${gcs} == "" ]] && CTorG=""|| CTorG="#CTorG "
# Encryption at Rest (local key, no cloud KMS). Generate the key once, reuse it thereafter, and mount it into
# every Scylla pod via the ${clusterName}-encryption-key secret; the scylla.yaml settings are in the configMap below.
ear="#EAR "
if [[ ${encryptionAtRest} == true ]]; then
  {
    ear=""
    CTorG=""   # ensure the racks' volumes:/volumeMounts: parents render for the key mount
    earKeyFile="encryption_keys/system_key"
    if [[ ! -e ${earKeyFile} ]]; then
      mkdir -p encryption_keys
      # Recover a previously-created key from the in-cluster secret if it exists, otherwise generate a new one.
      earExisting=$(kubectl -n ${clusterNamespace} get secret ${clusterName}-encryption-key -o jsonpath='{.data.system_key}' 2>/dev/null | base64 -d 2>/dev/null)
      if [[ -n ${earExisting} ]]; then
        printf "Encryption at Rest: recovering the existing key from the %s-encryption-key secret\n" "${clusterName}"
        printf '%s' "${earExisting}" > ${earKeyFile}
      else
        printf "Encryption at Rest: generating a new local key (LocalFileSystemKeyProviderFactory)\n"
        # scylla key-file format: <cipher_algorithm>:<key_strength_bits>:<base64 key material>
        printf 'AES/CBC/PKCS5Padding:128:%s\n' "$(openssl rand -base64 16)" > ${earKeyFile}
        chmod 600 ${earKeyFile}
        printf "*** Encryption at Rest: BACK UP %s -- losing it makes the encrypted data unrecoverable ***\n" "${earKeyFile}"
      fi
    else
      printf "Encryption at Rest: using existing local key %s\n" "${earKeyFile}"
    fi
    kubectl -n ${clusterNamespace} delete secret ${clusterName}-encryption-key > /dev/null 2>&1 || true
    kubectl -n ${clusterNamespace} create secret generic ${clusterName}-encryption-key --from-file=system_key=${earKeyFile}
  }
fi
certs="#CERTS "
# always generate the configMap (both kubectl and Helm paths mount it via scyllaConfig); the feature flags in
# init.conf decide which scylla.yaml lines are active
{
  printf "Creating a configMap to define the Scylla config properties (scylla.yaml)\n"
  if [[ ${enableTLS} == true ]]; then
    certs=""
    CTorG=""
  else
    certs="#CERTS "
  fi
  if [[ ${customCerts} == true ]]; then
    cust_certs=""
    oper_certs="# "
  else
    cust_certs="# "
    oper_certs=""
  fi
    if [[ ${dbVersion} == "2026"* ]]; then
    rf_rack_valid_keyspaces=${rf_rack_valid_keyspaces:-false}
    else
    rf_rack_valid_keyspaces=${rf_rack_valid_keyspaces:-true}
    fi
  [[ "$(printf '%s\n' "2026.2" "${dbVersion}" | sort -V | head -n1)" == "2026.2" ]] && feature_2026_2="" || feature_2026_2="# "
  # experimental logstor (kvlogstor in init.conf) - needs a build that has it, e.g. a scylladb-releng 2027.1 dev tag
  [[ ${kvlogstor:-false} == true ]] && logstor="" || logstor="# "
  # logstor_disk_size_in_mb is per shard: use logstorDiskSizeMb if set, otherwise size it from the expected data set
  # (record_bytes = key + value + 180 + 40*columns; keys_per_shard = keys*RF/(nodes*shards); / utilization / 1 MiB)
  logstorNodes=$(( ${members:-1} * 3 ))
  logstorSizeSource="fixed via logstorDiskSizeMb"
  if [[ -z ${logstorDiskSizeMb:-} ]]; then
    logstorSizeSource=$(printf "%s keys, %s+%s bytes, %s column(s), RF=%s, %s nodes x %s shards, utilization %s" \
      "${logstorKeys:-1000000}" "${logstorKeyBytes:-4}" "${logstorValueBytes:-1024}" "${logstorColumns:-1}" \
      "${logstorRF:-3}" "${logstorNodes}" "${logstorShardsPerNode:-${dbCpuLimit:-1}}" "${logstorTargetUtilization:-0.7}")
    logstorDiskSizeMb=$(awk -v k="${logstorKeys:-1000000}" -v kb="${logstorKeyBytes:-4}" -v vb="${logstorValueBytes:-1024}" \
      -v c="${logstorColumns:-1}" -v rf="${logstorRF:-3}" -v n="${logstorNodes}" -v s="${logstorShardsPerNode:-${dbCpuLimit:-1}}" \
      -v u="${logstorTargetUtilization:-0.7}" 'BEGIN {
        mb = (k * rf / (n * s)) * (kb + vb + 180 + 40 * c) / u / 1048576
        printf "%d\n", (mb == int(mb)) ? mb : int(mb) + 1 }')
  fi
  if [[ ${kvlogstor:-false} == true ]]; then
    printf "logstor: %s MB per shard (%s)\n" "${logstorDiskSizeMb}" "${logstorSizeSource}"
    # warn when logstor alone would not fit in the per-node data volume (dbCapacity, e.g. 100Gi)
    logstorNodeMb=$(( logstorDiskSizeMb * ${logstorShardsPerNode:-${dbCpuLimit:-1}} ))
    dbCapacityMb=$(awk -v c="${dbCapacity}" 'BEGIN { n = c + 0; u = substr(c, length(n "") + 1)
      f = (u == "Ti") ? 1048576 : (u == "Gi") ? 1024 : (u == "Mi") ? 1 : (u == "T") ? 953674 : (u == "G") ? 953.7 : (u == "M") ? 0.9537 : 0
      printf "%d\n", n * f }')
    if [[ ${dbCapacityMb} -gt 0 && ${logstorNodeMb} -gt ${dbCapacityMb} ]]; then
      printf "WARNING: logstor needs %s MB per node (%s MB x %s shards) but dbCapacity is %s (%s MB)\n" \
        "${logstorNodeMb}" "${logstorDiskSizeMb}" "${logstorShardsPerNode:-${dbCpuLimit:-1}}" "${dbCapacity}" "${dbCapacityMb}"
    fi
  fi
    
  # Superuser name/password for the config map. Single-quote the default salted password
  # assignment below so the '$' chars in the SHA-512 crypt hash ($6$...) are NOT expanded by
  # bash. Referencing the variable inside the (unquoted) heredoc inserts the value literally
  # without re-expanding those '$'. The quotes around the values in the heredoc itself are
  # literal to bash (heredocs don't honor quoting) and exist only for the YAML parser.
  # Both can be overridden from init.conf.
  authSuperuserName="${authSuperuserName:-scylla}"
  if [[ -z ${authSuperuserSaltedPassword:-} ]]; then
    authSuperuserSaltedPassword='$6$nkFE6Zuv5vfAAiaN$3FEqbteROUgOTVcd4Gz0CrR6BptX4mf.4Mh9eb9LXIQNDjWLUA9e67Iu4HQXlPA.S8l.7Gt4oTKmfnqaufikA/'
  fi
  # generate the configMap
  kubectl -n ${clusterNamespace} apply --server-side -f=- <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${clusterName}-config
data:
  scylla.yaml: |
    ${logstor}experimental_features: ["logstor"]
    ${logstor}logstor_disk_size_in_mb: ${logstorDiskSizeMb}
    api_address: 0.0.0.0
    ${auth}authorizer: CassandraAuthorizer
    ${passAuth}authenticator: PasswordAuthenticator
    # starting with 2026.2 the superuser is not preset/hardcoded/default (set via authSuperuserName/authSuperuserSaltedPassword in init.conf; the pw is a SHA-512 crypt hash)
    ${auth}${feature_2026_2}auth_superuser_name: '${authSuperuserName}'
    ${auth}${feature_2026_2}auth_superuser_salted_password: '${authSuperuserSaltedPassword}'
    # uncomment to disable non-TLS ports
    # ${certAuth}native_transport_port: 9142
    # ${certAuth}native_shard_aware_transport_port: 19142
    ${certAuth}authenticator: com.scylladb.auth.CertificateAuthenticator
    ${certAuth}auth_certificate_role_queries:
    ${certAuth}  - source: ALTNAME
    ${certAuth}    query: DNS=([^,\s]+)
    ${certAuth}  - source: SUBJECT
    ${certAuth}    query: CN\s*=\s*([^,\s]+)
    # Override defaults:
    audit: none
    auto_snapshot: false
    compaction_static_shares: 100
    rf_rack_valid_keyspaces: ${rf_rack_valid_keyspaces}
    ${feature_2026_2}enforce_rack_list: ${enforce_rack_list:-true}
    sstable_compression_dictionaries_retrain_period_in_seconds: 600 # 86400 (24 hours)
    sstable_compression_dictionaries_autotrainer_tick_period_in_seconds: 180 # 900 (15 minutes)
    sstable_compression_dictionaries_min_training_dataset_bytes: 1048576 # 1073741824 (1GB)
    # hinted_handoff_enabled: false
    # enable_repair_based_node_ops: true
    # allowed_repair_based_node_ops: replace,removenode,rebuild
    # Native Backup
    ${useS3}object_storage_endpoints:
    ${awss3}- name: s3.${awsRegion}.amazonaws.com
    ${awss3}  port: 443
    ${awss3}  https: true
    ${awss3}  aws_region: ${awsRegion}
    ${seaweedfs}- name: seaweedfs-s3.seaweedfs
    ${seaweedfs}  port: 8333
    ${seaweedfs}  https: false
    ${seaweedfs}  aws_region: local
    # Cert options
    ${certs}client_encryption_options:
      ${certs}enabled: ${enableTLS}
      ${certs}${certAuth}require_client_auth: true
      ${certs}optional: false
      ${certs}# priority_string: "SECURE128:-VERS-ALL:+VERS-TLS1.3"
      ${certs}${cust_certs}certificate: /var/run/secrets/${clusterName}-server-certs/tls.crt
      ${certs}${cust_certs}keyfile:     /var/run/secrets/${clusterName}-server-certs/tls.key
      ${certs}${cust_certs}truststore:  /var/run/secrets/${clusterName}-server-certs/ca.crt
      ${certs}# these certs and keys are generated by the operator and sent to client
      ${certs}${oper_certs}certificate: /var/run/secrets/scylla-operator.scylladb.com/scylladb/serving-certs/tls.crt
      ${certs}${oper_certs}keyfile:     /var/run/secrets/scylla-operator.scylladb.com/scylladb/serving-certs/tls.key
      ${certs}# operator CA bundle to validate client certs
      ${certs}${oper_certs}truststore:  /var/run/configmaps/scylla-operator.scylladb.com/scylladb/client-ca/ca-bundle.crt
    ${certs}server_encryption_options:
      ${certs}enabled: ${enableTLS}
      ${certs}internode_encryption: all # none, all, dc, rack
      ${certs}${cust_certs}certificate: /var/run/secrets/${clusterName}-server-certs/tls.crt
      ${certs}${cust_certs}keyfile:     /var/run/secrets/${clusterName}-server-certs/tls.key
      ${certs}${cust_certs}truststore:  /var/run/secrets/${clusterName}-server-certs/ca.crt
      ${certs}${oper_certs}certificate: /var/run/secrets/scylla-operator.scylladb.com/scylladb/serving-certs/tls.crt
      ${certs}${oper_certs}keyfile:     /var/run/secrets/scylla-operator.scylladb.com/scylladb/serving-certs/tls.key
      ${certs}${oper_certs}truststore:  /var/run/configmaps/scylla-operator.scylladb.com/scylladb/serving-ca/ca-bundle.crt
    # Encryption at Rest - local key (no cloud KMS). Key mounted from the ${clusterName}-encryption-key secret.
    ${ear}system_info_encryption:
    ${ear}  enabled: true
    ${ear}  key_provider: LocalFileSystemKeyProviderFactory
    ${ear}  secret_key_file: /etc/scylla/encryption_keys/system_key
    ${ear}user_info_encryption:
    ${ear}  enabled: true
    ${ear}  cipher_algorithm: AES/CBC/PKCS5Padding
    ${ear}  secret_key_strength: 128
    ${ear}  key_provider: LocalFileSystemKeyProviderFactory
    ${ear}  secret_key_file: /etc/scylla/encryption_keys/system_key
EOF
}

if [[ ${helmEnabled} == true ]]; then
  printf "Creating the ScyllaCluster resource via Helm\n"
  templateFile="templateClusterHelm.yaml"
else
  printf "Creating the ScyllaCluster resource via Kubectl\n"
  templateFile="templateCluster.yaml"
fi
#
[[ ${dataCenterName} == "dc2" ]] && mdc="" || mdc="#MDC "
yaml=${clusterNamespace}-${clusterName}.ScyllaCluster.yaml
if ! cat ${templateFile} | sed \
    -e "s|NAMESPACE|${clusterNamespace}|g" \
    -e "s|CLUSTERNAME|${clusterName}|g" \
    -e "s|DBREPOSITORY|${dbRepository}|g" \
    -e "s|DBVERSION|${dbVersion}|g" \
    -e "s|DEVMODE|${developerMode}|g" \
    -e "s|MEMBERS|${members}|g" \
    -e "s|AGENTVERSION|${agentVersion}|g" \
    -e "s|DATACENTER|${dataCenterName}|g" \
    -e "s|CAPACITY|${dbCapacity}|g" \
    -e "s|CPULIMIT|${dbCpuLimit}|g" \
    -e "s|MEMORYLIMIT|${dbMemoryLimit}|g" \
    -e "s|S3BUCKETNAME|${s3BucketName}|g" \
    -e "s|BACKUPLOCATION|${backupLocation}|g" \
    -e "s|GCSBUCKETNAME|${gcsBucketName}|g" \
    -e "s|#BAK |${bak}|g" \
    -e "s|#GCS |${gcs}|g" \
    -e "s|#MDC |${mdc}|g" \
    -e "s|#ALT |${alt}|g" \
    -e "s|#CLOUD |${cloud}|g" \
    -e "s|TOPOLOGYKEY|${topologyKey}|g" \
    -e "s|ZONE1|${ZONE1}|g" \
    -e "s|ZONE2|${ZONE2}|g" \
    -e "s|ZONE3|${ZONE3}|g" \
    -e "s|#DEV |${dev}|g" \
    -e "s|#PROD |${prod}|g" \
    -e "s|#CTorG |${CTorG}|g" \
    -e "s|#CERTS |${certs}|g" \
    -e "s|#CUSTC |${cust_certs}|g" \
    -e "s|#EAR |${ear}|g" \
    -e "s|WRITEISOLATION|${writeIsolation}|g" \
    -e "s|EXTERNAL-SEED-1|${externalSeeds[0]}|g" \
    -e "s|EXTERNAL-SEED-2|${externalSeeds[1]}|g" \
    -e "s|EXTERNAL-SEED-3|${externalSeeds[2]}|g" \
    -e "s|BROADCASTNODESTYPE|${broadcastNodesType}|g" \
    -e "s|BROADCASTCLIENTSTYPE|${broadcastClientsType}|g" \
    -e "s|NODESERVICETYPE|${nodeServiceType}|g" \
    -e "s|NODESELECTOR|${nodeSelector1}|g" \
    > ${yaml}; then
  printf "* * * Error: could not render %s for platform %s\n" "${yaml}" "${cloudProvider}" >&2
  exit 1
fi
if grep -Eq 'DBREPOSITORY|TOPOLOGYKEY|ZONE[123]|MEMBERS|NODESELECTOR' "${yaml}"; then
  printf "* * * Error: unresolved template token in %s\n" "${yaml}" >&2
  exit 1
fi
if [[ ${helmEnabled} == true ]]; then
  if ! helm upgrade --install scylla scylla/scylla --create-namespace --namespace ${clusterNamespace} -f ${yaml}; then
    printf "* * * Error: Helm could not apply the Scylla cluster\n" >&2
    exit 1
  fi
else
  if ! kubectl -n ${clusterNamespace} apply -f ${yaml}; then
    printf "* * * Error: kubectl could not apply the Scylla cluster\n" >&2
    exit 1
  fi
fi

# wait
printf "Waiting for ScyllaCluster/scylla resources to be ready within ${waitPeriod} \n" 
sleep 3 
# annotate the service account with the GCP service account email if using GCS for backup on GKE - this is needed for Workload Identity to work and allow the operator to access GCS using the annotated service account
[[ -s gcs-service-account.json && ${cloudProvider} == "gke" && -n ${gkeServiceAccount} ]] && kubectl annotate serviceaccount --namespace ${clusterNamespace} ${clusterName}-member iam.gke.io/gcp-service-account=${gkeServiceAccount} --overwrite

# The agent secrets are mounted with subPath, so Kubernetes never refreshes them
# in a running pod - without this a rotated GCS key or a changed backup endpoint
# is written to the secret and silently ignored by the agents. Only rolls when
# the content actually changed and the racks already exist, so a first deploy
# and a no-op re-run do not restart anything.
if [[ ( -n ${gcsSecretBefore} && ${gcsSecretBefore} != ${gcsSecretAfter} ) ||
      ( -n ${agentSecretBefore} && ${agentSecretBefore} != ${agentSecretAfter} ) ]]; then
  if [[ -n $( kubectl -n ${clusterNamespace} get sts -l scylla/cluster=${clusterName} -o name 2>/dev/null ) ]]; then
    printf "Manager agent credentials changed - restarting the racks to remount the secret\n"
    kubectl -n ${clusterNamespace} rollout restart sts -l scylla/cluster=${clusterName}
  fi
fi

kubectl -n ${clusterNamespace} wait ScyllaCluster/${clusterName} --for=condition=Available=True --timeout=${waitPeriod}
# Port 10000 is used for the Scylla REST API - patch the service to add this port if not already present
svc_json=$(kubectl -n ${clusterNamespace} get svc ${clusterName}-client -o json)
port_exists=$(echo "$svc_json" | jq '.spec.ports[] | select(.name=="api" or .port==10000)' )
if [ -z "$port_exists" ]; then
  printf "Patching the ${clusterName}-client service to add the api port 10000\n"
  kubectl -n ${clusterNamespace} patch svc ${clusterName}-client --type json -p='[{"op":"add","path":"/spec/ports/-","value":{"port":10000,"name":"api","protocol":"TCP"}}]'
fi
printf "Nodes and their IP addresses:\n"
kubectl -n ${clusterNamespace} get pods \
  ${clusterName}-${dataCenterName}-rack1-0 \
  ${clusterName}-${dataCenterName}-rack2-0 \
  ${clusterName}-${dataCenterName}-rack3-0 -o json \
  | jq -r '.items[] | "\t\(.metadata.name)\t\(.status.podIP)"'

# # create client certificates using cert-manager - this is needed to create a proper cert with SN with a CN
if [[ ${customCerts} == true || ${mTLS} == true ]]; then

# kubectl -n ${clusterNamespace} delete Certificate ${clusterName}-client-certs > /dev/null 2>&1
# generate the client certificate using the new cert-manager
  printf "Creating the client certificates: ${clusterName}-client-certs with issuer: ${issuerName}\n"
  [[ $( kubectl get ns ${scyllaManagerNamespace} 2>/dev/null ) ]] || kubectl create ns ${scyllaManagerNamespace}
  for ns in ${clusterNamespace} ${scyllaManagerNamespace}; do
  kubectl -n ${ns} delete Certificate ${clusterName}-client-certs > /dev/null 2>&1  || true
  kubectl -n ${ns} apply --server-side -f=- <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${clusterName}-client-certs
spec:
  secretName: ${clusterName}-client-certs # Secret where the certificate will be stored.
  duration: 2160h # Validity period (90 days).
  renewBefore: 360h # Renew before expiry (15 days).
  commonName: ${authSuperuserName:-scylla}
  dnsNames:
    - "${authSuperuserName:-scylla}"
    - admin
  issuerRef:
    name: ${issuerName}
    kind: ClusterIssuer
    group: cert-manager.io
  usages:
    - "digital signature"    # Required for TLS handshake
    - "key encipherment"     # Required for key exchange
    - "client auth"
EOF
# dns names but not needed
    # - ${clusterName}-client.${clusterNamespace}.svc
    # - ${clusterName}-client-external.${clusterNamespace}.svc
  done
fi # end of mTLS or customCerts

printf "Scylla Cluster resources created successfully.\n"
if [[ ${clusterOnly} == true ]]; then
  printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
  [[ ${dataCenterName} == 'dc1' ]] && ./port_forward.bash
  exit 0
fi

# if [[ ${helmEnabled} == false ]]; then
case "${cloudProvider}" in
  eks) defaultStorageClass="gp2" ;;
  oke) defaultStorageClass="oci-bv" ;;
  aks) defaultStorageClass="managed-csi" ;;
  *)   defaultStorageClass="standard" ;;
esac
prometheusStorage=""
if [[ ${cloudProvider} == "oke" ]]; then
  prometheusStorage=$(cat <<EOF
  storage:
    volumeClaimTemplate:
      spec:
        storageClassName: ${defaultStorageClass}
        accessModes:
          - ReadWriteOnce
        resources:
          requests:
            storage: ${monitoringCapacity}
EOF
)
fi
# Install the monitor resource
printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Creating the ScyllaDBMonitoring resources for cluster: ${clusterName}\n"
[[ $( kubectl get ns ${clusterNamespace} 2>/dev/null ) ]] || kubectl create ns ${clusterNamespace}
yaml=${clusterNamespace}-${clusterName}.ScyllaDBMonitoring.yaml
if ! sed \
    -e "s|CLUSTERNAME|${clusterName}|g" \
    -e "s|NAMESPACE|${clusterNamespace}|g" \
    -e "s|STORAGECLASS|${defaultStorageClass}|g" \
    -e "s|MONITORCAPACITY|${monitoringCapacity}|g" \
    -e "s|NODESELECTOR|${nodeSelector0}|g" \
    -e "s|GRAFANAANONYMOUS|${grafanaAnonymous:-false}|g" \
    templateDBMonitoring.yaml > ${yaml}; then
  printf "* * * Error: could not render %s\n" "${yaml}" >&2
  exit 1
fi
if grep -Eq 'CLUSTERNAME|NAMESPACE|STORAGECLASS|MONITORCAPACITY|NODESELECTOR|GRAFANAANONYMOUS' "${yaml}"; then
  printf "* * * Error: unresolved monitoring template token in %s\n" "${yaml}" >&2
  exit 1
fi
if ! kubectl -n ${clusterNamespace} apply --server-side -f ${yaml}; then
  printf "* * * Error: could not apply %s\n" "${yaml}" >&2
  exit 1
fi
# fi

sleep 5
# patch the configMap to update the grafana.ini file to reduce the number of dashboards to master
# kubectl apply -n ${clusterNamespace} --server-side -f=https://raw.githubusercontent.com/scylladb/scylla-operator/master/examples/monitoring/v1alpha1/prometheus.clusterrole.yaml
# kubectl apply -n ${clusterNamespace} --server-side -f=https://raw.githubusercontent.com/scylladb/scylla-operator/master/examples/monitoring/v1alpha1/prometheus.clusterrolebinding.yaml
# kubectl apply -n ${clusterNamespace} --server-side -f=https://raw.githubusercontent.com/scylladb/scylla-operator/master/examples/monitoring/v1alpha1/prometheus.service.yaml
# kubectl apply -n ${clusterNamespace} --server-side -f=https://raw.githubusercontent.com/scylladb/scylla-operator/master/examples/monitoring/v1alpha1/prometheus.yaml

[[  $( kubectl get serviceaccount -n ${clusterNamespace} "${clusterName}-prometheus" 2>/dev/null ) ]] || kubectl -n ${clusterNamespace} create serviceaccount "${clusterName}-prometheus"

kubectl -n ${clusterNamespace} apply --server-side -f=- <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: "prometheus"
rules:
  - apiGroups: [""]
    resources:
      - nodes
      - nodes/metrics
      - services
      - endpoints
      - pods
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources:
      - configmaps
    verbs: ["get"]
  - apiGroups:
      - discovery.k8s.io
    resources:
      - endpointslices
    verbs: ["get", "list", "watch"]
  - apiGroups:
      - networking.k8s.io
    resources:
      - ingresses
    verbs: ["get", "list", "watch"]
  - nonResourceURLs: ["/metrics"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: "prometheus"
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: prometheus
subjects:
  - kind: ServiceAccount
    name: "${clusterName}-prometheus"
    namespace: ${clusterNamespace}
---
apiVersion: v1
kind: Service
metadata:
  name: ${clusterName}-prometheus
spec:
  type: ClusterIP
  selector:
      app.kubernetes.io/name: prometheus
      app.kubernetes.io/instance: prometheus
      operator.prometheus.io/name: prometheus
      prometheus: prometheus
  ports:
    - name: web
      protocol: TCP
      port: 9090
---
apiVersion: monitoring.coreos.com/v1
kind: Prometheus
metadata:
  name: "prometheus"
spec:
  serviceAccountName: "${clusterName}-prometheus"
  serviceName: "${clusterName}-prometheus"
  resources:
    requests: { cpu: "500m", memory: "1Gi" }
    limits:   { cpu:    "2", memory: "2Gi" }
  version: "${prometheusVersion}" # "v3.7.2"
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    fsGroup: 65534
${prometheusStorage}
  web:
    pageTitle: "ScyllaDB Prometheus"
# [selectors]
  # {} = all namespaces (unset = only this namespace): picks up the scylla-manager ServiceMonitor
  # in scyllaManagerNamespace and, for multi-DC, the other DC's ServiceMonitors and rules -
  # the label selectors below still limit it to Scylla monitoring objects
  serviceMonitorNamespaceSelector: {}
  serviceMonitorSelector:
    matchExpressions:
      - key: scylla-operator.scylladb.com/scylladbmonitoring-name
        operator: In
        values: ["${clusterName}", "scylla1", "scylla2"]
    # matchLabels:
    #   scylla-operator.scylladb.com/scylladbmonitoring-name: "${clusterName}"
  ruleNamespaceSelector: {}
  ruleSelector:
    matchExpressions:
      - key: scylla-operator.scylladb.com/scylladbmonitoring-name
        operator: In
        values: ["${clusterName}", "scylla1", "scylla2"]
    # matchLabels:
    #   scylla-operator.scylladb.com/scylladbmonitoring-name: "${clusterName}"
# [/selectors]
  alerting:
    alertmanagers:
      - name: "scylla-monitoring"
        port: web
EOF

# the operator creates the Grafana ConfigMaps and Deployment asynchronously after the
# ScyllaDBMonitoring apply - wait for them, or every patch below hits NotFound
printf "Waiting for the operator to create the Grafana objects\n"
for ((i = 0; i < 60; i++)); do
  kubectl -n ${clusterNamespace} get configmap/${clusterName}-grafana-configs configmap/${clusterName}-grafana-provisioning \
    deployment/${clusterName}-grafana > /dev/null 2>&1 && break
  sleep 5
done
(( i < 60 )) || printf "* * * Grafana objects did not appear within 300s - is the scylla-operator running?\n" >&2

# Patch to set the default dashboard to scylla-overview.master.json and set the scrape interval
printf "Patching the Grafana config to set the default dashboard to scylla-overview.master.json\n"
kubectl -n ${clusterNamespace} get configmap ${clusterName}-grafana-configs -o yaml \
  | sed -e 's|default_home.*json|default_home_dashboard_path = /var/run/dashboards/scylladb/scylladb-master/scylla-overview.master.json|' \
  | kubectl -n ${clusterNamespace} apply set-last-applied --create-annotation=true -f -
kubectl -n ${clusterNamespace} get configmap ${clusterName}-grafana-configs -o yaml \
  | sed -e 's|default_home.*json|default_home_dashboard_path = /var/run/dashboards/scylladb/scylladb-master/scylla-overview.master.json|' \
  | kubectl -n ${clusterNamespace} apply -f -
# Grafana 13 downloads 18 plugins (~0.5GB) on every start, core datasources included; the dashboards
# only use prometheus, which is not bundled in the image. disable_plugins also drops a plugin from that
# download list, so only prometheus is fetched (~55MB).
grafanaUnusedPlugins="elasticsearch,grafana-advisor-app,grafana-exploretraces-app,grafana-lokiexplore-app,grafana-metricsdrilldown-app,grafana-postgresql-datasource,grafana-pyroscope-app,grafana-pyroscope-datasource,influxdb,jaeger,loki,mssql,mysql,opentsdb,stackdriver,tempo,zipkin"
grafanaIni=$(kubectl -n ${clusterNamespace} get configmap ${clusterName}-grafana-configs -o jsonpath='{.data.grafana\.ini}')
if [[ -n ${grafanaIni} && ${grafanaIni} != *"[plugins]"* ]]; then
  printf "Patching the Grafana config to skip downloading the plugins the dashboards do not use\n"
  kubectl -n ${clusterNamespace} patch configmap ${clusterName}-grafana-configs --type merge \
    -p "$(jq -n --arg ini "${grafanaIni}"$'\n\n[plugins]\ndisable_plugins = '"${grafanaUnusedPlugins}" '{data: {"grafana.ini": $ini}}')"
fi
printf "Patching the Grafana config for the prometheus source setting the scrape interval to ${scrape_interval}\n"
kubectl -n ${clusterNamespace} get configmap ${clusterName}-grafana-provisioning -o yaml \
  | sed -e "s|timeInterval:.*|timeInterval: \"$scrape_interval\"|" \
  | kubectl -n ${clusterNamespace} apply set-last-applied --create-annotation=true -f -
kubectl -n ${clusterNamespace} get configmap ${clusterName}-grafana-provisioning -o yaml \
  | sed -e "s|timeInterval:.*|timeInterval: \"$scrape_interval\"|" \
  | kubectl -n ${clusterNamespace} apply -f -

# add scylla-manager datasource for the manager dashboard to query cluster information from prometheus
printf "Manager dashboard will use Prometheus datasource for metrics\n"

printf "Patching the Grafana deployment to just use the most recent dashboards\n"
# Recreate stops the old pod before starting the new one (never 2 Grafana pods), and
# revisionHistoryLimit 0 lets Kubernetes garbage-collect the superseded ReplicaSet.
# The operator caps /var/lib/grafana at 100Mi. Grafana 13's plugin download filled it and got the pod
# evicted about once a minute; disable_plugins above cuts it to ~55MB, and 1Gi leaves room for any
# plugin a later Grafana adds to its default download list.
grafanaStorageSizeLimit="1Gi"
storageIndex=$(kubectl -n ${clusterNamespace} get deployment ${clusterName}-grafana -o json \
  | jq '.spec.template.spec.volumes | map(.name) | index("grafana-storage")')
storagePatch=""
if [[ ${storageIndex} =~ ^[0-9]+$ ]]; then
  # the test op makes the patch fail rather than resize the wrong volume if the operator reorders them
  storagePatch="{\"op\": \"test\", \"path\": \"/spec/template/spec/volumes/${storageIndex}/name\", \"value\": \"grafana-storage\"},
  {\"op\": \"replace\", \"path\": \"/spec/template/spec/volumes/${storageIndex}/emptyDir\", \"value\": {\"sizeLimit\": \"${grafanaStorageSizeLimit}\"}},"
else
  printf "* * * Warning: no grafana-storage volume in the Grafana deployment - leaving its size limit alone\n" >&2
fi
# The operator's gzip init container starts with a plain mkdir in an emptyDir, which outlives a node (or
# Docker Desktop) restart: it then fails with "File exists" and crash-loops until the pod is deleted.
# Empty the volume first so the init container can run again in the same pod.
initCleanup='rm -rf /var/run/decompressed-configmaps/*'
initPatch=$(kubectl -n ${clusterNamespace} get deployment ${clusterName}-grafana -o json \
  | jq -r --arg cleanup "${initCleanup}" '.spec.template.spec.initContainers[0]
      | select(.name == "gzip" and (.args | length) == 1)
      | .args[0] as $script
      | (if ($script | startswith($cleanup)) then $script else $cleanup + "\n" + $script end) as $new
      | [{op: "test", path: "/spec/template/spec/initContainers/0/name", value: "gzip"},
         {op: "replace", path: "/spec/template/spec/initContainers/0/args/0", value: $new}]
      | map(tojson) | join(",") + ","')
[[ -n ${initPatch} ]] || printf "* * * Warning: unexpected Grafana init container - leaving its script alone\n" >&2
patchOut=$(kubectl -n ${clusterNamespace} patch deployment ${clusterName}-grafana --type='json' \
  -p="[
  ${storagePatch}
  ${initPatch}
  {
    \"op\": \"replace\",
    \"path\": \"/spec/template/spec/initContainers/0/volumeMounts\",
    \"value\": [
      {\"name\": \"decompressed-configmaps\", \"mountPath\": \"/var/run/decompressed-configmaps\"},
      {\"name\": \"scylladb-master\", \"mountPath\": \"/var/run/configmaps/grafana-scylladb-dashboards/scylladb-master\"},
      {\"name\": \"manager-3\", \"mountPath\": \"/var/run/configmaps/grafana-scylladb-dashboards/manager-3\"}
    ]
  },
  {\"op\": \"replace\", \"path\": \"/spec/strategy\", \"value\": {\"type\": \"Recreate\"}},
  {\"op\": \"add\", \"path\": \"/spec/revisionHistoryLimit\", \"value\": 0}
  ]")
printf "%s\n" "${patchOut}"
# a re-run leaves the pod template unchanged, so no rollout happens - restart so Grafana re-reads grafana.ini
[[ ${patchOut} == *"(no change)"* ]] && kubectl -n ${clusterNamespace} rollout restart deployment ${clusterName}-grafana
kubectl -n ${clusterNamespace} rollout status deployment ${clusterName}-grafana --timeout=5m

# wait for the grafana deployment to be ready
kubectl -n ${clusterNamespace} wait scylladbmonitoring/${clusterName} --for=condition=Available=True --timeout=90s
username=$( kubectl -n ${clusterNamespace} get secret/${clusterName}-grafana-admin-credentials --template '{{ index .data "username" }}' | base64 -d )
password=$( kubectl -n ${clusterNamespace} get secret/${clusterName}-grafana-admin-credentials --template '{{ index .data "password" }}' | base64 -d )
printf  "\nGrafana credentials: \n\tUsername: ${username} \n\tPassword: ${password} \n\n"

# Install Scylla Manager
printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
if [[ ${helmEnabled} == true ]]; then
  printf "Creating the ScyllaManager resources via Helm\n"
  templateFile="templateManagerHelm.yaml"
else
  printf "Creating the ScyllaManager resources via Kubectl\n"
  templateFile="templateManager.yaml"
fi
[[ $( kubectl get ns ${scyllaManagerNamespace} 2>/dev/null ) ]] || kubectl create ns ${scyllaManagerNamespace}

if [[ ${customCerts} == true ]]; then
  printf "Using custom certificates for Scylla Manager\n"
  # issuerName="${clusterName}-client-issuer"
# make certs for Scylla Manager using the new cert-manager
# note: the first DNS name is the commonName for role mapping, the rest are SANs
kubectl -n ${scyllaManagerNamespace} apply --server-side -f=- <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: scylla-manager-certs
  namespace: ${scyllaManagerNamespace}
spec:
  secretName: scylla-manager-certs
  commonName: ${authSuperuserName:-scylla}
  dnsNames:
    - "${authSuperuserName:-scylla}"
    - "*.${scyllaManagerNamespace}.svc"
    - "*.${scyllaManagerNamespace}.svc.cluster.local"
  issuerRef:
    name: ${issuerName}
    kind: ClusterIssuer
  usages:
    - "digital signature"    # Required for TLS handshake
    - "key encipherment"     # Required for key exchange
    - "server auth"
    - "client auth"
EOF
fi

kubectl -n ${scyllaManagerNamespace} delete configmap scylla-manager-config > /dev/null 2>&1 || true
yaml=${clusterNamespace}-${clusterName}.ScyllaManager.yaml
if ! sed \
    -e "s|NAMESPACE|${scyllaManagerNamespace}|g" \
    -e "s|DBREPOSITORY|${dbRepository}|g" \
    -e "s|DBVERSION|${dbVersion}|g" \
    -e "s|DEVMODE|${developerMode}|g" \
    -e "s|AGENTVERSION|${agentVersion}|g" \
    -e "s|DATACENTER|${dataCenterName}|g" \
    -e "s|MANAGERVERSION|${managerVersion}|g" \
    -e "s|MANAGERCPULIMIT|${managerCpuLimit}|g" \
    -e "s|MANAGERMEMORYLIMIT|${managerMemoryLimit}|g" \
    -e "s|MANAGERMEMBERS|${managerMembers}|g" \
    -e "s|MANAGERDBCAPACITY|${managerDbCapacity}|g" \
    -e "s|MANAGERDBCPULIMIT|${managerDbCpuLimit}|g" \
    -e "s|MANAGERDBMEMORYLIMIT|${managerDbMemoryLimit}|g" \
    -e "s|STORAGECLASS|${defaultStorageClass}|g" \
    -e "s|NODESELECTOR|${nodeSelector0}|g" \
    -e "s|#DEV |${dev}|g" \
    -e "s|#PROD |${prod}|g" \
    -e "s|CLUSTERNAME|${clusterName}|g" \
    -e "s|#CUSTC |${certAuth}|g" \
    ${templateFile} > ${yaml}; then
  printf "* * * Error: could not render %s\n" "${yaml}" >&2
  exit 1
fi
if grep -Eq 'NAMESPACE|DBREPOSITORY|DBVERSION|DEVMODE|AGENTVERSION|DATACENTER|MANAGERVERSION|MANAGER(CPU|MEMORY|MEMBERS|DB)|STORAGECLASS|NODESELECTOR|CLUSTERNAME' "${yaml}"; then
  printf "* * * Error: unresolved Manager template token in %s\n" "${yaml}" >&2
  exit 1
fi
if [[ ${helmEnabled} == true ]]; then
  if ! helm upgrade --install scylla-manager scylla/scylla-manager --create-namespace --namespace ${scyllaManagerNamespace} -f ${yaml}; then
    printf "* * * Error: Helm could not apply Scylla Manager\n" >&2
    exit 1
  fi
  # the chart has no hook for extra volumes - mount the mTLS client certs as templateManager.yaml does
  # (strategic merge keys on name, so re-running is idempotent)
  if [[ ${mTLS} == true ]]; then
    kubectl -n ${scyllaManagerNamespace} patch deployment scylla-manager --type=strategic -p "
spec:
  template:
    spec:
      containers:
      - name: scylla-manager
        volumeMounts:
        - name: ${clusterName}-client-certs
          readOnly: true
          mountPath: /var/run/secrets/scylla-client-certs/
      volumes:
      - name: ${clusterName}-client-certs
        secret:
          secretName: ${clusterName}-client-certs
          defaultMode: 420
"
  fi
else
  if ! kubectl -n ${scyllaManagerNamespace} apply --server-side -f ${yaml}; then
    printf "* * * Error: kubectl could not apply Scylla Manager\n" >&2
    exit 1
  fi
fi
# wait for the scylla-manager deployment to be ready
kubectl -n ${scyllaManagerNamespace} wait deployment/scylla-manager --for=condition=Available=True --timeout=${waitPeriod}

# create a ServiceMonitor for Prometheus to scrape Scylla Manager metrics
kubectl apply --server-side -f=- <<EOF
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: scylla-manager
  namespace: ${scyllaManagerNamespace}
  labels:
    app.kubernetes.io/name: scylla-manager
    release: monitoring
    scylla-operator.scylladb.com/scylladbmonitoring-name: ${clusterName}
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: scylla-manager
  endpoints:
  - port: metrics
    interval: 30s
EOF

# add some permissions to the scylla and scylla-manager service accounts
printf "Updating permissions for the Scylla and Scylla Manager service accounts\n"
kubectl apply --server-side -f=- <<EOF #role-fix.yaml
kind: Role
apiVersion: rbac.authorization.k8s.io/v1
metadata:
  namespace: ${clusterNamespace}
  name: scylla-member-pod-watcher
rules:
- apiGroups: [""]
  resources: ["pods"]
  verbs: ["get", "list", "watch"]

---
kind: RoleBinding
apiVersion: rbac.authorization.k8s.io/v1
metadata:
  name: scylla-member-pod-watcher-binding
  namespace: ${clusterNamespace}
subjects:
- kind: ServiceAccount
  name: ${clusterName}-member
  namespace: ${clusterNamespace}
roleRef:
  kind: Role
  name: scylla-member-pod-watcher
  apiGroup: rbac.authorization.k8s.io

---
kind: Role
apiVersion: rbac.authorization.k8s.io/v1
metadata:
  namespace: scylla-manager
  name: scylla-member-pod-watcher
rules:
- apiGroups: [""]
  resources: ["pods"]
  verbs: ["get", "list", "watch"]

---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: scylla-manager-pod-watcher-binding
  namespace: scylla-manager
subjects:
- kind: ServiceAccount
  name: scylla-manager-member
  namespace: scylla-manager
roleRef:
  kind: Role
  name: scylla-member-pod-watcher
  apiGroup: rbac.authorization.k8s.io
EOF
printf "Scylla Manager deployed successfully.\n"

printf "Adding/Updating the Scylla Manager repair tasks and updating cluster passwords - running update_scylla_manager.bash.\n"
./update_scylla_manager.bash

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
# open up ports for Grafana, Scylla client (non-TLS and TLS), and SeaweedFS S3
kubectl -n ${clusterNamespace} wait deployment/${clusterName}-grafana  --for=condition=Available=True --timeout=90s
 
# forward ports to a headless client service
printf "Forwarding ports to the ${clusterName}-client-headless service for accessing Scylla and Grafana dashboards\n"
[[ ${dataCenterName} == 'dc1' ]] && ./port_forward.bash
  
date
