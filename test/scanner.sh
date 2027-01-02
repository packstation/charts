#!/usr/bin/env bash
# Tests the chart packstation-worker with a scanner of your own instead of ClamAV, see lib.sh. SCANNER is a local image of
# https://github.com/packstation/scanner-base, whose examples find the EICAR test file.
: "${SCANNER:?the image of the scanner}"
. "$(dirname "$0")/lib.sh"

section "a worker with its own scanner"
load_image "$SCANNER" || exit
check "register a worker" register_worker first acme
begin=$(now)
check "helm install" helm install packstation-worker charts/packstation-worker -n packstation-worker --set storage.className=test "${image_options[@]}" \
  --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=packstation-join-token \
  --set clamav.enabled=false --set 'scanners[0].name=acme' --set "scanners[0].image.repository=${SCANNER%:*}" --set "scanners[0].image.tag=${SCANNER##*:}"
check "the scanner works" scanner_works "$begin"
[ "$(kubectl -n packstation-worker get pod -o name | wc -l)" = 3 ] && ok "only the worker, its gate and the scanner run" || { bad "only the worker, its gate and the scanner run"; kubectl -n packstation-worker get pods; }
policy() { database -c "INSERT INTO policy_versions (version, document) SELECT version + 1, regexp_replace(replace(document, 'clamav', 'acme'), 'maxSignatureAge: [0-9]+d', 'maxSignatureAge: any') FROM policy_versions ORDER BY version DESC LIMIT 1"
  database -c "SELECT document FROM policy_versions ORDER BY version DESC LIMIT 1" | tr -d '\n' | grep '  acme:    maxSignatureAge: any'; }
check "the policy requires it" policy
check "a service account with a token" create_service_account
check "the pages" pages_answer
check "a normal file is CLEAN" upload_gives normal.txt "nothing to see here" CLEAN PENDING_RELEASE
check "the EICAR test file is MALICIOUS" upload_gives eicar.txt 'X5O!P%@AP[4\PZX54(P^)7CC)7}$''EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*' MALICIOUS REJECTED

port=$(kubectl -n packstation get service packstation-internal -o jsonpath='{.spec.clusterIP}'); dns=$(kubectl -n kube-system get service kube-dns -o jsonpath='{.spec.clusterIP}')
check "a pod without a policy reaches Packstation by address (control)" can_connect n1 packstation-worker a=b "$port" 9443
check "and the name server (control)" can_connect n2 packstation-worker a=b "$dns" 53
refused "a pod like the scanner does not reach Packstation" can_connect n3 packstation-worker "$(worker_labels scanner)" "$port" 9443
refused "nor the name server" can_connect n4 packstation-worker "$(worker_labels scanner)" "$dns" 53
refused "nor the gate" can_connect n5 packstation-worker "$(worker_labels scanner)" "$(kubectl -n packstation-worker get service packstation-worker-gate -o jsonpath='{.spec.clusterIP}')" 9443
scanner=$(kubectl -n packstation-worker get service packstation-worker-scanner -o jsonpath='{.spec.clusterIP}')
check "a pod like the worker reaches the scanner (control)" can_connect n6 packstation-worker "$(worker_labels worker)" "$scanner" 8000
refused "another pod does not" can_connect n7 packstation-worker a=b "$scanner" 8000
kubectl label --dry-run=server --overwrite namespace packstation-worker pod-security.kubernetes.io/enforce=restricted >"$tmp/restricted" 2>&1; cat "$tmp/restricted"
if grep -q '^Warning: packstation' "$tmp/restricted"; then bad "the worker runs with the Pod Security level restricted"; else ok "the worker runs with the Pod Security level restricted"; fi

begin=$(now); kubectl -n packstation-worker rollout restart deployment/packstation-worker-scanner >/dev/null; kubectl -n packstation-worker rollout status deployment/packstation-worker-scanner --timeout 60s >/dev/null
check "a file after a restart of the scanner" upload_gives after.txt "after the restart" CLEAN PENDING_RELEASE
finish
