#!/usr/bin/env bash
# Signs users of an LDAP server in the cluster in, with the settings of the README, see lib.sh.
#   test/ldap.sh openldap|samba
# LDAP_IMAGE is built from scripts/ldap in packstation/packstation.
kind=$1
. "$(dirname "$0")/lib.sh"
password=T1-$(openssl rand -hex 12); begin=$SECONDS # Samba refuses a simple one

section "the directory: $kind"
load_image "$LDAP_IMAGE" || exit
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=Company CA" -keyout "$tmp/ca.key" -out "$tmp/ca.pem" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=dc1" -keyout "$tmp/key.pem" -out "$tmp/csr" 2>/dev/null
openssl x509 -req -in "$tmp/csr" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" -days 2 -extfile <(echo "subjectAltName=DNS:directory.other.svc") -out "$tmp/cert.pem" 2>/dev/null
o() { kubectl -n other "$@"; }
o create secret generic directory-tls --from-file=ca.pem="$tmp/ca.pem" --from-file=cert.pem="$tmp/cert.pem" --from-file=key.pem="$tmp/key.pem" >/dev/null
o apply -f - >/dev/null <<Y
apiVersion: v1
kind: Service
metadata: {name: directory}
spec: {selector: {app: directory}, ports: [{port: 636}]}
---
apiVersion: v1
kind: Pod
metadata: {name: directory, labels: {app: directory}}
spec:
  hostname: dc1
  terminationGracePeriodSeconds: 1
  containers:
    - name: directory
      image: $LDAP_IMAGE
      imagePullPolicy: Never
      # Keep the limit of 1024: slapd reserves memory for every file that it may open. Without the limit it was not ready after 300 s in kind.
      command: [sh, -c, "ulimit -n 1024; exec sh /$kind.sh $password users"]
      readinessProbe: {tcpSocket: {port: 636}, periodSeconds: 2}
      resources: {limits: {memory: 1Gi}}
      volumeMounts: [{name: tls, mountPath: /tls, readOnly: true}]
  volumes: [{name: tls, secret: {secretName: directory-tls}}]
Y
check "it starts" o wait --for=condition=Ready pod/directory --timeout 300s || { o logs directory --tail 20; finish; }
echo "($((SECONDS - begin)) s for the directory. Without our limit, it could open $(o exec directory -- sh -c "ulimit -n") files)"

if [ "$kind" = samba ]; then type=activeDirectory search=search@example.test
  id_of() { o exec directory -- samba-tool group show "$1" --attributes=objectSid 2>/dev/null | sed -n 's/^objectSid: //p'; }
else type=other search=cn=search\\,dc=example\\,dc=test
  id_of() { o exec directory -- slapcat -f /tmp/slapd.conf -a "(cn=$1)" 2>/dev/null | sed -n 's/^entryUUID: //p'; }; fi
kubectl -n packstation create secret generic packstation-ldap --from-literal=password=$password >/dev/null
kubectl -n packstation create configmap company-ca --from-file=ca.crt="$tmp/ca.pem" >/dev/null
directory() { helm_packstation upgrade --set config.auth.ldap.type=$type --set "config.auth.ldap.addresses={ldaps://directory.other.svc}" --set config.auth.ldap.searchAccount="$search" \
  --set config.auth.ldap.baseDn='dc=example\,dc=test' --set secrets.ldapSearch=packstation-ldap "$@" && is_ready; }
opened=(--set 'networkPolicy.egress[0].ports[0].port=5432' --set 'networkPolicy.egress[0].ports[1].port=443' --set 'networkPolicy.egress[0].ports[2].port=636')
not="users of the LDAP directory can't sign in yet"; yes="users of the LDAP directory can sign in"

section "sign-in"
check "helm upgrade without the port in networkPolicy.egress (control)" directory --set trustedCAs[0].configMap=company-ca
check "it does not reach the directory" log_says packstation "$not"; grep "$not" "$tmp/log" | tail -1 | cut -c1-400
check "helm upgrade without trustedCAs (control)" directory "${opened[@]}"
check "its certificate is refused" log_says packstation "$not.*unknown authority"
check "helm upgrade as in the README" directory "${opened[@]}" --set trustedCAs[0].configMap=company-ca
check "the directory answers" log_says packstation "$yes"
admins=$(id_of admins) releasers=$(id_of releasers); echo "admins: $admins, releasers: $releasers"
check "the group admins gets the role admin" kubectl -n packstation exec deployment/packstation -- packstation grant --role admin --group "ldap:$admins"
check "the group releasers gets the role releaser" kubectl -n packstation exec deployment/packstation -- packstation grant --role releaser --group "ldap:$releasers"
pages_answer
person() { # name, method, path
  curl -sS --fail-with-body --cacert "$tmp/tls.crt" -b "$tmp/$1" -c "$tmp/$1" -H 'Origin: https://localhost:8443' -H 'Content-Type: application/json' -X "$2" "https://localhost:18443/api/v1/$3" "${@:4}"; }
enters() { person "$1" POST session -d "{\"source\": \"default\", \"username\": \"$1\", \"password\": \"${2:-$password}\"}"; }
may() { person "$1" GET me | tee "$tmp/me" | grep -q "\"$2\""; }
check "ada signs in" enters ada; check "ada is an admin" may ada access:manage
check "rob signs in" enters rob; check "rob can release" may rob submissions:release
refused "rob is no admin" may rob access:manage
check "uma signs in" enters uma; refused "uma has no role" may uma submissions:read
refused_with() { local out; out=$(enters "$@" 2>&1); echo "$out" | tail -2; grep -q "$want" <<<"$out"; }
want=' 400'; check "a wrong password is refused with 400" refused_with rob not-this-one
want=' 400'; check "an unknown user is refused with 400" refused_with nobody
check "rob signs in after that" enters rob

section "a wrong password of the search account, and the right one again"
set_password() { kubectl -n packstation create secret generic packstation-ldap --from-literal=password="$1" --dry-run=client -o yaml | kubectl -n packstation apply -f - >/dev/null 2>&1; }
logged() { for _ in $(seq 70); do [ "$(kubectl -n packstation logs deployment/packstation | grep -c "$1")" -ge "$2" ] && return; sleep 3; done; kubectl -n packstation logs deployment/packstation --tail 5; return 1; }
at=$SECONDS; set_password wrong-one; check "Packstation notices the new password" logged 'password of the search account has changed' 1; echo "(after $((SECONDS - at)) s)"
check "the log says that the directory refuses the account" logged 'refuses the search account' 1; kubectl -n packstation logs deployment/packstation | grep 'refuses the search' | tail -1 | cut -c1-400
at=$SECONDS; set_password $password; check "and the right one again" logged 'password of the search account has changed' 2; echo "(after $((SECONDS - at)) s)"
works() { for _ in $(seq 20); do enters uma >/dev/null 2>&1 && return; sleep 4; done; enters uma; }
check "uma signs in again" works
[ "$(kubectl -n packstation get pod -l app.kubernetes.io/instance=packstation -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" = 0 ] && ok "without a restart" || bad "without a restart"
echo "($((SECONDS - begin)) s for everything about LDAP)"
finish
