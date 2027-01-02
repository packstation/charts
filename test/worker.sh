#!/usr/bin/env bash
# Tests the chart packstation-worker, and a backup and restore with a released file, see README.md. Needs 5 GB of memory.
. "$(dirname "$0")/lib.sh"

# The worker

install_worker() {
  helm install packstation-worker charts/packstation-worker -n packstation-worker \
    --set storage.className=test "${image_options[@]}" \
    --set config.worker.url=https://packstation-internal.packstation.svc:9443 \
    --set secrets.joinToken=packstation-join-token \
    --set clamav.maxScanTime=21m
}

worker_connects() { # since when, see now
  retry 75 2 has_connected "$1" && return
  kubectl -n packstation-worker logs deployment/packstation-worker --tail 5
  return 1
}

has_connected() { # since when
  [ "$(database -c "SELECT count(*) FROM components WHERE id = 'cmp_first' AND used_at > '$1'")" = 1 ]
}

# The mirror, in the namespace other

start_mirror() {
  local clamav
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -subj /CN=mirror -addext subjectAltName=DNS:mirror.other.svc -keyout "$tmp/mirror.key" -out "$tmp/mirror.crt" &&
    kubectl -n other create secret tls mirror --cert "$tmp/mirror.crt" --key "$tmp/mirror.key" &&
    kubectl -n other create configmap mirror --from-file=test/mirror.py || return
  clamav=$(kubectl -n packstation-worker get deployment packstation-worker-signatures \
    -o jsonpath='{.spec.template.spec.containers[0].image}') || return
  sed "s|CLAMAV|$clamav|" test/lib/mirror-pod.yaml | kubectl -n other apply -f - &&
    kubectl -n other wait --for=condition=ready pod/mirror --timeout 180s
}

# Installs a second worker in the namespace closed. Only its pod with the signatures matters: it can reach nothing but the proxy.
install_behind_proxy() {
  helm install packstation-worker charts/packstation-worker -n closed \
    --set storage.className=test \
    --set config.worker.url=https://packstation-internal.packstation.svc:9443 \
    --set secrets.joinToken=none \
    --set secrets.proxy=proxy \
    --set 'trustedCAs[0].configMap=company-ca' \
    --set clamav.mirror=https://mirror.other.svc:8443 \
    --set 'networkPolicy.signatures[0].ports[0].port=3128' \
    --set 'clamav.resources.requests.cpu=1m'
}

mirror_log_has() { # regular expression
  kubectl -n other logs mirror >"$tmp/mirror-log"
  grep "$1" "$tmp/mirror-log"
}

mirror_is_asked() {
  retry 60 2 mirror_log_has 'mirror 200 /daily.cvd\|mirror 304 /daily.cvd' && return
  kubectl -n closed get pods
  signatures_log --tail 20
  return 1
}

signatures_log() { # options of kubectl logs
  kubectl -n closed logs deployment/packstation-worker-signatures "$@"
}

signatures_are_accepted() {
  retry 30 2 freshclam_is_content && return
  signatures_log --tail 20
  return 1
}

freshclam_is_content() {
  signatures_log >"$tmp/signatures-log"
  grep -q 'daily.cvd database is up-to-date\|daily.cvd updated' "$tmp/signatures-log"
}

# A released file

ada_becomes_releaser() {
  kubectl -n packstation exec deployment/packstation -- \
    packstation grant --role releaser --user "$(database -c "SELECT id FROM users WHERE subject = 'ada'")"
}

ada_releases_file() { # The ID of the release is in $release afterwards.
  local evaluation
  evaluation=$(as_ada GET "submissions/$file" | grep -o 'evl_[A-Za-z0-9]*' | head -1)
  if as_ada POST "submissions/$file/release" \
    -d "{\"evaluation_id\": \"$evaluation\", \"audience\": {\"uploader\": true}, \"reason\": \"test\"}"; then
    retry 30 1 is_released && return
  fi
  as_ada GET "submissions/$file"
  return 1
}

