#!/usr/bin/env bash
# Shows what OpenCost does when its ClusterRole is missing one permission: resourcequotas.
#
#   ./reproduce.sh before   the released image that chart 2.5.37 installs (v1.122.0)
#   ./reproduce.sh after    an image built from the fix
#   ./reproduce.sh clean    delete the kind cluster and the image tag the script made
#
# Needs bash, Docker, kind, kubectl, helm and jq. "after" also needs git and Go.
#
# Settings, all optional:
#   FIX_SRC          build the fix from this source directory (it is not modified)
#   FIX_REPO         otherwise, fetch from this repository
#   FIX_REF          and build this branch, tag or full commit SHA
#   CLUSTER          name of the kind cluster, created if missing
#   KUBECONFIG_FILE  kubeconfig the script writes and uses; ~/.kube/config is never touched
#   OBSERVE          seconds to watch the pod after the permission is removed
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fix_src=${FIX_SRC:-}
[ -z "$fix_src" ] || fix_src=$(cd "$fix_src" 2>/dev/null && pwd) || { echo "could not run: FIX_SRC is not a directory" >&2; exit 2; }
FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_REF=${FIX_REF:-ca71879d41dcc4b17cd96d07c35632f4d00c1273}
CLUSTER=${CLUSTER:-opencost-rbac-evidence}
KUBECONFIG_FILE=${KUBECONFIG_FILE:-$here/../opencost-rbac-evidence.kubeconfig}
OBSERVE=${OBSERVE:-270}

CHART_REPO=https://opencost.github.io/opencost-helm-chart
CHART_VERSION=2.5.37
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
FIX_IMAGE=localhost/opencost-fix:rbac
NS=opencost
RELEASE=opencost
ACCOUNT=system:serviceaccount:$NS:$RELEASE
RESOURCE=resourcequotas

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

need docker kind kubectl helm jq
docker info >/dev/null 2>&1 || die "Docker is not running"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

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

say "installing chart $CHART_VERSION with its full ClusterRole"
h uninstall "$RELEASE" -n "$NS" --wait >/dev/null 2>&1 || true
k delete namespace "$NS" --ignore-not-found --wait --timeout=180s >/dev/null
h install "$RELEASE" opencost --repo "$CHART_REPO" --version "$CHART_VERSION" -n "$NS" --create-namespace \
  -f "$out/values.yaml" ${image_args[@]+"${image_args[@]}"} >/dev/null

pods() { k -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" -o json; }
current_pod() { pods | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)][0].metadata.name // empty'; }
# Asks the pod for a URL through the Kubernetes API server, so no port-forward is needed.
get() { k get --raw "/api/v1/namespaces/$NS/pods/$1:9003/proxy$2" 2>&1; }
health() {
  local reply
  if reply=$(get "$1" /healthz); then
    echo "answered"
  elif [[ $reply == *"connection refused"* ]]; then
    echo "no answer (connection refused)"
  else
    echo "no answer ($(echo "$reply" | tail -1 | cut -c1-160))"
  fi
}
can_list() { k auth can-i list "$RESOURCE" --as="$ACCOUNT" 2>/dev/null || true; }

# ---- control: the full role ----
k -n "$NS" rollout status "deploy/$RELEASE" --timeout=420s >&2 ||
  die "control failed: OpenCost did not become Ready with the full role ($(k -n "$NS" get pods --no-headers))"
say "control: Ready; waiting 30s"
sleep 30
pod=$(current_pod)
{
  echo "can the service account list $RESOURCE: $(can_list)"
  echo
  k -n "$NS" get pod "$pod"
  echo
  echo "GET /healthz: $(health "$pod")"
  if reply=$(get "$pod" "/allocation?window=10m"); then
    echo "GET /allocation?window=10m: answered, code $(echo "$reply" | jq -r .code)"
  else
    echo "GET /allocation?window=10m: no answer ($(echo "$reply" | tail -1 | cut -c1-160))"
  fi
} >"$out/control.txt"
k -n "$NS" logs "$pod" -c opencost | plain >"$out/control.log"
echo "log lines mentioning 'forbidden' or marked FTL: $(grep -Ec 'forbidden| FTL ' "$out/control.log" || true)" >>"$out/control.txt"

