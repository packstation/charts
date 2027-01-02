#!/usr/bin/env bash
# Tests the chart packstation-worker with a scanner of your own instead of ClamAV, see README.md. SCANNER is a local image of
# https://github.com/packstation/scanner-base, whose examples find the EICAR test file.
: "${SCANNER:?the image of the scanner}"
. "$(dirname "$0")/lib.sh"

install_worker() {
  helm install packstation-worker charts/packstation-worker -n packstation-worker \
    --set storage.className=test "${image_options[@]}" \
    --set config.worker.url=https://packstation-internal.packstation.svc:9443 \
    --set secrets.joinToken=packstation-join-token \
    --set clamav.enabled=false \
    --set 'scanners[0].name=acme' \
    --set "scanners[0].image.repository=${SCANNER%:*}" \
    --set "scanners[0].image.tag=${SCANNER##*:}"
}

only_three_pods_run() {
  kubectl -n packstation-worker get pods
  [ "$(kubectl -n packstation-worker get pod -o name | wc -l)" = 3 ]
}

# Saves a policy that requires the scanner acme instead of ClamAV.
policy_requires_acme() {
  database <test/lib/require-acme.sql || return
  database -c "SELECT document FROM policy_versions ORDER BY version DESC LIMIT 1" >"$tmp/policy"
  grep -A 1 '^  acme:$' "$tmp/policy" | grep 'maxSignatureAge: any'
}

section "a worker with its own scanner"
load_image "$SCANNER" || exit
check "register a worker" register_worker first acme
begin=$(now)
check "helm install" install_worker
check "the scanner works" scanner_works "$begin"
check "only the worker, its gate and the scanner run" only_three_pods_run
check "the policy requires it" policy_requires_acme

check "a service account with a token" create_service_account
check "the pages" pages_answer
check "a normal file is CLEAN" upload_gives normal.txt "nothing to see here" CLEAN PENDING_RELEASE
check "the EICAR test file is MALICIOUS" upload_gives eicar.txt "$eicar" MALICIOUS REJECTED

# By address, because these pods have no name server
packstation=$(address packstation packstation-internal)
name_server=$(address kube-system kube-dns)
gate=$(address packstation-worker packstation-worker-gate)
scanner=$(address packstation-worker packstation-worker-scanner)
like_scanner=$(worker_labels scanner)
like_worker=$(worker_labels worker)
check "a pod without a policy reaches Packstation by address (control)" can_connect n1 packstation-worker a=b "$packstation" 9443
check "and the name server (control)" can_connect n2 packstation-worker a=b "$name_server" 53
refused "a pod like the scanner does not reach Packstation" can_connect n3 packstation-worker "$like_scanner" "$packstation" 9443
refused "nor the name server" can_connect n4 packstation-worker "$like_scanner" "$name_server" 53
refused "nor the gate" can_connect n5 packstation-worker "$like_scanner" "$gate" 9443
check "a pod like the worker reaches the scanner (control)" can_connect n6 packstation-worker "$like_worker" "$scanner" 8000
refused "another pod does not" can_connect n7 packstation-worker a=b "$scanner" 8000
check "the worker runs with the Pod Security level restricted" fits_restricted packstation-worker packstation

kubectl -n packstation-worker rollout restart deployment/packstation-worker-scanner >/dev/null
kubectl -n packstation-worker rollout status deployment/packstation-worker-scanner --timeout 60s >/dev/null
check "a file after a restart of the scanner" upload_gives after.txt "after the restart" CLEAN PENDING_RELEASE
finish
