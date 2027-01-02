#!/usr/bin/env bash
# Tests the chart packstation-worker, and a backup and restore with a released file, see lib.sh. Needs 5 GB of memory.
. "$(dirname "$0")/lib.sh"

section "a worker"
used() { kubectl -n packstation exec deployment/postgres -- psql -qtA -U postgres packstation -c "SELECT count(*) FROM components WHERE id = 'cmp_first' AND used_at > '$1'" | grep -qx 1; }
uses() { for _ in $(seq 75); do used "$1" && return; sleep 2; done; kubectl -n packstation-worker logs deployment/packstation-worker --tail 5; return 1; }
begin=$(now); check "register a worker" register_worker first clamav
check "helm install" helm install packstation-worker charts/packstation-worker -n packstation-worker --set storage.className=test "${image_options[@]}" \
  --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=packstation-join-token --set clamav.maxScanTime=21m
check "the scanner works" scanner_works "$begin"
check "ClamAV has the time limit" kubectl -n packstation-worker exec deployment/packstation-worker-clamav -- grep -qx 'MaxScanTime 1260000' /var/log/clamav/clamd.conf
check "the worker uses its certificate" uses "$begin"
# The second file is the EICAR test file, in two parts so that virus scanners leave this file alone.
check "a service account with a token" create_service_account
check "the pages" pages_answer
check "a normal file is CLEAN" upload_gives normal.txt "nothing to see here" CLEAN PENDING_RELEASE
check "the EICAR test file is MALICIOUS" upload_gives eicar.txt 'X5O!P%@AP[4\PZX54(P^)7CC)7}$''EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*' MALICIOUS REJECTED
web=$(kubectl -n packstation get service packstation -o jsonpath='{.spec.clusterIP}'); port=$(kubectl -n packstation get service packstation-internal -o jsonpath='{.spec.clusterIP}')
check "a pod without a policy reaches it by address (control)" can_connect n2 packstation-worker a=b "$port" 9443
refused "a pod like ClamAV does not, by address" can_connect n3 packstation-worker "$(worker_labels clamav)" "$port" 9443
refused "a pod like the worker does not without its gate" can_connect n4 packstation-worker "$(worker_labels worker)" "$port" 9443
refused "a pod like the gate does not reach the pages" can_connect n5 packstation-worker "$(worker_labels gate)" "$web" 443
refused "another pod does not reach ClamAV" can_connect n6 packstation-worker a=b packstation-worker-clamav 8000
kubectl label --dry-run=server --overwrite namespace packstation-worker pod-security.kubernetes.io/enforce=restricted >"$tmp/restricted" 2>&1; cat "$tmp/restricted"
if grep -q '^Warning: packstation' "$tmp/restricted"; then bad "the worker runs with the Pod Security level restricted"; else ok "the worker runs with the Pod Security level restricted"; fi
begin=$(now); kubectl -n packstation-worker rollout restart deployment/packstation-worker deployment/packstation-worker-clamav >/dev/null
check "after a restart, the scanner works" scanner_works "$begin"

