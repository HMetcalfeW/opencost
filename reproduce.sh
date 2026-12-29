#!/usr/bin/env bash
# Shows which time windows OpenCost asks a custom cost plugin for when CUSTOM_COST_QUERY_WINDOW_DAYS is 14.
# Set DAYS to try another value, for example: DAYS=0 ./reproduce.sh before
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
DAYS=${DAYS:-14}
BRANCH=fix/custom-cost-hourly-window
NS=opencost-demo
k() { kubectl --context "kind-$CLUSTER" "$@"; }
h() { helm --kube-context "kind-$CLUSTER" "$@"; }
clean() {
  h uninstall demo -n "$NS" --wait >/dev/null 2>&1 || true
  k delete namespace "$NS" --ignore-not-found --wait >/dev/null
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
[ "$DAYS" = 14 ] || out=$out-days-$DAYS
mkdir -p "$out"
k create namespace "$NS" >/dev/null
k -n "$NS" apply -f plugin.yaml >/dev/null
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml --set-string "opencost.exporter.extraEnv.CUSTOM_COST_QUERY_WINDOW_DAYS=$DAYS" ${image[@]+"${image[@]}"} >/dev/null
k -n "$NS" set env deploy/demo-opencost CUSTOM_COST_ENABLED=true >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" || echo "OpenCost did not become ready"
sleep 10
k -n "$NS" logs deploy/demo-opencost | sed $'s/\x1b\[[0-9;]*m//g' >"$out/opencost.log"

{
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n"}'
  k -n "$NS" get deploy demo-opencost -o json |
    jq -r '.spec.template.spec.containers[0].env[] | select(.name | startswith("CUSTOM_COST")) | "\(.name)=\(.value)"'
  k -n "$NS" get pods -o json | jq -r '.items[-1].status.containerStatuses[0] |
    "pod: ready=\(.ready) restarts=\(.restartCount) last exit=\(.lastState.terminated.reason // "none")"'
  printf '\nREQUESTS  WINDOW LENGTH\n'
  grep 'building window' "$out/opencost.log" |
    jq -Rr 'def t: strptime("%Y-%m-%dT%H:%M:%S+0000") | mktime;
      capture("window \\[(?<s>[^,]+), (?<e>[^)]+)\\)") | "\(((.e | t) - (.s | t)) / 3600) hours"' |
    sort -n | uniq -c | awk '{printf "%-9s %s %s\n", $1, $2, $3}'
} | tee "$out/result.txt"
