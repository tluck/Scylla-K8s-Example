#!/usr/bin/env bash

set -o pipefail
trap 'rc=$?; printf "* * * %s failed at line %d (exit %d)\n" "${BASH_SOURCE[0]##*/}" "${LINENO}" "$rc" >&2' ERR

date

if [[ ! -e init.conf ]]; then
  printf "* * * Error: init.conf not found in %s — run from the repo root\n" "$PWD" >&2
  exit 1
else
  if ! source init.conf; then
    printf "* * * Error: sourcing init.conf\n" >&2
    exit 1
  fi
fi

if [[ ${1:-} == '-d' || ${1:-} == '-x' ]]; then
  printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
  nc=$(kubectl get nodeconfig -o name 2>/dev/null) || true
  [[ -n "${nc}" ]] && kubectl delete ${nc} || true
  kubectl delete ns local-csi-driver --ignore-not-found
  kubectl delete ns scylla-operator-node-tuning --ignore-not-found
  helm uninstall monitoring       --namespace ${scyllaMonitoringNamespace}
  helm uninstall cert-manager     --namespace cert-manager
  # Mirror the operator install path: helm uninstall if installed via Helm,
  # otherwise kubectl delete the same upstream manifest URL.
  if [[ ${helmEnabled} == true ]]; then
    helm uninstall scylla-operator --namespace scylla-operator
  else
    if [[ ${operatorTag} == "latest" ]]; then
      operatorUrl="https://raw.githubusercontent.com/scylladb/scylla-operator/refs/heads/master/deploy/operator.yaml"
    else
      operatorUrl="https://raw.githubusercontent.com/scylladb/scylla-operator/v${operatorTag}/deploy/operator.yaml"
    fi
    kubectl -n scylla-operator delete --ignore-not-found -f "${operatorUrl}"
  fi

  [[ ${seaweedfsEnabled} == true ]] && ./deploySeaweedfs.bash ${1}

  if [[ ${1} == '-x' ]]; then
    kubectl delete ns ${scyllaMonitoringNamespace}
    kubectl delete ns cert-manager
    # kubectl delete ns scylla-operator || true # should alread be deleted
    for pattern in scylla cert-manager coreos; do
      items=$(kubectl get crds -o name 2>/dev/null | grep "${pattern}") || true
      [[ -n "${items}" ]] && kubectl delete ${items} || true
    done
    # cluster-scoped leftovers of the local storage install (the namespace delete above can't reach these)
    kubectl delete --ignore-not-found \
      -f=local-csi-driver/{00_clusterrole,00_clusterrole_def,00_scylladb-local-xfs.storageclass,10_csidriver,20_clusterrolebinding}.yaml
  fi
else

printf "Using context: ${context}\n"
printf "Detected platform: ${cloudProvider}\n"
if [[ ${cloudProvider} == "oke" ]] && ! kubectl get storageclass oci-bv > /dev/null 2>&1; then
  printf "* * * Error: OKE storage class oci-bv was not found\n" >&2
  printf "* * *        verify the OKE Block Volume CSI driver before continuing\n" >&2
  exit 1
fi
printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Import/Update Helm Repos\n"
# helm repo remove scylla
helm repo add scylla           	    https://scylla-operator-charts.storage.googleapis.com/stable
helm repo add jetstack            	https://charts.jetstack.io                                  
helm repo add prometheus-community	https://prometheus-community.github.io/helm-charts          
helm repo update

if [[ ${cloudProvider} == "docker" ]]; then
printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Label nodes for Scylla deployment\n"
# label nodes for Scylla - otherwise labels are set during provisioning
./labelNodes.bash
fi

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Installing the Cert-Manager via Helm\n"
# Install the cert-manager
status=$(helm status cert-manager --namespace cert-manager 2>&1) || true  # exits 1 when release absent — handled below
if [[ ${status} == *"not found"* ]]; then
helm install cert-manager jetstack/cert-manager --namespace cert-manager --create-namespace --set crds.enabled=true \
  --set "nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}" \
  --set "webhook.nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}" \
  --set "cainjector.nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}" \
  --set "startupapicheck.nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}"
else
  printf "✓ Cert-Manager is already installed\n"
