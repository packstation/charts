#!/usr/bin/env bash
# Tests the chart packstation, see README.md. Needs 3 GB of memory.
. "$(dirname "$0")/lib.sh"

# The pods of the command before the start have these labels too.
like_packstation=app.kubernetes.io/name=packstation,app.kubernetes.io/instance=packstation-command

has_first_admin() {
  [ "$(database -c "SELECT count(*) FROM local_users")" = 1 ]
}

delete_packstation_pod() {
  kubectl -n packstation delete pod -l "$packstation_pods" --wait >/dev/null
}

# Starts Packstation without waiting until it is ready.
begin_start() {
  kubectl -n packstation scale deployment/packstation --replicas 1 >/dev/null
}

# Lets Kubernetes set the rights of all files at the next start, which opens them for a group.
start_with_group_rights() {
  kubectl -n packstation patch deployment packstation >/dev/null \
    -p '{"spec": {"replicas": 1, "template": {"spec": {"securityContext": {"fsGroupChangePolicy": "Always"}}}}}'
}

second_certificate_is_used() {
  forward_port
  openssl s_client -connect localhost:18443 </dev/null 2>/dev/null | grep 'CN *= *second'
}

# Runs the command 3 seconds after the start of an upload that takes 20. Returns 1 if the upload is cut, and 2 if something
# else goes wrong.
during_upload() { # command
  local id upload
  pages_answer || return 2
  id=$(submissions POST "" -H 'Content-Type: application/json' -d '{"filename": "slow"}' | json_field id)
  [ -n "$id" ] || return 2
  submissions PUT "/$id/content" -H 'Content-Type: application/octet-stream' --limit-rate 1M -T "$tmp/slow" &
  upload=$!
  sleep 3
  kill -0 "$upload" && "$@" || return 2
  wait "$upload" || return 1
}

# Packstation is its own identity provider here: it has a private certificate, and answers with 404.
use_identity_provider() { # more options for helm
  helm_packstation upgrade \
    --set config.auth.oidc.issuer=https://localhost:8443 \
    --set "config.auth.oidc.apiAudiences={packstation}" "$@" && is_ready
}

# No LDAP server is needed: Packstation connects to itself, and cannot use what it finds there.
use_directory() { # more options for helm
  helm_packstation upgrade \
    --set config.auth.ldap.type=other \
    --set "config.auth.ldap.addresses={ldaps://localhost:8443}" \
    --set config.auth.ldap.searchAccount=cn=search \
    --set config.auth.ldap.baseDn=dc=test "$@"
}

set_search_password() { # password
  kubectl -n packstation create secret generic company-ldap --from-literal=password="$1" --dry-run=client -o yaml |
    kubectl -n packstation apply -f - >/dev/null 2>&1
}

new_password_is_used() {
  retry 60 3 log_has_new_password && return
  kubectl -n packstation logs deployment/packstation --tail 5
  return 1
}

log_has_new_password() {
  kubectl -n packstation logs deployment/packstation >"$tmp/log"
  grep -q 'the password of the search account has changed' "$tmp/log"
}

add_worker_to_database() {
  database -c "INSERT INTO components (id, kind, name, scanners, created_at) VALUES ('cmp_TEST', 'worker', 'test', '{clamav}', now())"
}

section "Pod Security"
kubectl -n packstation run root --restart Never --image "$BUSYBOX" --command -- true >/dev/null
check "a pod that runs as root breaks the level restricted (control)" breaks_restricted packstation root
check "Packstation does not" fits_restricted packstation packstation
kubectl -n packstation delete pod root >/dev/null

section "NetworkPolicies"
check "another namespace reaches the pages" can_connect web other a=b packstation.packstation 443
refused "another namespace does not reach the port for workers" can_connect w1 other a=b packstation-internal.packstation 9443
check "the namespace of the workers does" can_connect w2 packstation-worker a=b packstation-internal.packstation 9443
refused "another pod does not reach the database" can_connect d1 packstation a=b postgres 5432
check "a pod with the label of Packstation does" can_connect d2 packstation "$like_packstation" postgres 5432
# Not a port of the node: Kubernetes always allows the traffic between a pod and its own node.
check "a pod without a policy reaches port 9153 of the name server (control)" can_connect e1 packstation a=b kube-dns.kube-system 9153
refused "Packstation does not" can_connect e2 packstation "$like_packstation" kube-dns.kube-system 9153

section "a new pod of the database"
kubectl -n packstation delete pod -l app=postgres --wait >/dev/null
check "it starts" kubectl -n packstation rollout status deployment/postgres --timeout 180s
check "the first admin is still there" has_first_admin

section "restart and rights of the volumes"
delete_packstation_pod
check "ready after a restart" is_ready

