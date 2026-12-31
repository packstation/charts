#!/usr/bin/env bash
# Pushes a chart to a registry, and writes its digest to $GITHUB_OUTPUT. It never replaces a version that has other content. If the
# version is there with the same content, it only writes the digest, so a run that failed can be repeated.
#
#   CHART=packstation VERSION=1.2.3 scripts/publish.sh oci://ghcr.io/packstation/charts
#   CHART=packstation VERSION=1.2.3 scripts/publish.sh oci://localhost:5000/charts --plain-http
set -euo pipefail
cd "$(dirname "$0")/.."
to=$1; shift
chart=${CHART:-} version=${VERSION:-}
[[ $chart =~ ^packstation(-worker)?$ ]] || { echo "there is no chart '$chart'" >&2; exit 1; }
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "the version '$version' is not x.y.z" >&2; exit 1; }
if grep -rn 'localhost/' "charts/$chart" >&2; then echo "publish these images first, and set their address on ghcr.io" >&2; exit 1; fi
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/new" "$t/old"
helm package "charts/$chart" --version "$version" -d "$t" >/dev/null
if helm pull "$to/$chart" --version "$version" -d "$t/old" "$@" >"$t/out" 2>&1; then
  tar -xzf "$t/$chart-$version.tgz" -C "$t/new"; tar -xzf "$t/old/$chart-$version.tgz" -C "$t/old"
  diff -r "$t/old/$chart" "$t/new/$chart" >&2 || { echo "$chart $version exists already, with other content" >&2; exit 1; }
  echo "$chart $version exists already, with the same content"
elif grep -q "/$chart:$version: not found\$" "$t/out"; then
  helm push "$t/$chart-$version.tgz" "$to" "$@" >"$t/out" 2>&1 || { cat "$t/out" >&2; exit 1; }
  echo "$chart $version pushed"
else # the version may be there: a push would replace it
  cat "$t/out" >&2; echo "cannot find out whether $chart $version exists already" >&2; exit 1
fi
digest=$(sed -n 's/^Digest: *//p' "$t/out"); [ -n "$digest" ] || { cat "$t/out" >&2; exit 1; }
echo "digest=$digest" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
