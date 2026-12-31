#!/usr/bin/env bash
# Prints the notes of the next release of a chart: the commits that changed its folder since its last release.
#
#   CHART=packstation-worker scripts/release-notes.sh
set -euo pipefail

tags=$(git tag --list "$CHART-*" --merged HEAD --sort=-v:refname) # packstation-* finds the worker too
last=$(grep -m1 -xE "$CHART-[0-9]+\.[0-9]+\.[0-9]+" <<<"$tags" || true)
git log --no-merges --full-history --format='- %s (%h)' ${last:+"$last..HEAD"} -- "charts/$CHART"
