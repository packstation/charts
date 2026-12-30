#!/usr/bin/env bash
# Tests the chart packstation-worker with a scanner of your own instead of ClamAV, see lib.sh. SCANNER is a local image of
# https://github.com/packstation/scanner-base, whose examples find the EICAR test file.
: "${SCANNER:?the image of the scanner}"
. "$(dirname "$0")/lib.sh"

say "a worker with its own scanner"
$ENGINE save "$SCANNER" -o "$t/scanner.tar" && kind load image-archive "$t/scanner.tar" --name $C || exit
check "register a worker" joins first acme
begin=$(now)
check "helm install" helm install packstation-worker charts/packstation-worker -n packstation-worker --set storage.className=test ${IMAGE:+--set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}"} \
  --set config.worker.url=https://packstation-internal.packstation.svc:9443 --set secrets.joinToken=packstation-join-token \
  --set clamav.enabled=false --set 'scanners[0].name=acme' --set "scanners[0].image.repository=${SCANNER%:*}" --set "scanners[0].image.tag=${SCANNER##*:}"
check "the scanner works" works "$begin"
[ "$(w get pod -o name | wc -l)" = 3 ] && ok "only the worker, its gate and the scanner run" || { bad "only the worker, its gate and the scanner run"; w get pods; }
policy() { db -c "INSERT INTO policy_versions (version, document) SELECT version + 1, regexp_replace(replace(document, 'clamav', 'acme'), 'maxSignatureAge: [0-9]+d', 'maxSignatureAge: any') FROM policy_versions ORDER BY version DESC LIMIT 1"
  db -c "SELECT document FROM policy_versions ORDER BY version DESC LIMIT 1" | tr -d '\n' | grep '  acme:    maxSignatureAge: any'; }
check "the policy requires it" policy
check "a service account with a token" service_account
check "the pages" reachable
check "a normal file is CLEAN" scanned normal.txt "nothing to see here" CLEAN PENDING_RELEASE
check "the EICAR test file is MALICIOUS" scanned eicar.txt 'X5O!P%@AP[4\PZX54(P^)7CC)7}$''EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*' MALICIOUS REJECTED

port=$(k get service packstation-internal -o jsonpath='{.spec.clusterIP}'); dns=$(kubectl -n kube-system get service kube-dns -o jsonpath='{.spec.clusterIP}')
check "a pod without a policy reaches Packstation by address (control)" opens n1 packstation-worker a=b "$port" 9443
check "and the name server (control)" opens n2 packstation-worker a=b "$dns" 53
refused "a pod like the scanner does not reach Packstation" opens n3 packstation-worker "$(part scanner)" "$port" 9443
refused "nor the name server" opens n4 packstation-worker "$(part scanner)" "$dns" 53
refused "nor the gate" opens n5 packstation-worker "$(part scanner)" "$(w get service packstation-worker-gate -o jsonpath='{.spec.clusterIP}')" 9443
scanner=$(w get service packstation-worker-scanner -o jsonpath='{.spec.clusterIP}')
check "a pod like the worker reaches the scanner (control)" opens n6 packstation-worker "$(part worker)" "$scanner" 8000
refused "another pod does not" opens n7 packstation-worker a=b "$scanner" 8000
kubectl label --dry-run=server --overwrite namespace packstation-worker pod-security.kubernetes.io/enforce=restricted >"$t/restricted" 2>&1; cat "$t/restricted"
if grep -q '^Warning: packstation' "$t/restricted"; then bad "the worker runs with the Pod Security level restricted"; else ok "the worker runs with the Pod Security level restricted"; fi

begin=$(now); w rollout restart deployment/packstation-worker-scanner >/dev/null; w rollout status deployment/packstation-worker-scanner --timeout 60s >/dev/null
check "a file after a restart of the scanner" scanned after.txt "after the restart" CLEAN PENDING_RELEASE
end
