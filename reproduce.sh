#!/usr/bin/env bash
# Sends OpenCost's MCP server allocation and efficiency queries while Prometheus is slow, with
# MCP_QUERY_TIMEOUT_SECONDS=10, and records how long each one takes and what comes back.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's branch, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm, jq and curl. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# Set IMAGE to use an OpenCost image that is already loaded into the cluster.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
BRANCH=fix/mcp-query-timeout
FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_COMMIT=${FIX_COMMIT:-0411229baab32cea892b1b1005b67aa43cf8182b}
NS=opencost-demo
k() { kubectl --context "kind-$CLUSTER" "$@"; }
h() { helm --kube-context "kind-$CLUSTER" "$@"; }
clean() {
  h uninstall demo -n "$NS" --wait >/dev/null 2>&1 || true
  k delete namespace "$NS" --ignore-not-found --wait >/dev/null
  k delete clusterrole,clusterrolebinding opencost-demo-prometheus --ignore-not-found >/dev/null
}

mode=${1:-}
case "$mode" in
  before | after) ;;
  clean) clean; echo "Removed. To delete the cluster too: kind delete cluster --name $CLUSTER"; exit ;;
  *) sed -n '2,/^set/{/^#/p;}' "$0"; exit 2 ;;
esac

kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER"

