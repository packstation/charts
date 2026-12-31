#!/usr/bin/env bash
# Tests what release.yml does for each chart: the next version, its check, the notes and scripts/publish.sh, with a history of its
# own and a registry on this computer. Needs Node.js 22, Helm, and Docker or Podman. Publishes nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
ENGINE=${ENGINE:-podman} C=packstation-test-release-$$ root=$PWD
t=$(mktemp -d)
trap '$ENGINE rm -f -v $C >/dev/null 2>&1 || true; rm -rf "$t"' EXIT
fail() { echo "FAIL: $*" >&2; cat "$t/log" >&2; exit 1; }
: >"$t/log"
(cd .github/release && npm ci --ignore-scripts --no-audit --no-fund --silent)

g() { git -C "$t/repo" -c user.name=test -c user.email=test@example.org -c commit.gpgsign=false "$@"; }
new() { rm -rf "$t/repo"; git init -q -b main "$t/repo"; mkdir "$t/repo/charts"; cp -r charts/* "$t/repo/charts"; cp -r scripts "$t/repo"; g add .; g commit -q -m "chore: start"
  grep -rl 'localhost/' "$t/repo/charts" | xargs -r sed -i 's#localhost/#ghcr.io/packstation/#g'; g commit -q -a --allow-empty -m "build: use published images"; } # publish.sh refuses the others
commit() { # MESSAGE FOLDER...: changes a file in each folder
  local message=$1; shift
  for folder; do echo "# $message" >>"$t/repo/$folder/values.yaml"; done
  g add .; g commit -q --allow-empty -m "$message"
}
P=charts/packstation W=charts/packstation-worker
env_of() { sed -n "/id: $1\$/,/run:/s/^ *\(TAG_PREFIX\|FOLDER\): //p" .github/workflows/release.yml | paste -sd' '; } # as in release.yml
version() { # CHART
  local id=${1#packstation-} prefix folder
  read -r prefix folder <<<"$(env_of "$id")"
  : >"$t/output"
  (cd "$t/repo" && GITHUB_OUTPUT=$t/output TAG_PREFIX=$prefix FOLDER=$folder node "$root/.github/release/next.mjs") >"$t/log" 2>&1 || fail next.mjs
  sed -n 's/^version=//p' "$t/output"
}
checked() { REPO_URL=$t/repo CHART=$1 VERSION=$2 scripts/check-release-version.sh >"$t/log" 2>&1; }
due() { # VERSION of packstation, VERSION of the worker, or nothing
  local chart found wanted
  for chart in packstation packstation-worker; do
    [ $chart = packstation ] && wanted=$1 || wanted=$2
    found=$(version $chart); [ "$found" = "$wanted" ] || fail "the next version of $chart is '$found', not '$wanted'"
    [ -z "$found" ] || checked $chart "$found" || fail "$chart $found is refused"
  done
}

$ENGINE run -d --name $C -p 127.0.0.1::5000 docker.io/library/registry:3 >"$t/log" 2>&1 || fail registry
address=$($ENGINE port $C 5000/tcp)
for _ in $(seq 100); do curl -fs "http://$address/v2/" >/dev/null && break; sleep 0.2; done
publish() { : >"$t/output"; CHART=$1 VERSION=$2 GITHUB_OUTPUT=$t/output "$t/repo/scripts/publish.sh" "oci://$address/charts" --plain-http >"$t/log" 2>&1; }
says() { grep -qxF "$1" "$t/log" || fail "it does not say: $1"; }
refuses() { ! publish "$1" "$2" || fail "'$1 $2' is accepted"; grep -qF "$3" "$t/log" || fail "'$1 $2' is refused for another reason than: $3"; }
digest() { curl -fsI -H 'Accept: application/vnd.oci.image.manifest.v1+json' "http://$address/v2/charts/$1/manifests/$2" | tr -d '\r' | sed -n 's/^Docker-Content-Digest: //Ip'; }
pushed() { publish "$1" "$2" || fail "push $1 $2"; says "$1 $2 pushed"; [ "$(cat "$t/output")" = "digest=$(digest "$1" "$2")" ] || fail "$1 $2 has another digest"; }
release() { pushed "$1" "$2"; g tag "$1-$2"; }
notes() { (cd "$t/repo" && CHART=$1 scripts/release-notes.sh) | sed 's/ ([0-9a-f]*)$//' | paste -sd';'; }

new; due 0.1.0 0.1.0
release packstation 0.1.0; due "" 0.1.0 # stopped between the two charts: a new run releases only the worker
release packstation-worker 0.1.0; due "" ""
echo "ok: a run that stopped between the two charts goes on with the second one"

commit "docs: nothing to release" $P $W; commit "feat: outside of the charts"; due "" ""
commit "feat(packstation-worker): one" $W; due "" 0.2.0
[ "$(notes packstation-worker)" = "- feat(packstation-worker): one;- docs: nothing to release" ] || fail "notes: $(notes packstation-worker)"
release packstation-worker 0.2.0; due "" ""
for chart in packstation:0.1.0 packstation-worker:0.2.0; do
  helm show chart "oci://$address/charts/${chart%:*}" --version "${chart#*:}" --plain-http >"$t/log" 2>&1 || fail "helm show chart"
  says "version: ${chart#*:}"; says "$(sed -n 's/^\(appVersion: [^ ]*\).*/\1/p' "charts/${chart%:*}/Chart.yaml")"
done
[ -z "$(digest packstation 0.2.0)" ] || fail "packstation was released too"
echo "ok: only the chart that changed gets a new version, 0.1.0 of one beside 0.2.0 of the other"

commit "fix: both" $P $W; due 0.1.1 0.2.1
[ "$(notes packstation)" = "- fix: both;- docs: nothing to release" ] || fail "notes: $(notes packstation)"
[ "$(notes packstation-worker)" = "- fix: both" ] || fail "notes: $(notes packstation-worker)"
commit "feat(packstation)!: more" $P; due 0.2.0 0.2.1
g switch -q -c branch; commit "feat(packstation-worker): on a branch" $W; g switch -q main; commit "docs: meanwhile" $P; g merge -q --no-ff -m "Merge pull request #1" branch; due 0.2.0 0.3.0
echo "ok: a commit counts for the charts that it changed"

for wrong in "packstation 0.2.1" "packstation 0.1.0" "packstation-worker 0.1.1" "packstation-worker 0.2.0" "packstation 1.1.0" "packstation v0.2.0" "worker 0.1.0"; do
  ! checked $wrong || fail "$wrong is accepted"
done
for wrong in "" 1.2 v0.1.0 0.1.0-rc1 $'0.1.0\nx'; do refuses packstation "$wrong" "is not x.y.z"; done
refuses worker 0.1.0 "there is no chart 'worker'"

pushed packstation 0.2.0; before=$(digest packstation 0.2.0)
publish packstation 0.2.0 || fail "the second run"; says "packstation 0.2.0 exists already, with the same content"
[ "$(cat "$t/output")" = "digest=$before" ] || fail "the second run writes another digest"
commit "fix: later" $P; refuses packstation 0.2.0 "packstation 0.2.0 exists already, with other content"
[ "$(digest packstation 0.2.0)" = "$before" ] || fail "packstation 0.2.0 was replaced"
$ENGINE stop -t 1 $C >/dev/null; refuses packstation 0.3.0 "cannot find out whether packstation 0.3.0 exists already"
echo "ok: a version is never replaced"
