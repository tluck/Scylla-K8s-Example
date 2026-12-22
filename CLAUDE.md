# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A collection of bash scripts and YAML templates for deploying ScyllaDB on Kubernetes via the [Scylla Operator](https://github.com/scylladb/scylla-operator). It is **not** a Go project, Helm chart, or Terraform module — it is a configuration-driven shell pipeline that reads `init.conf`, renders templates with `sed`, and applies the result with `kubectl` or `helm`.

Prereqs on the operator's machine: `kubectl`, `helm`, `jq`, `bash` (the scripts assume bash 4+ in places), and a working kubeconfig context. Cloud provisioning additionally needs `terraform` (EKS) or `gcloud` (GKE).

## Core architecture

Three things drive everything:

1. **`init.conf`** — sourced by almost every script. Defines install mode (`helmEnabled`), feature flags (`backupEnabled`, `seaweedfsEnabled`, `enableAlternator`, `enableAuth`, `enableTLS`, `mTLS`, `customCerts`), versions (`operatorTag`, `dbRepository`, `dbVersion`, `managerVersion`, `agentVersion`, `prometheusVersion`), and topology (`clusterName`, `dataCenterName`, `clusterNamespace`, `externalSeeds`, node selectors, resource caps). **The bottom of the file branches by `kubectl` context** — Docker Desktop gets tiny resource limits and force-enables SeaweedFS (in-cluster S3); non-Docker gets cloud-sized defaults and assumes pre-labeled nodepools. Almost every behavioral switch in the pipeline can be traced back to this file.

