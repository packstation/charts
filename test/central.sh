#!/usr/bin/env bash
# Tests the chart packstation, see lib.sh. Needs 3 GB of memory.
. "$(dirname "$0")/lib.sh"

section "Pod Security"
kubectl -n packstation run root --restart Never --image $BUSYBOX --command -- true >/dev/null
kubectl label --dry-run=server --overwrite namespace packstation pod-security.kubernetes.io/enforce=restricted >"$tmp/restricted" 2>&1; cat "$tmp/restricted"
check "a pod that runs as root breaks the level restricted (control)" grep -q '^Warning: root' "$tmp/restricted"
if grep -q '^Warning: packstation' "$tmp/restricted"; then bad "Packstation does not"; else ok "Packstation does not"; fi
kubectl -n packstation delete pod root >/dev/null

section "NetworkPolicies"
check "another namespace reaches the pages" can_connect web other a=b packstation.packstation 443
refused "another namespace does not reach the port for workers" can_connect w1 other a=b packstation-internal.packstation 9443
check "the namespace of the workers does" can_connect w2 packstation-worker a=b packstation-internal.packstation 9443
refused "another pod does not reach the database" can_connect d1 packstation a=b postgres 5432
check "a pod with the label of Packstation does" can_connect d2 packstation app.kubernetes.io/name=packstation,app.kubernetes.io/instance=packstation-command postgres 5432
# Not a port of the node: Kubernetes always allows the traffic between a pod and its own node.
check "a pod without a policy reaches port 9153 of the name server (control)" can_connect e1 packstation a=b kube-dns.kube-system 9153
refused "Packstation does not" can_connect e2 packstation app.kubernetes.io/name=packstation,app.kubernetes.io/instance=packstation-command kube-dns.kube-system 9153

section "a new pod of the database"
kubectl -n packstation delete pod -l app=postgres --wait >/dev/null; check "it starts" kubectl -n packstation rollout status deployment/postgres --timeout 180s
[ "$(database -c "SELECT count(*) FROM local_users")" = 1 ] && ok "the first admin is still there" || bad "the first admin is still there"

section "restart and rights of the volumes"
kubectl -n packstation delete pod -l app.kubernetes.io/instance=packstation --wait >/dev/null; check "ready after a restart" is_ready
# Kubernetes sets the rights of such a volume only while no other pod has it.
stop_packstation >/dev/null; kubectl -n packstation patch deployment packstation -p '{"spec":{"replicas":1,"template":{"spec":{"securityContext":{"fsGroupChangePolicy":"Always"}}}}}' >/dev/null
check "with fsGroupChangePolicy Always, the CA is refused with its path (control)" log_says ca 'ca.pem: other users can read'
kubectl -n packstation rollout undo deployment/packstation >/dev/null; stop_packstation >/dev/null
on_volume packstation-keys 'chown 0:0 /v; chmod 755 /v; chmod 644 /v/ca.pem'; on_volume packstation-quarantine 'chown 0:0 /v; chmod -R go+rX /v'
kubectl -n packstation scale deployment/packstation --replicas 1 >/dev/null
check "restored volumes are refused" log_says ca 'ca.pem: other users can read'
stop_packstation >/dev/null; kubectl -n packstation apply -f examples/repair-volumes.yaml >/dev/null
check "repair-volumes.yaml" kubectl -n packstation wait --for=condition=complete job/repair-volumes --timeout 60s
check "ready after the repair" start_packstation
kubectl -n packstation delete pod -l app.kubernetes.io/instance=packstation --wait >/dev/null; check "and after another restart" is_ready
[ "$(ca_checksum)" = "$first_ca" ] && ok "the CA is the same" || bad "the CA is the same"

section "certificate and settings"
create_certificate second
served() { forward_port; openssl s_client -connect localhost:18443 </dev/null 2>/dev/null | grep -q 'CN *= *second'; }
renewed() { for _ in $(seq 50); do served && return; done; return 1; }
check "a renewed certificate is used" renewed
[ "$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" = 0 ] && ok "without a restart" || bad "without a restart"
before=$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o name)
check "helm upgrade with another setting" helm_packstation upgrade --set config.ui.timeZone=Europe/Berlin; check "ready" is_ready
[ "$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o name)" != "$before" ] && ok "it started again" || bad "it started again"

section "a stop during an upload"
check "a user for the upload" create_service_account
head -c 20000000 /dev/zero >"$tmp/slow"
slow() { # command: runs it 3 seconds after the start of an upload that takes 20
  local id upload; pages_answer && id=$(submissions POST "" -H 'Content-Type: application/json' -d '{"filename": "slow"}' | json_field id) && [ -n "$id" ] || return 2
  submissions PUT "/$id/content" -H 'Content-Type: application/octet-stream' --limit-rate 1M -T "$tmp/slow" & upload=$!
  sleep 3; kill -0 $upload && "$@" || return 2
  wait $upload || return 1; }
