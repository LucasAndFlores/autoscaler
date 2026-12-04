# Local CAPI/Kubemark debugging

This directory sets up two persistent clusters for debugging this repository's
Cluster Autoscaler: a kind management cluster (`local-debug-mgmt`) and a CAPD
workload cluster (`local-debug`) with one Kubemark worker. Its MachineSet has
autoscaler limits of one to two workers. The setup does **not** run the
autoscaler or create the workload that triggers scale-up.

## Requirements

Linux/amd64, Docker (including buildx and access to the daemon), kind,
kubectl, curl, tar, Go 1.26+ and enough disk/RAM/network access to build the
CAPK and Kubernetes/Kubemark images. On the first run, `setup.sh` downloads
the source of `openshift/cluster-api` at commit
`a4fa38a220b50742f6d0be74e24a45c5ddbabcac`, builds `clusterctl` into
`local-debug/clusterctl` and reuses it on subsequent runs when
`local-debug/clusterctl.commit` matches that commit. It does not install
anything globally. The **management controllers** remain CAPI/CAPD v1.14.4
from upstream; only the CLI comes from the OpenShift fork.

The images and manifests are based on the local e2e setup in
`cluster-autoscaler-provider-cluster-api/test`: kind node v1.37.0, CAPI/CAPD
v1.14.4, CAPK v0.13.0 and Kubemark v1.37.0. CAPK v0.13.0 only documents
support through Kubernetes 1.35, so this combination is experimental. If the
first worker never becomes Ready, investigate that incompatibility before
debugging scale-up.

## Start the clusters

From the repository root:

```sh
bash local-debug/setup.sh
kubectl --kubeconfig local-debug/mgmt -n default get clusters,machinesets,machines
kubectl --kubeconfig local-debug/workload get nodes
```

The two host-accessible kubeconfigs are `local-debug/mgmt` (management) and
`local-debug/workload` (workload); both are private files ignored by Git. If
setup stops partway through, it leaves resources in place for inspection.

## Run the autoscaler

In a terminal, run:

```sh
bash local-debug/run-autoscaler.sh
```

The script runs `make build BUILD_TAGS=clusterapi` in this repository's CA
module and executes its `cluster-autoscaler-$(go env GOARCH)` binary with the
management and workload kubeconfigs. Stop it with Ctrl-C; the clusters stay
running.

In another terminal, **you** trigger scale-up on the workload:

```sh
kubectl --kubeconfig local-debug/workload apply -f local-debug/manifests/deployment.yaml
kubectl --kubeconfig local-debug/workload get pods -w
kubectl --kubeconfig local-debug/mgmt -n default get machineset local-debug-kubemark-ms-0 -w
```

The Deployment asks for two Pods requesting 1500m CPU each, restricted to
Kubemark nodes with 2 CPU. One should remain Pending until the autoscaler
changes the MachineSet from one to two replicas. The Deployment is never
applied by `setup.sh`.

## Clean up manually

The workload is **not** a kind cluster. Remove its CAPI Cluster first and wait
for CAPD to delete its Docker resources; only then delete the kind management
cluster:

```sh
kubectl --kubeconfig local-debug/mgmt -n default delete cluster local-debug --wait=true --timeout=5m
kind delete cluster --name local-debug-mgmt
rm -f local-debug/mgmt local-debug/workload
```

If the workload deletion times out, inspect CAPI controllers and Docker
containers before deleting the management cluster; otherwise workload
containers can be left orphaned.

To test the local scripts without creating clusters or starting the autoscaler:

```sh
bash local-debug/test-setup.sh
bash local-debug/test-run-autoscaler.sh
```
