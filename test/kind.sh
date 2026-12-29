#!/usr/bin/env bash
# Tests the chart on a new cluster with kind, and deletes the cluster at the end. Needs kind, kubectl, helm, openssl, python3 and curl.
#
#   test/kind.sh                                        with the published image of the chart
#   IMAGE=localhost/packstation:trial test/kind.sh      with a local image
#
# ENGINE=docker for Docker, KEEP=1 keeps the cluster, WORKER=no leaves out the worker, which needs 5 GB of memory
set -uo pipefail
cd "$(dirname "$0")/.." || exit
IMAGE=${IMAGE:-} ENGINE=${ENGINE:-podman} WORKER=${WORKER:-yes} C=packstation-test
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
check() { local what=$1; shift; if "$@" >"$t/out" 2>&1; then ok "$what"; else bad "$what"; tail -5 "$t/out"; fi; }
refused() { local what=$1; shift; "$@" >"$t/out" 2>&1; if [ $? = 1 ]; then ok "$what"; else bad "$what"; tail -5 "$t/out"; fi; }
ready() { k rollout status deployment/packstation --timeout "${1:-90s}"; }
gone() { k wait --for=delete pod -l app.kubernetes.io/instance=packstation --timeout 90s; }
stop() { k scale deployment/packstation --replicas 0 && gone; }
start() { k scale deployment/packstation --replicas 1 && ready "$@"; }
install() { helm "$1" packstation charts/packstation -n packstation -f examples/trial.yaml --set storage.className=test ${IMAGE:+--set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}"} "${@:2}"; }
once() { install "$1" --set "command={$2}" && k logs job/packstation-command; } # install or upgrade, command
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
owner=$(openssl rand -hex 24) runtime=$(openssl rand -hex 24)
k create secret generic packstation-database --from-literal=owner-password="$owner" --from-literal=password="$runtime" \
  --from-literal=migration-url="postgres://packstation_owner:$owner@postgres/packstation?sslmode=disable" --from-literal=url="postgres://packstation:$runtime@postgres/packstation?sslmode=disable" >/dev/null
k create secret generic packstation-local-key --from-literal=local-key="$(openssl rand -base64 32)" >/dev/null
certificate first; k apply -f examples/postgres.yaml >/dev/null
check "the database starts" k rollout status deployment/postgres --timeout 180s
check "helm install" install install
check "Packstation is ready" ready
check "the first admin" k exec deployment/packstation -- packstation init --admin-user ada
setup=$(sed -n 's/^setup code: //p' "$t/out")
forwards
check "the setup page through port-forward" curl -sf --cacert "$t/tls.crt" -o /dev/null https://localhost:18443/setup
first=$(ca); echo "CA: ${first:0:12}"

say "Pod Security"
k run root --restart Never --image $BUSYBOX --command -- true >/dev/null
kubectl label --dry-run=server --overwrite namespace packstation pod-security.kubernetes.io/enforce=restricted >"$t/restricted" 2>&1; cat "$t/restricted"
check "a pod that runs as root breaks the level restricted (control)" grep -q '^Warning: root' "$t/restricted"
if grep -q '^Warning: packstation' "$t/restricted"; then bad "Packstation does not"; else ok "Packstation does not"; fi
k delete pod root >/dev/null

say "NetworkPolicies"
check "another namespace reaches the pages" opens web other a=b packstation.packstation 443
refused "another namespace does not reach the port for workers" opens w1 other a=b packstation-internal.packstation 9443
check "the namespace of the workers does" opens w2 packstation-worker a=b packstation-internal.packstation 9443
refused "another pod does not reach the database" opens d1 packstation a=b postgres 5432
check "a pod with the label of Packstation does" opens d2 packstation app.kubernetes.io/name=packstation,app.kubernetes.io/instance=packstation-command postgres 5432
# Not a port of the node: Kubernetes always allows the traffic between a pod and its own node.
check "a pod without a policy reaches port 9153 of the name server (control)" opens e1 packstation a=b kube-dns.kube-system 9153
refused "Packstation does not" opens e2 packstation app.kubernetes.io/name=packstation,app.kubernetes.io/instance=packstation-command kube-dns.kube-system 9153

say "restart and rights of the volumes"
k delete pod -l app.kubernetes.io/instance=packstation --wait >/dev/null; check "ready after a restart" ready
k patch deployment packstation -p '{"spec":{"template":{"spec":{"securityContext":{"fsGroupChangePolicy":"Always"}}}}}' >/dev/null
check "with fsGroupChangePolicy Always, the CA is refused with its path (control)" says ca 'ca.pem: other users can read'
k rollout undo deployment/packstation >/dev/null; stop >/dev/null
volume packstation-keys 'chown 0:0 /v; chmod 755 /v; chmod 644 /v/ca.pem'; volume packstation-quarantine 'chown 0:0 /v; chmod -R go+rX /v'
k scale deployment/packstation --replicas 1 >/dev/null
check "restored volumes are refused" says ca 'ca.pem: other users can read'
stop >/dev/null; k apply -f examples/repair-volumes.yaml >/dev/null
check "repair-volumes.yaml" k wait --for=condition=complete job/repair-volumes --timeout 60s
check "ready after the repair" start
k delete pod -l app.kubernetes.io/instance=packstation --wait >/dev/null; check "and after another restart" ready
[ "$(ca)" = "$first" ] && ok "the CA is the same" || bad "the CA is the same"

say "certificate and settings"
certificate second
served() { forwards; openssl s_client -connect localhost:18443 </dev/null 2>/dev/null | grep -q 'CN *= *second'; }
renewed() { for _ in $(seq 50); do served && return; done; return 1; }
check "a renewed certificate is used" renewed
[ "$(k get pod -l app.kubernetes.io/instance=packstation -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" = 0 ] && ok "without a restart" || bad "without a restart"
before=$(k get pod -l app.kubernetes.io/instance=packstation -o name)
check "helm upgrade with another setting" install upgrade --set config.ui.timeZone=Europe/Berlin; check "ready" ready
[ "$(k get pod -l app.kubernetes.io/instance=packstation -o name)" != "$before" ] && ok "it started again" || bad "it started again"

say "a private CA"
# Packstation is its own identity provider here: it has a private certificate, and answers with 404.
k create configmap company-ca --from-file=company.pem="$t/tls.crt" >/dev/null
provider() { install upgrade --set config.auth.oidc.issuer=https://localhost:8443 --set "config.auth.oidc.apiAudiences={packstation}" "$@" && ready; }
check "helm upgrade with an identity provider" provider
check "without trustedCAs, its certificate is refused (control)" says packstation "certificate signed by unknown authority"
check "helm upgrade with trustedCAs" provider --set trustedCAs[0].configMap=company-ca --set trustedCAs[0].key=company.pem
check "its certificate is trusted" says packstation "identity provider.*404 Not Found"

if [ "$WORKER" = yes ]; then
  say "a worker"
  w() { kubectl -n packstation-worker "$@"; }
  joins() { # name of the worker: registers it as the page for workers does, and saves its join token
    local token; token=pkj_$( { volume packstation-keys 'cat /v/ca.pem' | openssl x509 -outform DER | openssl dgst -sha256 -binary; openssl rand 32; } | base64 -w0 | tr '+/' '-_' | tr -d =)
    k exec -i deployment/postgres -- psql -q -v ON_ERROR_STOP=1 -U postgres packstation <<SQL || return
INSERT INTO components (id, kind, name, scanners, created_at) VALUES ('cmp_$1', 'worker', '$1', '{clamav}', now());
INSERT INTO join_tokens (hash, component_id, created_at, expires_at) VALUES (sha256('$token'), 'cmp_$1', now(), now() + interval '1 hour');
SQL
    w create secret generic packstation-join-token --from-literal=join-token="$token" >/dev/null; }
  works() { for _ in $(seq 120); do w logs deployment/packstation-worker --since-time "$1" 2>/dev/null | grep -q 'the scanner works' && return; sleep 2; done; w get pods; w logs deployment/packstation-worker --tail 5; w logs deployment/packstation-worker-clamav --tail 5; return 1; }
  used() { k exec deployment/postgres -- psql -qtA -U postgres packstation -c "SELECT count(*) FROM components WHERE id = 'cmp_first' AND used_at > '$1'" | grep -qx 1; }
  uses() { for _ in $(seq 75); do used "$1" && return; sleep 2; done; w logs deployment/packstation-worker --tail 5; return 1; }
  now() { date -u +%FT%TZ; }
  begin=$(now); check "register a worker" joins first
  check "helm install" helm install packstation-worker charts/packstation-worker -n packstation-worker --set storage.className=test ${IMAGE:+--set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}"} \
    --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=packstation-join-token
  check "the scanner works" works "$begin"
  check "the worker uses its certificate" uses "$begin"
  # A service account uploads two files. The second one is the EICAR test file, in two parts so that virus scanners leave this file alone.
  token=pks_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d =)
  check "a service account with a token" k exec deployment/postgres -- psql -q -v ON_ERROR_STOP=1 -U postgres packstation -c "
INSERT INTO users (id, issuer, subject, name) VALUES ('usr_test', 'service', 'test', 'test'), ('usr_owner', 'local', 'owner', 'owner');
INSERT INTO service_accounts (user_id, responsible_groups, responsible_users) VALUES ('usr_test', '{}', '{usr_owner}');
INSERT INTO grants (id, role, user_id) VALUES ('grt_test', 'submitter', 'usr_test');
INSERT INTO service_tokens (id, user_id, name, hash, destination, networks, created_at, expires_at) VALUES ('tok_test', 'usr_test', 'test', sha256('$token'), 'central', '{}', now(), now() + interval '1 hour')"
  check "the pages after the upgrade" reachable
  api() { curl -sS --fail-with-body --cacert "$t/tls.crt" -H "Authorization: Bearer $token" -X "$1" "https://localhost:18443/api/v1/submissions$2" "${@:3}"; }
  scanned() { # name, content, result, state
    local id all; id=$(api POST "" -H 'Content-Type: application/json' -d "{\"filename\": \"$1\"}" | grep -o '"id": *"[^"]*"' | head -1 | cut -d'"' -f4)
    [ -n "$id" ] && printf %s "$2" | api PUT "/$id/content" -H 'Content-Type: application/octet-stream' --data-binary @- || return
    for _ in $(seq 60); do all=$(api GET "/$id/inspections"); grep -q '"verdict"' <<<"$all" && break; sleep 2; done
    grep -q "\"verdict\": *\"$3\"" <<<"$all" || { echo "$all"; api GET "/$id"; return 1; }
    for _ in $(seq 15); do [ "$(api GET "/$id" | field state)" != "$4" ] || return 0; sleep 2; done; echo "$all"; api GET "/$id"; return 1; }
  check "a normal file is CLEAN" scanned normal.txt "nothing to see here" CLEAN PENDING_RELEASE
  check "the EICAR test file is MALICIOUS" scanned eicar.txt 'X5O!P%@AP[4\PZX54(P^)7CC)7}$''EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*' MALICIOUS REJECTED
  part() { echo "app.kubernetes.io/name=packstation-worker,app.kubernetes.io/instance=packstation-worker,app.kubernetes.io/component=$1"; }
  web=$(k get service packstation -o jsonpath='{.spec.clusterIP}'); port=$(k get service packstation-internal -o jsonpath='{.spec.clusterIP}')
  check "a pod without a policy reaches it by address (control)" opens n2 packstation-worker a=b "$port" 9443
  refused "a pod like ClamAV does not, by address" opens n3 packstation-worker "$(part clamav)" "$port" 9443
  refused "a pod like the worker does not without its gate" opens n4 packstation-worker "$(part worker)" "$port" 9443
  refused "a pod like the gate does not reach the pages" opens n5 packstation-worker "$(part gate)" "$web" 443
  refused "another pod does not reach ClamAV" opens n6 packstation-worker a=b packstation-worker-clamav 3310
  kubectl label --dry-run=server --overwrite namespace packstation-worker pod-security.kubernetes.io/enforce=restricted >"$t/restricted" 2>&1; cat "$t/restricted"
  if grep -q '^Warning: packstation' "$t/restricted"; then bad "the worker runs with the Pod Security level restricted"; else ok "the worker runs with the Pod Security level restricted"; fi
  begin=$(now); w rollout restart deployment/packstation-worker deployment/packstation-worker-clamav >/dev/null
  check "after a restart, the scanner works" works "$begin"
fi

say "backup and restore, as in the README"
# With a worker, there is a file that ada released before the backup.
check "the pages" reachable; check "ada sets up the account" sets_up
if [ "$WORKER" = yes ]; then
  check "ada is a releaser" k exec deployment/packstation -- packstation grant --role releaser --user "$(db -c "SELECT id FROM users WHERE subject = 'ada'")"
  check "ada signs in" signs_in
  file=$(db -c "SELECT id FROM submissions WHERE filename = 'normal.txt'")
  releases() { local e; e=$(ada GET "submissions/$file" | grep -o 'evl_[A-Za-z0-9]*' | head -1)
    ada POST "submissions/$file/release" -d "{\"evaluation_id\": \"$e\", \"audience\": {\"uploader\": true}, \"reason\": \"test\"}" || { ada GET "submissions/$file"; return 1; }
    for _ in $(seq 30); do release=$(ada GET "submissions/$file" | field release_id); [ -z "$release" ] || return 0; sleep 1; done; ada GET "submissions/$file"; return 1; }
  downloads() { curl -sS --fail-with-body --cacert "$t/tls.crt" -H "Authorization: Bearer $token" "https://localhost:18443/api/v1/releases/$release/content" >"$t/got" || { cat "$t/got"; return 1; }; [ "$(cat "$t/got")" = "nothing to see here" ]; }
  check "ada releases the normal file" releases; check "the service account downloads it" downloads
fi
backup() ( set -e; umask 077
  k exec deployment/postgres -- pg_dump -Fc -U postgres packstation >"$t/packstation.dump"
  k apply -f examples/volumes.yaml; k wait --for=condition=ready pod/volumes --timeout 60s
  k exec volumes -- tar -c -C /volumes --exclude lost+found keys quarantine release >"$t/volumes.tar"
  k delete pod volumes
  k get secret packstation-database packstation-local-key packstation-tls -o yaml >"$t/secrets.yaml" )
check "backup while Packstation runs" backup; tar -tf "$t/volumes.tar" | head -20
kubectl delete namespace packstation >/dev/null; kubectl create namespace packstation >/dev/null
restore() ( set -e
  python3 - "$t/secrets.yaml" <<'P'
import re, sys
s = open(sys.argv[1]).read(); open(sys.argv[1], "w").write(re.sub(r"(?m)^    (uid|resourceVersion|creationTimestamp): .*\n", "", s))
P
  k apply -f "$t/secrets.yaml" -f examples/postgres.yaml; k rollout status deployment/postgres --timeout 120s
  k exec -i deployment/postgres -- pg_restore --exit-on-error -U postgres -d packstation <"$t/packstation.dump"
  once install restored,--yes
  k apply -f examples/volumes.yaml; k wait --for=condition=ready pod/volumes --timeout 60s
  k exec -i volumes -- tar -x -C /volumes <"$t/volumes.tar"
  k delete pod volumes )
check "restore in a new namespace" restore; grep -A20 '^restore mode is on' "$t/out"
[ -z "$(k get pod -l app.kubernetes.io/instance=packstation -o name)" ] && ok "Packstation is still stopped" || bad "Packstation is still stopped"
check "helm upgrade" install upgrade; check "ready" ready
[ "$(ca)" = "$first" ] && ok "the CA is the same" || bad "the CA is the same"
check "the pages" reachable; check "ada signs in with the old password" signs_in
at=$(ada GET restore | field restored_at); [ -n "$at" ] && ok "restore mode is on" || bad "restore mode is on"
if [ "$WORKER" = yes ]; then refused "nobody can download in restore mode" curl -sS -o /dev/null --fail --cacert "$t/tls.crt" -H "Authorization: Bearer $token" "https://localhost:18443/api/v1/releases/$release/content"; fi
check "ada ends restore mode" ada POST restore/finish -d "{\"restored_at\": \"$at\"}"
if [ "$WORKER" = yes ]; then
  downloads >"$t/out" 2>&1; grep -q release_paused "$t/out" && ok "the release is paused" || { bad "the release is paused"; cat "$t/out"; }
  check "ada confirms it" ada POST "releases/$release/confirm" -d '{}'; check "the file is the same" downloads
  check "the worker connects without a new join token" uses "$(date -u -d '+1 minute' +%FT%TZ)"
  check "and scans a new file" scanned after.txt "after the restore" CLEAN PENDING_RELEASE
fi

say "uninstall and install again"
helm uninstall packstation -n packstation >/dev/null; gone >/dev/null
check "the volumes are still there" k get pvc packstation-keys packstation-quarantine packstation-release
check "helm install" install install; check "ready" ready
[ "$(ca)" = "$first" ] && ok "the CA is the same" || bad "the CA is the same"
[ "$WORKER" != yes ] || check "the worker connects again" uses "$(date -u -d '+1 minute' +%FT%TZ)"

say "a lost CA"
k exec deployment/postgres -- psql -q -U postgres packstation -c "INSERT INTO components (id, kind, name, scanners, created_at) VALUES ('cmp_TEST', 'worker', 'test', '{clamav}', now())" || bad "register a worker"
stop >/dev/null; volume packstation-keys 'mv /v/ca.pem /v/lost'; k scale deployment/packstation --replicas 1 >/dev/null
check "with a worker and without its CA, it does not start, and the log contains the reason" says ca 'ca.pem is missing, but workers are registered'
check "helm upgrade with the command ca replace" once upgrade ca,replace; grep '^created' "$t/out"
check "helm upgrade" install upgrade; check "ready with the new CA" ready
[ "$(ca)" != "$first" ] && ok "it is another CA" || bad "it is another CA"
kill $forward 2>/dev/null
echo; [ $failed = 0 ] && echo "all passed (${SECONDS}s)" || { echo "something failed (${SECONDS}s)"; k get pods,events | tail -30; }
exit $failed
