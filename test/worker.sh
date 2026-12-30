#!/usr/bin/env bash
# Tests the chart packstation-worker, and a backup and restore with a released file, see lib.sh. Needs 5 GB of memory.
. "$(dirname "$0")/lib.sh"

say "a worker"
# Until it has a release, scanner-clamav is a local image.
scanner_clamav=$(helm template test charts/packstation-worker --set config.worker.url=https://localhost:9443 --set secrets.joinToken=token | sed -n 's#^ *image: "\(.*/scanner-clamav[:@].*\)"$#\1#p' | sort -u)
if [ -n "$IMAGE" ] && $ENGINE image inspect "$scanner_clamav" >/dev/null 2>&1; then
  $ENGINE save "$scanner_clamav" -o "$t/scanner-clamav.tar" && kind load image-archive "$t/scanner-clamav.tar" --name $C || exit
fi
used() { k exec deployment/postgres -- psql -qtA -U postgres packstation -c "SELECT count(*) FROM components WHERE id = 'cmp_first' AND used_at > '$1'" | grep -qx 1; }
uses() { for _ in $(seq 75); do used "$1" && return; sleep 2; done; w logs deployment/packstation-worker --tail 5; return 1; }
begin=$(now); check "register a worker" joins first clamav
check "helm install" helm install packstation-worker charts/packstation-worker -n packstation-worker --set storage.className=test ${IMAGE:+--set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}"} \
  --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=packstation-join-token --set clamav.maxScanTime=21m
check "the scanner works" works "$begin"
check "ClamAV has the time limit" w exec deployment/packstation-worker-clamav -- grep -qx 'MaxScanTime 1260000' /var/log/clamav/clamd.conf
check "the worker uses its certificate" uses "$begin"
# The second file is the EICAR test file, in two parts so that virus scanners leave this file alone.
check "a service account with a token" service_account
check "the pages" reachable
check "a normal file is CLEAN" scanned normal.txt "nothing to see here" CLEAN PENDING_RELEASE
check "the EICAR test file is MALICIOUS" scanned eicar.txt 'X5O!P%@AP[4\PZX54(P^)7CC)7}$''EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*' MALICIOUS REJECTED
web=$(k get service packstation -o jsonpath='{.spec.clusterIP}'); port=$(k get service packstation-internal -o jsonpath='{.spec.clusterIP}')
check "a pod without a policy reaches it by address (control)" opens n2 packstation-worker a=b "$port" 9443
refused "a pod like ClamAV does not, by address" opens n3 packstation-worker "$(part clamav)" "$port" 9443
refused "a pod like the worker does not without its gate" opens n4 packstation-worker "$(part worker)" "$port" 9443
refused "a pod like the gate does not reach the pages" opens n5 packstation-worker "$(part gate)" "$web" 443
refused "another pod does not reach ClamAV" opens n6 packstation-worker a=b packstation-worker-clamav 8000
kubectl label --dry-run=server --overwrite namespace packstation-worker pod-security.kubernetes.io/enforce=restricted >"$t/restricted" 2>&1; cat "$t/restricted"
if grep -q '^Warning: packstation' "$t/restricted"; then bad "the worker runs with the Pod Security level restricted"; else ok "the worker runs with the Pod Security level restricted"; fi
begin=$(now); w rollout restart deployment/packstation-worker deployment/packstation-worker-clamav >/dev/null
check "after a restart, the scanner works" works "$begin"

say "signatures from a mirror with a private CA, through a proxy with a password"
o() { kubectl -n other "$@"; }
mirror() ( set -e
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj /CN=mirror -addext subjectAltName=DNS:mirror.other.svc -keyout "$t/mirror.key" -out "$t/mirror.crt"
  o create secret tls mirror --cert "$t/mirror.crt" --key "$t/mirror.key"; o create configmap mirror --from-file=test/mirror.py
  clamav=$(w get deployment packstation-worker-signatures -o jsonpath='{.spec.template.spec.containers[0].image}')
  o apply -f - <<Y
apiVersion: v1
kind: Pod
metadata: {name: mirror, labels: {app: mirror}}
spec:
  initContainers:
    - {name: files, image: "$clamav", command: [sh, -c, "cp /var/lib/clamav/*.cvd /mirror/"], volumeMounts: [{name: files, mountPath: /mirror}]}
  containers:
    - name: mirror
      image: docker.io/library/python:3.14-alpine
      command: [python, /test/mirror.py]
      readinessProbe: {tcpSocket: {port: 3128}, periodSeconds: 1}
      volumeMounts: [{name: files, mountPath: /mirror}, {name: test, mountPath: /test}, {name: tls, mountPath: /tls}]
  volumes: [{name: files, emptyDir: {}}, {name: test, configMap: {name: mirror}}, {name: tls, secret: {secretName: mirror}}]
---
apiVersion: v1
kind: Service
metadata: {name: mirror}
spec: {selector: {app: mirror}, ports: [{name: proxy, port: 3128}, {name: mirror, port: 8443}]}
Y
  o wait --for=condition=ready pod/mirror --timeout 180s )
check "a mirror and a proxy" mirror
kubectl create namespace closed >/dev/null; kubectl -n closed create secret generic proxy --from-literal=proxy='http://scan:a%23b@mirror.other.svc:3128' >/dev/null
kubectl -n closed create configmap company-ca --from-file=ca.crt="$t/mirror.crt" >/dev/null
# Only the pod with the signatures matters here. It can reach nothing but the proxy.
check "helm install" helm install packstation-worker charts/packstation-worker -n closed --set storage.className=test --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=none \
  --set secrets.proxy=proxy --set 'trustedCAs[0].configMap=company-ca' --set clamav.mirror=https://mirror.other.svc:8443 --set 'networkPolicy.signatures[0].ports[0].port=3128' --set 'clamav.resources.requests.cpu=1m'
loads() { for _ in $(seq 60); do o logs mirror | grep -q 'mirror 200 /daily.cvd\|mirror 304 /daily.cvd' && return; sleep 2; done; kubectl -n closed get pods; kubectl -n closed logs deployment/packstation-worker-signatures --tail 20; return 1; }
check "the mirror gets a request for the signatures" loads; o logs mirror | sort | uniq -c
[ -n "$(o logs mirror | grep 'proxy ok mirror.other.svc:8443')" ] && ok "it came through the proxy, with the password" || bad "it came through the proxy, with the password"
updated() { for _ in $(seq 30); do kubectl -n closed logs deployment/packstation-worker-signatures | grep -q 'daily.cvd database is up-to-date\|daily.cvd updated' && return; sleep 2; done; kubectl -n closed logs deployment/packstation-worker-signatures --tail 20; return 1; }
check "freshclam accepts the signatures" updated
kubectl delete namespace closed >/dev/null; o delete pod mirror >/dev/null

say "backup and restore, as in the README"
check "ada sets up the account" sets_up
check "ada is a releaser" k exec deployment/packstation -- packstation grant --role releaser --user "$(db -c "SELECT id FROM users WHERE subject = 'ada'")"
check "ada signs in" signs_in
k rollout restart deployment/packstation >/dev/null; check "restart" ready; check "the pages" reachable; check "ada signs in again" signs_in
file=$(db -c "SELECT id FROM submissions WHERE filename = 'normal.txt'")
releases() { local e; e=$(ada GET "submissions/$file" | grep -o 'evl_[A-Za-z0-9]*' | head -1)
  ada POST "submissions/$file/release" -d "{\"evaluation_id\": \"$e\", \"audience\": {\"uploader\": true}, \"reason\": \"test\"}" || { ada GET "submissions/$file"; return 1; }
  for _ in $(seq 30); do release=$(ada GET "submissions/$file" | field release_id); [ -z "$release" ] || return 0; sleep 1; done; ada GET "submissions/$file"; return 1; }
downloads() { curl -sS --fail-with-body --cacert "$t/tls.crt" -H "Authorization: Bearer $token" "https://localhost:18443/api/v1/releases/$release/content" >"$t/got" || { cat "$t/got"; return 1; }; [ "$(cat "$t/got")" = "nothing to see here" ]; }
check "ada releases the normal file" releases; check "the service account downloads it" downloads
backup() ( set -e; umask 077
  k exec deployment/postgres -- pg_dump -Fc -U postgres packstation >"$t/packstation.dump"
  k apply -f examples/volumes.yaml; k wait --for=condition=ready pod/volumes --timeout 60s
  k exec volumes -- tar -c -C /volumes --exclude lost+found keys quarantine release >"$t/volumes.tar"
  k delete pod volumes )
check "backup while Packstation runs" backup; tar -tf "$t/volumes.tar" | head -20
kubectl delete namespace packstation >/dev/null; kubectl create namespace packstation >/dev/null
restore() ( set -e
  passwords; certificate second
  k apply -f examples/postgres.yaml; k rollout status deployment/postgres --timeout 120s
  k exec -i deployment/postgres -- pg_restore --exit-on-error -U postgres -d packstation <"$t/packstation.dump"
  once install restored,--yes --timeout 30m; once upgrade block-user,owner
  k apply -f examples/volumes.yaml; k wait --for=condition=ready pod/volumes --timeout 60s
  k exec -i volumes -- tar -x -C /volumes <"$t/volumes.tar"
  k delete pod volumes )
check "restore in a new namespace, with new passwords" restore; grep -A20 '^restore mode is on' "$t/out"
[ "$(db -c "SELECT count(*) FROM users WHERE id = 'usr_owner' AND blocked_at IS NOT NULL")" = 1 ] && ok "the former admin is blocked" || bad "the former admin is blocked"
[ -z "$(k get pod -l app.kubernetes.io/instance=packstation -o name)" ] && ok "Packstation is still stopped" || bad "Packstation is still stopped"
check "helm upgrade" install upgrade; check "ready" ready
[ "$(ca)" = "$first" ] && ok "the CA is the same" || bad "the CA is the same"
check "the pages" reachable; check "ada signs in with the old password" signs_in
at=$(ada GET restore | field restored_at); [ -n "$at" ] && ok "restore mode is on" || bad "restore mode is on"
[ "$(curl -s -o /dev/null -w '%{http_code}' --cacert "$t/tls.crt" -H "Authorization: Bearer $token" "https://localhost:18443/api/v1/releases/$release/content")" = 503 ] && ok "nobody can download in restore mode" || bad "nobody can download in restore mode"
check "ada ends restore mode" ada POST restore/finish -d "{\"restored_at\": \"$at\"}"
downloads >"$t/out" 2>&1; grep -q release_paused "$t/out" && ok "the release is paused" || { bad "the release is paused"; cat "$t/out"; }
check "ada confirms it" ada POST "releases/$release/confirm" -d '{}'; check "the file is the same" downloads
check "the worker connects without a new join token" uses "$(date -u -d '+1 minute' +%FT%TZ)"
check "and scans a new file" scanned after.txt "after the restore" CLEAN PENDING_RELEASE

say "the key for local users in a Secret"
volume packstation-keys 'cat /v/local.key' >"$t/local-key" 2>/dev/null; k create secret generic packstation-local-key --from-file=local-key="$t/local-key" >/dev/null
stop >/dev/null; volume packstation-keys 'rm /v/local.key' >/dev/null
check "helm upgrade" install upgrade --set secrets.localKey=packstation-local-key; check "ready" ready; check "the pages" reachable; check "ada signs in with the same key" signs_in
[ "$(volume packstation-keys 'ls /v')" = ca.pem ] && ok "no other key was created" || bad "no other key was created"
check "helm upgrade without the Secret" install upgrade; check "it does not start with another key" says ca 'local.key is missing, but local users have an authenticator app'
end
