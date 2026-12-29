#!/usr/bin/env bash
# Shows how the memory of OpenCost's MCP server grows as clients connect.
#
#   ./reproduce.sh before   the released image that chart 2.5.37 installs (v1.122.0)
#   ./reproduce.sh after    an image built from the fix
#   ./reproduce.sh clean    delete the kind cluster and the image tag the script made
#
# Needs bash, curl, Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
#
# Settings, all optional:
#   FIX_SRC          build the fix from this source directory (it is not modified)
#   FIX_REPO         otherwise, fetch from this repository
#   FIX_REF          and build this branch, tag or full commit SHA
#   CLUSTER          name of the kind cluster, created if missing
#   KUBECONFIG_FILE  kubeconfig the script writes and uses; ~/.kube/config is never touched
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fix_src=${FIX_SRC:-}
[ -z "$fix_src" ] || fix_src=$(cd "$fix_src" 2>/dev/null && pwd) || { echo "could not run: FIX_SRC is not a directory" >&2; exit 2; }
FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_REF=${FIX_REF:-36df90fe7a4704dff7576e86b757a3fc4a78eece}
CLUSTER=${CLUSTER:-opencost-mcp-evidence}
KUBECONFIG_FILE=${KUBECONFIG_FILE:-$here/../opencost-mcp-evidence.kubeconfig}
# Left behind when the script creates the cluster, so that no other one is touched.
created=$KUBECONFIG_FILE.created

CHART_REPO=https://opencost.github.io/opencost-helm-chart
CHART_VERSION=2.5.37
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
FIX_IMAGE=localhost/opencost-mcp-evidence:fix
NS=opencost
RELEASE=opencost
MCP_PORT=8081
API_PORT=9003

# The clients that connect, the same in both runs: first ones with a short name,
# as a real client has, then ones whose name makes the request about 60 KiB.
# They connect one at a time, and each sends one initialize request.
SHORT_STEPS=4
SHORT_PER_STEP=500
LONG_STEPS=4
LONG_PER_STEP=100
LONG_NAME_BYTES=61440
WARMUP=90  # seconds from Ready to the first measurement
IDLE=180   # seconds without requests before the last one; Go collects at least every 120s

export KUBECONFIG="$KUBECONFIG_FILE"
export GIT_OPTIONAL_LOCKS=0

usage() { sed -n '2,/^set /{/^#/s/^# \{0,1\}//p;}' "$0"; }
die() { echo "could not run: $*" >&2; exit 2; }
say() { echo "==> $*" >&2; }
k() { kubectl --kubeconfig "$KUBECONFIG_FILE" --context "kind-$CLUSTER" --request-timeout=30s "$@"; }
h() { helm --kubeconfig "$KUBECONFIG_FILE" --kube-context "kind-$CLUSTER" "$@"; }
plain() { sed $'s/\x1b\\[[0-9;]*m//g'; }
cluster_exists() { grep -qx "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)"; }
need() {
  local tool
  for tool in "$@"; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
}
ours() { [ -f "$created" ] && grep -qx "$CLUSTER" "$created"; }

clean() {
  need docker kind
  docker info >/dev/null 2>&1 || die "Docker is not running"
  if cluster_exists; then
    ours || die "cluster $CLUSTER was not created by this script; not deleting it"
    kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG_FILE"
  fi
  if docker image inspect "$FIX_IMAGE" >/dev/null 2>&1; then docker image rm "$FIX_IMAGE"; fi
  rm -f "$KUBECONFIG_FILE" "$created"
}

[ $# -eq 1 ] || { usage >&2; exit 2; }
mode=$1
case "$mode" in
  before | after) ;;
  clean) clean; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

need curl docker kind kubectl helm jq
docker info >/dev/null 2>&1 || die "Docker is not running"
work=$(mktemp -d)
forward=
finish() {
  [ -z "$forward" ] || kill "$forward" 2>/dev/null || true
  rm -rf "$work"
}
trap finish EXIT