is_released() {
  release=$(as_ada GET "submissions/$file" | json_field release_id)
  [ -n "$release" ]
}

download() { # more arguments for curl. It downloads the released file as the service account.
  curl -sS --cacert "$tmp/tls.crt" -H "Authorization: Bearer $service_token" -o "$tmp/downloaded" "$@" \
    "https://localhost:18443/api/v1/releases/$release/content"
}

file_is_the_same() {
  download --fail-with-body && [ "$(cat "$tmp/downloaded")" = "nothing to see here" ] && return
  cat "$tmp/downloaded"
  return 1
}

download_is_refused_with() { # text in the answer
  download
  grep "$1" "$tmp/downloaded" && return
  cat "$tmp/downloaded"
  return 1
}

download_status_is() { # status
  [ "$(download -w '%{http_code}')" = "$1" ]
}

# Backup and restore, with the commands of the README

start_volumes_pod() {
  kubectl -n packstation apply -f examples/volumes.yaml &&
    kubectl -n packstation wait --for=condition=ready pod/volumes --timeout 60s
}

back_up() {
  kubectl -n packstation exec deployment/postgres -- \
    pg_dump -Fc -U postgres packstation >"$tmp/packstation.dump" &&
    start_volumes_pod &&
    kubectl -n packstation exec volumes -- \
      tar -c -C /volumes --exclude lost+found keys quarantine release >"$tmp/volumes.tar" &&
    kubectl -n packstation delete pod volumes
}

restore() {
  create_database_passwords &&
    create_certificate second &&
    kubectl -n packstation apply -f examples/postgres.yaml &&
    kubectl -n packstation rollout status deployment/postgres --timeout 120s &&
    kubectl -n packstation exec -i deployment/postgres -- \
      pg_restore --exit-on-error -U postgres -d packstation <"$tmp/packstation.dump" &&
    helm_command install restored,--yes --timeout 30m &&
    helm_command upgrade block-user,owner &&
    start_volumes_pod &&
    kubectl -n packstation exec -i volumes -- tar -x -C /volumes <"$tmp/volumes.tar" &&
    kubectl -n packstation delete pod volumes
}

owner_is_blocked() {
  [ "$(database -c "SELECT count(*) FROM users WHERE id = 'usr_owner' AND blocked_at IS NOT NULL")" = 1 ]
}

restore_mode_is_on() { # The time of the restore is in $restored_at afterwards.
  restored_at=$(as_ada GET restore | json_field restored_at)
  [ -n "$restored_at" ]
}

section "a worker"
begin=$(now)
check "register a worker" register_worker first clamav
check "helm install" install_worker
check "the scanner works" scanner_works "$begin"
check "ClamAV has the time limit" kubectl -n packstation-worker exec deployment/packstation-worker-clamav -- \
  grep -qx 'MaxScanTime 1260000' /var/log/clamav/clamd.conf
check "the worker uses its certificate" worker_connects "$begin"

check "a service account with a token" create_service_account
check "the pages" pages_answer
check "a normal file is CLEAN" upload_gives normal.txt "nothing to see here" CLEAN PENDING_RELEASE
check "the EICAR test file is MALICIOUS" upload_gives eicar.txt "$eicar" MALICIOUS REJECTED

pages=$(address packstation packstation)
workers_port=$(address packstation packstation-internal)
check "a pod without a policy reaches it by address (control)" can_connect n2 packstation-worker a=b "$workers_port" 9443
refused "a pod like ClamAV does not, by address" can_connect n3 packstation-worker "$(worker_labels clamav)" "$workers_port" 9443
refused "a pod like the worker does not without its gate" can_connect n4 packstation-worker "$(worker_labels worker)" "$workers_port" 9443
refused "a pod like the gate does not reach the pages" can_connect n5 packstation-worker "$(worker_labels gate)" "$pages" 443
refused "another pod does not reach ClamAV" can_connect n6 packstation-worker a=b packstation-worker-clamav 8000
check "the worker runs with the Pod Security level restricted" fits_restricted packstation-worker packstation

