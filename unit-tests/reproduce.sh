#!/usr/bin/env bash
# Runs this pull request's new tests on the code without the fix and with it.
# Needs git and Go. The source is fetched into a temporary folder, removed at the end.
#
#   ./reproduce.sh without-fix    the new tests on the original router.go and costmodel.go
#   ./reproduce.sh with-fix       the same tests on the pull request
set -euo pipefail

FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_COMMIT=${FIX_COMMIT:-2f9d2c5349c7b69212d6405b3b01a9e24e5f5d9c}
BASE_REPO=https://github.com/opencost/opencost.git
BASE_COMMIT=3535a89e5aa7d76f267c4b8bf0187f72f134b383
FIXED_FILES=(pkg/costmodel/router.go pkg/costmodel/costmodel.go)
PACKAGE=./pkg/costmodel/
# Adds the one function that the new tests call directly, so that they compile against the original code.
STAND_IN=$(cd "$(dirname "$0")" && pwd)/stand-in.patch

mode=${1:-}
case "$mode" in
  without-fix | with-fix) ;;
  *) sed -n '2,6s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git init -q "$work/src"
cd "$work/src"
git fetch -q --depth 1 "$FIX_REPO" "$FIX_COMMIT"
git checkout -q FETCH_HEAD
echo "pull request commit: $(git rev-parse HEAD)"
if [ "$mode" = without-fix ]; then
  git fetch -q --depth 1 "$BASE_REPO" "$BASE_COMMIT"
  git checkout -q FETCH_HEAD -- "${FIXED_FILES[@]}"
  echo "restored from $BASE_COMMIT: ${FIXED_FILES[*]}"
  git apply "$STAND_IN"
  echo "applied stand-in.patch"
fi
go version

# Prints the command, runs it and reports its exit code without stopping the script.
# OpenCost's own log lines are left out.
run() {
  local arg code=0
  printf '\n$'
  for arg in "$@"; do
    case "$arg" in *[!A-Za-z0-9./=_-]*) printf " '%s'" "$arg" ;; *) printf ' %s' "$arg" ;; esac
  done
  echo
  "$@" >"$work/output" 2>&1 || code=$?
  grep -v '^{"level":' "$work/output" || true
  echo "exit code: $code"
}
# -trimpath keeps this machine's folder names out of the output.
run go test -trimpath -count=1 -v -run '^(TestCostDataAnnotations|TestCostDataModelAnnotationsFollowSettings|TestOrphanedPodsRequiresAdminToken|TestSensitiveReadRoutesRequireAdminAuth)$' "$PACKAGE"
