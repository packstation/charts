# shellcheck shell=bash
# For the tests in this directory: the functions, a new cluster with kind, and an installation as in the README. The cluster is
# deleted at the end. Needs kind, kubectl, helm, openssl, python3 and curl.
#
#   test/central.sh                                        with the published image of the chart
#   IMAGE=localhost/packstation:trial test/central.sh      with a local image
#
# ENGINE=docker for Docker, KEEP=1 keeps the cluster
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit
IMAGE=${IMAGE:-} ENGINE=${ENGINE:-podman} C=packstation-test-$(basename "$0" .sh)
NODE=docker.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
BUSYBOX=docker.io/library/busybox:1.37
[ "$ENGINE" = docker ] || export KIND_EXPERIMENTAL_PROVIDER=$ENGINE
t=$(mktemp -d) || exit; export KUBECONFIG=$t/kubeconfig; failed=0 forward= release=none
trap '[ -n "${KEEP:-}" ] || kind delete cluster -q --name $C; rm -rf "${t:?}"' EXIT
trap 'exit 1' INT TERM
k() { kubectl -n packstation "$@"; }
say() { printf '\n== %s (%ds)\n' "$1" "$SECONDS"; }
ok() { echo "ok      $1"; }
bad() { echo "FAILED  $1"; failed=1; }
check() { local what=$1; shift; if "$@" >"$t/out" 2>&1; then ok "$what"; else bad "$what"; tail -40 "$t/out"; fi; }
refused() { local what=$1; shift; "$@" >"$t/out" 2>&1; if [ $? = 1 ]; then ok "$what"; else bad "$what"; tail -5 "$t/out"; fi; }
ready() { k rollout status deployment/packstation --timeout "${1:-90s}" || { waits; return 1; }; }
waits() { # what the pod of Packstation waits for
  local pod c; pod=$(k get pod -l app.kubernetes.io/instance=packstation -o jsonpath='{.items[0].metadata.name}'); k get pods -o wide
  k get events --field-selector "involvedObject.name=$pod"; for c in migrate ca packstation; do echo "log of $c:"; k logs "$pod" -c $c --timestamps --tail 5; done; }
gone() { k wait --for=delete pod -l app.kubernetes.io/instance=packstation --timeout 90s; }
stop() { k scale deployment/packstation --replicas 0 && gone; }
start() { k scale deployment/packstation --replicas 1 && ready "$@"; }
install() { helm "$1" packstation charts/packstation -n packstation -f examples/trial.yaml --set storage.className=test ${IMAGE:+--set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}"} "${@:2}"; }
once() { install "$1" --set "command={$2}" "${@:3}" && k logs job/packstation-command; } # install or upgrade, command
ended() { # namespace, pod: waits for its end and removes it. 0: it was successful, 1: it was not, 2: it has not ended
  local phase=; for _ in $(seq 60); do phase=$(kubectl -n "$1" get pod "$2" -o jsonpath='{.status.phase}'); case $phase in Succeeded | Failed) break ;; esac; sleep 1; done
  kubectl -n "$1" logs "$2"; kubectl -n "$1" delete pod "$2" --wait >/dev/null
  case $phase in Succeeded) return 0 ;; Failed) return 1 ;; *) return 2 ;; esac; }
opens() { # name, namespace, labels, host, port: whether a pod reaches it. It waits first, because the network plugin has to see a new pod.
  kubectl -n "$2" run "$1" --restart Never --image $BUSYBOX --labels "$3" --command -- sh -c "sleep 5; timeout 20 nc -z -w 4 $4 $5" >/dev/null && ended "$2" "$1"; }
volume() { # claim, command: runs it as root on a volume
  k run volume --restart Never --image $BUSYBOX --overrides "{\"spec\":{\"containers\":[{\"name\":\"volume\",\"image\":\"$BUSYBOX\",\"command\":[\"sh\",\"-ec\",\"$2\"],\"volumeMounts\":[{\"name\":\"v\",\"mountPath\":\"/v\"}]}],\"volumes\":[{\"name\":\"v\",\"persistentVolumeClaim\":{\"claimName\":\"$1\"}}]}}" >/dev/null && ended packstation volume; }