# Builds the fix the same way the release builds its image: a static binary wrapped by Dockerfile.cross.
build_fix() {
  need git go
  local src=$fix_src arch commit label modified=no diff_sha=
  if [ -z "$src" ]; then
    src=$work/src
    say "fetching $FIX_REF from $FIX_REPO"
    git init -q "$src"
    git -C "$src" fetch -q --depth 1 "$FIX_REPO" "$FIX_REF" || die "cannot fetch $FIX_REF from $FIX_REPO (set FIX_SRC, FIX_REPO or FIX_REF)"
    git -C "$src" checkout -q FETCH_HEAD
  fi
  [ -f "$src/Dockerfile.cross" ] || die "the fix source has no Dockerfile.cross"
  commit=unknown
  [ ! -e "$src/.git" ] || commit=$(git -C "$src" rev-parse HEAD)
  if [ "$commit" = unknown ]; then
    modified=unknown
    diff_sha=$(cd "$src" && find . -type f \( -name '*.go' -o -name go.mod -o -name go.sum \) -print0 |
      LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -d' ' -f1)
  elif ! git -C "$src" diff --quiet HEAD; then
    modified=yes
    diff_sha=$(git -C "$src" diff HEAD | shasum -a 256 | cut -d' ' -f1)
  fi
  label=${commit:0:8}
  [ "$modified" != yes ] || label=$label-modified

  case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
  say "building the fix (commit ${commit:0:8}, uncommitted changes: $modified)"
  mkdir "$work/context"
  (cd "$src/cmd/costmodel" && CGO_ENABLED=0 GOOS=linux GOARCH=$arch nice -n 10 go build -p 3 -buildvcs=false \
    -ldflags "-X github.com/opencost/opencost/core/pkg/version.Version=fix -X github.com/opencost/opencost/core/pkg/version.GitCommit=$label" \
    -o "$work/context/costmodel" .)
  cp -R "$src/configs" "$src/Dockerfile.cross" "$src/THIRD_PARTY_LICENSES.txt" "$work/context/"
  nice -n 10 docker build -q --provenance=false -f "$work/context/Dockerfile.cross" \
    --build-arg binarypath=costmodel --build-arg version=fix --build-arg commit="$label" --build-arg revision="$commit" \
    -t "$FIX_IMAGE" "$work/context" >/dev/null

  {
    echo "fix source commit: $commit"
    echo "uncommitted changes on top of it: $modified"
    [ "$commit" != unknown ] || echo "sha256 over its Go sources, go.mod and go.sum: $diff_sha"
    if [ "$modified" = yes ]; then
      echo "sha256 of 'git diff HEAD': $diff_sha"
      echo "changed files:"
      git -C "$src" diff --stat HEAD | sed 's/^/ /'
    fi
    go version | awk '{print "built with: " $3}'
  } >"$work/source.txt"
}

[ "$mode" != after ] || build_fix

if cluster_exists; then
  ours || die "cluster $CLUSTER exists and was not created by this script (set CLUSTER)"
  kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG_FILE"
else
  say "creating kind cluster $CLUSTER"
  echo "$CLUSTER" >"$created"
  kind create cluster --name "$CLUSTER" --image "$NODE_IMAGE" --kubeconfig "$KUBECONFIG_FILE" --wait 180s
fi

