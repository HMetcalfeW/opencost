#!/usr/bin/env bash
# Shows what a running OpenCost does when a read of its pricing CSV fails.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's commit, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# Set IMAGE to use an OpenCost image that is already loaded into the cluster.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
REPO=https://github.com/HMetcalfeW/opencost.git
COMMIT=e1991fd8643df08f1a3975e5ed64cd1541272fb6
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
source_line=
if [ "$mode" = after ]; then
  if [ -z "${IMAGE:-}" ]; then
    IMAGE=localhost/opencost:csv-pricing-read-errors
    if [ ! -d src ]; then
      git init -q src
      git -C src fetch -q --depth 1 "$REPO" "$COMMIT"
      git -C src checkout -q FETCH_HEAD
    fi
    source_line="built from commit $(git -C src rev-parse HEAD)"
    case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
    (cd src/cmd/costmodel && CGO_ENABLED=0 GOOS=linux GOARCH=$arch nice -n 10 go build -p 3 -o "costmodel-$arch" .)
    docker build -q -f src/Dockerfile.cross --build-arg "binarypath=./cmd/costmodel/costmodel-$arch" -t "$IMAGE" src >/dev/null
    kind load docker-image "$IMAGE" --name "$CLUSTER"
  else
    source_line="image set with IMAGE, commit not checked"
  fi
  image=(--set "opencost.exporter.image.fullImageName=$IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

clean
out=out/$mode
mkdir -p "$out"
follow=
trap '[ -z "$follow" ] || kill "$follow" 2>/dev/null || true' EXIT

k create namespace "$NS" >/dev/null
k -n "$NS" create configmap s3-stub --from-file=s3-stub.py --from-file=client.py >/dev/null
k -n "$NS" apply -f s3-stub.yaml >/dev/null
k -n "$NS" rollout status deploy/s3-stub --timeout=180s >/dev/null
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null || echo "OpenCost did not become ready"

pod() { k -n "$NS" get pods -l app.kubernetes.io/name=opencost -o json | jq -r ".items[0]$1"; }
NODE=$(pod .spec.nodeName)
API=http://$(pod .status.podIP):9003

api() { k -n "$NS" exec deploy/s3-stub -- python /stub/client.py "$@"; }
stub() { api GET "http://127.0.0.1:8080/mode/$1" >/dev/null; }
refresh() {
  local reply
  reply=$(api POST "$API/refreshPricing")
  # The status line, and the message if there is one.
  local message
  message=$(tail -n +2 <<<"$reply" | jq -r '.message // empty' 2>/dev/null || true)
  printf 'POST /refreshPricing: %s%s\n' "$(head -n1 <<<"$reply")" "${message:+, $message}"
}
price_list() {
  local reply
  reply=$(api GET "$API/pricingSourceSummary")
  case "$reply" in
    "HTTP 200"*) tail -n +2 <<<"$reply" | jq -r '.data | to_entries | sort_by(.key)
      | map("\(.key)=\(.value.MarketPriceHourly)") | if length == 0 then "empty" else join("  ") end' ;;
    *) head -n1 <<<"$reply" ;;
  esac
}
# The node price that OpenCost works out while answering the request.
live_price() {
  local reply
  reply=$(api GET "$API/costDataModel?timeWindow=5m")
  case "$reply" in
    "HTTP 200"*) tail -n +2 <<<"$reply" | jq -r '[.data[].node // empty
      | if .hourlyCost == "" then "none; default rates, CPU \(.CPUHourlyCost) and RAM \(.RAMGBHourlyCost)" else .hourlyCost end]
      | unique | if length == 0 then "no node price in the reply" else join(" ") end' ;;
    *) head -n1 <<<"$reply" ;;
  esac
}
# The node price that Prometheus would scrape. OpenCost updates it once a minute.
metric() {
  api GET "$API/metrics" | grep '^node_total_hourly_cost{' | grep "node=\"$NODE\"" |
    awk '{printf "%.4f\n", $NF}' || true
}
cpu() {
  k get --raw "/api/v1/nodes/$NODE/proxy/stats/summary" | jq -r --arg ns "$NS" '.pods[]
    | select(.podRef.namespace == $ns and (.podRef.name | startswith("demo-opencost")))
    | .containers[0].cpu.usageNanoCores | (. / 1000000 | round)'
}
pod_state() { pod '.status.containerStatuses[0] | "ready=\(.ready) restarts=\(.restartCount) last exit=\(.lastState.terminated.reason // "none")"'; }
wait_metric() { # price, seconds
  local end=$((SECONDS + $2))
  until [ "$(metric)" = "$1" ]; do
    [ $SECONDS -lt "$end" ] || break
    sleep 3
  done
}
plain() { sed $'s/\x1b\[[0-9;]*m//g'; }
# Keeps the first 5 of a run of identical read errors and counts the rest.
collapse() {
  awk '
    function flush() { if (n > 5) printf "[... %d more lines like the 5 above, apart from the time ...]\n", n - 5; n = 0 }
    /Error during spot info decode: unexpected EOF/ { if (++n <= 5) print; next }
    { flush(); print }
    END { flush() }'
}