# Kubernetes sets the rights of such a volume only while no other pod has it.
stop_packstation >/dev/null
start_with_group_rights
check "with fsGroupChangePolicy Always, the CA is refused with its path (control)" log_says ca 'ca.pem: other users can read'
kubectl -n packstation rollout undo deployment/packstation >/dev/null

stop_packstation >/dev/null
on_volume packstation-keys 'chown 0:0 /v; chmod 755 /v; chmod 644 /v/ca.pem'
on_volume packstation-quarantine 'chown 0:0 /v; chmod -R go+rX /v'
begin_start
check "restored volumes are refused" log_says ca 'ca.pem: other users can read'

stop_packstation >/dev/null
kubectl -n packstation apply -f examples/repair-volumes.yaml >/dev/null
check "repair-volumes.yaml" kubectl -n packstation wait --for=condition=complete job/repair-volumes --timeout 60s
check "ready after the repair" start_packstation
delete_packstation_pod
check "and after another restart" is_ready
check "the CA is the same" [ "$(ca_checksum)" = "$first_ca" ]

section "certificate and settings"
create_certificate second
check "a renewed certificate is used" retry 50 0 second_certificate_is_used
check "without a restart" has_not_restarted
before=$(packstation_pod)
check "helm upgrade with another setting" helm_packstation upgrade --set config.ui.timeZone=Europe/Berlin
check "ready" is_ready
check "it started again" [ "$(packstation_pod)" != "$before" ]

section "a stop during an upload"
check "a user for the upload" create_service_account
head -c 20000000 /dev/zero >"$tmp/slow"
check "during a helm upgrade, the upload ends normally" \
  during_upload helm_packstation upgrade --set config.ui.timeZone=Europe/Paris
check "ready" is_ready
refused "with only 10 seconds to stop, it is cut (control)" \
  during_upload kubectl -n packstation delete pod -l "$packstation_pods" --grace-period 10 --wait=false
check "ready" is_ready

section "a private CA"
kubectl -n packstation create configmap company-ca --from-file=company.pem="$tmp/tls.crt" >/dev/null
check "helm upgrade with an identity provider" use_identity_provider
check "without trustedCAs, its certificate is refused (control)" log_says packstation "certificate signed by unknown authority"
check "helm upgrade with trustedCAs" \
  use_identity_provider --set 'trustedCAs[0].configMap=company-ca' --set 'trustedCAs[0].key=company.pem'
check "its certificate is trusted" log_says packstation "identity provider.*404 Not Found"

section "LDAP"
set_search_password first
refused "helm upgrade with a directory and without its Secret" use_directory
cp "$tmp/out" "$tmp/refusal" # check writes its own output to $tmp/out
check "it says why" grep 'secrets.ldapSearch is missing' "$tmp/refusal"
check "helm upgrade with a directory" use_directory --set secrets.ldapSearch=company-ldap
check "ready" is_ready
check "it connects to the directory" log_says packstation "users of the LDAP directory can't sign in yet"
before=$(packstation_pod)
set_search_password second
check "a new password is used" new_password_is_used
check "without a restart" [ "$(packstation_pod)" = "$before" ]

section "uninstall and install again"
helm uninstall packstation -n packstation >/dev/null
is_gone >/dev/null
check "the volumes are still there" kubectl -n packstation get pvc packstation-keys packstation-quarantine packstation-release
check "helm install" helm_packstation install
check "ready" is_ready
check "the CA is the same" [ "$(ca_checksum)" = "$first_ca" ]

section "a lost CA"
add_worker_to_database || bad "register a worker"
stop_packstation >/dev/null
on_volume packstation-keys 'mv /v/ca.pem /v/lost'
begin_start
check "with a worker and without its CA, it does not start, and the log contains the reason" \
  log_says ca 'ca.pem is missing, but workers are registered'
check "helm upgrade with the command ca replace" helm_command upgrade ca,replace
grep '^created' "$tmp/out"
check "helm upgrade" helm_packstation upgrade
check "ready with the new CA" is_ready
check "it is another CA" [ "$(ca_checksum)" != "$first_ca" ]

section "a command instead of Packstation"
check "helm upgrade with a command, while Packstation runs" helm_command upgrade ca,replace
check "Packstation is stopped" is_gone
refused "helm upgrade with a command that fails" helm_command upgrade block-user,nobody
kubectl -n packstation logs job/packstation-command >"$tmp/command-log"
check "the log contains the reason" grep nobody "$tmp/command-log"
check "the next command works" helm_command upgrade ca,replace
check "helm upgrade" helm_packstation upgrade
check "Packstation runs again" is_ready
stop_packstation >/dev/null
check "helm upgrade after kubectl scale" helm_packstation upgrade
check "Packstation runs again" is_ready
finish