begin=$(now)
kubectl -n packstation-worker rollout restart deployment/packstation-worker deployment/packstation-worker-clamav >/dev/null
check "after a restart, the scanner works" scanner_works "$begin"

section "signatures from a mirror with a private CA, through a proxy with a password"
check "a mirror and a proxy" start_mirror
kubectl create namespace closed >/dev/null
kubectl -n closed create secret generic proxy \
  --from-literal=proxy='http://scan:a%23b@mirror.other.svc:3128' >/dev/null
kubectl -n closed create configmap company-ca --from-file=ca.crt="$tmp/mirror.crt" >/dev/null
check "helm install" install_behind_proxy
check "the mirror gets a request for the signatures" mirror_is_asked
check "it came through the proxy, with the password" mirror_log_has 'proxy ok mirror.other.svc:8443'
check "freshclam accepts the signatures" signatures_are_accepted
kubectl delete namespace closed >/dev/null
kubectl -n other delete pod mirror >/dev/null

section "backup and restore, as in the README"
check "ada sets up the account" ada_sets_up_account
check "ada is a releaser" ada_becomes_releaser
check "ada signs in" ada_signs_in
kubectl -n packstation rollout restart deployment/packstation >/dev/null
check "restart" is_ready
check "the pages" pages_answer
check "ada signs in again" ada_signs_in

file=$(database -c "SELECT id FROM submissions WHERE filename = 'normal.txt'")
release=none # until ada has released the file
check "ada releases the normal file" ada_releases_file
check "the service account downloads it" file_is_the_same
check "backup while Packstation runs" back_up
tar -tf "$tmp/volumes.tar" | head -20

kubectl delete namespace packstation >/dev/null
kubectl create namespace packstation >/dev/null
check "restore in a new namespace, with new passwords" restore
grep -A20 '^restore mode is on' "$tmp/out"
check "the former admin is blocked" owner_is_blocked
check "Packstation is still stopped" [ -z "$(packstation_pod)" ]
check "helm upgrade" helm_packstation upgrade
check "ready" is_ready
check "the CA is the same" [ "$(ca_checksum)" = "$first_ca" ]
check "the pages" pages_answer
check "ada signs in with the old password" ada_signs_in

check "restore mode is on" restore_mode_is_on
check "nobody can download in restore mode" download_status_is 503
check "ada ends restore mode" as_ada POST restore/finish -d "{\"restored_at\": \"$restored_at\"}"
check "the release is paused" download_is_refused_with release_paused
check "ada confirms it" as_ada POST "releases/$release/confirm" -d '{}'
check "the file is the same" file_is_the_same
check "the worker connects without a new join token" worker_connects "$(date -u -d '+1 minute' +%FT%TZ)"
check "and scans a new file" upload_gives after.txt "after the restore" CLEAN PENDING_RELEASE

section "the key for local users in a Secret"
on_volume packstation-keys 'cat /v/local.key' >"$tmp/local-key" 2>/dev/null
kubectl -n packstation create secret generic packstation-local-key --from-file=local-key="$tmp/local-key" >/dev/null
stop_packstation >/dev/null
on_volume packstation-keys 'rm /v/local.key' >/dev/null
check "helm upgrade" helm_packstation upgrade --set secrets.localKey=packstation-local-key
check "ready" is_ready
check "the pages" pages_answer
check "ada signs in with the same key" ada_signs_in
check "no other key was created" [ "$(on_volume packstation-keys 'ls /v')" = ca.pem ]
check "helm upgrade without the Secret" helm_packstation upgrade
check "it does not start with another key" log_says ca 'local.key is missing, but local users have an authenticator app'
finish
