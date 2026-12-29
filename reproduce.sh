#!/usr/bin/env bash
# Runs OpenCost's Azure provider against a stand-in Azure and sends it several requests at once.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's commit, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm, jq and openssl. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# It adds 202 Node objects with no machine behind them, so use a cluster that is only for this.
# Set IMAGE to use an OpenCost image that is already loaded into the cluster.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
LOAD_SECONDS=${LOAD_SECONDS:-120}
REPO=https://github.com/HMetcalfeW/opencost.git
COMMIT=7176c2bdcb13c2584c742a54932d2b20498f143e
NS=opencost-demo
k() { kubectl --context "kind-$CLUSTER" "$@"; }
h() { helm --kube-context "kind-$CLUSTER" "$@"; }
die() { echo "$*" >&2; exit 1; }
# The fake nodes go first, and every wait has a limit.
clean() {
  k delete nodes -l opencost-demo=fake-node --timeout=120s >/dev/null ||
    die "clean: the fake nodes were not deleted within 120 s"
  h uninstall demo -n "$NS" --wait --timeout 120s >/dev/null 2>&1 || true # there may be no release
  k delete namespace "$NS" --ignore-not-found --wait --timeout=120s >/dev/null ||
    die "clean: namespace $NS was not deleted within 120 s; see: kubectl --context kind-$CLUSTER get pods -n $NS -o wide"
}
# No pod may be bound to a node that has no machine behind it, because it could never start or stop.
check_placement() {
  local fake pods
  fake=$(k get nodes -l opencost-demo=fake-node -o json | jq '[.items[].metadata.name]')
  pods=$(k get pods -A -o json | jq -r --argjson fake "$fake" \
    '.items[] | select(.spec.nodeName as $n | $fake | index($n)) | "\(.metadata.namespace)/\(.metadata.name) on \(.spec.nodeName)"')
  [ -z "$pods" ] || die "pods were scheduled onto fake nodes: $pods"
  [ -n "$(pod .spec.nodeName | sed 's/^null$//')" ] || die "the OpenCost pod was not scheduled; see: kubectl get pods -n $NS"
}

mode=${1:-}
case "$mode" in
  before | after) ;;
  clean)
    kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || { echo "There is no cluster $CLUSTER. Nothing to remove."; exit; }
    clean
    echo "Removed. To delete the cluster too: kind delete cluster --name $CLUSTER"
    exit ;;
  *) sed -n '2,/^set/{/^#/p;}' "$0"; exit 2 ;;
esac