{
  cat "$work/source.txt" 2>/dev/null || true
  echo "chart: opencost $CHART_VERSION from $CHART_REPO"
  pods | jq -r '.items[0] | "image: \(.spec.containers[0].image)", "image ID in the cluster: \(.status.containerStatuses[0].imageID)"'
  grep -m1 'Starting cost-model version' "$out/control.log" | sed 's/.*Starting/log: Starting/' || true
  echo "Kubernetes: $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)"
  echo "node image: $NODE_IMAGE"
  echo "node architecture: $(k get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}')"
  echo "kind: $(kind version | awk '{print $2}')"
  echo "helm: $(helm version --short)"
} >"$out/versions.txt"

# ---- remove one permission and restart the pod ----
rules() {
  jq -r '.rules[] | . as $rule | .apiGroups[] as $group | $rule.resources[] as $name
    | "\(if $group == "" then "core" else $group end) \($name) \($rule.verbs | join(","))"' "$1"
}
say "removing $RESOURCE from the ClusterRole"
k get clusterrole "$RELEASE" -o json >"$work/role.json"
jq --arg name "$RESOURCE" '.rules |= map(.resources -= [$name])' "$work/role.json" >"$work/role-new.json"
k replace -f "$work/role-new.json" >/dev/null
k get clusterrole "$RELEASE" -o json >"$work/role-after.json"
{
  echo "ClusterRole $RELEASE, rules removed (-) or added (+):"
  diff <(rules "$work/role.json") <(rules "$work/role-after.json") | sed -n 's/^< /- /p; s/^> /+ /p' || true
  echo "can the service account list $RESOURCE: $(can_list)"
} >"$out/role-change.txt"
[ "$(can_list)" = no ] || die "the service account can still list $RESOURCE"

old=$pod
k -n "$NS" delete pod "$old" --wait=false >/dev/null
pod=
for _ in $(seq 1 60); do
  pod=$(current_pod)
  [ -n "$pod" ] && [ "$pod" != "$old" ] && break
  sleep 1
done
[ -n "$pod" ] && [ "$pod" != "$old" ] || die "no new pod appeared"

# ---- watch ----
probe_kills() {
  k -n "$NS" get events --field-selector "involvedObject.name=$pod,reason=Killing" -o json |
    jq '[.items[] | select(.message | test("probe")) | (.series.count // .count // 1)] | add // 0'
}

