#!/usr/bin/env bash
# Shows what OpenCost does with replies from a network-costs target that never end, break off part way
# or hold a negative value.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's branch, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# IMAGE is the name "after" gives the image it builds. WAIT is how many seconds to wait for OpenCost.
# WATCH is how many seconds each broken reply is left in place.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
IMAGE=${IMAGE:-localhost/opencost:demo}
BRANCH=fix/collector-reply-limits
REPO=https://github.com/HMetcalfeW/opencost.git
NS=opencost-demo
SCRAPES=12
WATCH=${WATCH:-60}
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
  [ -d src ] || git clone -q --depth 1 -b "$BRANCH" "$REPO" src
  commit=$(git -C src rev-parse HEAD)
  case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
  (cd src/cmd/costmodel && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -o "costmodel-$arch" .)
  docker build -q -f src/Dockerfile.cross --build-arg "binarypath=./cmd/costmodel/costmodel-$arch" \
    --build-arg "revision=$commit" -t "$IMAGE" src >/dev/null
  kind load docker-image "$IMAGE" --name "$CLUSTER"
  image=(--set "opencost.exporter.image.fullImageName=$IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

clean
out=out/$mode
rm -rf "$out"
mkdir -p "$out"
k create namespace "$NS" >/dev/null
until k -n "$NS" get serviceaccount default >/dev/null 2>&1; do sleep 1; done
# The broken stand-ins never outlive the run.
trap 'k -n "$NS" delete pod cut-off-target endless-target --ignore-not-found >/dev/null 2>&1 || true' EXIT
k -n "$NS" create configmap stand-in --from-file=server.py >/dev/null
k -n "$NS" apply -f stand-ins.yaml >/dev/null
k -n "$NS" wait --for=condition=Ready pod --all --timeout=240s >/dev/null
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} >/dev/null

wait_ready() {
  k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null || echo "OpenCost did not become ready"
}
opencost_pod() { k -n "$NS" get pod -l app.kubernetes.io/name=opencost -o json | jq '.items | map(select(.metadata.deletionTimestamp == null))[0]'; }
status() { opencost_pod | jq -r ".status.containerStatuses[0] | $1"; }
requests() { k -n "$NS" logs healthy-target | grep -c ' GET ' || true; }
# The network costs OpenCost reports for today, by pod.
allocation() {
  k get --raw "/api/v1/namespaces/$NS/services/demo-opencost:9003/proxy/allocation?window=today&aggregate=pod&accumulate=true"
}
cost() { # cost FILE POD
  if jq -e '. == null' "$1" >/dev/null; then
    echo "not available, /allocation did not answer"
  elif jq -e --arg pod "$2" 'has($pod) | not' "$1" >/dev/null; then
    echo "not available, /allocation does not list the pod"
  else
    jq -r --arg pod "$2" '.[$pod].networkInternetCost // 0' "$1" | awk '{printf "$%.4f\n", $1}'
  fi
}
save_allocation() { # save_allocation FILE: the two workload pods, or null if /allocation does not answer
  local reply
  if reply=$(allocation 2>/dev/null); then
    jq '(.data[0] // {}) | with_entries(select(.key == ("web-frontend", "search-api")))' <<<"$reply" >"$1"
  else
    echo null >"$1"
  fi
}
plain() { sed $'s/\x1b\\[[0-9;]*m//g'; } # OpenCost colors its log

# Part 1: wait for the same number of scrapes in both runs, then read what OpenCost reports.
wait_ready
deadline=$((SECONDS + ${WAIT:-180}))
until [ "$(requests)" -ge "$SCRAPES" ] && save_allocation "$out/allocation.json" &&
  jq -e '."web-frontend".networkInternetCost > 0' "$out/allocation.json" >/dev/null; do
  if [ "$SECONDS" -ge "$deadline" ]; then echo "Gave up waiting for the healthy target's numbers"; break; fi
  sleep 5
done
k -n "$NS" logs deploy/demo-opencost | plain >"$out/opencost-normal.log"
reply_size=$(k -n "$NS" exec healthy-target -- python -c \
  'import urllib.request as u; print(len(u.urlopen("http://localhost:3001/metrics").read()))')

