#!/usr/bin/env bash
# Runs OpenCost against a real Thanos Query, takes one of its two stores down, and counts what OpenCost logs
# about the warnings Thanos then puts in its replies.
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
BRANCH=fix/prometheus-warnings
FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_COMMIT=${FIX_COMMIT:-8d671caba7ff8f8a37de220864ef95d76190a8b9}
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
built=
if [ "$mode" = after ]; then
  if [ -z "${IMAGE:-}" ]; then
    IMAGE=localhost/opencost:query-warnings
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
# ask WINDOW: asks OpenCost for an allocation and prints the answer in one line
ask() {
  local http
  http=$(curl -s -o "$tmp/body" -w '%{http_code}' --max-time 90 "$OPENCOST/allocation/compute?window=$1&aggregate=pod") || true
  if [ "$http" = 200 ]; then
    jq -r '.data[0] // {} | "HTTP 200, \(length) pods"' "$tmp/body"
  else
    echo "HTTP $http: $(tr '\n' ' ' <"$tmp/body" | cut -c1-230)"
  fi
}
logs() { k -n "$NS" logs deploy/demo-opencost | sed $'s/\x1b\[[0-9;]*m//g'; }
count() { grep -c "$1" "$out/opencost.log" || true; }
warned() { curl -s "$PROXY/_warnings" | jq .replies; }
wait_for_stores() {
  local n=0
  for _ in $(seq 1 90); do
    n=$(curl -s "$THANOS/api/v1/stores" | jq '[.data.sidecar[]? | select(.lastError == null and .minTime > 0)] | length' || echo 0)
    [ "${n:-0}" -ge 2 ] && return 0
    sleep 2
  done
  echo "Thanos did not report two healthy stores" >&2
  return 1
}

echo "Installing Prometheus, Thanos, the counting proxy and OpenCost..."
k create namespace "$NS" >/dev/null
k -n "$NS" create configmap counting-proxy --from-file=proxy.py >/dev/null
k -n "$NS" apply -f thanos.yaml -f proxy.yaml >/dev/null
for d in prometheus-a prometheus-b thanos-query counting-proxy; do
  k -n "$NS" rollout status "deploy/$d" --timeout=300s >/dev/null
done
forward deploy/counting-proxy 9090
PROXY=http://127.0.0.1:$LOCAL
echo "Waiting for Prometheus to start scraping..."
for _ in $(seq 1 90); do
  n=$(curl -s --get "$PROXY/api/v1/query" --data-urlencode "query=up" | jq '.data.result | length' || echo 0)
  [ "${n:-0}" -ge 1 ] && break
  sleep 2
done
forward deploy/thanos-query 9090
THANOS=http://127.0.0.1:$LOCAL
wait_for_stores
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null || echo "OpenCost did not become ready"

forward deploy/demo-opencost 9003
OPENCOST=http://127.0.0.1:$LOCAL
echo "Waiting for Prometheus to collect about a minute of data..."
for metric in kube_pod_container_status_running container_cpu_allocation; do
  for _ in $(seq 1 90); do
    n=$(curl -s --get "$PROXY/api/v1/query" --data-urlencode "query=max(count_over_time($metric[5m]))" | jq -r '.data.result[0].value[1] // "0"')
    [ "$n" -ge 8 ] && break
    sleep 2
  done
  [ "$n" -ge 8 ] || { echo "no data for $metric"; exit 1; }
done

{
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n"}'
  if [ "$mode" = after ]; then
    echo "built from commit: ${built:-unknown, IMAGE was given}"
  fi
  k -n "$NS" get deploy thanos-query -o jsonpath='Thanos: {.spec.template.spec.containers[0].image}{"\n"}'

  printf '\n1. Both stores up\n'
  echo "  allocation for the last 10 minutes: $(ask 10m)"
  echo "  replies with warnings so far: $(warned)"

  k -n "$NS" scale deploy/prometheus-b --replicas=0 >/dev/null
  k -n "$NS" wait --for=delete pod -l app=prometheus-b --timeout=120s >/dev/null
  sleep 15
  printf '\n2. One store taken down (partial responses are on)\n'
  for i in 1 2 3; do echo "  allocation for the last 10 minutes, request $i: $(ask 10m)"; done
  echo "  replies with warnings so far: $(warned)"

  # bring the second store back and wait until Thanos reports both as healthy, with a time range
  k -n "$NS" scale deploy/prometheus-b --replicas=1 >/dev/null
  k -n "$NS" rollout status deploy/prometheus-b --timeout=300s >/dev/null
  wait_for_stores
  old=$(jq -nr '(now | floor) - 864000 | "\(.),\(. + 600)"')
  printf '\n3. Both stores up again; a window from 10 days ago, before either store has data\n'
  echo "  allocation: $(ask "$old")"
  echo "  replies with warnings so far: $(warned)"
  sleep 5

  logs >"$out/opencost.log"
  curl -s "$PROXY/_warnings" | jq . >"$out/warnings-from-thanos.json"

  printf '\nWARNINGS THANOS SENT\n'
  jq -r '"  replies that carried a warning: \(.replies)",
    "  of those warnings, \"No StoreAPIs matched for this query\": \([.seen | to_entries[] | select(.key | test("No StoreAPIs matched")) | .value] | add // 0)",
    "  about the store that is down: \([.seen | to_entries[] | select(.key | test("No StoreAPIs matched") | not) | .value] | add // 0)"' "$out/warnings-from-thanos.json"
  printf '  one of them: %s\n' "$(jq -r '[.seen | keys[] | select(test("No StoreAPIs matched") | not)][0] // "none"' "$out/warnings-from-thanos.json" | cut -c1-230)"

  printf '\nLINES IN THE OPENCOST LOG\n'
  echo "  warning lines that quote the reply's warning: $(count 'WRN fetching query .*: "')"
  echo "  'further ones suppressed' lines: $(count 'INF .*fetching query .*logged 5 times: suppressing future logs')"
  echo "  'no Thanos store matched' lines: $(count 'WRN .*no Thanos store matched')"
  echo "  any line with the text of a warning: $(grep -c -e 'No StoreAPIs' -e 'store-b' -e 'no Thanos store' "$out/opencost.log" || true)"
  k -n "$NS" get pods -l app.kubernetes.io/name=opencost -o json |
    jq -r '.items[0].status.containerStatuses[0] | "\nOpenCost pod: ready=\(.ready) restarts=\(.restartCount)"'
} | tee "$out/result.txt"
