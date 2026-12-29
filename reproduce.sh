#!/usr/bin/env bash
# Shows what OpenCost does with a scrape target that redirects, or that answers with an error status.
#
#   ./reproduce.sh before   the released v1.122.0
#   ./reproduce.sh after    this pull request's branch, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# IMAGE is the name "after" gives the image it builds. WAIT is how many seconds to wait for OpenCost.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
IMAGE=${IMAGE:-localhost/opencost:demo}
BRANCH=fix/collector-scrape-redirects
REPO=https://github.com/HMetcalfeW/opencost.git
NS=opencost-demo
SCRAPES=12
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
k -n "$NS" create configmap stand-in --from-file=server.py >/dev/null
k -n "$NS" apply -f stand-ins.yaml >/dev/null
k -n "$NS" wait --for=condition=Ready pod --all --timeout=240s >/dev/null
h install demo opencost --repo https://opencost.github.io/opencost-helm-chart --version 2.5.37 \
  -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} >/dev/null
k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" || echo "OpenCost did not become ready"

# The network costs OpenCost reports for today, by pod.
allocation() {
  k get --raw "/api/v1/namespaces/$NS/services/demo-opencost:9003/proxy/allocation?window=today&aggregate=pod&accumulate=true"
}
internet_cost() { jq -r --arg pod "$1" '.data[0][$pod].networkInternetCost // 0'; }
requests() { k -n "$NS" logs "$1" | grep -c ' GET ' || true; }

# Wait for the same number of scrapes in both runs, and for the healthy target's numbers to show up.
deadline=$((SECONDS + ${WAIT:-180}))
until [ "$(requests healthy-target)" -ge "$SCRAPES" ] &&
  allocation 2>/dev/null | internet_cost web-frontend | awk '{exit !($1 > 0)}'; do
  if [ "$SECONDS" -ge "$deadline" ]; then echo "Gave up waiting for the healthy target's numbers"; break; fi
  sleep 5
done

allocation | jq '.data[0] | with_entries(select(.key == ("billing-api", "search-api", "web-frontend")))' >"$out/allocation.json"
k -n "$NS" logs deploy/demo-opencost | sed $'s/\x1b\\[[0-9;]*m//g' >"$out/opencost.log"
k -n "$NS" logs other-server >"$out/other-server.log"
opencost_ip=$(k -n "$NS" get pod -l app.kubernetes.io/name=opencost -o jsonpath='{.items[0].status.podIP}')

cost() { jq -r --arg pod "$1" '.[$pod].networkInternetCost // 0' "$out/allocation.json" | awk '{printf "$%.4f", $1}'; }
{
  if [ "$mode" = before ]; then
    k -n "$NS" get pod -l app.kubernetes.io/name=opencost -o json |
      jq -r '.items[0] | "OpenCost: released image \(.spec.containers[0].image | sub("@.*"; "")), \(.status.containerStatuses[0].imageID | sub(".*@"; "digest "))"'
  else
    echo "OpenCost: built from $REPO"
    echo "          branch $BRANCH, commit $commit"
  fi
  k -n "$NS" get pod -l app.kubernetes.io/name=opencost -o json |
    jq -r '.items[0].status.containerStatuses[0] | "pod: ready=\(.ready) restarts=\(.restartCount)"'
  cat <<TEXT

Three pods carry the network-costs labels, so OpenCost scrapes them every 10s:
  redirect-target  answers 302 to http://other-server:8080/metrics (metrics about billing-api)
  error-target     answers 503 with metrics about search-api in the body
  healthy-target   answers 200 with metrics about web-frontend
Scrapes of healthy-target when the results were read: $(requests healthy-target)

Requests received by other-server, which has none of those labels: $(grep -c ' GET ' "$out/other-server.log" || true)
TEXT
  awk '/ GET /{print $3}' "$out/other-server.log" | sort | uniq -c |
    awk -v ip="$opencost_ip" '{printf "  %s from %s%s\n", $1, $2, ($2 == ip ? " (the OpenCost pod)" : "")}'
  cat <<TEXT

Internet egress cost OpenCost reports for each pod (/allocation, window=today):
  billing-api   $(cost billing-api)   reported only by other-server, behind the redirect
  search-api    $(cost search-api)   reported only in the 503 reply
  web-frontend  $(cost web-frontend)   reported by healthy-target

OpenCost log lines with "failed to scrape target", counted without their time:
TEXT
  lines=$(grep 'failed to scrape target' "$out/opencost.log" | sed 's/^.*failed to scrape target/failed to scrape target/' | sort | uniq -c || true)
  echo "${lines:-  none}"
} | tee "$out/result.txt"
