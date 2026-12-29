#!/usr/bin/env bash
# Asks a running OpenCost for /orphanedPods and /costDataModel, first as installed
# by default, then with an admin token and the annotation settings turned on.
#
#   ./reproduce.sh before   the released 1.122.0 image that chart 2.5.37 installs
#   ./reproduce.sh after    this pull request's branch, built from source
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm, jq and curl. "after" also needs git and Go.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# Set IMAGE to use an OpenCost image you already have instead of building one.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
BRANCH=fix/orphaned-pods-admin-auth
CHART_VERSION=2.5.37
NS=opencost-demo
APP=shop-demo
POD=demo-lone-pod
TOKEN=demo-not-a-real-token
WRONG_TOKEN=demo-wrong-token
k() { kubectl --context "kind-$CLUSTER" "$@"; }
h() { helm --kube-context "kind-$CLUSTER" "$@"; }
clean() {
  h uninstall demo -n "$NS" --wait >/dev/null 2>&1 || true
  k delete namespace "$NS" "$APP" --ignore-not-found --wait >/dev/null
}

mode=${1:-}
case "$mode" in
  before | after) ;;
  clean) clean; echo "Removed. To delete the cluster too: kind delete cluster --name $CLUSTER"; exit ;;
  *) sed -n '2,/^set/{/^#/p;}' "$0"; exit 2 ;;
esac

work=$(mktemp -d)
pf_pid=
stop_forward() {
  [ -z "$pf_pid" ] || { kill "$pf_pid" 2>/dev/null; wait "$pf_pid" 2>/dev/null; } || true
  pf_pid=
}
trap 'stop_forward; rm -rf "$work"' EXIT

image=()
commit=
if [ "$mode" = after ] && [ -z "${IMAGE:-}" ]; then
  [ -d src ] || git clone -q --depth 1 -b "$BRANCH" https://github.com/HMetcalfeW/opencost.git src
  git -C src fetch -q --depth 1 origin "$BRANCH"
  git -C src checkout -q --detach FETCH_HEAD
  commit=$(git -C src rev-parse HEAD)
  IMAGE=localhost/opencost:${commit:0:12}
  case "$(docker info -f '{{.Architecture}}')" in aarch64 | arm64) arch=arm64 ;; *) arch=amd64 ;; esac
  (cd src/cmd/costmodel && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath -o "costmodel-$arch" .)
  docker build -q -f src/Dockerfile.cross --build-arg "binarypath=./cmd/costmodel/costmodel-$arch" -t "$IMAGE" src >/dev/null
fi

kind get clusters 2>/dev/null | grep -x "$CLUSTER" >/dev/null || kind create cluster --name "$CLUSTER"
if [ "$mode" = after ]; then
  ! docker image inspect "$IMAGE" >/dev/null 2>&1 || kind load docker-image "$IMAGE" --name "$CLUSTER"
  image=(--set "opencost.exporter.image.fullImageName=$IMAGE" --set opencost.exporter.image.pullPolicy=Never)
fi

clean
out=out/$mode
rm -rf "$out"
mkdir -p "$out"
# A pod cannot be created until its new namespace has a default service account.
for _ in $(seq 30); do
  k create -f demo-pod.yaml >/dev/null 2>&1 || true
  k -n "$APP" get pod "$POD" >/dev/null 2>&1 && break
  sleep 1
done
k -n "$APP" wait --for=condition=Ready "pod/$POD" --timeout=120s >/dev/null
k create namespace "$NS" >/dev/null

# install <extra helm arguments>: installs or upgrades OpenCost, waits until only
# the new pod is left and forwards a local port to it. Sets $pod and $url.
install() {
  stop_forward
  h upgrade --install demo opencost --repo https://opencost.github.io/opencost-helm-chart \
    --version "$CHART_VERSION" -n "$NS" -f values.yaml ${image[@]+"${image[@]}"} "$@" >/dev/null
  k -n "$NS" rollout status deploy/demo-opencost --timeout="${WAIT:-180}s" >/dev/null ||
    echo "OpenCost did not become ready"
  for _ in $(seq 60); do
    [ "$(k -n "$NS" get pods -o name | wc -l)" -eq 1 ] && break
    sleep 2
  done
  pod=$(k -n "$NS" get pods -o name | tail -1)
  : >"$work/forward"
  kubectl --context "kind-$CLUSTER" -n "$NS" port-forward "$pod" :9003 >"$work/forward" 2>&1 &
  pf_pid=$!
  url=
  for _ in $(seq 60); do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$work/forward")
    [ -n "$port" ] && url=http://127.0.0.1:$port && break
    sleep 1
  done
  for _ in $(seq 60); do
    curl -sf -m 5 -o /dev/null "$url/healthz" && break
    sleep 1
  done
}

# get <path> [curl arguments]: sets $code and leaves the headers and body in $work.
get() {
  local path=$1
  shift
  : >"$work/headers"
  : >"$work/body"
  code=$(curl -sS -m 60 -D "$work/headers" -o "$work/body" -w '%{http_code}' "$@" "$url$path") || true
}