fi

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Installing the prometheus-operator via Helm\n"
# Install Prometheus Operator
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_alertmanagerconfigs.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_alertmanagers.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_podmonitors.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_probes.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_prometheusagents.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_prometheuses.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_prometheusrules.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_scrapeconfigs.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml
# kubectl apply --force-conflicts --server-side -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_thanosrulers.yaml
# Only the operator + CRDs are needed for Scylla: deployScylla.bash creates the Scylla Prometheus CR,
# and the ScyllaDBMonitoring CR owns Grafana. The chart's Grafana, Alertmanager and default alert rules
# are always off. lensMetrics (init.conf) adds the chart's own Prometheus, kube-state-metrics,
# node-exporter and kubelet/apiserver/coredns ServiceMonitors - the data Lens's metrics need.
# upgrade --install, so changing lensMetrics and re-running applies it to an existing release.
# The CRDs come from the chart's crds/ folder: Helm installs them once and never upgrades or deletes them
# (crds.upgradeJob below handles the upgrades; nothing deletes them except setupK8s.bash -x).
promStackArgs=(
  --set crds.enabled=true
  # a pre-install/pre-upgrade hook Job server-side-applies this chart version's CRDs, so raising
  # kubePrometheusStackVersion also upgrades them (Helm itself never updates crds/ folder CRDs)
  --set crds.upgradeJob.enabled=true
  --set alertmanager.enabled=false
  --set grafana.enabled=false
  --set defaultRules.create=false
  --set prometheusOperator.serviceMonitor.selfMonitor=false
  --set "prometheusOperator.nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}"
)
if [[ ${lensMetrics} == true ]]; then
  printf "lensMetrics=true: also deploying Prometheus, kube-state-metrics and node-exporter for Lens\n"
  promStackArgs+=(
    --set prometheus.enabled=true
    --set kubeStateMetrics.enabled=true
    --set nodeExporter.enabled=true
    --set kubernetesServiceMonitors.enabled=true
    # control-plane targets Lens does not use (and managed clusters do not expose)
    --set kubeEtcd.enabled=false
    --set kubeControllerManager.enabled=false
    --set kubeScheduler.enabled=false
    --set kubeProxy.enabled=false
    --set "prometheus.prometheusSpec.nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}"
    --set "kube-state-metrics.nodeSelector.scylla\.scylladb\.com/node-type=${nodeSelector0}"
    # node-exporter stays unpinned: Lens shows node metrics for every node it runs on
  )
else
  promStackArgs+=(
    --set prometheus.enabled=false
    --set kubeStateMetrics.enabled=false
    --set nodeExporter.enabled=false
    --set kubernetesServiceMonitors.enabled=false
  )
fi
if ! helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  ${kubePrometheusStackVersion:+--version ${kubePrometheusStackVersion}} \
  --create-namespace \
  --namespace ${scyllaMonitoringNamespace} \
  "${promStackArgs[@]}"; then
  printf "%s\n" "* * * Error - Installing kube-prometheus-stack"
  exit 1
fi
if ! kubectl -n ${scyllaMonitoringNamespace} wait deployment/monitoring-kube-prometheus-operator --for=condition=Available=True --timeout=180s; then
  printf "%s\n" "* * * Error - Launching Prometheus Operator"
  exit 1
fi
printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
if [[ ${helmEnabled} == true ]]; then
printf "Installing the scylla-operator v${operatorTag} via Helm\n"
cat templateOperator.yaml | sed \
  -e "s|REPOSITORY|${operatorRepository}|g" \
  -e "s|IMAGETAG|${operatorTag}|g" \
  -e "s|NODESELECTOR|${nodeSelector0}|g" \
  > scylla-operator.yaml
[[ ${operatorTag} == "latest" ]] && repo=scylla-latest || repo=scylla
# upgrade --install: a re-run applies templateOperator.yaml changes to an existing release (no-op when unchanged)
helm upgrade --install scylla-operator ${repo}/scylla-operator --create-namespace --namespace scylla-operator -f scylla-operator.yaml --version ${operatorTag}
if [ $? -ne 0 ]; then
  printf "%s\n" "* * * Error - Launching Scylla Operator"
  exit 1
fi
else
  #operatorTag=$(curl -s https://api.github.com/repos/scylladb/scylla-operator/releases/latest | grep tag_name | cut -d '"' -f 4 | sed 's/v//g')
if [[ ${operatorTag} == "latest" ]]; then
  url="https://raw.githubusercontent.com/scylladb/scylla-operator/refs/heads/master/deploy/operator.yaml"
else
  url="https://raw.githubusercontent.com/scylladb/scylla-operator/v${operatorTag}/deploy/operator.yaml"
fi
printf "Installing the scylla-operator v${operatorTag} via kubectl\n"
# upstream pins a floating minor tag (e.g. 1.22) - use the exact ${operatorRepository}/scylla-operator:${operatorTag}
# image the Helm path runs, for the containers and the SCYLLA_OPERATOR_IMAGE env var alike
if ! manifest=$(curl -fsSL "${url}"); then
  printf "%s\n" "* * * Error - Downloading ${url}"
  exit 1
fi
sed -E "s#docker\.io/scylladb/scylla-operator:[^\"[:space:]]+#${operatorRepository}/scylla-operator:${operatorTag}#g" <<< "${manifest}" \
  | kubectl -n=scylla-operator apply --server-side --force-conflicts -f=-
if [ ${PIPESTATUS[1]} -ne 0 ]; then
  printf "%s\n" "* * * Error - Launching Scylla Operator"
  exit 1
fi
# upstream operator.yaml has no nodeSelector - pin to the nodeSelector0 pool as templateOperator.yaml does on the Helm path
for d in scylla-operator webhook-server; do
  kubectl -n scylla-operator patch deployment ${d} --type=strategic \
    -p "{\"spec\":{\"template\":{\"spec\":{\"nodeSelector\":{\"scylla.scylladb.com/node-type\":\"${nodeSelector0}\"}}}}}"
