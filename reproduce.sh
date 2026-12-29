#!/usr/bin/env bash
# Shows what GET /metrics answers while a pod lists the same owner twice.
#
#   ./reproduce.sh before   the released image that chart 2.5.37 installs (v1.122.0)
#   ./reproduce.sh after    an image built from the fix
#   ./reproduce.sh clean    delete the kind cluster and the image tag the script made
#
# Needs bash, Docker, kind, kubectl, helm, jq and curl. "after" also needs git and Go.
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
FIX_REF=${FIX_REF:-87dddad57e5eb63dccc409765194d71f1f4bff3d}
CLUSTER=${CLUSTER:-opencost-metrics-evidence}
KUBECONFIG_FILE=${KUBECONFIG_FILE:-$here/../opencost-metrics-evidence.kubeconfig}

CHART_REPO=https://opencost.github.io/opencost-helm-chart
CHART_VERSION=2.5.37
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
FIX_IMAGE=localhost/opencost-fix:metrics
NS=opencost
RELEASE=opencost
DEMO=demo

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

clean() {
  need docker kind
  docker info >/dev/null 2>&1 || die "Docker is not running"
  if cluster_exists; then kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG_FILE"; fi
  if docker image inspect "$FIX_IMAGE" >/dev/null 2>&1; then docker image rm "$FIX_IMAGE"; fi
  rm -f "$KUBECONFIG_FILE"
}

mode=${1:-}
case "$mode" in
  before | after) ;;
  clean) clean; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

need docker kind kubectl helm jq curl
docker info >/dev/null 2>&1 || die "Docker is not running"
work=$(mktemp -d)
forward=
trap '[ -z "$forward" ] || kill "$forward" 2>/dev/null || true; rm -rf "$work"' EXIT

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
  kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG_FILE"
else
  say "creating kind cluster $CLUSTER"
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
# collects its own metrics (no Prometheus to install) and the UI is left out.
cat >"$out/values.yaml" <<'EOF'
opencost:
  exporter:
    collectorDataSource:
      enabled: true
  prometheus:
    internal:
      enabled: false
  ui:
    enabled: false
EOF

say "installing chart $CHART_VERSION"
h uninstall "$RELEASE" -n "$NS" --wait >/dev/null 2>&1 || true
k delete namespace "$NS" "$DEMO" --ignore-not-found --wait --timeout=180s >/dev/null
h install "$RELEASE" opencost --repo "$CHART_REPO" --version "$CHART_VERSION" -n "$NS" --create-namespace \
  -f "$out/values.yaml" ${image_args[@]+"${image_args[@]}"} >/dev/null

k -n "$NS" rollout status "deploy/$RELEASE" --timeout=420s >&2 ||
  die "OpenCost did not become Ready ($(k -n "$NS" get pods --no-headers))"
pod=$(k -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" -o jsonpath='{.items[0].metadata.name}')

k -n "$NS" port-forward --address 127.0.0.1 "pod/$pod" :9003 >"$work/forward" 2>&1 &
forward=$!
port=
for _ in $(seq 1 30); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/forward")
  [ -z "$port" ] || break
  sleep 1
done
[ -n "$port" ] || die "port-forward did not start: $(cat "$work/forward")"

# Scrapes /metrics into $work/body and prints the HTTP status.
scrape() { curl -s -m 30 -o "$work/body" -w '%{http_code}' "http://127.0.0.1:$port/metrics" || true; }
owner_series() { grep "^kube_pod_owner{.*namespace=\"$DEMO\"" "$work/body" | grep "pod=\"$1\"" || true; }

# Records one scrape: its status, its size, the error, if any, and the owner series of each pod named.
record() {
  local status name
  status=$(scrape)
  echo "GET /metrics: HTTP $status, $(grep -vc '^#' "$work/body" || true) lines that are not comments"
  if [ "$status" != 200 ]; then sed 's/^/  /' "$work/body" | cut -c1-400; fi
  for name in "$@"; do
    echo "kube_pod_owner series for $name: $(owner_series "$name" | grep -c . || true)"
    owner_series "$name" | sed 's/^/  /'
  done
}

# Creates a pod whose owner is the ConfigMap that every namespace has. Extra arguments are
# the blockOwnerDeletion values, one reference for each.
create_pod() {
  local name=$1 uid
  shift
  uid=$(k -n "$DEMO" get configmap kube-root-ca.crt -o jsonpath='{.metadata.uid}')
  jq -n --arg name "$name" --arg uid "$uid" '{
    apiVersion: "v1", kind: "Pod",
    metadata: {name: $name, ownerReferences: [$ARGS.positional[] | {
      apiVersion: "v1", kind: "ConfigMap", name: "kube-root-ca.crt", uid: $uid, blockOwnerDeletion: .}]},
    spec: {containers: [{name: "pause", image: "registry.k8s.io/pause:3.10"}]}
  }' --jsonargs "$@" | k -n "$DEMO" create -f - 2>&1
}
stored_refs() {
  k -n "$DEMO" get pod "$1" -o json |
    jq -r '.metadata.ownerReferences[] | "  \(.kind)/\(.name) blockOwnerDeletion=\(.blockOwnerDeletion)"'
}
# Waits until OpenCost has seen the pod: its series appear, or the scrape fails.
wait_for_pod() {
  for _ in $(seq 1 30); do
    [ "$(scrape)" = 200 ] || return 0
    [ -z "$(owner_series "$1")" ] || return 0
    sleep 2
  done
  die "OpenCost did not pick up pod $1 within 60s"
}

k create namespace "$DEMO" >/dev/null
k -n "$DEMO" wait --for=create configmap/kube-root-ca.crt --timeout=60s >/dev/null
k -n "$DEMO" wait --for=create serviceaccount/default --timeout=60s >/dev/null

{
  echo "== versions"
  cat "$work/source.txt" 2>/dev/null || true
  echo "chart: opencost $CHART_VERSION from $CHART_REPO"
  k -n "$NS" get pod "$pod" -o json | jq -r '"image: \(.spec.containers[0].image)", "image ID in the cluster: \(.status.containerStatuses[0].imageID)"'
  echo "Kubernetes: $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)"
  echo "node image: $NODE_IMAGE"
  echo "kind: $(kind version | awk '{print $2}')"
  echo "helm: $(helm version --short)"

  echo
  echo "== control: a pod with one owner reference"
  create_pod one-reference true
  stored_refs one-reference
  wait_for_pod one-reference
  record one-reference

  echo
  echo "== a pod with the same owner listed twice, differing only in blockOwnerDeletion"
  create_pod two-references true false
  echo "the references that the API server stored:"
  stored_refs two-references
  wait_for_pod two-references
  record one-reference two-references
  echo "again, 60 seconds later:"
  sleep 60
  record one-reference two-references

  echo
  echo "== after deleting that pod"
  k -n "$DEMO" delete pod two-references --wait --timeout=90s
  sleep 10
  record one-reference two-references

  echo
  echo "container restarts: $(k -n "$NS" get pod "$pod" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
} | tee "$work/result.txt" >&2
cp "$work/result.txt" "$out/result.txt"
k -n "$NS" logs "$pod" -c opencost | plain >"$out/opencost.log"

# Keep the cluster name and the Docker network address out of the recorded files.
for file in "$out"/*; do
  sed -E -e "s/$CLUSTER/kind/g" -e 's/(172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]+\.[0-9]+/<node-ip>/g' "$file" >"$work/scrubbed"
  cat "$work/scrubbed" >"$file"
done
if grep -rnF -e "$HOME" "$out" >&2; then die "a home directory path was recorded in $out"; fi

say "recorded in $mode/"
