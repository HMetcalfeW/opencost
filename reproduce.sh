#!/usr/bin/env bash
# Shows what OpenCost charges when it listens on port 9100 and uses the collector data source.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's branch, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# Add "flag" (./reproduce.sh before flag) to set the port with --port instead of API_PORT.
# Set IMAGE to use an OpenCost image that is already loaded into the cluster.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
BRANCH=fix/collector-api-port
NS=opencost-demo
k() { kubectl --context "kind-$CLUSTER" "$@"; }
h() { helm --kube-context "kind-$CLUSTER" "$@"; }
clean() {
  h uninstall demo -n "$NS" --wait >/dev/null 2>&1 || true
  k delete namespace "$NS" shop --ignore-not-found --wait >/dev/null
}

mode=${1:-}
case "$mode" in
  before | after) ;;
  clean) clean; echo "Removed. To delete the cluster too: kind delete cluster --name $CLUSTER"; exit ;;
  *) sed -n '2,/^set/{/^#/p;}' "$0"; exit 2 ;;
esac

kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER"

image=()
if [ "$mode" = after ]; then
  if [ -z "${IMAGE:-}" ]; then
    IMAGE=localhost/opencost:demo
    [ -d src ] || git clone -q --depth 1 -b "$BRANCH" https://github.com/HMetcalfeW/opencost.git src
    case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
    (cd src/cmd/costmodel && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -o "costmodel-$arch" .)
    docker build -q -f src/Dockerfile.cross --build-arg "binarypath=./cmd/costmodel/costmodel-$arch" -t "$IMAGE" src
    kind load docker-image "$IMAGE" --name "$CLUSTER"
  fi
  image=(--set "opencost.exporter.image.fullImageName=$IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

clean
out=out/$mode${2:+-$2}
mkdir -p "$out"
k apply -f workload.yaml >/dev/null
# kind has no load balancer controller, so give the service an address by hand.
k -n shop patch svc web --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"203.0.113.10"}]}}}' >/dev/null
k -n shop rollout status deploy/web --timeout=120s >/dev/null
flag=()
[ "${2:-}" = flag ] && flag=(--set 'opencost.exporter.extraArgs={port=9100}')
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" --create-namespace -f values.yaml ${image[@]+"${image[@]}"} ${flag[@]+"${flag[@]}"} >/dev/null
# The chart always sets API_PORT, so take it away to test --port alone.
[ "${2:-}" = flag ] && k -n "$NS" set env deploy/demo-opencost -c demo-opencost API_PORT- >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout=180s

echo "Waiting 100 seconds for OpenCost to collect prices."
sleep 100
api="/api/v1/namespaces/$NS/services/demo-opencost:9100/proxy"
k get --raw "$api/allocation?window=today&aggregate=namespace&accumulate=true" >"$out/allocation.json"
k get --raw "$api/metrics" | grep -E '^(node_total_hourly_cost|kubecost_load_balancer_cost)' >"$out/published-prices.txt"
k -n "$NS" logs deploy/demo-opencost -c demo-opencost | sed $'s/\x1b\[[0-9;]*m//g' >"$out/opencost.log"

{
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n"}'
  k -n "$NS" get deploy demo-opencost -o jsonpath='API_PORT: {.spec.template.spec.containers[0].env[?(@.name=="API_PORT")].value}{"\n"}args: {.spec.template.spec.containers[0].args}{"\n"}'
  printf '\nPrices OpenCost publishes on port 9100:\n'
  cat "$out/published-prices.txt"
  printf '\nCosts OpenCost reports:\n'
  jq -r '["NAMESPACE", "CPU", "MEMORY", "LOAD BALANCER", "TOTAL"], (.data[0] | to_entries[]
    | [.key] + ([.value.cpuCost, .value.ramCost, .value.loadBalancerCost, .value.totalCost] | map(. * 100000 | round / 100000 | tostring))) | @tsv' "$out/allocation.json" |
    awk -F'\t' '{printf "%-20s %-10s %-10s %-15s %s\n", $1, $2, $3, $4, $5}'
  printf '\nFailed scrapes in the log: %s\n' "$(grep -c 'failed to scrape' "$out/opencost.log" || true)"
  grep -m 3 'failed to scrape' "$out/opencost.log" || true
} | tee "$out/result.txt"