done
fi

# wait
# kubectl -n scylla-operator wait --for='condition=established' crd/scyllaclusters.scylla.scylladb.com crd/nodeconfigs.scylla.scylladb.com crd/scyllaoperatorconfigs.scylla.scylladb.com crd/scylladbmonitorings.scylla.scylladb.com
kubectl -n scylla-operator rollout status --timeout=90s deployment/scylla-operator deployment/webhook-server
# kubectl -n scylla-operator wait deployment/scylla-operator --for=condition=Available=True --timeout=90s
# kubectl -n scylla-operator wait deployment/webhook-server  --for=condition=Available=True --timeout=90s

sleep 5
# update the scylla-operator config
utilsRepository=${dbRepository:-docker.io/scylladb/scylla}
utilsImage=${dbVersion}
[[ ${cloudProvider} == "eks" ]] && utilsRepository="docker.io/scylladb/scylla" && utilsImage="2025.1.9" # because of the EKS image bug

# the 2025.2.x and 2025.3.x images have a bug that prevents the scylla-operator from working properly
printf "Updating the ScyllaOperatorConfig with UtilsImage ${utilsRepository}:${utilsImage}\n"
kubectl apply --server-side --force-conflicts -f=- <<EOF # ScyllaOperatorConfig.yaml
apiVersion: scylla.scylladb.com/v1alpha1
kind: ScyllaOperatorConfig
metadata:
  name: cluster
spec:
  scyllaUtilsImage: ${utilsRepository}:${utilsImage}
EOF

# Install the storageclass scylladb-local-xfs
if [[ ${cloudProvider} == "docker" ]]; then
printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Installing the scylladb-local-xfs storageclass\n"
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: scylladb-local-xfs
  annotations:
    storageclass.kubernetes.io/is-default-class: "false"
provisioner: rancher.io/local-path
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF

else

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Applying the scylla nodeconfig\n"
# fix the nodeconfig for the local-csi-driver based on the context (cloud provider k8s type)
if [[ ${cloudProvider} == "oke" ]]; then
  # OKE Dense I/O nodes use /dev/nvme* instance storage and require the
  # complete sysctl set from the ScyllaDB Operator OKE reference deployment.
  if ! cat local-csi-driver/nodeconfigOKE.yaml > local-csi-driver/nodeconfig.yaml; then
    printf "* * * Error: could not render the OKE NodeConfig\n" >&2
    exit 1
  fi
else
  [[ ${cloudProvider} == "eks" ]] && eks="" || eks="#AWS "
  # AKS v4 L-series boot from an NVMe OS disk (MSFT NVMe Accelerator) - select local disks by model
  [[ ${cloudProvider} == "aks" ]] && aks="" || aks="#AKS "
  if ! cat local-csi-driver/nodeconfigTemplate.yaml | sed \
    -e "s|#AWS |${eks}|g" \
    -e "s|#AKS |${aks}|g" \
    > local-csi-driver/nodeconfig.yaml; then
    printf "* * * Error: could not render the cloud NodeConfig\n" >&2
    exit 1
  fi
fi
if ! kubectl -n scylla-operator apply --server-side -f local-csi-driver/nodeconfig.yaml; then
  printf "* * * Error: could not apply the Scylla NodeConfig\n" >&2
  exit 1
fi
# Wait for NodeConfig to apply changes to the Kubernetes nodes.
if [[ ${cloudProvider} == "oke" ]]; then
  if ! kubectl wait --timeout=10m --for='condition=Progressing=False' nodeconfigs.scylla.scylladb.com/scylladb-nodepool-1 \
    || ! kubectl wait --timeout=10m --for='condition=Degraded=False' nodeconfigs.scylla.scylladb.com/scylladb-nodepool-1 \
    || ! kubectl wait --timeout=10m --for='condition=Available=True' nodeconfigs.scylla.scylladb.com/scylladb-nodepool-1; then
    printf "* * * Error: OKE NodeConfig did not become healthy\n" >&2
    kubectl get nodeconfig scylladb-nodepool-1 -o yaml >&2 || true
    exit 1
  fi
else
  if ! kubectl wait --for='condition=Reconciled' --timeout=10m nodeconfigs.scylla.scylladb.com/scylladb-nodepool-1; then
    printf "* * * Error: NodeConfig did not reconcile\n" >&2
    exit 1
  fi
fi

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'
printf "Installing the scylladb-local-xfs storageclass\n"
kubectl -n=local-csi-driver apply --server-side \
-f=local-csi-driver/\
{00_namespace,\
00_clusterrole,\
00_clusterrole_def,\
00_scylladb-local-xfs.storageclass,\
10_csidriver,\
10_serviceaccount,\
20_clusterrolebinding,\
50_daemonset}.yaml

# Wait for it to deploy.
kubectl -n=local-csi-driver rollout status --timeout=10m daemonset.apps/local-csi-driver
fi

[[ ${seaweedfsEnabled} == true ]] && ./deploySeaweedfs.bash ${1}
fi

printf "\n%s\n" '------------------------------------------------------------------------------------------------------------------------'

date