ca() { volume packstation-keys 'sha256sum /v/ca.pem | cut -c1-64'; }
says() { # container, text: waits until the log of the pod contains the text
  for _ in $(seq 40); do k logs -l app.kubernetes.io/instance=packstation -c "$1" --tail 20 2>/dev/null | tee "$t/log" | grep -q -- "$2" && return; sleep 1.5; done; cat "$t/log"; return 1; }
forwards() { # connects port 18443 with the pod that runs now. It waits for the end of the last connection, which has the port.
  [ -z "$forward" ] || { kill "$forward"; wait "$forward"; } 2>/dev/null
  k port-forward service/packstation 18443:443 >/dev/null 2>&1 & forward=$!; sleep 2.5; }
certificate() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=$1" -addext subjectAltName=DNS:localhost -keyout "$t/tls.key" -out "$t/tls.crt" 2>/dev/null
  k create secret tls packstation-tls --cert "$t/tls.crt" --key "$t/tls.key" --dry-run=client -o yaml | k apply -f - >/dev/null; }

db() { k exec -i deployment/postgres -- psql -qtA -v ON_ERROR_STOP=1 -U postgres packstation "$@"; }
reachable() { for _ in $(seq 10); do forwards; curl -sf --cacert "$t/tls.crt" -o /dev/null https://localhost:18443/readyz && return; done; return 1; }
field() { grep -o "\"$1\": *\"[^\"]*\"" | head -1 | cut -d'"' -f4; }
otp() { python3 -c 'import base64, hmac, struct, sys, time
h = hmac.digest(base64.b32decode(sys.argv[1].replace(" ", "")), struct.pack(">Q", int(time.time()) // 30), "sha1"); o = h[19] & 15
print("%06d" % ((int.from_bytes(h[o:o + 4], "big") & 0x7fffffff) % 10**6))' "$1"; }
ada() { # method, path: a request of the first admin in a browser
  curl -sS --fail-with-body --cacert "$t/tls.crt" -b "$t/ada" -c "$t/ada" -H 'Origin: https://localhost:8443' -H 'Content-Type: application/json' -X "$1" "https://localhost:18443/api/v1/$2" "${@:3}"; }
sets_up() { secret=$(ada POST setup -d "{\"setup_code\": \"$setup\"}" | field secret); [ -n "$secret" ] &&
  ada POST setup/finish -d "{\"setup_code\": \"$setup\", \"password\": \"a password for the test\", \"code\": \"$(otp "$secret")\"}"; }
signs_in() { sleep $((31 - $(date +%s) % 30)) # each code works once
  ada POST session -d "{\"username\": \"ada\", \"password\": \"a password for the test\", \"code\": \"$(otp "$secret")\"}"; }

# For the tests with a worker
w() { kubectl -n packstation-worker "$@"; }
joins() { # name of the worker, its scanner: registers it as the page for workers does, and saves its join token
  local token; token=pkj_$( { volume packstation-keys 'cat /v/ca.pem' | openssl x509 -outform DER | openssl dgst -sha256 -binary; openssl rand 32; } | base64 -w0 | tr '+/' '-_' | tr -d =)
  k exec -i deployment/postgres -- psql -q -v ON_ERROR_STOP=1 -U postgres packstation <<SQL || return
INSERT INTO components (id, kind, name, scanners, created_at) VALUES ('cmp_$1', 'worker', '$1', '{$2}', now());
INSERT INTO join_tokens (hash, component_id, created_at, expires_at) VALUES (sha256('$token'), 'cmp_$1', now(), now() + interval '1 hour');
SQL
  w create secret generic packstation-join-token --from-literal=join-token="$token" >/dev/null; }
works() { for _ in $(seq 120); do w logs deployment/packstation-worker --since-time "$1" 2>/dev/null | grep -q 'the scanner works' && return; sleep 2; done; w get pods; w logs -l app.kubernetes.io/instance=packstation-worker --prefix --tail 5; return 1; }
now() { date -u +%FT%TZ; }
token=pks_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d =)
service_account() { k exec deployment/postgres -- psql -q -v ON_ERROR_STOP=1 -U postgres packstation -c "
INSERT INTO users (id, issuer, subject, name) VALUES ('usr_test', 'service', 'test', 'test'), ('usr_owner', 'local', 'owner', 'owner');
INSERT INTO service_accounts (user_id, responsible_groups, responsible_users) VALUES ('usr_test', '{}', '{usr_owner}');
INSERT INTO grants (id, role, user_id) VALUES ('grt_test', 'submitter', 'usr_test');
INSERT INTO service_tokens (id, user_id, name, hash, destination, networks, created_at, expires_at) VALUES ('tok_test', 'usr_test', 'test', sha256('$token'), 'central', '{}', now(), now() + interval '1 hour')"; }
api() { curl -sS --fail-with-body --cacert "$t/tls.crt" -H "Authorization: Bearer $token" -X "$1" "https://localhost:18443/api/v1/submissions$2" "${@:3}"; }
scanned() { # name, content, result, state
  local id all; id=$(api POST "" -H 'Content-Type: application/json' -d "{\"filename\": \"$1\"}" | grep -o '"id": *"[^"]*"' | head -1 | cut -d'"' -f4)
  [ -n "$id" ] && printf %s "$2" | api PUT "/$id/content" -H 'Content-Type: application/octet-stream' --data-binary @- || return
  for _ in $(seq 60); do all=$(api GET "/$id/inspections"); grep -q '"verdict"' <<<"$all" && break; sleep 2; done
  grep -q "\"verdict\": *\"$3\"" <<<"$all" || { echo "$all"; api GET "/$id"; return 1; }
  for _ in $(seq 15); do [ "$(api GET "/$id" | field state)" != "$4" ] || return 0; sleep 2; done; echo "$all"; api GET "/$id"; return 1; }
part() { echo "app.kubernetes.io/name=packstation-worker,app.kubernetes.io/instance=packstation-worker,app.kubernetes.io/component=$1"; }

end() { kill "$forward" 2>/dev/null
  echo; [ $failed = 0 ] && echo "all passed (${SECONDS}s)" || { echo "something failed (${SECONDS}s)"; k get pods,events | tail -30; }
  exit $failed; }

say "cluster"
kind create cluster -q --name $C --image $NODE --wait 120s || exit
if [ -n "$IMAGE" ]; then
  $ENGINE save "$IMAGE" -o "$t/image.tar" && kind load image-archive "$t/image.tar" --name $C || exit
fi
# The volumes that kind makes by default ignore fsGroup. These do not.
kubectl apply -f - >/dev/null <<'Y'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: test, annotations: {defaultVolumeType: local}}
provisioner: rancher.io/local-path
volumeBindingMode: WaitForFirstConsumer
Y
for n in packstation packstation-worker other; do kubectl create namespace $n >/dev/null; done

say "installation, as in the README"
passwords() { local owner runtime; owner=$(openssl rand -hex 24) runtime=$(openssl rand -hex 24)
  k create secret generic packstation-database --from-literal=owner-password="$owner" --from-literal=password="$runtime" \
  --from-literal=migration-url="postgres://packstation_owner:$owner@postgres/packstation?sslmode=disable" --from-literal=url="postgres://packstation:$runtime@postgres/packstation?sslmode=disable" >/dev/null; }
passwords
certificate first; k apply -f examples/postgres.yaml >/dev/null
check "the database starts" k rollout status deployment/postgres --timeout 180s
check "helm install" install install
check "Packstation is ready" ready
check "the first admin" k exec deployment/packstation -- packstation init --admin-user ada
setup=$(sed -n 's/^setup code: //p' "$t/out")
forwards
check "the setup page through port-forward" curl -sf --cacert "$t/tls.crt" -o /dev/null https://localhost:18443/setup
first=$(ca); echo "CA: ${first:0:12}"

