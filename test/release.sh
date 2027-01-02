#!/usr/bin/env bash
# Tests what release.yml does for each chart: the next version, its check, the notes and scripts/publish.sh, with a history of its
# own and a registry on this computer. Needs Node.js 22, Helm, and Docker or Podman. Publishes nothing.
#
# It ends at the first mistake, because each step needs the one before.
set -euo pipefail
cd "$(dirname "$0")/.."

ENGINE=${ENGINE:-podman}
root=$PWD
container=packstation-test-release-$$
tmp=$(mktemp -d)
repo=$tmp/repo     # the history that the scripts see
output=$tmp/output # GITHUB_OUTPUT of the last script
log=$tmp/log       # what the last command said

central=charts/packstation
worker=charts/packstation-worker

clean_up() {
  $ENGINE rm -f -v "$container" >/dev/null 2>&1 || true
  rm -rf "${tmp:?}"
}
trap clean_up EXIT

fail() { # message
  echo "FAIL: $1" >&2
  cat "$log" >&2
  exit 1
}

# The history

git_repo() { # arguments of git
  git -C "$repo" -c user.name=test -c user.email=test@example.org -c commit.gpgsign=false "$@"
}

create_repo() {
  git init -q -b main "$repo"
  mkdir "$repo/charts"
  cp -R charts/* "$repo/charts"
  cp -R scripts "$repo"
  git_repo add .
  git_repo commit -q -m "chore: start"
}

commit() { # message, folders. It changes a file in each of them.
  local folder message=$1
  shift
  for folder; do
    echo "# $message" >>"$repo/$folder/values.yaml"
  done
  git_repo add .
  git_repo commit -q --allow-empty -m "$message"
}

# The next version

from_workflow() { # chart, TAG_PREFIX or FOLDER. It prints the value that release.yml sets for next.mjs.
  sed -n "/id: ${1#packstation-}\$/,/run:/s/^ *$2: //p" .github/workflows/release.yml
}

next_version() { # chart. It prints nothing if there is nothing to release.
  local prefix folder
  prefix=$(from_workflow "$1" TAG_PREFIX)
  folder=$(from_workflow "$1" FOLDER)
  : >"$output"
  (
    cd "$repo"
    GITHUB_OUTPUT=$output TAG_PREFIX=$prefix FOLDER=$folder node "$root/.github/release/next.mjs"
  ) >"$log" 2>&1 || fail "next.mjs"
  sed -n 's/^version=//p' "$output"
}

version_is_accepted() { # chart, version
  REPO_URL=$repo CHART=$1 VERSION=$2 scripts/check-release-version.sh >"$log" 2>&1
}

next_is() { # chart, the expected version, or an empty text for none
  local found
  found=$(next_version "$1")
  [ "$found" = "$2" ] || fail "the next version of $1 is '$found', not '$2'"
  [ -z "$found" ] || version_is_accepted "$1" "$found" || fail "$1 $found is refused"
}

next_are() { # the expected versions of packstation and of packstation-worker
  next_is packstation "$1"
  next_is packstation-worker "$2"
}

notes_are() { # chart, the expected lines with ";" between them, without the commits
  local found
  found=$(cd "$repo" && CHART=$1 scripts/release-notes.sh | sed 's/ ([0-9a-f]*)$//' | paste -sd';')
  [ "$found" = "$2" ] || fail "the notes of $1 are '$found', not '$2'"
}

# The registry

start_registry() {
  $ENGINE run -d --name "$container" -p 127.0.0.1::5000 docker.io/library/registry:3 >"$log" 2>&1 || fail "registry"
  registry=$($ENGINE port "$container" 5000/tcp)
  for _ in $(seq 100); do
    curl -fs "http://$registry/v2/" >/dev/null && return
    sleep 0.2
  done
  fail "the registry does not answer"
}

publish() { # chart, version
  : >"$output"
  CHART=$1 VERSION=$2 GITHUB_OUTPUT=$output "$repo/scripts/publish.sh" "oci://$registry/charts" --plain-http >"$log" 2>&1
}

log_has_line() { # line
  grep -qxF "$1" "$log" || fail "it does not say: $1"
}

digest() { # chart, version. It prints what the registry has, or nothing.
  curl -fsI -H 'Accept: application/vnd.oci.image.manifest.v1+json' "http://$registry/v2/charts/$1/manifests/$2" |
    tr -d '\r' | sed -n 's/^Docker-Content-Digest: //Ip'
}

push() { # chart, version
  publish "$1" "$2" || fail "push $1 $2"
  log_has_line "$1 $2 pushed"
  [ "$(cat "$output")" = "digest=$(digest "$1" "$2")" ] || fail "$1 $2 has another digest"
}

release() { # chart, version
  push "$1" "$2"
  git_repo tag "$1-$2"
}

refuses_to_publish() { # chart, version, text in the reason
  ! publish "$1" "$2" || fail "'$1 $2' is accepted"
  grep -qF "$3" "$log" || fail "'$1 $2' is refused for another reason than: $3"
}

registry_has() { # chart, version
  helm show chart "oci://$registry/charts/$1" --version "$2" --plain-http >"$log" 2>&1 || fail "helm show chart"
  log_has_line "version: $2"
  log_has_line "$(sed -n 's/^\(appVersion: [^ ]*\).*/\1/p' "charts/$1/Chart.yaml")"
}