2. **`setupK8s.bash`** (alias `_step_1`) — cluster-wide prerequisites: cert-manager, kube-prometheus-stack via `helm upgrade --install` (Scylla needs only the operator + CRDs — `deployScylla.bash` creates the Scylla `Prometheus` CR and the monitoring CR owns Grafana; the chart's Grafana, Alertmanager and default rules are always off. `lensMetrics` in `init.conf` adds the chart's own Prometheus, kube-state-metrics, node-exporter and kubelet/apiserver/coredns ServiceMonitors for Lens. Its CRDs come from Helm's `crds/` folder, which Helm never upgrades or deletes — `crds.upgradeJob.enabled=true` (a preview chart feature) runs a hook Job that server-side-applies them on every install/upgrade so a `kubePrometheusStackVersion` bump updates them; `helm uninstall` leaves the Scylla `Prometheus` CR alone, and only `setupK8s.bash -x` removes the CRDs), Scylla Operator (Helm renders `templateOperator.yaml`; non-Helm path applies upstream `operator.yaml` keyed off `operatorTag`), `ScyllaOperatorConfig` aligning `scyllaUtilsImage` with `dbVersion`, local storage (Docker: `rancher.io/local-path` StorageClass; cloud: applies the manifest set under `local-csi-driver/` after rendering `nodeconfigTemplate.yaml`), and optional SeaweedFS via `deploySeaweedfs.bash` — a single `weed mini` pod serving S3 at `http://seaweedfs-s3.seaweedfs:8333`. It replaced MinIO, whose community images were deleted from Docker Hub in September 2026; there is no MinIO code left.

3. **`deployScylla.bash`** (alias `_step_2`) — the Scylla cluster, monitoring, and manager. Preflights for the `xfs` storage class, creates the backup-agent secret (S3 / SeaweedFS / GCS / Azure Blob depending on context and `gcs-service-account.json` presence), provisions TLS material when `customCerts` / `mTLS`, always writes a `${clusterName}-config` ConfigMap with `scylla.yaml` (lines toggled by `enableAuth`, `mTLS`, `enableTLS`, `encryptionAtRest`, `kvlogstor`), renders `templateCluster.yaml` (or `templateClusterHelm.yaml`) per-namespace and applies it, waits for the cluster Available condition, patches `${clusterName}-client` to expose port 10000 (REST API), then applies `templateDBMonitoring.yaml` (with Prometheus CR + RBAC + Grafana ConfigMap patches) and the manager template, and finally runs `port_forward.bash` for `dataCenterName=dc1`.

Teardown flags are uniform across both scripts:
- **`-d`** — delete deployments / Helm releases, leave PVCs / CRDs / namespaces.
- **`-x`** — `-d` plus patches finalizers, deletes PVCs/PVs, removes cluster/manager namespaces; `setupK8s.bash -x` additionally removes CRDs matching `scylla`/`cert-manager`/`coreos` and the cluster-scoped local storage objects (`scylladb-local-xfs` StorageClass, CSIDriver, ClusterRoles/Binding).

`deployScylla.bash -c` deploys the cluster only, port-forwards if `dataCenterName=dc1`, and exits before monitoring/manager.

## The `sed` template engine

Most `template*.yaml` files contain literal placeholders (`NAMESPACE`, `CLUSTERNAME`, `DBVERSION`, `BACKUPLOCATION`, `#BAK `, `#GCS `, `#MDC `, `#ALT `, `#CERTS `, `#CUSTC `, etc.) that the deploy scripts substitute via long `sed` pipelines (see `deployScylla.bash:343-375`, `672-690`). Outputs are written to namespaced files like `${clusterNamespace}-${clusterName}.ScyllaCluster.yaml`.

When changing cluster shape (racks, capacities, broadcast types), **edit the template, not the rendered file** — the rendered file is overwritten on the next deploy.

The `#XYZ ` placeholders work as comment toggles: a sed replacement of `#BAK ` → empty string un-comments the lines tagged with that prefix; non-replacement leaves them as comments. Be careful adding new tokens — the existing set has at least one collision (`#CUSTC ` is reused for two distinct meanings between the cluster template and the manager template).

## Common commands

```bash
# Full setup from a fresh kubeconfig
./setupK8s.bash         # or ./_step_1
./deployScylla.bash     # or ./_step_2

# Cluster only (skip monitoring + manager)
./deployScylla.bash -c

# Teardown
./deployScylla.bash -d   # keep PVCs / namespaces
./deployScylla.bash -x   # full wipe of cluster + manager namespaces
./setupK8s.bash -d       # remove operators, keep CRDs/namespaces
./setupK8s.bash -x       # full wipe of operators, CRDs, and namespaces

# CQL access
./client.bash            # cqlsh against local port-forward (default host: scylla-client)
./client.bash -r         # cqlsh via `kubectl exec` into the in-cluster client service
./client_tls.bash        # TLS variant

# Manager + backups
./manager.bash           # exec sctool inside the manager pod
./create_backup.bash     # ad-hoc backup; -n uses Manager native mode
./list_backups.bash      # list tasks and stored backups

# Stuck-resource recovery
./remove_stuck_crds.bash <type/name> <namespace>   # strips finalizers, then deletes
./remove_stuck_namespace.bash <namespace>
./remove_stuck_manager_tasks.bash [namespace]      # Degraded ScyllaDBManagerTasks
./remove_stuck_pv.bash <pv-name> [<pv-name>...]    # validated: refuses --all / non-pv

# Operator upgrade
./upgrade_operator_latest_helm.bash
```

## Cluster provisioning (cloud)

Underlying Kubernetes provisioning lives in sibling trees — **not** in `setupK8s.bash`:

- **`makeK8s_GKE/`** — `makeBasicCluster.bash`, plus `create_second_pool.bash` for a second nodepool. `createServiceAccount.bash` creates the `gke-sa` GCP service account, grants it the bucket roles, and mints a JSON key to `gcs-service-account.json` (symlinked into the repo root). **The credentials that actually reach the agents are that key file** — `deployScylla.bash` puts it in the `gcs-service-account` secret, which `templateCluster.yaml` mounts at `/etc/scylla-manager-agent/gcs-service-account.json`. `deployScylla.bash` also applies the `iam.gke.io/gcp-service-account` Workload Identity annotation to the member ServiceAccount, but nothing depends on it while the key file is mounted; treat the key file as the authoritative mechanism.
- **`makeK8s_EKS/`** — Terraform (`eks.tf`, `variables.tf`, `outputs.tf`); driven by `makeBasicClusterTerraform.bash`. Also has `create_cluster_eksctl.bash` (alternative path) and `nodeadm.bash` / `nodeconfig.bash` for in-place node tuning.
- **`makeK8s_AKS/`** — Azure CLI provisioning modeled on the GKE flow: `aks.conf` (VM sizes, counts) plus `makeBasicCluster.bash`, which sources `init.conf` for `azRegion`, `singleZone`, and `nodeSelector0/1/2`. It creates `<clusterName>-rg`, a `system` pool (D4s_v5), a `scylla` pool (`Standard_L8as_v4`, one node per zone), and an arm64 `app` pool (D8ps_v6, zone 1). The context is `aks_<region>_<clusterName>`, which `init.conf` maps to `cloudProvider=aks`. `createStorageAccount.bash` creates the backup storage account and container (`azStorageAccount` / `azBlobContainer` in `init.conf`) inside the cluster's resource group, so `-d` deletes the backups too. Backups use account/key access: `deployScylla.bash` reads the key with `az storage account keys list` at deploy time. Role-based access would need `roleAssignments/write`, which Contributor lacks.
- **`makeK8s_OKE/`** — OCI CLI provisioning driven by `makeBasicCluster.bash`. It creates the VCN/networking, an OKE Enhanced Cluster, a three-node system pool, a Dense I/O ScyllaDB pool spread across OCI fault domains (default `VM.DenseIO.E5.Flex`, which OKE offers in `us-phoenix-1` but not `us-sanjose-1`), and an arm64 `VM.Standard.A1.Flex` application pool — labeled `scylla-operator` / `scylla` / `application` to match `nodeSelector0/1/2`. An empty `OCI_COMPARTMENT_OCID` finds or creates a compartment named after the cluster; `--resume` adds missing pools and resizes the system/application pools. The generated context ends in `-oke`; `setupK8s.bash` selects `local-csi-driver/nodeconfigOKE.yaml`, and monitoring/Manager use `oci-bv`. OKE backups deliberately default to in-cluster SeaweedFS because OCI Object Storage is not in ScyllaDB Manager's documented S3 provider list.

All flows typically accept `-d` for teardown. After provisioning, the rest of the pipeline (`setupK8s.bash` → `deployScylla.bash`) is identical.

## Sample apps (`sample_app/`)

This folder is the source of truth; `Scylla-Examples/sample_app` is a copy refreshed by `Scylla-Examples/sync_sample_app.bash` (its pre-commit hook in `githooks/` blocks commits of a stale copy). Edit here, never in the copy.

Workloads that exercise the deployed cluster. They have their **own** `sample_app/init.conf` (separate from the top-level one — with overlapping variable names; treat them as independent files) and helper scripts:

- **`_deploy_python-apps_k8s.bash` / `_deploy_java-apps_k8s.bash`** — deploy app pods.
- **`build_python_docker_image.bash` / `build_java_docker_image.bash`** — build the images first.
- **`run_app_k8s.bash <script.py> [args]`** — exec a Python script (or `cqlsh`) inside an app pod with env-derived credentials and contact points (`CLUSTER`, `DC`, `USERNAME`, `PASSWORD`, `CONTACT_POINTS`).
- **`get_certs_k8s.bash`** — copies operator-issued TLS material out of the cluster into the app for TLS clients.

Top-level Python load generators live directly under `sample_app/` (`loader.py`, `slow_loader.py`, `query.py`, `tombstone.py`, `proxy.py`). Subdirectories:

| Path | Purpose |
| --- | --- |
| `alternator-client/` | Python Alternator + CQL load generators, blob encode/decode helpers. Has its own README with per-script flags. |
| `alternator-boto3/` | boto3 Alternator scripts (table create/ingest/query) + CA cert helper. |
| `alternator-java-ingest/` | Java Alternator ingest sample (Maven `pom.xml`, `Dockerfile`, `run_it.bash`). |
| `cql-java-ingest/` | Java CQL ingest sample with comparison helpers (`compare_ingest_java.bash`). |
| `alternator-to-cql/` | Java library + integration tests using Alternator's internal CQL layout. Has a `Makefile`. |

Nested `.git` directories may appear under some `sample_app/` subtrees — vendored from other repos.

## Sharp edges (read before editing)

- **Scripts intentionally run without `set -e`.** `deployScylla.bash` has `# set -eo pipefail` commented out on line 3; `setupK8s.bash` has none. Errors propagate as confusing downstream timeouts rather than immediate failures. Be cautious adding logic that depends on prior commands succeeding — wrap with explicit checks.

- **Script casing matters.** `setupK8s.bash` has a capital **U**. The README warns about this explicitly.

- **`init.conf` is silently optional.** Each script does `[[ -e init.conf ]] && source init.conf`. If you run from the wrong directory, every variable expands to empty and you get cryptic `kubectl -n  apply ...` failures.

- **K8s convention: node-role labels carry empty-string values.** `labelNodes.bash` previously used `select(... != "")` and silently labeled nothing on Docker Desktop — now uses `has(...)`. Apply the same `has()` pattern if you write similar selectors.

- **Two TLS / auth flags are tightly coupled.** `mTLS` swaps user/password auth for client certs and needs both `enableAuth` and `enableTLS` (the script warns otherwise); `enableTLS` and `encryptionAtRest` no longer need `enableAuth`, since the ConfigMap is always written; `customCerts` replaces operator-managed certs (needed for two DCs in one k8s cluster with TLS). See `TLS Certs - Use Cases.md` for what each operator-issued secret is for.

- **kubectl vs Helm templates are kept in sync manually** — `templateCluster.yaml` ↔ `templateClusterHelm.yaml` and `templateManager.yaml` ↔ `templateManagerHelm.yaml` must render the same ScyllaCluster / Manager specs (verified identical on 2026-10-15). Touch both of a pair, and check with `helm template ... --show-only templates/scyllacluster.yaml` against the kubectl render. The Manager chart cannot add volumes, so `deployScylla.bash` patches the mTLS client-cert mount onto the Helm-installed Deployment. `templateOperator.yaml` must not set memory limits — a 60Mi limit OOMKilled the operator and silently stalled monitoring and Manager.

- **The `scylla-latest` symlink** at the repo root points to `/opt/Source/scylla/scylla-operator/helm/` — a developer-machine path. Only used when `operatorTag=latest`; will hard-fail for anyone else.

- **`dbRepository`/`dbVersion` also set the operator's utils image and Manager's own DB.** `dbRepository` fills the `DBREPOSITORY` token in all four cluster/manager templates, so a releng dev tag (e.g. for logstor) also runs Manager's backing ScyllaCluster. `setupK8s.bash` sets `ScyllaOperatorConfig.scyllaUtilsImage` to `${dbRepository}:${dbVersion}`, except on EKS, where it is hardcoded to `docker.io/scylladb/scylla:2025.1.9` to work around the 2025.2 / 2025.3 image bug. Revisit that pin when changing `dbVersion` on EKS.

- **`gcs-service-account.json` must be non-empty, and every guard tests `-s`, not `-e`.** A failed `gcloud iam service-accounts keys create` leaves a zero-byte file; with `-e` that file selected the GCS path, mounted empty credentials, and produced a misleading `403: Provided scope(s) are not authorized` when Manager validated the backup location — while also making `createServiceAccount.bash` exit early forever, so it could never repair itself. Use `-s` for any new test of this file.

- **The agent secrets are mounted with `subPath`, which Kubernetes never refreshes.** `gcs-service-account` and `${clusterName}-agent-config-secret` reach the agents via `subPath` mounts (`templateCluster.yaml:125` and friends). Rewriting the secret does **nothing** to a running pod. `deployScylla.bash` hashes both secrets before and after writing and rolls the rack StatefulSets only when the content actually changed, so a first deploy and a no-op re-run restart nothing. Anything else that edits these secrets must restart the racks itself.

- **Deleting a working `ScyllaDBManagerClusterRegistration` orphans the Manager tasks.** The operator removes the cluster from Manager and re-registers it under a new cluster ID, then re-creates the tasks; its status writes hit conflicts while it does, it loses the new task ID, and the retry fails with `task name <name> is already used`. `update_scylla_manager.bash` used to delete the registration on every run, which broke every re-run of `deployScylla.bash` — it now deletes it only when `sctool status` cannot reach the cluster. The operator also backs off for a long time before retrying a Degraded `ScyllaDBManagerTask` — a task whose root cause was fixed can sit Degraded for the better part of an hour. `remove_stuck_manager_tasks.bash` handles both; it keeps its resync annotation until the tasks settle, because removing it at once causes the same status conflict.

- **ScyllaDB node pools need `cpuManagerPolicy: static`.** Without it, NodeConfig tuning goes Degraded with `can't find Scylla container cpuset`, and the Scylla pods sit at ignition until the startup probe kills them. GKE sets it in `makeK8s_GKE/systemconfig.yaml`, EKS in `eks.tf`, and AKS in `makeK8s_AKS/kubeletconfig.json`. AKS accepts a kubelet config only at pool creation (`az aks nodepool update` has no `--kubelet-config`), so fixing a live pool means `deployScylla.bash -x`, then recreating the pool.

- **AKS v4 L-series boot from an NVMe OS disk.** `/dev/nvme0n1` is the OS disk (`MSFT NVMe Accelerator v1.0`), so a `nameRegex` match alone would RAID it. The `#AKS ` toggle in `nodeconfigTemplate.yaml` adds `modelRegex: Microsoft NVMe Direct Disk`, which selects only the local disks, the same way the `#AWS ` toggle does on EKS.


- **The step symlinks (`_step_1`, `_step_2`) may not exist in every checkout.** Call the underlying scripts by name when in doubt.

## Reference

- Scylla Operator docs: https://operator.docs.scylladb.com
- Scylla Manager docs: https://docs.scylladb.com/operating-scylla/manager/
- `README.md` is the long-form walkthrough of every flag and step — keep it in sync with script behavior.
- `TLS Certs - Use Cases.md` documents what each operator-issued TLS secret is for.
