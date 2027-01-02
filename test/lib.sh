# shellcheck shell=bash
# The start of every test with a cluster: it loads the helpers, creates a cluster with kind, and installs Packstation as in the
# README. README.md in this directory says which test checks what, and how to run it.
#
# A failed check does not end the test. The others still run, and "finish" at the end of each test reports the failure.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit

# What you can set, see README.md
IMAGE=${IMAGE:-}
ENGINE=${ENGINE:-podman}
KEEP=${KEEP:-}

NODE_IMAGE=docker.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=docker.io/library/busybox:1.37

cluster=packstation-test-$(basename "$0" .sh)
tmp=$(mktemp -d) || exit

. test/lib/checks.sh
. test/lib/cluster.sh
. test/lib/packstation.sh
. test/lib/requests.sh
. test/lib/worker.sh

trap clean_up EXIT
trap 'exit 1' INT TERM

section "cluster"
create_cluster || exit

section "installation, as in the README"
create_database_passwords
create_certificate first
kubectl -n packstation apply -f examples/postgres.yaml >/dev/null
check "the database starts" kubectl -n packstation rollout status deployment/postgres --timeout 180s
check "helm install" helm_packstation install
check "Packstation is ready" is_ready
check "the first admin" kubectl -n packstation exec deployment/packstation -- packstation init --admin-user ada
setup_code=$(sed -n 's/^setup code: //p' "$tmp/out")
forward_port
check "the setup page through port-forward" curl -sf --cacert "$tmp/tls.crt" -o /dev/null https://localhost:18443/setup
first_ca=$(ca_checksum)
echo "CA: ${first_ca:0:12}"
