# Scylla K8s Example

This repository holds examples of deploying ScyllaDB with the Kubernetes [Scylla Operator](https://github.com/scylladb/scylla-operator).

## End-to-End Deployment in K8s

This example deploys a small-scale three-node cluster (three racks with one member each) in a single datacenter (cloud region). The per-rack member count is configurable via `members` in `init.conf`. Two node groups are typical: one dedicated to ScyllaDB and a second for supporting workloads. Optionally, a second datacenter can be deployed by changing `init.conf` and re-running the deploy script.

### Prerequisites

Install these tools in addition to this repository:

- A clone of this repository (or copy of the `k8s` tree).
- [Helm](https://helm.sh/) — for installing operators and optional chart-based Scylla resources.
- `kubectl` — for applying manifests and managing resources.
- `jq` — for JSON processing (used during teardown and patches).
- OCI CLI — required only for provisioning Oracle Kubernetes Engine (OKE).
- Azure CLI (`az`) — required for provisioning Azure Kubernetes Service (AKS) and for AKS backups to Azure Blob Storage.
- Network access to pull Helm charts and container images (for example from Docker Hub and chart repositories).

### TL;DR

1. Provision Kubernetes: GKE with `./makeK8s_GKE/makeBasicCluster.bash`, EKS with `./makeK8s_EKS/makeBasicClusterTerraform.bash`, AKS with `./makeK8s_AKS/makeBasicCluster.bash`, or OKE with `./makeK8s_OKE/makeBasicCluster.bash`.
2. Run `./setupK8s.bash` — installs cert-manager, monitoring stack operator dependencies, Scylla Operator, local storage, and optional SeaweedFS (in-cluster S3 for backups).
3. Edit `init.conf` as needed, then run `./deployScylla.bash` — deploys the Scylla cluster, ScyllaDB Monitoring, Scylla Manager, and optional port-forwards.

Some environments use convenience symlinks `./_step_1` → `setupK8s.bash` and `./_step_2` → `deployScylla.bash`; if those links are not present, invoke the scripts by name as above.

These flows assume node tuning (for example kubelet CPU manager policy) is applied as part of your cluster provisioning scripts where required.

---

## Oracle Kubernetes Engine (OKE)

The OKE flow follows the ScyllaDB Operator OKE reference architecture and uses the OCI CLI rather than introducing another infrastructure toolchain. It creates a VCN, public control-plane and load-balancer subnets, a private worker/pod subnet, an OKE Enhanced Cluster with VCN-native pod networking, and three node pools like the GKE and EKS flows: a three-node system pool, a Dense I/O ScyllaDB pool, and an arm64 (Ampere) application pool. When `OCI_COMPARTMENT_OCID` is not set, it finds or creates a compartment named after the cluster.

```bash
cp makeK8s_OKE/oke.conf.example makeK8s_OKE/oke.conf
$EDITOR makeK8s_OKE/oke.conf
./makeK8s_OKE/makeBasicCluster.bash
./setupK8s.bash
./deployScylla.bash
```

The provisioning script enables static CPU management on the dedicated nodes, adds the repository's node labels and taints, configures kubeconfig, and names the context `${OKE_CLUSTER_NAME}-oke`. `setupK8s.bash` then uses the OKE-specific NodeConfig to RAID and format Dense I/O local NVMe storage as XFS. `deployScylla.bash` places one rack in each OCI fault domain and uses `oci-bv` for monitoring and Manager PVCs.

For configuration, security defaults, and teardown instructions, see [`makeK8s_OKE/README.md`](makeK8s_OKE/README.md).

---

## Azure Kubernetes Service (AKS)

The AKS flow follows the GKE pattern: `makeK8s_AKS/aks.conf` holds the VM sizes and node counts, and `makeBasicCluster.bash` reads the region (`azRegion`), `singleZone`, and `nodeSelector0/1/2` from `init.conf`. It uses the Azure CLI to create the resource group `<clusterName>-rg` and an AKS cluster (Azure CNI Overlay, Free tier, automatic upgrades off) with three node pools:

| Pool | Default VM size | Nodes | Zones |
| --- | --- | --- | --- |
| `system` | `Standard_D4s_v5` | 3 | 1, 2, 3 |
| `scylla` | `Standard_L8as_v4` (4 local NVMe disks) | 3 | 1, 2, 3 |
| `app` | `Standard_D8ps_v6` (arm64) | 1 | 1 |

```bash
az login
./makeK8s_AKS/makeBasicCluster.bash
./setupK8s.bash
./deployScylla.bash
```

Every pool gets `makeK8s_AKS/kubeletconfig.json` (`cpuManagerPolicy: static`). AKS accepts a kubelet config only when a pool is created, so a pool built without it has to be recreated. Without static CPU management, NodeConfig tuning fails with `can't find Scylla container cpuset` and the Scylla pods never finish ignition.

The kube context is named `aks_<region>_<clusterName>`, and `init.conf` maps any context containing `aks` to `cloudProvider=aks`. `setupK8s.bash` selects the local disks by NVMe model (`Microsoft NVMe Direct Disk`) because the v4 L-series VMs boot from an NVMe OS disk (`MSFT NVMe Accelerator`) that a device-name match would also pick up. `deployScylla.bash` places one rack in each of the zones `<azRegion>-1/2/3` and uses `managed-csi` for monitoring and Manager PVCs.

Backups go to Azure Blob Storage (`azure:<azBlobContainer>`). `makeBasicCluster.bash` runs `createStorageAccount.bash` to create the storage account and container named in `init.conf`. `deployScylla.bash` reads the account key at deploy time and writes it into the agent config secret. The storage account is in the cluster's resource group, so `makeBasicCluster.bash -d` deletes the backups with the cluster.

See [`makeK8s_AKS/README.md`](makeK8s_AKS/README.md) for details.

---

## Configuration: `init.conf`

`setupK8s.bash` and `deployScylla.bash` both source `init.conf` when it exists. It defines:

- **Install mode:** `helmEnabled` — Scylla cluster / manager via Helm charts vs raw manifests.
- **Features:** `backupEnabled`, `seaweedfsEnabled`, `enableAlternator`, `enableAuth`, `enableTLS`, `mTLS`, `customCerts`, `encryptionAtRest`, `kvlogstor`, `writeIsolation`, `grafanaAnonymous`, `lensMetrics`.
  - **`encryptionAtRest`** (Enterprise) — encrypts system data and all user tables at rest using a **locally-generated key** (`LocalFileSystemKeyProviderFactory`), no cloud KMS. On the first deploy `deployScylla.bash` generates `encryption_keys/system_key`, stores it as the `${clusterName}-encryption-key` secret, and mounts it into every Scylla pod at `/etc/scylla/encryption_keys/`; later deploys reuse the same key (from the local file, or recovered from the existing secret). **Back up `encryption_keys/system_key` — losing it makes the encrypted data unrecoverable.**
  - **`kvlogstor`** (experimental) — adds `experimental_features: ["logstor"]` and `logstor_disk_size_in_mb` (per shard) to the `scylla.yaml` ConfigMap. The size is computed from the `logstor*` settings in `init.conf` (keys, average key/value bytes, non-key columns, RF, shards per node, target utilization): `record_bytes = key + value + 180 + 40 × columns`, `keys_per_shard = keys × RF / (nodes × shards)`, `MB = keys_per_shard × record_bytes / utilization / 1 MiB`, rounded up. Set `logstorDiskSizeMb` to use a fixed size instead. `deployScylla.bash` warns when the per-node total (MB × shards) exceeds `dbCapacity`. Needs a build that has logstor, such as a `docker.io/scylladb/scylladb-releng` 2027.1 dev tag (set `dbRepository`/`dbVersion`).
  - **`grafanaAnonymous`** — sets `insecureEnableAnonymousAccess` on the `ScyllaDBMonitoring` Grafana, so dashboards open without a login (anonymous users get the Viewer role; the admin login still works for edits). Defaults to `true` for every context, since Grafana is only reached through `port_forward.bash`; set it `false` if Grafana is ever exposed through a LoadBalancer or Ingress.
  - **`lensMetrics`** — deploys the Kubernetes metrics that Lens charts: kube-prometheus-stack’s own Prometheus plus kube-state-metrics, node-exporter and the kubelet (cAdvisor), apiserver and CoreDNS ServiceMonitors. In Lens, set Cluster Settings → Metrics → Prometheus to *Prometheus Operator* with service `scylla-monitoring/prometheus-operated:9090`. Auto detect can pick the Scylla Prometheus in the cluster namespace instead, because its `prometheus-operated` service carries the same label. Re-run `setupK8s.bash` after changing it. Defaults to `true`; `false` leaves only the Prometheus Operator.
- **Versions:** `operatorTag`, `dbRepository` (default `docker.io/scylladb/scylla`; use `docker.io/scylladb/scylladb-releng` for dev/nightly builds), `dbVersion`, `managerVersion`, `agentVersion`, `prometheusVersion`, `kubePrometheusStackVersion`.
- **Platform and topology:** `cloudProvider` (normally inferred from the current context), `clusterName`, `dataCenterName`, `clusterNamespace`, `externalSeeds` (multi-DC), node selectors, `members` (nodes per rack), capacities, and limits — adjusted per `kubectl` context (`docker-desktop`, `gke`, `eks`, `aks`, `oke`, etc.).

---

## `setupK8s.bash` — cluster prerequisites and operators

Run from the `k8s` directory (same directory as `init.conf`).

### Normal run (no flags)

1. **Helm repositories** — Adds/updates: Scylla operator charts, Jetstack (cert-manager), Prometheus community (kube-prometheus-stack).
2. **Node labels (Docker Desktop only)** — If `context` matches `*docker*`, runs `./labelNodes.bash` so workloads can target labeled nodes.
3. **cert-manager** — Installs via Helm into `cert-manager` if not already present, with node selectors from `init.conf`.
4. **kube-prometheus-stack** — Installs (`helm upgrade --install`) as `monitoring` in `scyllaMonitoringNamespace` (from `init.conf`). The Scylla monitoring needs only the Prometheus Operator and its CRDs: `deployScylla.bash` creates the Scylla `Prometheus` CR, and the `ScyllaDBMonitoring` CR owns Grafana. The chart’s Grafana, Alertmanager and default alert rules are always disabled. With `lensMetrics=true` the chart also runs its own Prometheus, kube-state-metrics, node-exporter (on every node) and the kubelet/apiserver/coredns ServiceMonitors for Lens; with `false` those are off too. The chart ships its CRDs in Helm’s `crds/` folder, which Helm installs once and never upgrades or deletes. `crds.upgradeJob.enabled=true` covers upgrades: a hook Job server-side-applies the chart version’s CRDs before every install or upgrade, so raising `kubePrometheusStackVersion` updates them too (the chart marks this feature as preview). `helm uninstall` leaves the CRDs (and the Scylla `Prometheus` CR) in place; only `setupK8s.bash -x` removes them.
5. **Scylla Operator** — Either:
  - **Helm** (`helmEnabled=true`): renders `templateOperator.yaml` to `scylla-operator.yaml` and `helm install`s, or  
  - **kubectl** (`helmEnabled=false`): applies `operator.yaml` from the Scylla Operator GitHub release matching `operatorTag`.
6. **Waits** — For `scylla-operator` and `webhook-server` deployments to become available.
7. **ScyllaOperatorConfig** — Applies a `ScyllaOperatorConfig` named `cluster` setting `scyllaUtilsImage` to `${dbRepository}:${dbVersion}` (aligned with your DB image; on EKS pinned to `docker.io/scylladb/scylla:2025.1.9`).
8. **Local storage for Scylla**
  - **Docker / local:** Creates `StorageClass` `scylladb-local-xfs` using `rancher.io/local-path`.
  - **Cloud (non-Docker):** Renders `local-csi-driver/nodeconfig.yaml` from `nodeconfigTemplate.yaml` (EKS and AKS select local NVMe disks by model; others by device name), or uses `nodeconfigOKE.yaml` on OKE; applies NodeConfig, applies the local CSI driver manifest set under `local-csi-driver/`, and waits for the driver DaemonSet.
9. **SeaweedFS** — If `seaweedfsEnabled=true` (forced on for Docker Desktop and OKE when `backupEnabled=true`), runs `./deploySeaweedfs.bash`. It deploys a single-pod `weed mini` S3 server (Deployment + PVC + Service in namespace `seaweedfs`) at `http://seaweedfs-s3.seaweedfs:8333`, with the `scylla-backups` bucket and the `seaweedfsAccessKey` / `seaweedfsSecretKey` credentials from `init.conf`. SeaweedFS replaced MinIO, which deleted its community images from Docker Hub in September 2026. `-d` keeps the PVC and its backups; `-x` deletes the namespace.

### Teardown flags


| Flag     | Behavior                                                                                                                                                                                                                                                    |
| -------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **`-d`** | Deletes NodeConfigs, namespaces `local-csi-driver` and `scylla-operator-node-tuning`, uninstalls Helm releases: `monitoring`, `cert-manager`, `scylla-operator`. Optionally removes SeaweedFS if enabled (`-d` keeps its PVC). Does **not** remove namespaces or CRDs by default. |
| **`-x`** | Same as **`-d`**, plus deletes monitoring / cert-manager / scylla-operator namespaces, CRDs matching `scylla`, `cert-manager`, and `coreos` (Prometheus operator CRDs), and the cluster-scoped local storage objects (`scylladb-local-xfs` StorageClass, `local.csi.scylladb.com` CSIDriver, and its ClusterRoles / ClusterRoleBinding) — returning the cluster to a clean slate. |


**Note:** Script filename is **`setupK8s.bash`** (capital **U**), not `SetupK8s.bash` or `setupK8s.bash`.

---

## `deployScylla.bash` — Scylla cluster, monitoring, and manager

Run from the `k8s` directory after `setupK8s.bash` has created the `scylladb-local-xfs` storage class.

### Flags


| Flag     | Behavior                                                                                                                                                                                                                  |
| -------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **`-c`** | **Cluster only** — Deploys the Scylla cluster (and related cert/config setup), waits for it, then runs `./port_forward.bash` when `dataCenterName` is `dc1`, and **exits** without ScyllaDB Monitoring or Scylla Manager. |
| **`-d`** | Removes Scylla cluster, manager, monitoring CRs, certificates, and issuers for the namespaces in `init.conf`. Leaves PVCs unless **`-x`**.                                                                                |
| **`-x`** | Same as **`-d`**, plus patches finalizers, deletes PVCs/PVs for the cluster and manager namespaces, and deletes those namespaces.                                                                                         |


### Normal deploy flow (no teardown flags)

1. **Preflight** — Verifies a storage class containing `xfs` exists (expects prior `setupK8s.bash`).
2. **Namespace** — Ensures `clusterNamespace` exists.
3. **Backup agent secret** — If `backupEnabled`, creates `${clusterName}-agent-config-secret` with S3, SeaweedFS, GCS, or Azure Blob settings depending on platform and `seaweedfsEnabled` / `gcs-service-account.json`. On AKS, the storage account key is read with `az storage account keys list`. OKE defaults to SeaweedFS because OCI Object Storage is not a documented ScyllaDB Manager S3 provider.
4. **TLS** — Optional custom server issuers/certificates (`customCerts`), client ClusterIssuer and certificates for `mTLS` or custom client TLS.
5. **Scylla configuration** — Always applies a ConfigMap `${clusterName}-config` with `scylla.yaml` (either install mode). The feature flags decide which lines are active: auth (`enableAuth`, with `mTLS` choosing certificate auth), TLS (`enableTLS`), encryption at rest, logstor (`kvlogstor`), object storage endpoints, etc.
6. **ScyllaCluster** — Renders `templateClusterHelm.yaml` or `templateCluster.yaml` to a namespaced YAML and applies via Helm or `kubectl`. Supports multi-DC via `externalSeeds` when not `dc1`.
7. **GKE** — If `gcs-service-account.json` exists and context matches `*gke*`, annotates the member service account for Workload Identity.
8. **Wait and patch** — Waits for `ScyllaCluster` to be Available; patches `${clusterName}-client` to expose port **10000** (REST API) if missing.
9. With **`-c`** — Port-forward for `dc1` only, then stop.
10. **ScyllaDB Monitoring** — Applies `templateDBMonitoring.yaml` output; creates Prometheus RBAC and `Prometheus` CR; patches Grafana ConfigMaps (default dashboard, scrape interval, and `disable_plugins` so Grafana 13 downloads only the Prometheus plugin instead of ~0.5GB of unused ones), patches the Grafana deployment (dashboard mounts, `Recreate` strategy, `revisionHistoryLimit: 0` so only one Grafana pod/ReplicaSet ever exists, and a 1Gi `/var/lib/grafana` size limit in place of the operator's 100Mi, which Grafana 13's plugin download overran) and waits for the rollout, restarting it on a re-run so ConfigMap changes are picked up; prints Grafana admin credentials from the secret.
11. **Scylla Manager** — Renders manager template (Helm or kubectl); optional manager TLS certificate when `customCerts`; applies and waits for `scylla-manager` deployment.
12. **RBAC** — Applies pod watch Role/RoleBindings for Scylla member and manager service accounts.
13. **Port forwards** — For `dataCenterName=dc1`, runs `./port_forward.bash` (kills existing `kubectl port-forward`, optional SeaweedFS S3 on 8333, headless client service, CQL/TLS/shard-aware ports, Alternator, Grafana, Prometheus — the Grafana/Prometheus/cert steps are skipped when monitoring is not deployed, e.g. after `-c`; on macOS can trust Grafana cert in Keychain; may append `/etc/hosts` entries).

---

## Access

- **CQL (non-TLS):** `./client.bash`
- **CQL from inside a pod:** `./client.bash -r`
- **CQL with TLS:** `./client_tls.bash`
- **Scylla Manager CLI:** `./manager.bash`

Port-forward details and local hostnames are handled in `port_forward.bash` when invoked from `deployScylla.bash`.

---

## Backup

- Create backups with **`./create_backup.bash`**, or use `sctool` on the manager pod.
- Pass **`-n`** to use Manager’s **native** backup method (see the script for details).
- List backup tasks and stored backups with **`./list_backups.bash`** (same `init.conf` / bucket context as `create_backup.bash`).

Example manager commands (adjust cluster name and namespace to match `init.conf`):

```bash
sctool cluster update --username ${authSuperuserName} --password ${authSuperuserPassword} -c region1/scylla
sctool backup -c region1/scylla -L s3:scylla-backups-uswest2
sctool backup -c region1/scylla -L gcs:scylla-backups-gke
sctool backup -c region1/scylla -L azure:scylla-backups
sctool backup --name="hourly_backup" --cluster="region1/scylla" --location='s3:scylla-backups-uswest2' --cron="@hourly" --retention=24
```

For GKE backups to GCS, provide `gcs-service-account.json` and configure buckets as in `init.conf`.

For AKS backups to Azure Blob Storage, run `makeK8s_AKS/createStorageAccount.bash` (`makeBasicCluster.bash` runs it for you) and set `azStorageAccount` / `azBlobContainer` in `init.conf`. The agents use account/key access. Role-based access requires `Microsoft.Authorization/roleAssignments/write`, which the Contributor role does not include.

For OKE, backups use the in-cluster SeaweedFS endpoint by default. OCI Object Storage exposes an S3 Compatibility API, but OCI is not in ScyllaDB Manager's documented provider list; this example deliberately does not configure it as though it were natively supported. SeaweedFS is not on that list either. It is used here because it is a self-contained test target, and backups to it are verified end to end on Docker Desktop.

---

## Sample app

Under `sample_app/` you can build images and deploy workloads with scripts such as:

- **`_deploy_python-apps_k8s.bash`** / **`_deploy_java-apps_k8s.bash`** — deploy sample apps to the cluster.
  They don't need the operator or ScyllaDB. Each one creates the cluster namespace if it's missing and applies `sample-apps-k8s-access.yaml`, which sets up the `sample-apps` ServiceAccount and the access the in-pod scripts need. The only prerequisite is a node labeled `scylla.scylladb.com/node-type=<nodeSelector2>`. On Docker Desktop, `labelNodes.bash` (run by `setupK8s.bash`) adds that label. `-d` removes the pod, and removes the ServiceAccount and RBAC once neither app pod is left.
- **`run_app_k8s.bash`** — run a Python script or `cqlsh` against the cluster from a configured environment.
- **`build_python_docker_image.bash`** / **`build_java_docker_image.bash`** — build the sample container images before deploy.

Top-level Python examples in `sample_app/` include **`loader.py`**, **`query.py`**, **`slow_loader.py`**, **`test_compression.py`**, **`tombstone.py`**, and **`proxy.py`** (see each file’s usage).

**`scylla_connection_library.py`** holds the connection code shared by `loader.py`, `query.py`, `slow_loader.py`, and `tombstone.py`, so those four take the same connection flags: `-s host[:port]`, `-u`, `-p`, `--dc`, `-z/--rack`, `-e/--tls`, `-m/--mtls`, and `-l/--local_only`. `-s`, `-u`, `-p` and `--dc` default to `$CONTACT_POINTS`, `$USERNAME`, `$PASSWORD` and `$DC` when set, so after `. cluster-<id>.env` (written by `sc_api/gen_cluster_env.bash` in Scylla-Examples) `./loader.py` and `./query.py` need no connection flags; an explicit flag still wins, and with nothing set the defaults are `127.0.0.1`, `scylla`/`scylla` and `dc1`. Use `-l` when the client reaches the cluster through a single endpoint it can route to — a `kubectl port-forward`, typically. In that mode every node address the cluster advertises is translated to the contact point, since the pod IPs returned by node discovery are not reachable from outside the cluster; shard-aware and token-aware routing are disabled to match. Without `-l` the driver discovers and connects to all nodes normally, which is what you want from inside the cluster (`run_app_k8s.bash`).

**AZ-aware connections (`-z/--rack`).** `-z` names the rack the client itself sits in and switches the driver to `RackAwareRoundRobinPolicy`, so it prefers replicas in that rack before the rest of the datacenter. Since `templateCluster.yaml` pins `rack1`/`rack2`/`rack3` to one `topology.kubernetes.io/zone` each, the rack *is* the availability zone: reads stay inside the client's AZ whenever a replica lives there, which cuts cross-AZ latency and cross-AZ traffic charges. It only changes host preference — with no local replica the driver still falls through to the rest of the DC — and it is ignored with `-l`, where there is a single endpoint to route to.

Pass the ScyllaDB rack name (`rack1`, as `nodetool status` reports it), not the cloud AZ name; a value matching no node is logged as a warning and leaves you with plain datacenter-local routing. Set `appRack` in `sample_app/init.conf` to wire this up end to end: `_deploy_python-apps_k8s.bash` then schedules the application pod in that rack's zone and sets `RACK` in it, and `run_app_k8s.bash` passes `RACK` on as `-z`. `$RACK` is also the default for `-z` when a script is run directly.

Subdirectories (each may have its own README, Makefile, or `run_it.bash`):


| Path                          | Role                                                                                                                                                                             |
| ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **`alternator-client/`**      | Python Alternator and CQL load generators, blob encode/decode helpers, cleanup utility — see [sample_app/alternator-client/README.md](sample_app/alternator-client/README.md). |
| **`alternator-boto3/`**       | boto3-oriented Alternator scripts (table create, ingest, query) and cert helper.                                                                                                 |
| **`alternator-java-ingest/`** | Java Alternator ingest sample (Maven, Docker).                                                                                                                                   |
| **`cql-java-ingest/`**        | Java CQL ingest sample and comparison helper scripts.                                                                                                                            |
| **`alternator-to-cql/`**      | Java library and integration tests for Alternator-to-CQL style writes.                                                                                                           |


Use `kubectl exec` into the application pod as needed. For TLS material from the cluster into a sample app, see `sample_app/get_certs_k8s.bash`.

---

## Destroy / cleanup

- **`setupK8s.bash -d`** or **`-x`** — Removes operators, monitoring stack install, cert-manager, local CSI driver namespace pieces, and optionally CRDs/namespaces (see table above).
- **`deployScylla.bash -d`** or **`-x`** — Removes Scylla cluster, manager, monitoring, and certs; **`-x`** also clears PVCs/PVs and deletes cluster/manager namespaces.
- **Cluster provisioning scripts** — `makeBasicCluster.bash` (GKE/AKS/OKE) and `makeBasicClusterTerraform.bash` (EKS) support **`-d`** to tear down the whole Kubernetes cluster. The GKE, EKS, and AKS scripts also remove the cluster's kubeconfig context, cluster, and user entries.

---

## Consistency notes (repository hygiene)

These are worth knowing when navigating the tree:


| Topic                | Note                                                                                                                                                    |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Step symlinks**    | README historically referenced `./_step_1` / `./_step_2`; they may not exist in every checkout — call `setupK8s.bash` and `deployScylla.bash` directly. |
| **sample_app VCS**   | Nested `.git` directories under `sample_app` may appear; treat as optional submodules or vendored trees.                                                |


---

## Documentation

Scylla Operator documentation: [Scylla Operator Docs](https://operator.docs.scylladb.com).

---

## Features (high level)

- Multi-zone clusters and multi-datacenter patterns via `init.conf` and seeds.
- Scaling racks/nodes per operator and templates.
- Monitoring with Prometheus and Grafana (ScyllaDB Monitoring CR + kube-prometheus-stack base).
- [Scylla Manager](https://docs.scylladb.com/operating-scylla/manager/) for backups, repairs, and operations.
- TLS (operator-managed, custom, or mTLS), Alternator API, optional in-cluster SeaweedFS S3 or cloud object storage for backups.
- Dead node replacement, upgrades, and other operator workflows as documented upstream.

Contributions can be submitted as pull requests to the owning repository.
