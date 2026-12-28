#!/usr/bin/env bash
# Runs this pull request's new tests on the code without the fix and with it.
# Needs git, Go and a C compiler (for the race detector). The source is fetched into a temporary folder, removed at the end.
#
#   ./reproduce.sh without-fix    the new tests on the original provider.go
#   ./reproduce.sh with-fix       the same tests on the pull request
set -euo pipefail

FIX_REPO=${FIX_REPO:-https://github.com/HMetcalfeW/opencost.git}
FIX_COMMIT=${FIX_COMMIT:-7176c2bdcb13c2584c742a54932d2b20498f143e}
BASE_REPO=https://github.com/opencost/opencost.git
BASE_COMMIT=3535a89e5aa7d76f267c4b8bf0187f72f134b383
FIXED_FILES=(pkg/cloud/azure/provider.go)
PACKAGE=./pkg/cloud/azure/
TESTS='^(TestNodePricing.*|TestAzurePricingSnapshots|TestDownloadPricingDataLeavesSharedConfigAlone)$'
CONCURRENT_TEST='^TestAzurePricingConcurrentAccess$'

mode=${1:-}
case "$mode" in
  without-fix | with-fix) ;;
  *) sed -n '2,7s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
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
fi
go version

# Prints the command, runs it and reports its exit code without stopping the script.
# OpenCost's own log lines are left out, because the tests produce hundreds of them.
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
run go test -trimpath -count=1 -v -run "$TESTS" "$PACKAGE"
# Many requests at once: first with the race detector, stopping at the first race it finds,
# then 20 times without it, because the crash does not happen on every run.
run env GORACE=halt_on_error=1 go test -trimpath -count=1 -race -run "$CONCURRENT_TEST" "$PACKAGE"
run go test -trimpath -count=20 -run "$CONCURRENT_TEST" "$PACKAGE"