{
  echo "OpenCost with CSV pricing read from a stand-in S3, chart 2.5.37, CPU limit 500m"
  echo "mode: $mode"
  echo "image: $(pod '.spec.containers[0].image')"
  echo "image digest: $(pod '.status.containerStatuses[0].imageID')"
  [ -z "$source_line" ] || echo "$source_line"

  printf '\n1. Startup. The CSV gives this node (%s) a price of 0.50 an hour.\n' "$NODE"
  wait_metric 0.5000 150
  echo "price list (GET /pricingSourceSummary): $(price_list)"
  echo "node price now (GET /costDataModel):    $(live_price)"
  echo "node_total_hourly_cost (GET /metrics):  $(metric)"
  echo "OpenCost CPU: $(cpu)m"
  echo "pod: $(pod_state)"

  printf '\n2. S3 refuses the next read (404).\n'
  stub refused
  refresh
  echo "price list:     $(price_list)"
  echo "node price now: $(live_price)"

  printf '\n3. The same file is readable again.\n'
  stub good
  refresh
  echo "price list:     $(price_list)"
  echo "node price now: $(live_price)"

  printf '\n4. A new file (0.70 for this node) is uploaded, and the connection drops part way through reading it.\n'
  k -n "$NS" logs deploy/demo-opencost | plain >"$out/startup.tmp"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$out/t4.tmp"
  stub cut
  kubectl --context "kind-$CLUSTER" -n "$NS" logs -f --since=1s deploy/demo-opencost >"$out/follow.tmp" 2>/dev/null &
  follow=$!
  sleep 1
  refresh
  sleep 2
  kill "$follow" 2>/dev/null || true
  wait "$follow" 2>/dev/null || true
  follow=
  sleep 70
  echo "70 s later:"
  echo "  OpenCost CPU: $(cpu)m"
  echo "  read error lines returned by kubectl logs --since=1s: $(k -n "$NS" logs --since=1s deploy/demo-opencost | grep -c 'spot info decode: unexpected EOF' || true)"
  echo "  price list:     $(price_list)"
  echo "  node price now: $(live_price)"
  echo "  node_total_hourly_cost: $(metric)"
  echo "  pod: $(pod_state)"

  printf '\n5. The new file can be read whole.\n'
  date -u +%Y-%m-%dT%H:%M:%SZ >"$out/t5.tmp"
  stub new
  refresh
  wait_metric 0.7000 75
  echo "price list:     $(price_list)"
  echo "node price now: $(live_price)"
  echo "node_total_hourly_cost, waiting up to 75 s for 0.70: $(metric)"
  echo "OpenCost CPU: $(cpu)m"
  echo "pod: $(pod_state)"
} | tee "$out/result.txt"

k -n "$NS" logs deploy/demo-opencost | plain >"$out/end.tmp"
if grep -q 'Using CSV Provider' "$out/end.tmp"; then
  collapse <"$out/end.tmp" >"$out/opencost.log"
else
  # The kubelet has rotated the log, so put it together from what was saved on the way.
  t4=$(cat "$out/t4.tmp")
  t5=$(cat "$out/t5.tmp")
  {
    echo "===== from startup to the start of step 4 ====="
    cat "$out/startup.tmp"
    echo "===== followed live from just before the request in step 4 ($t4) until it was answered or given up, repeated lines collapsed ====="
    plain <"$out/follow.tmp" | collapse
    echo "===== what the kubelet still held at the end, from step 5 on ($t5), last 2000 lines ====="
    k -n "$NS" logs --since-time="$t5" deploy/demo-opencost | plain | tail -n 2000 | collapse
  } >"$out/opencost.log"
fi
k -n "$NS" logs deploy/s3-stub >"$out/s3-stub.log"
rm -f "${out:?}"/*.tmp
