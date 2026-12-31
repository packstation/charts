#!/usr/bin/env bash
# Refuses a version of a chart that is not the next patch, minor or major after its latest tag on the remote: no release reuses a
# tag, skips ahead, or goes back. The first release is 0.1.0.
#
#   CHART=packstation-worker VERSION=1.2.3 scripts/check-release-version.sh
set -euo pipefail

VERSION=${VERSION:-} REPO_URL=${REPO_URL:-https://github.com/packstation/charts.git}
[[ ${CHART:-} =~ ^packstation(-worker)?$ ]] || { echo "there is no chart '${CHART:-}'" >&2; exit 1; }
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "the version '$VERSION' is not x.y.z" >&2; exit 1; }

# In a variable of its own, so that an error is not taken for a repository without tags. packstation-* finds the worker too.
tags=$(git ls-remote --tags --refs "$REPO_URL" "$CHART-*")
last=$(sed -nE "s#.*refs/tags/$CHART-([0-9]+\.[0-9]+\.[0-9]+)\$#\1#p" <<<"$tags" | sort -V | tail -n1)
if [ -z "$last" ]; then
  [ "$VERSION" = 0.1.0 ] || { echo "the first release of $CHART is 0.1.0, not $VERSION" >&2; exit 1; }
  exit 0
fi

IFS=. read -r major minor patch <<<"$last"
case $VERSION in
  "$major.$minor.$((patch + 1))" | "$major.$((minor + 1)).0" | "$((major + 1)).0.0") ;;
  *) echo "$CHART $VERSION does not follow the latest release $last" >&2; exit 1 ;;
esac
