#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ca_dir=$(cd -- "$root/../cluster-autoscaler" && pwd)
if [[ ! -f "$root/mgmt" || ! -f "$root/workload" ]]; then
  echo 'Run local-debug/setup.sh first to create the management and workload kubeconfigs' >&2
  exit 1
fi

make -C "$ca_dir" build BUILD_TAGS=clusterapi
arch=$(go env GOARCH)
exec "$ca_dir/cluster-autoscaler-$arch" \
  --cloud-provider=clusterapi \
  --cloud-config="$root/mgmt" \
  --kubeconfig="$root/workload" \
  --node-group-auto-discovery=clusterapi:namespace=default,clusterName=local-debug \
  --scale-down-enabled=true \
  --scale-down-delay-after-add=1m \
  --scale-down-unneeded-time=1m \
  --scan-interval=10s --v=4