# orphaned <label> [curl arguments]: one GET /orphanedPods. The saved body is cut
# down to the demo pod.
orphaned() {
  local label=$1 summary=
  shift
  get /orphanedPods "$@"
  {
    printf 'GET /orphanedPods    credential: %s\n' "$label"
    tr -d '\r' <"$work/headers" | grep -Ei '^(HTTP/|Cache-Control:|WWW-Authenticate:)' || true
    if [ "$code" = 200 ]; then
      echo "pods in the list: $(jq -r '[.[] | .Namespace + "/" + .Name] | join(", ")' "$work/body")"
      echo "the demo pod's entry:"
      jq --arg pod "$POD" '.[] | select(.Name == $pod)' "$work/body"
    else
      cat "$work/body"
    fi
    echo
  } >>"$out/$step-orphanedPods.txt"
  if [ "$code" = 200 ]; then
    summary=$(jq -r --arg pod "$POD" 'map(select(.Name == $pod))[0] // empty |
      "the demo pod object: \(.Labels | length) label(s), \(.Annotations | length) annotation(s), volumes \([.Spec.Volumes[].name] | join(" ")), pod IP \(.Status.PodIP)"' "$work/body")
    [ -n "$summary" ] || summary="the demo pod is not in the list"
  else
    summary=$(head -1 "$work/body")
  fi
  printf '  %-22s %s  %s\n' "$label" "$code" "$summary"
}

# Waits until the demo pod has an entry, then saves that entry.
cost_data() {
  local path='/costDataModel?timeWindow=1h'
  for _ in $(seq 30); do
    get "$path"
    jq -e --arg pod "$POD" '[.data[]? | select(.podName == $pod)] | length > 0' "$work/body" >/dev/null 2>&1 && break
    sleep 2
  done
  echo "GET $path    credential: none"
  if ! jq -e '.data' "$work/body" >/dev/null 2>&1; then
    echo "  $code  $(head -c 300 "$work/body")"
    return
  fi
  jq --arg pod "$POD" '{code, data: (.data | with_entries(select(.value.podName == $pod)))}' \
    "$work/body" >"$out/$step-costDataModel.json"
  jq -r --arg pod "$POD" --arg code "$code" '
    def list: (. // {}) | to_entries | map("\(.key)=\(.value)") | if . == [] then ["(none)"] else . end;
    ([.data[] | select(.podName == $pod)][0]) as $demo |
    "  \($code)  entries in the reply: \(.data | length), of which with annotations: \([.data[] | select((.annotations // {}) != {})] | length)",
    if $demo == null then "  the demo pod has no entry" else
      "  demo pod annotations:", ($demo.annotations | list[] | "    " + .),
      "  demo pod labels:", ($demo.labels | list[] | select(test("made-up")) | "    " + .)
    end' "$work/body"
}

# /metrics needs no token. Counts the two annotation metrics in it.
metrics() {
  get /metrics
  echo "GET /metrics    $code"
  local name
  for name in kube_pod_annotations kube_namespace_annotations; do
    echo "  $name series: $(grep -c "^$name{" "$work/body" || true)"
  done
}

# What is running, read back from the cluster.
versions() {
  k -n "$NS" get deploy demo-opencost -o jsonpath='image: {.spec.template.spec.containers[0].image}{"\n"}'
  k -n "$NS" get pods -o jsonpath='image ID: {.items[0].status.containerStatuses[0].imageID}{"\n"}'
  [ "$mode" != after ] || echo "built from commit: ${commit:-unknown, IMAGE was given}"
}

# run_step <name> <title> [extra helm arguments]
run_step() {
  step=$1
  local title=$2
  shift 2
  install "$@"
  : >"$out/$step-orphanedPods.txt"
  [ "$step" != 1-default ] || versions
  printf '\n== %s\n' "$title"
  k -n "$NS" get deploy demo-opencost -o json | jq -r '
    [.spec.template.spec.containers[0].env[] | select(.name | test("^(ADMIN_TOKEN$|EMIT_.*ANNOTATIONS)")) |
      if .valueFrom then "\(.name) (from a Secret)" else "\(.name)=\(.value)" end] |
    "settings on the OpenCost container: " + (if . == [] then "none of the three" else join(", ") end)'
  echo "GET /orphanedPods"
  orphaned "none"
  if [ "$step" != 1-default ]; then
    orphaned "Basic, not Bearer" -H "Authorization: Basic $TOKEN"
    orphaned "wrong token" -H "Authorization: Bearer $WRONG_TOKEN"
    orphaned "right token" -H "Authorization: Bearer $TOKEN"
  fi
  cost_data
  metrics
  k -n "$NS" get pods -o json | jq -r '.items[-1].status.containerStatuses[0] |
    "OpenCost pod: ready=\(.ready) restarts=\(.restartCount)"'
  { echo "== $title"; k -n "$NS" logs "$pod" | sed $'s/\x1b\[[0-9;]*m//g'; } >>"$out/opencost.log"
}

token=(--set opencost.exporter.adminToken.enabled=true --set-string "opencost.exporter.adminToken.value=$TOKEN")
emit() {
  echo "--set opencost.metrics.kubeStateMetrics.emitPodAnnotations=$1 --set opencost.metrics.kubeStateMetrics.emitNamespaceAnnotations=$2"
}

{
  # The port-forward is started in this subshell, so it is stopped from here.
  trap stop_forward EXIT
  echo "OpenCost, $mode the change (opencost/opencost#4602)"
  echo "chart: opencost $CHART_VERSION"
  echo "demo pod: $APP/$POD, no controller. Its namespace has annotations too."
  run_step 1-default "default install: no admin token, neither annotation setting"
  # shellcheck disable=SC2046
  run_step 2-token-both "admin token set, pod and namespace annotation settings true" "${token[@]}" $(emit true true)
  # shellcheck disable=SC2046
  run_step 3-token-pod "admin token set, only the pod annotation setting true" "${token[@]}" $(emit true false)
  # shellcheck disable=SC2046
  run_step 4-token-namespace "admin token set, only the namespace annotation setting true" "${token[@]}" $(emit false true)
} | tee "$out/result.txt"