{
  if [ "$mode" = before ]; then
    opencost_pod | jq -r '"OpenCost: released image \(.spec.containers[0].image | sub("@.*"; "")), \(.status.containerStatuses[0].imageID | sub(".*@"; "digest "))"'
  else
    echo "OpenCost: built from $REPO"
    echo "          branch $BRANCH, commit $commit"
  fi
  opencost_pod | jq -r '"memory limit: \(.spec.containers[0].resources.limits.memory), scrape interval: 10s"'
  cat <<TEXT

1. A normal reply, and a reply with a negative value
  Both pods had the same internet traffic. healthy-target sends $reply_size bytes for web-frontend. negative-target
  reports search-api with one more counter, which never changes and reads -1 in every third reply.
  Internet egress cost OpenCost reports (/allocation, window=today):
    web-frontend  $(cost "$out/allocation.json" web-frontend)
    search-api    $(cost "$out/allocation.json" search-api)
  Log lines about it:
TEXT
  lines=$(grep -E 'failed to scrape target|negative, NaN' "$out/opencost-normal.log" |
    sed -E 's/^[^ ]+ (ERR|WRN) +/\1 /' | grep -v 'localhost:9003' | sort | uniq -c || true)
  echo "${lines:-    none}"
} | tee "$out/result.txt"

# Parts 2 and 3: each starts from a new OpenCost pod that is scraping, then adds one broken target.
broken() { # broken NAME TITLE
  local name=$1 cid before_scrapes after_scrapes sampler follower log="$out/opencost-$1.log" memory="$out/memory-$1.txt"
  k -n "$NS" delete pod -l app.kubernetes.io/name=opencost --wait >/dev/null
  wait_ready
  local seen
  seen=$(requests)
  deadline=$((SECONDS + ${WAIT:-180}))
  until [ "$(requests)" -ge $((seen + 2)) ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then echo "OpenCost is not scraping"; break; fi
    sleep 2
  done

  # Memory of the OpenCost container, read from its cgroup on the node twice a second until it is gone.
  cid=$(status '.containerID | sub("containerd://"; "")')
  docker exec "$CLUSTER-control-plane" bash -c '
    pid=$(crictl inspect --output go-template --template "{{.info.pid}}" "$1")
    cgroup=/sys/fs/cgroup$(sed -n "s/^0:://p" "/proc/$pid/cgroup")
    start=$(date +%s%3N)
    while now=$(date +%s%3N) && [ $((now - start)) -le $(($2 * 1000)) ]; do
      used=$(cat "$cgroup/memory.current" 2>/dev/null) || break
      echo "$((now - start)) $used"
      sleep 0.5
    done' _ "$cid" "$WATCH" |
    awk 'BEGIN {print "seconds  MiB"} {printf "%7.1f %4.0f\n", $1 / 1000, $2 / 1048576; fflush()}' >"$memory" &
  sampler=$!
  # The log of this same container, followed from before the broken target exists until the container is gone.
  k -n "$NS" logs -f "$(opencost_pod | jq -r .metadata.name)" >"$log.raw" 2>/dev/null &
  follower=$!
  before_scrapes=$(requests)
  k -n "$NS" apply -f "$name.yaml" >/dev/null
  sleep "$WATCH" # the time the broken target is left in place
  wait "$sampler" || true
  after_scrapes=$(requests)

  kill "$follower" 2>/dev/null || true
  wait "$follower" 2>/dev/null || true
  plain <"$log.raw" >"$log"
  rm "$log.raw"
  save_allocation "$out/allocation-$name.json"
  {
    printf '\n%s, for %ss\n' "$2" "$WATCH"
    status '"  OpenCost pod: ready=\(.ready) restarts=\(.restartCount) last exit=\(.lastState.terminated.reason // "none")"'
    awk -v watch="$WATCH" 'NR == 2 {first = $2} NR > 1 {if ($2 > max) max = $2; last = $1}
      END {
        printf "  memory: %d MiB at the start, %d MiB at most", first, max
        if (last < watch - 2) printf ", the container was gone after %.0fs", last
        print ""
      }' "$memory"
    echo "  scrapes of healthy-target in that time: $((after_scrapes - before_scrapes))"
    echo "  requests the broken target received: $(k -n "$NS" logs "$name-target" | grep -c ' GET ' || true)"
    echo "  web-frontend internet egress cost reported at the end: $(cost "$out/allocation-$name.json" web-frontend)"
    echo "  log lines about it:"
    lines=$(grep 'failed to scrape target' "$log" | grep -v 'localhost:9003' |
      sed -E 's/^[^ ]+ (ERR|WRN) +/\1 /' | sort | uniq -c || true)
    echo "${lines:-    none}"
  } | tee -a "$out/result.txt"
  k -n "$NS" delete -f "$name.yaml" --wait >/dev/null
}

broken cut-off "2. A reply that breaks off part way"
broken endless "3. A reply that never ends"