image=()
built=
if [ "$mode" = after ]; then
  if [ -z "${IMAGE:-}" ]; then
    IMAGE=localhost/opencost:mcp-query-timeout
    if [ ! -d src ]; then
      git init -q src
      git -C src fetch -q --depth 1 "$FIX_REPO" "$FIX_COMMIT"
      git -C src checkout -q FETCH_HEAD
    fi
    built=$(git -C src rev-parse HEAD)
    case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
    (cd src/cmd/costmodel && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -o "costmodel-$arch" .)
    docker build -q -f src/Dockerfile.cross --build-arg "binarypath=./cmd/costmodel/costmodel-$arch" -t "$IMAGE" src
    kind load docker-image "$IMAGE" --name "$CLUSTER"
  fi
  image=(--set "opencost.exporter.image.fullImageName=$IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

clean
out=out/$mode
rm -rf "$out"
mkdir -p "$out"
tmp=$(mktemp -d)
pids=()
trap 'kill ${pids[@]+"${pids[@]}"} 2>/dev/null || true; rm -rf "$tmp"' EXIT

# forward TARGET PORT: forwards a free local port and sets LOCAL
forward() {
  : >"$tmp/forward"
  kubectl --context "kind-$CLUSTER" -n "$NS" port-forward "$1" ":$2" >"$tmp/forward" 2>&1 &
  pids+=("$!")
  for _ in $(seq 1 100); do
    LOCAL=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$tmp/forward" | head -1)
    [ -z "$LOCAL" ] || return 0
    sleep 0.2
  done
  cat "$tmp/forward" >&2
  return 1
}
# post BODY: one MCP message over streamable HTTP
post() {
  curl -s --max-time 600 -D "$tmp/headers" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' ${session:+-H "Mcp-Session-Id: $session"} "$MCP" -d "$1"
}
# call NAME TOOL ARGUMENTS DELAY: makes one MCP tool call while every Prometheus query takes DELAY seconds longer
call() {
  local start seconds steps
  curl -s -X POST "$PROXY/_delay?seconds=$4" >/dev/null
  start=$(date +%s)
  post "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"$2\",\"arguments\":$3}}" >"$out/$1.json" || echo '{}' >"$out/$1.json"
  seconds=$(($(date +%s) - start))
  steps=$(curl -s "$PROXY/_delay" | jq .steps)
  curl -s -X POST "$PROXY/_delay?seconds=0" >/dev/null
  printf '  %s %s\n  each Prometheus query delayed %s s\n' "$2" "$3" "$4"
  printf '  answered after %s s, allocation steps computed: %s\n' "$seconds" "$steps"
  jq -r 'if .error then "  protocol error: \(.error.message)"
    elif .result.isError then "  ERROR: \(.result.content[0].text)"
    else .result.structuredContent.data as $d |
      if $d.allocations then "  data: \([$d.allocations[].allocations[].name] | unique | length) namespaces, CPU core-hours \([$d.allocations[].allocations[].cpuCoreHours] | add // 0 | . * 1000 | round / 1000)"
      else "  data: \($d.efficiencies | length) pods with efficiency figures" end
    end' "$out/$1.json" | cut -c1-300
  # wait for the queries of this call to drain before the next one
  sleep 5
}

echo "Installing Prometheus, the delaying proxy and OpenCost..."
k create namespace "$NS" >/dev/null
k -n "$NS" create configmap slow-proxy --from-file=proxy.py >/dev/null
k -n "$NS" apply -f prometheus.yaml -f proxy.yaml >/dev/null
k -n "$NS" rollout status deploy/prometheus --timeout=300s >/dev/null
k -n "$NS" rollout status deploy/slow-proxy --timeout=300s >/dev/null
forward deploy/slow-proxy 9090
PROXY=http://127.0.0.1:$LOCAL
echo "Waiting for Prometheus to start scraping..."
for _ in $(seq 1 90); do
  n=$(curl -s --get "$PROXY/api/v1/query" --data-urlencode "query=up" | jq '.data.result | length' || echo 0)
  [ "${n:-0}" -ge 1 ] && break
  sleep 2
done
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null || echo "OpenCost did not become ready"

echo "Waiting for Prometheus to collect about a minute of data..."
for metric in kube_pod_container_status_running container_cpu_allocation container_cpu_usage_seconds_total; do
  for _ in $(seq 1 90); do
    n=$(curl -s --get "$PROXY/api/v1/query" --data-urlencode "query=max(count_over_time($metric[5m]))" | jq -r '.data.result[0].value[1] // "0"')
    [ "$n" -ge 8 ] && break
    sleep 2
  done
  [ "$n" -ge 8 ] || { echo "no data for $metric"; exit 1; }
done

forward deploy/demo-opencost 8081
MCP=http://127.0.0.1:$LOCAL/
session=
post '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}' >/dev/null
session=$(tr -d '\r' <"$tmp/headers" | awk 'tolower($1) == "mcp-session-id:" {print $2}')
post '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null

{
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n"}'
  if [ "$mode" = after ]; then
    echo "built from commit: ${built:-unknown, IMAGE was given}"
  fi
  k -n "$NS" get deploy demo-opencost -o json |
    jq -r '.spec.template.spec.containers[0].env[] | select(.name | startswith("MCP_")) | "\(.name)=\(.value)"'

  printf '\n1. Fast query, Prometheus not delayed\n'
  call fast get_allocation_costs '{"window":"10m","aggregate":"namespace"}' 0
  printf '\n2. Allocation query of 12 steps, slow Prometheus\n'
  call allocation get_allocation_costs '{"window":"1h","aggregate":"namespace","step":"5m"}' 0.5
  printf '\n3. Efficiency query over 24 hours (OpenCost picks the step: 1 hour), slow Prometheus\n'
  call efficiency get_efficiency '{"window":"24h"}' 0.5
  printf '\n4. Allocation query of one step (the MCP default), slower Prometheus\n'
  call single-step get_allocation_costs '{"window":"10m","aggregate":"namespace"}' 2
  printf '\n5. The fast query again\n'
  call fast-again get_allocation_costs '{"window":"10m","aggregate":"namespace"}' 0

  k -n "$NS" get pods -l app.kubernetes.io/name=opencost -o json |
    jq -r '.items[0].status.containerStatuses[0] | "\nOpenCost pod: ready=\(.ready) restarts=\(.restartCount)"'
} | tee "$out/result.txt"
k -n "$NS" logs deploy/demo-opencost | sed $'s/\x1b\[[0-9;]*m//g' | cut -c1-600 >"$out/opencost.log"