image_args=()
if [ "$mode" = after ]; then
  say "loading the fix image into the cluster"
  kind load docker-image "$FIX_IMAGE" --name "$CLUSTER"
  image_args=(--set "opencost.exporter.image.fullImageName=$FIX_IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

out=$here/$mode
rm -rf "$out"
mkdir -p "$out"

# Chart defaults, including the probes and resource limits, except that OpenCost
# collects its own metrics (no Prometheus to install), the UI is left out, and
# Go's profiling endpoints are on so that the heap can be read. The MCP server
# and its port are written out although they are the chart's defaults.
cat >"$out/values.yaml" <<EOF
opencost:
  mcp:
    enabled: true
    port: $MCP_PORT
  exporter:
    collectorDataSource:
      enabled: true
    extraEnv:
      PPROF_ENABLED: "true"
  prometheus:
    internal:
      enabled: false
  ui:
    enabled: false
EOF

say "installing chart $CHART_VERSION"
h uninstall "$RELEASE" -n "$NS" --wait >/dev/null 2>&1 || true
k delete namespace "$NS" --ignore-not-found --wait --timeout=180s >/dev/null
h install "$RELEASE" opencost --repo "$CHART_REPO" --version "$CHART_VERSION" -n "$NS" --create-namespace \
  -f "$out/values.yaml" ${image_args[@]+"${image_args[@]}"} >/dev/null

pods() { k -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" -o json; }

k -n "$NS" rollout status "deploy/$RELEASE" --timeout=420s >&2 ||
  die "OpenCost did not become Ready ($(k -n "$NS" get pods --no-headers))"
pod=$(pods | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)][0].metadata.name')
node=$(k -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')

# Not through k: its request timeout would end the forwarding.
kubectl --kubeconfig "$KUBECONFIG_FILE" --context "kind-$CLUSTER" -n "$NS" \
  port-forward "pod/$pod" ":$MCP_PORT" ":$API_PORT" >"$work/forward.log" 2>&1 &
forward=$!
local_port() { sed -n "s/^Forwarding from 127\.0\.0\.1:\([0-9]*\) -> $1\$/\1/p" "$work/forward.log"; }
for _ in $(seq 1 30); do
  [ -n "$(local_port "$MCP_PORT")" ] && [ -n "$(local_port "$API_PORT")" ] && break
  sleep 1
done
mcp_url=http://127.0.0.1:$(local_port "$MCP_PORT")/
api_url=http://127.0.0.1:$(local_port "$API_PORT")
curl -sf -m 30 "$api_url/healthz" >/dev/null || die "no answer through the port forward: $(cat "$work/forward.log")"

# ---- one normal client ----
session=
# Sends one MCP message and prints the HTTP status. The reply goes to $work/reply.
mcp() {
  curl -sS -m 90 -D "$work/headers" -o "$work/reply" -w '%{http_code}' \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -H 'Mcp-Protocol-Version: 2025-06-18' ${session:+-H "Mcp-Session-Id: $session"} \
    --data-binary "$1" "$mcp_url" || true
}
initialize_body() {
  printf '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"%s","version":"1.0.0"}}}' "$1"
}
# Prints what each step was answered with, and fails if any of them did not work.
client_check() {
  local status ok=yes
  session=
  status=$(mcp "$(initialize_body example-client)")
  session=$(tr -d '\r' <"$work/headers" | awk 'tolower($1) == "mcp-session-id:" {print $2}')
  echo "initialize: HTTP $status, server $(jq -r '.result.serverInfo | "\(.name) \(.version)"' "$work/reply" 2>/dev/null || true), session ID returned: $([ -n "$session" ] && echo yes || echo no)"
  [ "$status" = 200 ] || ok=no
  status=$(mcp '{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}')
  echo "notifications/initialized: HTTP $status"
  [ "$status" = 202 ] || ok=no
  status=$(mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
  echo "tools/list: HTTP $status, tools: $(jq -r '[.result.tools[].name] | join(", ")' "$work/reply" 2>/dev/null || true)"
  [ "$status" = 200 ] && jq -e '.result.tools | length > 0' "$work/reply" >/dev/null 2>&1 || ok=no
  status=$(mcp '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_allocation_costs","arguments":{"window":"1h","aggregate":"namespace"}}}')
  echo "tools/call get_allocation_costs: HTTP $status, tool error: $(jq -r 'if .result then .result.isError // false else .error.message end' "$work/reply" 2>/dev/null || true)"
  [ "$status" = 200 ] && jq -e '.result and (.result.isError | not)' "$work/reply" >/dev/null 2>&1 || ok=no
  [ "$ok" = yes ]
}

# ---- measurements ----
# The kubelet's figures for the OpenCost container, from stats/summary through
# the API server. Waits for a sample taken after this function was called.
container_memory() {
  local asked sample taken working rss
  asked=$(date +%s)
  for _ in $(seq 1 45); do
    sample=$(k get --raw "/api/v1/nodes/$node/proxy/stats/summary" |
      jq -r --arg pod "$pod" --arg ns "$NS" '.pods[] | select(.podRef.name == $pod and .podRef.namespace == $ns)
        | .containers[] | select(.name == "opencost") | .memory
        | "\(.time | fromdateiso8601) \(.workingSetBytes) \(.rssBytes)"')
    read -r taken working rss <<<"$sample"
    if [ -n "$taken" ] && [ "$taken" -gt "$asked" ]; then
      echo "$working $rss"
      return
    fi
    sleep 2
  done
  die "the kubelet gave no new memory sample for $pod"
}
mib() { awk -v bytes="$1" 'BEGIN {printf "%.1f", bytes / 1048576}'; }
clients=0
# Adds one line to the table. The container is read first, because reading the
# heap with gc=1 makes the process collect garbage.
measure() {
  local memory working rss heap goroutines
  memory=$(container_memory)
  read -r working rss <<<"$memory"
  heap=$(curl -sf -m 60 "$api_url/debug/pprof/heap?gc=1&debug=1" | awk '/^# HeapAlloc = /{print $4}')
  goroutines=$(curl -sf -m 60 "$api_url/debug/pprof/goroutine?debug=1" | awk 'NR == 1 {print $NF}')
  [ -n "$heap" ] && [ -n "$goroutines" ] || die "cannot read the heap or goroutine profile"
  printf '%-34s %7s %12s %13s %9s %11s\n' "$1" "$clients" "$(mib "$heap")" "$(mib "$working")" "$(mib "$rss")" "$goroutines" >>"$out/table.txt"
  say "$1: $clients clients, heap $(mib "$heap") MiB, container $(mib "$working") MiB"
  last_heap=$heap
  last_working=$working
}
# Connects $1 clients one after another, each sending the request in file $2.
connect() {
  local i status
  for ((i = 0; i < $1; i++)); do
    status=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' \
      -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
      --data-binary "@$2" "$mcp_url") || die "client $((clients + 1)) got no answer"
    [ "$status" = 200 ] || die "client $((clients + 1)): initialize answered HTTP $status"
    clients=$((clients + 1))
  done
}

say "Ready; waiting ${WARMUP}s"
sleep "$WARMUP"
client_check >"$out/client-before.txt" || die "the normal client did not work: $(cat "$out/client-before.txt")"
cat "$out/client-before.txt" >&2

initialize_body example-client >"$work/short.json"
initialize_body "$(head -c "$LONG_NAME_BYTES" /dev/zero | tr '\0' a)" >"$work/long.json"
short_bytes=$(wc -c <"$work/short.json" | tr -d ' ')
long_bytes=$(wc -c <"$work/long.json" | tr -d ' ')

printf '%-34s %7s %12s %13s %9s %11s\n' "when" clients "heap MiB" "container MiB" "RSS MiB" goroutines >"$out/table.txt"
measure "start"
start_heap=$last_heap
start_working=$last_working
for _ in $(seq 1 "$SHORT_STEPS"); do
  connect "$SHORT_PER_STEP" "$work/short.json"
  measure "short names"
done
short_heap=$last_heap
for _ in $(seq 1 "$LONG_STEPS"); do
  connect "$LONG_PER_STEP" "$work/long.json"
  measure "60 KiB names"
done
long_heap=$last_heap
say "no more requests; waiting ${IDLE}s"
sleep "$IDLE"
measure "after ${IDLE}s without requests"

check_after=worked
client_check >"$out/client-after.txt" || check_after=FAILED
cat "$out/client-after.txt" >&2

# The change in the heap over $2 clients, in total and for each.
change() { awk -v bytes="$1" -v n="$2" 'BEGIN {printf "%+.1f MiB, or %.1f KiB per client", bytes / 1048576, bytes / n / 1024}'; }
{
  n=$((SHORT_STEPS * SHORT_PER_STEP))
  echo "heap over the $n clients with short names (${short_bytes}-byte requests): $(change $((short_heap - start_heap)) "$n")"
  n=$((LONG_STEPS * LONG_PER_STEP))
  echo "heap over the $n clients with 60 KiB names (${long_bytes}-byte requests): $(change $((long_heap - short_heap)) "$n")"
  echo "still there after ${IDLE}s without requests, compared with the start:"
  echo "  heap: $(mib $((last_heap - start_heap))) MiB"
  echo "  container working set: $(mib $((last_working - start_working))) MiB"
} >"$out/growth.txt"

k -n "$NS" logs "$pod" -c opencost | plain >"$out/opencost.log"
{
  cat "$work/source.txt" 2>/dev/null || true
  echo "chart: opencost $CHART_VERSION from $CHART_REPO"
  pods | jq -r '.items[0] | "image: \(.spec.containers[0].image)", "image ID in the cluster: \(.status.containerStatuses[0].imageID)",
    "memory limit: \(.spec.containers[] | select(.name == "opencost") | .resources.limits.memory)"'
  grep -m1 'Starting cost-model version' "$out/opencost.log" | sed 's/.*Starting/log: Starting/' || true
  echo "Kubernetes: $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)"
  echo "node image: $NODE_IMAGE"
  echo "node architecture: $(k get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}')"
  echo "kind: $(kind version | awk '{print $2}')"
  echo "helm: $(helm version --short)"
} >"$out/versions.txt"
pods | jq -r '.items[0].status.containerStatuses[] | select(.name == "opencost")
  | "container restarts: \(.restartCount)", "last termination: \(.lastState.terminated.reason // "none")"' >"$out/restarts.txt"

{
  echo "== versions"
  cat "$out/versions.txt"
  echo
  echo "== one normal client, before"
  cat "$out/client-before.txt"
  echo
  echo "== memory as clients connect, one initialize request each"
  echo "container and RSS: working set and RSS of the opencost container, from the kubelet's stats/summary"
  echo "heap: Go HeapAlloc after a forced garbage collection, from /debug/pprof/heap?gc=1&debug=1"
  echo "goroutines: from /debug/pprof/goroutine?debug=1"
  echo "OpenCost's own work moves the heap by a few MiB from one reading to the next."
  echo
  cat "$out/table.txt"
  echo
  cat "$out/growth.txt"
  echo
  echo "== one normal client, after ($check_after)"
  cat "$out/client-after.txt"
  echo
  cat "$out/restarts.txt"
} >"$out/result.txt"
rm "$out/versions.txt" "$out/client-before.txt" "$out/client-after.txt" "$out/table.txt" "$out/growth.txt" "$out/restarts.txt"

# Keep the cluster name and the Docker network address out of the recorded files.
for file in "$out"/*; do
  sed -E -e "s/$CLUSTER/kind/g" -e 's/(172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]+\.[0-9]+/<node-ip>/g' "$file" >"$work/scrubbed"
  cat "$work/scrubbed" >"$file"
done
if grep -rnF -e "$HOME" "$out" >&2; then die "a home directory path was recorded in $out"; fi

cat "$out/result.txt"
say "recorded in $mode/"
[ "$check_after" = worked ] || die "the normal client did not work at the end"