check "during a helm upgrade, the upload ends normally" slow helm_packstation upgrade --set config.ui.timeZone=Europe/Paris; check "ready" is_ready
refused "with only 10 seconds to stop, it is cut (control)" slow kubectl -n packstation delete pod -l app.kubernetes.io/instance=packstation --grace-period 10 --wait=false; check "ready" is_ready

section "a private CA"
# Packstation is its own identity provider here: it has a private certificate, and answers with 404.
kubectl -n packstation create configmap company-ca --from-file=company.pem="$tmp/tls.crt" >/dev/null
provider() { helm_packstation upgrade --set config.auth.oidc.issuer=https://localhost:8443 --set "config.auth.oidc.apiAudiences={packstation}" "$@" && is_ready; }
check "helm upgrade with an identity provider" provider
check "without trustedCAs, its certificate is refused (control)" log_says packstation "certificate signed by unknown authority"
check "helm upgrade with trustedCAs" provider --set trustedCAs[0].configMap=company-ca --set trustedCAs[0].key=company.pem
check "its certificate is trusted" log_says packstation "identity provider.*404 Not Found"

section "LDAP"
# No LDAP server is needed: Packstation connects to itself, and cannot use what it finds there.
kubectl -n packstation create secret generic company-ldap --from-literal=password=first >/dev/null
directory() { helm_packstation upgrade --set config.auth.ldap.type=other --set "config.auth.ldap.addresses={ldaps://localhost:8443}" --set config.auth.ldap.searchAccount=cn=search --set config.auth.ldap.baseDn=dc=test "$@"; }
refused "helm upgrade with a directory and without its Secret" directory; grep -q 'secrets.ldapSearch is missing' "$tmp/out" && ok "it says why" || bad "it says why"
check "helm upgrade with a directory" directory --set secrets.ldapSearch=company-ldap; check "ready" is_ready
check "it connects to the directory" log_says packstation "users of the LDAP directory can't sign in yet"
before=$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o name)
kubectl -n packstation create secret generic company-ldap --from-literal=password=second --dry-run=client -o yaml | kubectl -n packstation apply -f - >/dev/null 2>&1
changed() { for _ in $(seq 60); do kubectl -n packstation logs deployment/packstation | grep -q 'the password of the search account has changed' && return; sleep 3; done; kubectl -n packstation logs deployment/packstation --tail 5; return 1; }
check "a new password is used" changed
[ "$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o name)" = "$before" ] && ok "without a restart" || bad "without a restart"

section "uninstall and install again"
helm uninstall packstation -n packstation >/dev/null; is_gone >/dev/null
check "the volumes are still there" kubectl -n packstation get pvc packstation-keys packstation-quarantine packstation-release
check "helm install" helm_packstation install; check "ready" is_ready
[ "$(ca_checksum)" = "$first_ca" ] && ok "the CA is the same" || bad "the CA is the same"

section "a lost CA"
kubectl -n packstation exec deployment/postgres -- psql -q -U postgres packstation -c "INSERT INTO components (id, kind, name, scanners, created_at) VALUES ('cmp_TEST', 'worker', 'test', '{clamav}', now())" || bad "register a worker"
stop_packstation >/dev/null; on_volume packstation-keys 'mv /v/ca.pem /v/lost'; kubectl -n packstation scale deployment/packstation --replicas 1 >/dev/null
check "with a worker and without its CA, it does not start, and the log contains the reason" log_says ca 'ca.pem is missing, but workers are registered'
check "helm upgrade with the command ca replace" helm_command upgrade ca,replace; grep '^created' "$tmp/out"
check "helm upgrade" helm_packstation upgrade; check "ready with the new CA" is_ready
[ "$(ca_checksum)" != "$first_ca" ] && ok "it is another CA" || bad "it is another CA"

section "a command instead of Packstation"
check "helm upgrade with a command, while Packstation runs" helm_command upgrade ca,replace; check "Packstation is stopped" is_gone
refused "helm upgrade with a command that fails" helm_command upgrade block-user,nobody
kubectl -n packstation logs job/packstation-command | tee "$tmp/out"; grep -q nobody "$tmp/out" && ok "the log contains the reason" || bad "the log contains the reason"
check "the next command works" helm_command upgrade ca,replace
check "helm upgrade" helm_packstation upgrade; check "Packstation runs again" is_ready
stop_packstation >/dev/null; check "helm upgrade after kubectl scale" helm_packstation upgrade; check "Packstation runs again" is_ready
finish