: >"$log"
(cd .github/release && npm ci --ignore-scripts --no-audit --no-fund --silent)
start_registry
create_repo

next_are 0.1.0 0.1.0
release packstation 0.1.0
next_are "" 0.1.0 # stopped between the two charts: a new run releases only the worker
release packstation-worker 0.1.0
next_are "" ""
echo "ok: a run that stopped between the two charts goes on with the second one"

commit "docs: nothing to release" $central $worker
commit "feat: outside of the charts"
next_are "" ""
commit "feat(packstation-worker): one" $worker
next_are "" 0.2.0
notes_are packstation-worker "- feat(packstation-worker): one;- docs: nothing to release"
release packstation-worker 0.2.0
next_are "" ""
registry_has packstation 0.1.0
registry_has packstation-worker 0.2.0
[ -z "$(digest packstation 0.2.0)" ] || fail "packstation was released too"
echo "ok: only the chart that changed gets a new version, 0.1.0 of one beside 0.2.0 of the other"

commit "fix: both" $central $worker
next_are 0.1.1 0.2.1
notes_are packstation "- fix: both;- docs: nothing to release"
notes_are packstation-worker "- fix: both"
commit "feat(packstation)!: more" $central
next_are 0.2.0 0.2.1
git_repo switch -q -c branch
commit "feat(packstation-worker): on a branch" $worker
git_repo switch -q main
commit "docs: meanwhile" $central
git_repo merge -q --no-ff -m "Merge pull request #1" branch
next_are 0.2.0 0.3.0
echo "ok: a commit counts for the charts that it changed"

# The next ones are 0.2.0 and 0.3.0.
while read -r chart version; do
  ! version_is_accepted "$chart" "$version" || fail "$chart $version is accepted"
done <<'WRONG'
packstation 0.2.1
packstation 0.1.0
packstation 1.1.0
packstation v0.2.0
packstation-worker 0.1.1
packstation-worker 0.2.0
worker 0.1.0
WRONG
for version in "" 1.2 v0.1.0 0.1.0-rc1 $'0.1.0\nx'; do
  refuses_to_publish packstation "$version" "is not x.y.z"
done
refuses_to_publish worker 0.1.0 "there is no chart 'worker'"

push packstation 0.2.0
before=$(digest packstation 0.2.0)
publish packstation 0.2.0 || fail "the second run"
log_has_line "packstation 0.2.0 exists already, with the same content"
[ "$(cat "$output")" = "digest=$before" ] || fail "the second run writes another digest"
commit "fix: later" $central
refuses_to_publish packstation 0.2.0 "packstation 0.2.0 exists already, with other content"
[ "$(digest packstation 0.2.0)" = "$before" ] || fail "packstation 0.2.0 was replaced"
$ENGINE stop -t 1 "$container" >/dev/null
refuses_to_publish packstation 0.3.0 "cannot find out whether packstation 0.3.0 exists already"
echo "ok: a version is never replaced"
