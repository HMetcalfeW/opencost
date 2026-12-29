#!/usr/bin/env bash
# Sends OpenCost Prometheus replies that are valid JSON of the wrong shape, one kind at a time, asks it for
# an allocation and records what happens.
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
BRANCH=fix/prometheus-malformed-response
FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_COMMIT=${FIX_COMMIT:-8e0d1df5acda3b589f29034019bebfbda4591aaa}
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
    IMAGE=localhost/opencost:malformed-reply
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

# forward TARGET PORT: forwards a free local port and sets LOCAL and PF
forward() {
  : >"$tmp/forward"
  kubectl --context "kind-$CLUSTER" -n "$NS" port-forward "$1" ":$2" >"$tmp/forward" 2>&1 &
  PF=$!
  pids+=("$PF")
  for _ in $(seq 1 100); do
    LOCAL=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$tmp/forward" | head -1)
    [ -z "$LOCAL" ] || return 0
    sleep 0.2
  done
  cat "$tmp/forward" >&2
  return 1
}
# OpenCost's port-forward is renewed for every request, because it ends when the pod restarts
ask_opencost() {
  local code=0
  forward deploy/demo-opencost 9003
  HTTP=$(curl -s -o "$tmp/body" -w '%{http_code}' --max-time 90 "http://127.0.0.1:$LOCAL/allocation/compute?window=10m&aggregate=pod") || code=$?
  CURL=$code
  kill "$PF" 2>/dev/null || true
}
answer() {
  if [ "$CURL" != 0 ]; then
    echo "no HTTP response (curl exit $CURL: $([ "$CURL" = 52 ] && echo 'empty reply from server' || echo 'request failed'))"
  elif [ "$HTTP" = 200 ]; then
    jq -r '.data[0] | "HTTP 200, \(length) pods, \([.[] | select((.pvByteHours // 0) > 0)] | length) with PersistentVolume use"' "$tmp/body"
  else
    echo "HTTP $HTTP, an error: $(jq -r '.message | capture("Request Error: (?<e>[^.]+)").e' "$tmp/body" 2>/dev/null || cut -c1-200 "$tmp/body")"
  fi
}
restarts() { k -n "$NS" get pods -l app.kubernetes.io/name=opencost -o json | jq '.items[0].status.containerStatuses[0].restartCount'; }
ready() { k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null || echo "OpenCost did not become ready"; }
logs() { k -n "$NS" logs deploy/demo-opencost "$@" 2>/dev/null | sed $'s/\x1b\[[0-9;]*m//g' | cut -c1-600; }
handler_panics() { logs | grep -c 'http: panic serving' || true; }
changed() { k -n "$NS" logs deploy/fault-proxy | grep -c "^changed ($1," || true; }
skipped() { logs | grep -c 'Found no data points in range result' || true; }
set_fault() { curl -s -X POST --get "$PROXY/_fault" --data-urlencode "mode=$1" --data-urlencode "match=${2:-}" >/dev/null; }

echo "Installing Prometheus, the stand-in proxy and OpenCost..."
k create namespace "$NS" >/dev/null
k -n "$NS" create configmap fault-proxy --from-file=proxy.py >/dev/null
k -n "$NS" apply -f prometheus.yaml -f proxy.yaml >/dev/null
k -n "$NS" rollout status deploy/prometheus --timeout=300s >/dev/null
k -n "$NS" rollout status deploy/fault-proxy --timeout=300s >/dev/null
forward deploy/fault-proxy 9090
PROXY=http://127.0.0.1:$LOCAL
echo "Waiting for Prometheus to start scraping..."
for _ in $(seq 1 90); do
  n=$(curl -s --get "$PROXY/api/v1/query" --data-urlencode "query=up" | jq '.data.result | length' || echo 0)
  [ "${n:-0}" -ge 1 ] && break
  sleep 2
done
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} >/dev/null
ready

echo "Waiting for Prometheus to collect about a minute of data..."
for metric in kube_pod_container_status_running container_cpu_allocation kube_persistentvolume_capacity_bytes container_cpu_usage_seconds_total; do
  for _ in $(seq 1 90); do
    n=$(curl -s --get "$PROXY/api/v1/query" --data-urlencode "query=max(count_over_time($metric[5m]))" | jq -r '.data.result[0].value[1] // "0"')
    [ "$n" -ge 8 ] && break
    sleep 2
  done
  [ "$n" -ge 8 ] || { echo "no data for $metric"; exit 1; }
done

: >"$out/opencost.log"
{
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n"}'
  if [ "$mode" = after ]; then
    echo "built from commit: ${built:-unknown, IMAGE was given}"
  fi
  ask_opencost
  printf '\nBefore any fault: %s\n' "$(answer)"

  # case: fault mode, a text that picks the query, what the reply looks like
  while IFS='|' read -r fault match what; do
    seen=$(restarts)
    handled=$(handler_panics)
    changes=$(changed "$fault")
    skips=$(skipped)
    set_fault "$fault" "$match"
    ask_opencost
    result=$(answer)
    if [ "$CURL" = 0 ] && [ "$HTTP" != 200 ]; then cp "$tmp/body" "$out/error-$fault.json"; fi
    sleep 8
    set_fault off
    # after a crash this waits for the restarted container, which Kubernetes may delay
    ready
    now=$(restarts)
    printf '\n%s\n  proxy:    changed %s Prometheus reply(ies)\n  request:  %s\n' "$what" "$(($(changed "$fault") - changes))" "$result"
    printf '  OpenCost: %s restart(s) during this case\n' "$((now - seen))"
    if [ "$now" != "$seen" ]; then
      logs --previous >"$tmp/previous.log"
      { printf '\n===== container that stopped during: %s =====\n' "$fault"; cat "$tmp/previous.log"; } >>"$out/opencost.log"
      grep -m1 '^panic:' "$tmp/previous.log" | sed 's/^/  log:      /' || true
      grep -m1 -o 'pkg/prom/result\.go:[0-9]*' "$tmp/previous.log" | sed 's/^/  at:       /' || true
    elif [ "$(handler_panics)" != "$handled" ]; then
      # a panic in a request handler is caught by Go's HTTP server: it is logged and the process carries on
      logs >"$tmp/current.log"
      grep 'http: panic serving' "$tmp/current.log" | tail -1 | sed 's/.*http: panic serving [^ ]*/  log:      panic in the request handler:/'
      grep -A30 'http: panic serving' "$tmp/current.log" | grep -m1 -o 'pkg/costmodel/[a-z_]*\.go:[0-9]*' | sed 's/^/  at:       /' || true
    elif [ "$(skipped)" != "$skips" ]; then
      echo "  log:      warning: Found no data points in range result, skipping series"
    fi
    ask_opencost
    printf '  same request with the fault off: %s\n' "$(answer)"
  done <<'CASES'
number-value|container_cpu_allocation{|A sample value sent as a number, not a string (CPU allocation query)
array-reply|container_memory_allocation_bytes{|A JSON array instead of an object (memory allocation query)
string-time|kube_pod_container_resource_requests{resource="cpu"|A sample time sent as a string, not a number (CPU request query)
no-samples|avg(kube_persistentvolume_capacity_bytes{|A range series with "values":[] (PersistentVolume active time query)
CASES

  printf '\nRestarts of the OpenCost container in the whole run: %s\n' "$(restarts)"
} | tee "$out/result.txt"

{ printf '\n===== container running at the end =====\n'; logs; } >>"$out/opencost.log"
k -n "$NS" logs deploy/fault-proxy | grep -E '^(fault|changed)' | cut -c1-300 >"$out/proxy.log"