# The image is built before the cluster exists, so that a failed build leaves nothing behind.
image=()
source_line=
load=
if [ "$mode" = after ]; then
  if [ -z "${IMAGE:-}" ]; then
    IMAGE=localhost/opencost:azure-pricing-lock
    if [ ! -d src ]; then
      git init -q src
      git -C src fetch -q --depth 1 "$REPO" "$COMMIT"
      git -C src checkout -q FETCH_HEAD
    fi
    [ "$(git -C src rev-parse HEAD)" = "$COMMIT" ] || die "src/ is not at $COMMIT; remove it and run again"
    source_line="built from commit $COMMIT"
    case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
    (cd src/cmd/costmodel && CGO_ENABLED=0 GOOS=linux GOARCH=$arch nice -n 10 go build -p 3 -o "costmodel-$arch" .)
    docker build -q -f src/Dockerfile.cross --build-arg "binarypath=./cmd/costmodel/costmodel-$arch" -t "$IMAGE" src >/dev/null
    load=yes
  else
    source_line="image set with IMAGE, commit not checked"
  fi
  image=(--set "opencost.exporter.image.fullImageName=$IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER"
[ -z "$load" ] || kind load docker-image "$IMAGE" --name "$CLUSTER"

clean
out=out/$mode
mkdir -p "$out"
rm -f "${out:?}"/*.tmp

# A throwaway CA and one certificate for the three Azure hosts, deleted when the script ends.
tls=$(mktemp -d)
trap 'rm -f "${tls:?}"/*; rmdir "${tls:?}"' EXIT
printf '[req]\ndistinguished_name=dn\n[dn]\n[ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n' >"$tls/ca.cnf"
printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:prices.azure.com,DNS:management.azure.com,DNS:login.microsoftonline.com\n' >"$tls/server.ext"
openssl req -x509 -new -newkey rsa:2048 -nodes -days 2 -config "$tls/ca.cnf" -extensions ca -subj '/CN=throwaway test CA' \
  -keyout "$tls/ca.key" -out "$tls/ca.crt" 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -config "$tls/ca.cnf" -subj '/CN=azure-stub' \
  -keyout "$tls/tls.key" -out "$tls/server.csr" 2>/dev/null
openssl x509 -req -in "$tls/server.csr" -CA "$tls/ca.crt" -CAkey "$tls/ca.key" -CAcreateserial -days 2 \
  -extfile "$tls/server.ext" -out "$tls/tls.crt" 2>/dev/null

k create namespace "$NS" >/dev/null
k -n "$NS" create configmap test-ca --from-file="ca.crt=$tls/ca.crt" >/dev/null
k -n "$NS" create secret tls azure-stub-tls --cert="$tls/tls.crt" --key="$tls/tls.key" >/dev/null
k -n "$NS" create configmap azure-stub --from-file=azure-stub.py --from-file=load.py --from-file=client.py >/dev/null
k -n "$NS" apply -f azure-stub.yaml >/dev/null
k -n "$NS" rollout status deploy/azure-stub --timeout=180s >/dev/null

# Node objects with Azure's labels: 200 different VM sizes, and two nodes of one GPU size.
jq -n '
  def node($name; $size; $extra): {apiVersion: "v1", kind: "Node",
    metadata: {name: $name, labels: ({"opencost-demo": "fake-node", "topology.kubernetes.io/region": "eastus",
      "node.kubernetes.io/instance-type": $size} + $extra)},
    spec: {taints: [{key: "opencost-demo/fake", effect: "NoSchedule"}, {key: "opencost-demo/fake", effect: "NoExecute"}]},
    status: {capacity: {cpu: "4", memory: "16Gi", pods: "10"}, allocatable: {cpu: "4", memory: "16Gi", pods: "10"}}};
  {apiVersion: "v1", kind: "List", items: ([range(100; 300) | node("demo-size-\(.)"; "Standard_D\(.)_v3"; {})] +
    [node("demo-gpu-labelled"; "Standard_NC6s_v3"; {accelerator: "nvidia"}), node("demo-gpu-plain"; "Standard_NC6s_v3"; {})])}' |
  k create -f - >/dev/null

# Installed with no replicas, so that OpenCost never starts without the stand-in addresses.
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml --set opencost.exporter.replicas=0 ${image[@]+"${image[@]}"} >/dev/null
stub_ip=$(k -n "$NS" get service azure-stub -o jsonpath='{.spec.clusterIP}')
k -n "$NS" patch deploy demo-opencost -p "{\"spec\":{\"replicas\":1,\"template\":{\"spec\":{\"hostAliases\":[{\"ip\":\"$stub_ip\",
  \"hostnames\":[\"prices.azure.com\",\"management.azure.com\",\"login.microsoftonline.com\"]}]}}}}" >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null || echo "OpenCost did not become ready"

pod() { k -n "$NS" get pods -l app.kubernetes.io/name=opencost -o json | jq -r ".items[0]$1"; }
check_placement
API=http://$(pod .status.podIP):9003
api() { k -n "$NS" exec deploy/azure-stub -- python /stub/client.py "$@"; }
metrics() { api GET "$API/metrics" || true; }
pod_state() { pod '.status.containerStatuses[0] | "ready=\(.ready) restarts=\(.restartCount) last exit=\(.lastState.terminated.reason // "none")"'; }
plain() { sed $'s/\x1b\[[0-9;]*m//g'; }
# The value of one node's metric.
value() { # metric node
  awk -v metric="$1{" -v node="node=\"$2\"" 'index($0, metric) == 1 && index($0, node) { print $NF }' <<<"$values"
}
# Prices and GPU counts as Prometheus would scrape them, after two more rounds of pricing.
check() {
  local end=$((SECONDS + 150))
  until grep -q '^node_gpu_count{.*node="demo-gpu-plain"' <<<"$(metrics)"; do
    [ $SECONDS -lt "$end" ] || break
    sleep 3
  done
  api GET "$API/costDataModel?timeWindow=1m" >/dev/null || true
  api GET "$API/costDataModel?timeWindow=1m" >/dev/null || true
  sleep 65 # OpenCost updates these metrics once a minute
  values=$(metrics)
  awk '
    /^node_total_hourly_cost\{/ && match($0, /node="demo-[^"]*"/) {
      node = substr($0, RSTART + 6, RLENGTH - 7)
      want = node ~ /^demo-gpu/ ? 3.06 : substr(node, 11) / 1000
      total++
      if ($NF - want < 0.0005 && want - $NF < 0.0005) right++
    }
    END { printf "  nodes whose hourly price matches the stand-in price for their size: %d of %d\n", right, total }' <<<"$values"
  local node
  for node in demo-gpu-labelled demo-gpu-plain; do
    local gpus cost
    gpus=$(value node_gpu_count "$node")
    cost=$(value node_total_hourly_cost "$node")
    [ -z "$cost" ] || cost=$(printf '%.4f' "$cost")
    printf '  %-18s node_gpu_count=%s node_total_hourly_cost=%s\n' "$node" "${gpus:-none}" "${cost:-none}"
  done
  echo "  cached price for Standard_NC6s_v3 (GET /allNodePricing): $(api GET "$API/allNodePricing" | tail -n +2 |
    jq -c '.data["eastus,Standard_NC6s_v3,ondemand"].Node | {hourlyCost, gpu}' 2>/dev/null || echo "not available")"
  echo "  pod: $(pod_state)"
}

{
  echo "OpenCost's Azure provider with a stand-in Azure, chart 2.5.37, CPU limit 2, memory limit 384Mi"
  echo "mode: $mode"
  echo "image: $(pod '.spec.containers[0].image')"
  echo "image digest: $(pod '.status.containerStatuses[0].imageID')"
  [ -z "$source_line" ] || echo "$source_line"
  logs=$(k -n "$NS" logs deploy/demo-opencost 2>/dev/null | plain) || true
  echo "provider line in the log: $(grep -m1 -o 'Using cloud provider from.*' <<<"$logs" || echo none)"
  printf '%s\n' "$logs" >"$out/startup.tmp"

  printf '\n1. 200 nodes of different sizes and two nodes of one GPU size, one request at a time.\n'
  echo "  demo-gpu-labelled has the label accelerator=nvidia; demo-gpu-plain does not. Neither reports a GPU to Kubernetes."
  check

  printf '\n2. Eight requests at a time, with a price refresh every 3 s.\n'
  check_placement
  k -n "$NS" exec deploy/azure-stub -- python /stub/load.py "$API" "$LOAD_SECONDS" | sed 's/^/  /'
  sleep 15
  echo "  pod: $(pod_state)"
  if [ "$(pod '.status.containerStatuses[0].restartCount')" != 0 ]; then
    k -n "$NS" logs --previous deploy/demo-opencost | plain >"$out/crashed.tmp"
    echo "  in the log of the container that stopped:"
    grep -m1 '^fatal error' "$out/crashed.tmp" | sed 's/^/    /' || echo "    no line starting with \"fatal error\""
    sed -n '/^fatal error/,$p' "$out/crashed.tmp" | grep -m1 'cloud/azure\.' | sed 's/(0x.*//; s/^/    first Azure provider frame: /' || true
  fi

  printf '\n3. The same check as step 1, after the load.\n'
  k -n "$NS" rollout status deploy/demo-opencost --timeout=180s >/dev/null || echo "  OpenCost did not become ready"
  API=http://$(pod .status.podIP):9003
  check
} | tee "$out/result.txt"

# The log is long, so only parts of it are kept: the crash, or else the start and the end.
if [ -s "$out/crashed.tmp" ]; then
  {
    echo "===== the container that stopped ====="
    head -n 45 "$out/crashed.tmp"
    echo "[... lines left out of this file ...]"
    grep -m1 -B10 -A80 '^fatal error' "$out/crashed.tmp" || tail -n 80 "$out/crashed.tmp"
  } >"$out/opencost.log"
else
  {
    echo "===== the start of the log, read before step 1 ====="
    head -n 60 "$out/startup.tmp"
    echo "[... lines left out of this file ...]"
    echo "===== the end of the log ====="
    k -n "$NS" logs --tail=40 deploy/demo-opencost | plain
  } >"$out/opencost.log"
fi
k -n "$NS" logs deploy/azure-stub >"$out/azure-stub.log"
rm -f "${out:?}"/*.tmp
