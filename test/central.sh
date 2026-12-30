#!/usr/bin/env bash
# Tests the chart packstation, see lib.sh. Needs 3 GB of memory.
. "$(dirname "$0")/lib.sh"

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

say "a new pod of the database"
k delete pod -l app=postgres --wait >/dev/null; check "it starts" k rollout status deployment/postgres --timeout 180s
[ "$(db -c "SELECT count(*) FROM local_users")" = 1 ] && ok "the first admin is still there" || bad "the first admin is still there"

say "restart and rights of the volumes"
k delete pod -l app.kubernetes.io/instance=packstation --wait >/dev/null; check "ready after a restart" ready
# Kubernetes sets the rights of such a volume only while no other pod has it.
stop >/dev/null; k patch deployment packstation -p '{"spec":{"replicas":1,"template":{"spec":{"securityContext":{"fsGroupChangePolicy":"Always"}}}}}' >/dev/null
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

say "a stop during an upload"
check "a user for the upload" service_account
head -c 20000000 /dev/zero >"$t/slow"
slow() { # command: runs it 3 seconds after the start of an upload that takes 20
  local id upload; reachable && id=$(api POST "" -H 'Content-Type: application/json' -d '{"filename": "slow"}' | field id) && [ -n "$id" ] || return 2
  api PUT "/$id/content" -H 'Content-Type: application/octet-stream' --limit-rate 1M -T "$t/slow" & upload=$!
  sleep 3; kill -0 $upload && "$@" || return 2
  wait $upload || return 1; }
check "during a helm upgrade, the upload ends normally" slow install upgrade --set config.ui.timeZone=Europe/Paris; check "ready" ready
refused "with only 10 seconds to stop, it is cut (control)" slow k delete pod -l app.kubernetes.io/instance=packstation --grace-period 10 --wait=false; check "ready" ready

say "a private CA"
# Packstation is its own identity provider here: it has a private certificate, and answers with 404.
k create configmap company-ca --from-file=company.pem="$t/tls.crt" >/dev/null
provider() { install upgrade --set config.auth.oidc.issuer=https://localhost:8443 --set "config.auth.oidc.apiAudiences={packstation}" "$@" && ready; }
check "helm upgrade with an identity provider" provider
check "without trustedCAs, its certificate is refused (control)" says packstation "certificate signed by unknown authority"
check "helm upgrade with trustedCAs" provider --set trustedCAs[0].configMap=company-ca --set trustedCAs[0].key=company.pem
check "its certificate is trusted" says packstation "identity provider.*404 Not Found"

say "LDAP"
# No LDAP server is needed: Packstation connects to itself, and cannot use what it finds there.
k create secret generic company-ldap --from-literal=password=first >/dev/null
directory() { install upgrade --set config.auth.ldap.type=other --set "config.auth.ldap.addresses={ldaps://localhost:8443}" --set config.auth.ldap.searchAccount=cn=search --set config.auth.ldap.baseDn=dc=test "$@"; }
refused "helm upgrade with a directory and without its Secret" directory; grep -q 'secrets.ldapSearch is missing' "$t/out" && ok "it says why" || bad "it says why"
check "helm upgrade with a directory" directory --set secrets.ldapSearch=company-ldap; check "ready" ready
check "it connects to the directory" says packstation "users of the LDAP directory can't sign in yet"
before=$(k get pod -l app.kubernetes.io/instance=packstation -o name)
k create secret generic company-ldap --from-literal=password=second --dry-run=client -o yaml | k apply -f - >/dev/null 2>&1
changed() { for _ in $(seq 60); do k logs deployment/packstation | grep -q 'the password of the search account has changed' && return; sleep 3; done; k logs deployment/packstation --tail 5; return 1; }
check "a new password is used" changed
[ "$(k get pod -l app.kubernetes.io/instance=packstation -o name)" = "$before" ] && ok "without a restart" || bad "without a restart"

say "uninstall and install again"
helm uninstall packstation -n packstation >/dev/null; gone >/dev/null
check "the volumes are still there" k get pvc packstation-keys packstation-quarantine packstation-release
check "helm install" install install; check "ready" ready
[ "$(ca)" = "$first" ] && ok "the CA is the same" || bad "the CA is the same"

say "a lost CA"
k exec deployment/postgres -- psql -q -U postgres packstation -c "INSERT INTO components (id, kind, name, scanners, created_at) VALUES ('cmp_TEST', 'worker', 'test', '{clamav}', now())" || bad "register a worker"
stop >/dev/null; volume packstation-keys 'mv /v/ca.pem /v/lost'; k scale deployment/packstation --replicas 1 >/dev/null
check "with a worker and without its CA, it does not start, and the log contains the reason" says ca 'ca.pem is missing, but workers are registered'
check "helm upgrade with the command ca replace" once upgrade ca,replace; grep '^created' "$t/out"
check "helm upgrade" install upgrade; check "ready with the new CA" ready
[ "$(ca)" != "$first" ] && ok "it is another CA" || bad "it is another CA"

say "a command instead of Packstation"
check "helm upgrade with a command, while Packstation runs" once upgrade ca,replace; check "Packstation is stopped" gone
refused "helm upgrade with a command that fails" once upgrade block-user,nobody
k logs job/packstation-command | tee "$t/out"; grep -q nobody "$t/out" && ok "the log contains the reason" || bad "the log contains the reason"
check "the next command works" once upgrade ca,replace
check "helm upgrade" install upgrade; check "Packstation runs again" ready
stop >/dev/null; check "helm upgrade after kubectl scale" install upgrade; check "Packstation runs again" ready
end
