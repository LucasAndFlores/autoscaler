#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
name=local-debug
mgmt="$root/mgmt"
workload="$root/workload"
clusterctl_bin="$root/clusterctl"
clusterctl_commit=a4fa38a220b50742f6d0be74e24a45c5ddbabcac

for command in kind kubectl docker; do
  command -v "$command" >/dev/null || { echo "Missing prerequisite: $command" >&2; exit 1; }
done
if [[ -e "$mgmt" || -e "$workload" ]]; then
  echo "Existing kubeconfig found in $root; clean up the previous cluster first" >&2
  exit 1
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/local-debug.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
umask 077

if [[ ! -x "$clusterctl_bin" || ! -f "$root/clusterctl.commit" || $(cat "$root/clusterctl.commit") != "$clusterctl_commit" ]]; then
  for command in curl tar go; do
    command -v "$command" >/dev/null || { echo "Missing prerequisite: $command" >&2; exit 1; }
  done
  echo 'Building clusterctl from openshift/cluster-api (first run may take a while)'
  curl -fsSL --retry 3 -o "$scratch/cluster-api.tar.gz" \
    "https://codeload.github.com/openshift/cluster-api/tar.gz/$clusterctl_commit"
  mkdir -p "$scratch/source"
  tar -xzf "$scratch/cluster-api.tar.gz" -C "$scratch/source" --strip-components=1
  (cd "$scratch/source" && GO111MODULE=on go build -o "$clusterctl_bin" ./cmd/clusterctl)
  printf '%s\n' "$clusterctl_commit" > "$root/clusterctl.commit"
fi

docker buildx build --load --platform linux/amd64 -t localhost/e2e/capk:v0.13.0 -f "$root/images/Dockerfile.capk" "$root/images"
docker buildx build --load --platform linux/amd64 -t localhost/e2e/kubemark:v1.37.0 -f "$root/images/Dockerfile.kubemark" "$root/images"

kind create cluster --name "$name-mgmt" --image kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5 --config "$root/manifests/kind.yaml" --kubeconfig "$mgmt" --wait 5m --retain
chmod 600 "$mgmt"
kind load docker-image --name "$name-mgmt" localhost/e2e/capk:v0.13.0 localhost/e2e/kubemark:v1.37.0
kubectl --kubeconfig "$mgmt" rollout status daemonset/kube-proxy -n kube-system --timeout=90s

components="$root/manifests/infrastructure-kubemark/v0.13.0/infrastructure-components.yaml"
if [[ $(grep -Fxc '        image: quay.io/cluster-api-provider-kubemark/cluster-api-kubemark-controller-amd64:latest' "$components") != 1 ||
      $(grep -Fxc '        imagePullPolicy: Always' "$components") != 1 ||
      $(grep -Fxc '        - --leader-elect' "$components") != 1 ]]; then
  echo 'Unexpected CAPK release manifest' >&2
  exit 1
fi
provider_dir="$scratch/infrastructure-kubemark/v0.13.0"
mkdir -p "$provider_dir"
cp "$root/manifests/infrastructure-kubemark/v0.13.0/metadata.yaml" "$provider_dir/metadata.yaml"
sed -e 's|quay.io/cluster-api-provider-kubemark/cluster-api-kubemark-controller-amd64:latest|localhost/e2e/capk:v0.13.0|' \
    -e 's|imagePullPolicy: Always|imagePullPolicy: IfNotPresent|' \
    -e '/^        - --leader-elect$/a\        - --kubemark-image=localhost/e2e/kubemark' \
    "$components" > "$provider_dir/infrastructure-components.yaml"
sed "s|\${CAPK_COMPONENTS_PATH}|$provider_dir/infrastructure-components.yaml|" \
  "$root/manifests/clusterctl.yaml" > "$scratch/clusterctl.yaml"

"$clusterctl_bin" init --kubeconfig "$mgmt" --config "$scratch/clusterctl.yaml" \
  --core cluster-api:v1.14.4 --bootstrap kubeadm:v1.14.4 \
  --control-plane kubeadm:v1.14.4 --infrastructure docker:v1.14.4,kubemark:v0.13.0 \
  --wait-providers --wait-provider-timeout 300

sed "s|\${CLUSTER_NAME}|$name|g" "$root/manifests/cluster-template.yaml" > "$scratch/cluster.yaml"
for attempt in {1..24}; do
  if kubectl --kubeconfig "$mgmt" apply -f "$scratch/cluster.yaml"; then break; fi
  if ((attempt == 24)); then echo 'Could not create workload resources' >&2; exit 1; fi
  sleep 5
done

for attempt in {1..144}; do
  if "$clusterctl_bin" get kubeconfig "$name" --kubeconfig "$mgmt" --namespace default > "$workload" 2>/dev/null; then break; fi
  if ((attempt == 144)); then echo 'Workload kubeconfig not available' >&2; exit 1; fi
  sleep 5
done
for attempt in {1..60}; do
  if port=$(docker inspect --format '{{ (index (index .NetworkSettings.Ports "6443/tcp") 0).HostPort }}' "$name-lb" 2>/dev/null) && [[ $port =~ ^[0-9]+$ ]]; then break; fi
  if ((attempt == 60)); then echo 'Workload API port not published' >&2; exit 1; fi
  sleep 5
done
cluster=$(kubectl --kubeconfig "$workload" config view -o jsonpath='{.clusters[0].name}')
kubectl --kubeconfig "$workload" config set-cluster "$cluster" --server="https://127.0.0.1:$port"
chmod 600 "$workload"

for attempt in {1..60}; do
  if kubectl --kubeconfig "$workload" get nodes >/dev/null 2>&1; then break; fi
  if ((attempt == 60)); then echo 'Workload API not reachable from host' >&2; exit 1; fi
  sleep 5
done
sed -e 's|${DOCKER_POD_CIDRS}|192.168.0.0/16|g' \
  -e 's|${DOCKER_POD_IPV6_CIDRS}|fd00:100:96::/48|g' \
  "$root/manifests/kindnet.yaml" > "$scratch/kindnet.yaml"
kubectl --kubeconfig "$workload" apply -f "$scratch/kindnet.yaml"

for attempt in {1..144}; do
  if kubectl --kubeconfig "$workload" wait node -l autoscaler.example.com/role=hollow --for=condition=Ready --timeout=5s >/dev/null 2>&1; then break; fi
  if ((attempt == 144)); then echo 'No Ready Kubemark worker; inspect the management cluster' >&2; exit 1; fi
  sleep 5
done
printf 'Management: %s\nWorkload:   %s\n' "$mgmt" "$workload"
