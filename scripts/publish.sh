#!/usr/bin/env bash
# Pushes both charts to a registry, and writes their digests to $GITHUB_OUTPUT. It never replaces a version that has other content,
# and a second run after a failure goes on where the first one stopped.
#
#   scripts/publish.sh oci://ghcr.io/packstation/charts
#   scripts/publish.sh oci://localhost:5000/charts --plain-http
set -euo pipefail
cd "$(dirname "$0")/.."
to=$1; shift
t=$(mktemp -d)
field() { sed -n "s/^$2: //p" "charts/$1/Chart.yaml"; }
version=$(field packstation version)
[ "$version" = "$(field packstation-worker version)" ] || { echo "the two charts have different versions" >&2; exit 1; }
if grep -rn 'localhost/' charts >&2; then echo "publish these images first, and set their address on ghcr.io" >&2; exit 1; fi
for chart in packstation packstation-worker; do
  mkdir -p "$t/new" "$t/old"
  helm package "charts/$chart" -d "$t" >/dev/null
  if helm pull "$to/$chart" --version "$version" -d "$t/old" "$@" >"$t/out" 2>&1; then
    tar -xzf "$t/$chart-$version.tgz" -C "$t/new"; mkdir -p "$t/old/files"; tar -xzf "$t/old/$chart-$version.tgz" -C "$t/old/files"
    diff -r "$t/old/files/$chart" "$t/new/$chart" >&2 || { echo "$chart $version exists already, with other content" >&2; exit 1; }
    echo "$chart $version exists already, with the same content"
  elif grep -q "/$chart:$version: not found\$" "$t/out"; then
    helm push "$t/$chart-$version.tgz" "$to" "$@" >"$t/out" 2>&1 || { cat "$t/out" >&2; exit 1; }
    echo "$chart $version pushed"
  else # the version may be there: a push would replace it
    cat "$t/out" >&2; echo "cannot find out whether $chart $version exists already" >&2; exit 1
  fi
  digest=$(sed -n 's/^Digest: *//p' "$t/out"); [ -n "$digest" ] || { cat "$t/out" >&2; exit 1; }
  echo "$chart=$digest" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
done
echo "version=$version" >>"${GITHUB_OUTPUT:-/dev/null}"