say "watching $pod for ${OBSERVE}s"
: >"$out/timeline.txt"
: >"$out/terminations.txt"
start=$SECONDS
next=0
restarts=-1
kills=0
count=0
seen=" "
samples=0
answered=0
was_ready=no
while [ $((SECONDS - start)) -le "$OBSERVE" ]; do
  elapsed=$((SECONDS - start))
  state=$(k -n "$NS" get pod "$pod" -o json) || { sleep 5; continue; }
  now_restarts=$(jq -r '.status.containerStatuses[0].restartCount // 0' <<<"$state")
  [ "$(jq -r '.status.containerStatuses[0].ready // false' <<<"$state")" != true ] || was_ready=yes

  while IFS=$'\t' read -r which code reason started finished lasted; do
    [ -n "$finished" ] || continue
    case "$seen" in *" $finished "*) continue ;; esac
    seen="$seen$finished "
    count=$((count + 1))
    previous=
    [ "$which" != last ] || previous=--previous
    log=$out/termination-$count.log
    k -n "$NS" logs "$pod" -c opencost $previous | plain >"$log" || true
    now_kills=$(probe_kills)
    fatal=no
    [[ $(tail -n 1 "$log") != *' FTL '* ]] || fatal=yes
    if [ "$fatal" = yes ] && [ "$now_kills" -eq "$kills" ]; then
      ender="OpenCost itself: its last log line is FTL, and there is no probe 'Killing' event"
    elif [ "$fatal" = no ] && [ "$now_kills" -gt "$kills" ]; then
      ender="the kubelet: 'Killing' event for a failed probe, and no FTL line in the log"
    else
      ender="unclear (last log line FTL: $fatal, new probe 'Killing' events: $((now_kills - kills)))"
    fi
    kills=$now_kills
    {
      echo "termination $count"
      echo "  exit code: $code   reason: $reason"
      echo "  started:  $started"
      echo "  finished: $finished   (ran ${lasted}s)"
      echo "  ended by $ender"
    } >>"$out/terminations.txt"
    say "termination $count: exit code $code, ran ${lasted}s"
  done < <(jq -r '.status.containerStatuses[0]
    | (["last", .lastState.terminated], ["now", .state.terminated])
    | select(.[1] != null)
    | [.[0], .[1].exitCode, .[1].reason, .[1].startedAt, .[1].finishedAt,
       ((.[1].finishedAt | fromdateiso8601) - (.[1].startedAt | fromdateiso8601))]
    | @tsv' <<<"$state")

  if [ "$elapsed" -ge "$next" ] || [ "$now_restarts" != "$restarts" ]; then
    api=$(health "$pod")
    samples=$((samples + 1))
    [ "$api" != answered ] || answered=$((answered + 1))
    printf 't+%3ss  %s  | API %s\n' "$elapsed" "$(k -n "$NS" get pod "$pod" --no-headers)" "$api" >>"$out/timeline.txt"
    restarts=$now_restarts
    next=$((elapsed + 15))
  fi
  sleep 3
done

k -n "$NS" logs "$pod" -c opencost | plain >"$out/current.log" || true
k -n "$NS" describe pod "$pod" >"$out/describe.txt"
k -n "$NS" get events --field-selector "involvedObject.name=$pod" --sort-by=.lastTimestamp >"$out/events.txt"

{
  echo "== versions"
  cat "$out/versions.txt"
  echo
  echo "== control: full ClusterRole"
  cat "$out/control.txt"
  echo
  echo "== the change"
  cat "$out/role-change.txt"
  echo
  echo "== after restarting the pod, watched for ${OBSERVE}s"
  cat "$out/timeline.txt"
  echo
  echo "pod became Ready at any point: $was_ready"
  echo "API answered in $answered of $samples checks"
  echo "container terminations: $count"
  cat "$out/terminations.txt"
  echo
  echo "== logs of each container instance that ended"
  for log in "$out"/termination-*.log; do
    [ -e "$log" ] || continue
    echo "-- $(basename "$log")"
    echo "client-go error lines: $(grep -c ' reflector\.go:' "$log" || true), the first being:"
    grep -m1 ' reflector\.go:' "$log" || true
    echo "OpenCost's own WRN, ERR and FTL lines:"
    grep -E ' (WRN|ERR|FTL) ' "$log" | head -n 20 || echo "(none)"
    echo "last line:"
    tail -n 1 "$log"
  done
  echo
  echo "== events (kubectl describe pod)"
  sed -n '/^Events:/,$p' "$out/describe.txt"
} >"$out/result.txt"
rm "$out/timeline.txt" "$out/terminations.txt" "$out/role-change.txt" "$out/control.txt" "$out/versions.txt"

# Keep the cluster name and the Docker network address out of the recorded files.
for file in "$out"/*; do
  sed -E -e "s/$CLUSTER/kind/g" -e 's/(172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]+\.[0-9]+/<node-ip>/g' "$file" >"$work/scrubbed"
  cat "$work/scrubbed" >"$file"
done
if grep -rnF -e "$HOME" "$out" >&2; then die "a home directory path was recorded in $out"; fi

cat "$out/result.txt"
say "recorded in $mode/"