section "signatures from a mirror with a private CA, through a proxy with a password"
o() { kubectl -n other "$@"; }
mirror() ( set -e
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj /CN=mirror -addext subjectAltName=DNS:mirror.other.svc -keyout "$tmp/mirror.key" -out "$tmp/mirror.crt"
  o create secret tls mirror --cert "$tmp/mirror.crt" --key "$tmp/mirror.key"; o create configmap mirror --from-file=test/mirror.py
  clamav=$(kubectl -n packstation-worker get deployment packstation-worker-signatures -o jsonpath='{.spec.template.spec.containers[0].image}')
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
kubectl -n closed create configmap company-ca --from-file=ca.crt="$tmp/mirror.crt" >/dev/null
# Only the pod with the signatures matters here. It can reach nothing but the proxy.
check "helm install" helm install packstation-worker charts/packstation-worker -n closed --set storage.className=test --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=none \
  --set secrets.proxy=proxy --set 'trustedCAs[0].configMap=company-ca' --set clamav.mirror=https://mirror.other.svc:8443 --set 'networkPolicy.signatures[0].ports[0].port=3128' --set 'clamav.resources.requests.cpu=1m'
loads() { for _ in $(seq 60); do o logs mirror | grep -q 'mirror 200 /daily.cvd\|mirror 304 /daily.cvd' && return; sleep 2; done; kubectl -n closed get pods; kubectl -n closed logs deployment/packstation-worker-signatures --tail 20; return 1; }
check "the mirror gets a request for the signatures" loads; o logs mirror | sort | uniq -c
[ -n "$(o logs mirror | grep 'proxy ok mirror.other.svc:8443')" ] && ok "it came through the proxy, with the password" || bad "it came through the proxy, with the password"
updated() { for _ in $(seq 30); do kubectl -n closed logs deployment/packstation-worker-signatures | grep -q 'daily.cvd database is up-to-date\|daily.cvd updated' && return; sleep 2; done; kubectl -n closed logs deployment/packstation-worker-signatures --tail 20; return 1; }
check "freshclam accepts the signatures" updated
kubectl delete namespace closed >/dev/null; o delete pod mirror >/dev/null

section "backup and restore, as in the README"
check "ada sets up the account" ada_sets_up_account
check "ada is a releaser" kubectl -n packstation exec deployment/packstation -- packstation grant --role releaser --user "$(database -c "SELECT id FROM users WHERE subject = 'ada'")"
check "ada signs in" ada_signs_in
kubectl -n packstation rollout restart deployment/packstation >/dev/null; check "restart" is_ready; check "the pages" pages_answer; check "ada signs in again" ada_signs_in
release=none # until ada has released the file
file=$(database -c "SELECT id FROM submissions WHERE filename = 'normal.txt'")
releases() { local e; e=$(as_ada GET "submissions/$file" | grep -o 'evl_[A-Za-z0-9]*' | head -1)
  as_ada POST "submissions/$file/release" -d "{\"evaluation_id\": \"$e\", \"audience\": {\"uploader\": true}, \"reason\": \"test\"}" || { as_ada GET "submissions/$file"; return 1; }
  for _ in $(seq 30); do release=$(as_ada GET "submissions/$file" | json_field release_id); [ -z "$release" ] || return 0; sleep 1; done; as_ada GET "submissions/$file"; return 1; }
downloads() { curl -sS --fail-with-body --cacert "$tmp/tls.crt" -H "Authorization: Bearer $service_token" "https://localhost:18443/api/v1/releases/$release/content" >"$tmp/got" || { cat "$tmp/got"; return 1; }; [ "$(cat "$tmp/got")" = "nothing to see here" ]; }
check "ada releases the normal file" releases; check "the service account downloads it" downloads
backup() ( set -e; umask 077
  kubectl -n packstation exec deployment/postgres -- pg_dump -Fc -U postgres packstation >"$tmp/packstation.dump"
  kubectl -n packstation apply -f examples/volumes.yaml; kubectl -n packstation wait --for=condition=ready pod/volumes --timeout 60s
  kubectl -n packstation exec volumes -- tar -c -C /volumes --exclude lost+found keys quarantine release >"$tmp/volumes.tar"
  kubectl -n packstation delete pod volumes )
check "backup while Packstation runs" backup; tar -tf "$tmp/volumes.tar" | head -20
kubectl delete namespace packstation >/dev/null; kubectl create namespace packstation >/dev/null
restore() ( set -e
  create_database_passwords; create_certificate second
  kubectl -n packstation apply -f examples/postgres.yaml; kubectl -n packstation rollout status deployment/postgres --timeout 120s
  kubectl -n packstation exec -i deployment/postgres -- pg_restore --exit-on-error -U postgres -d packstation <"$tmp/packstation.dump"
  helm_command install restored,--yes --timeout 30m; helm_command upgrade block-user,owner
  kubectl -n packstation apply -f examples/volumes.yaml; kubectl -n packstation wait --for=condition=ready pod/volumes --timeout 60s
  kubectl -n packstation exec -i volumes -- tar -x -C /volumes <"$tmp/volumes.tar"
  kubectl -n packstation delete pod volumes )
check "restore in a new namespace, with new passwords" restore; grep -A20 '^restore mode is on' "$tmp/out"
[ "$(database -c "SELECT count(*) FROM users WHERE id = 'usr_owner' AND blocked_at IS NOT NULL")" = 1 ] && ok "the former admin is blocked" || bad "the former admin is blocked"
[ -z "$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o name)" ] && ok "Packstation is still stopped" || bad "Packstation is still stopped"
check "helm upgrade" helm_packstation upgrade; check "ready" is_ready
[ "$(ca_checksum)" = "$first_ca" ] && ok "the CA is the same" || bad "the CA is the same"
check "the pages" pages_answer; check "ada signs in with the old password" ada_signs_in
at=$(as_ada GET restore | json_field restored_at); [ -n "$at" ] && ok "restore mode is on" || bad "restore mode is on"
[ "$(curl -s -o /dev/null -w '%{http_code}' --cacert "$tmp/tls.crt" -H "Authorization: Bearer $service_token" "https://localhost:18443/api/v1/releases/$release/content")" = 503 ] && ok "nobody can download in restore mode" || bad "nobody can download in restore mode"
check "ada ends restore mode" as_ada POST restore/finish -d "{\"restored_at\": \"$at\"}"
downloads >"$tmp/out" 2>&1; grep -q release_paused "$tmp/out" && ok "the release is paused" || { bad "the release is paused"; cat "$tmp/out"; }
check "ada confirms it" as_ada POST "releases/$release/confirm" -d '{}'; check "the file is the same" downloads
check "the worker connects without a new join token" uses "$(date -u -d '+1 minute' +%FT%TZ)"
check "and scans a new file" upload_gives after.txt "after the restore" CLEAN PENDING_RELEASE

section "the key for local users in a Secret"
on_volume packstation-keys 'cat /v/local.key' >"$tmp/local-key" 2>/dev/null; kubectl -n packstation create secret generic packstation-local-key --from-file=local-key="$tmp/local-key" >/dev/null
stop_packstation >/dev/null; on_volume packstation-keys 'rm /v/local.key' >/dev/null
check "helm upgrade" helm_packstation upgrade --set secrets.localKey=packstation-local-key; check "ready" is_ready; check "the pages" pages_answer; check "ada signs in with the same key" ada_signs_in
[ "$(on_volume packstation-keys 'ls /v')" = ca.pem ] && ok "no other key was created" || bad "no other key was created"
check "helm upgrade without the Secret" helm_packstation upgrade; check "it does not start with another key" log_says ca 'local.key is missing, but local users have an authenticator app'
finish
