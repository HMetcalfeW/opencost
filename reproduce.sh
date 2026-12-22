#!/usr/bin/env bash
# Shows what OpenCost charges for a load balancer whose Deployment is scaled to zero.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's branch, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# Set IMAGE to use an OpenCost image that is already loaded into the cluster.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
BRANCH=fix/unmatched-lb-double-cost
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
out=out/$mode
mkdir -p "$out"
k apply -f workload.yaml >/dev/null
# kind has no load balancer controller, so give each service an address by hand.
k -n shop patch svc web --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"203.0.113.10"}]}}}' >/dev/null
k -n shop patch svc old-web --subresource=status --type=merge -p '{"status":{"loadBalancer":{"ingress":[{"ip":"203.0.113.11"}]}}}' >/dev/null
k -n shop rollout status deploy/web --timeout=120s >/dev/null
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" --create-namespace -f values.yaml ${image[@]+"${image[@]}"} >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout=180s

echo "Waiting until the load balancer in use has cost \$2, about two minutes."
api="/api/v1/namespaces/$NS/services/demo-opencost:9003/proxy/allocation?window=today&aggregate=service&accumulate=true"
for _ in $(seq 1 72); do
  k get --raw "$api" >"$out/allocation.json" 2>/dev/null || true
  jq -e '(.data[0].web.loadBalancerCost // 0) >= 1.99' "$out/allocation.json" >/dev/null 2>&1 && break
  sleep 5
done

{
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n\n"}'
  jq -r '["ROW", "SERVICES", "LOAD BALANCER COST"], (.data[0] | to_entries[] | select(.value.loadBalancerCost > 0)
    | [.key, (.value.properties.services | join(",")), (.value.loadBalancerCost * 100 | round / 100 | tostring)]) | @tsv' "$out/allocation.json" |
    awk -F'\t' '{printf "%-15s %-17s %s\n", $1, $2, $3}'
} | tee "$out/result.txt"
