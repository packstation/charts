#!/usr/bin/env bash
# Signs users of an LDAP server in the cluster in, with the settings of the README, see README.md in this directory.
#   test/ldap.sh openldap|samba
# LDAP_IMAGE is built from scripts/ldap in packstation/packstation.
kind=$1
. "$(dirname "$0")/lib.sh"
begin=$SECONDS
password=T1-$(openssl rand -hex 12) # of everybody in the directory. Samba refuses a simple one.

# What the log of Packstation says
cannot_sign_in="users of the LDAP directory can't sign in yet"
can_sign_in="users of the LDAP directory can sign in"

# The directory, in the namespace other

create_directory_certificate() { # from a CA of its own
  local key=(-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes)
  openssl req -x509 "${key[@]}" -days 2 -subj "/CN=Company CA" -keyout "$tmp/ca.key" -out "$tmp/ca.pem"
  openssl req "${key[@]}" -subj "/CN=dc1" -keyout "$tmp/key.pem" -out "$tmp/csr"
  openssl x509 -req -in "$tmp/csr" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" -days 2 \
    -extfile <(echo "subjectAltName=DNS:directory.other.svc") -out "$tmp/cert.pem"
  kubectl -n other create secret generic directory-tls \
    --from-file=ca.pem="$tmp/ca.pem" --from-file=cert.pem="$tmp/cert.pem" --from-file=key.pem="$tmp/key.pem"
}

directory_starts() {
  sed "s|IMAGE|$LDAP_IMAGE|; s/KIND/$kind/; s/PASSWORD/$password/" test/lib/directory-pod.yaml | kubectl -n other apply -f - &&
    kubectl -n other wait --for=condition=Ready pod/directory --timeout 300s && return
  kubectl -n other logs directory --tail 20
  return 1
}

in_directory() { # command
  kubectl -n other exec directory -- "$@"
}

case $kind in
  samba)
    type=activeDirectory
    search_account=search@example.test
    id_of_group() { # name
      in_directory samba-tool group show "$1" --attributes=objectSid 2>/dev/null | sed -n 's/^objectSid: //p'
    }
    ;;
  openldap)
    type=other
    search_account='cn=search\,dc=example\,dc=test'
    id_of_group() { # name
      in_directory slapcat -f /tmp/slapd.conf -a "(cn=$1)" 2>/dev/null | sed -n 's/^entryUUID: //p'
    }
    ;;
esac

# Packstation with the directory

use_directory() { # more options for helm
  helm_packstation upgrade \
    --set config.auth.ldap.type="$type" \
    --set "config.auth.ldap.addresses={ldaps://directory.other.svc}" \
    --set config.auth.ldap.searchAccount="$search_account" \
    --set config.auth.ldap.baseDn='dc=example\,dc=test' \
    --set secrets.ldapSearch=packstation-ldap "$@" && is_ready
}

trusted_ca=(--set 'trustedCAs[0].configMap=company-ca')
open_port=( # the two that the chart opens, and the one for LDAP
  --set 'networkPolicy.egress[0].ports[0].port=5432'
  --set 'networkPolicy.egress[0].ports[1].port=443'
  --set 'networkPolicy.egress[0].ports[2].port=636'
)

set_search_password() { # password
  kubectl -n packstation create secret generic packstation-ldap --from-literal=password="$1" --dry-run=client -o yaml |
    kubectl -n packstation apply -f - >/dev/null 2>&1
}

grant_to_group() { # role, ID of the group
  kubectl -n packstation exec deployment/packstation -- packstation grant --role "$1" --group "ldap:$2"
}

log_has_lines() { # how many at least, regular expression
  retry 70 3 count_in_log "$1" "$2" && return
  kubectl -n packstation logs deployment/packstation --tail 5
  return 1
}

count_in_log() { # how many at least, regular expression
  [ "$(kubectl -n packstation logs deployment/packstation | grep -c "$2")" -ge "$1" ]
}

# People who sign in

as_person() { # name, method, path, then more arguments for curl
  curl -sS --fail-with-body --cacert "$tmp/tls.crt" -b "$tmp/$1" -c "$tmp/$1" \
    -H 'Origin: https://localhost:8443' -H 'Content-Type: application/json' \
    -X "$2" "https://localhost:18443/api/v1/$3" "${@:4}"
}

signs_in() { # name, password if it is another one
  as_person "$1" POST session \
    -d "{\"source\": \"default\", \"username\": \"$1\", \"password\": \"${2:-$password}\"}"
}

sign_in_gives_400() { # name, password if it is another one
  signs_in "$@" >"$tmp/sign-in" 2>&1
  tail -2 "$tmp/sign-in"
  grep -q ' 400' "$tmp/sign-in"
}

may() { # name, permission
  as_person "$1" GET me >"$tmp/me" || return 2 # no answer is not a no
  grep "\"$2\"" "$tmp/me"
}

section "the directory: $kind"
load_image "$LDAP_IMAGE" || exit
create_directory_certificate >/dev/null 2>&1
check "it starts" directory_starts || finish
echo "($((SECONDS - begin)) s for the directory. Without our limit, it could open $(in_directory sh -c "ulimit -n") files)"
set_search_password "$password"
kubectl -n packstation create configmap company-ca --from-file=ca.crt="$tmp/ca.pem" >/dev/null

section "sign-in"
check "helm upgrade without the port in networkPolicy.egress (control)" use_directory "${trusted_ca[@]}"
check "it does not reach the directory" log_says packstation "$cannot_sign_in"
grep "$cannot_sign_in" "$tmp/log" | tail -1 | cut -c1-400
check "helm upgrade without trustedCAs (control)" use_directory "${open_port[@]}"
check "its certificate is refused" log_says packstation "$cannot_sign_in.*unknown authority"
check "helm upgrade as in the README" use_directory "${open_port[@]}" "${trusted_ca[@]}"
check "the directory answers" log_says packstation "$can_sign_in"

admins=$(id_of_group admins)
releasers=$(id_of_group releasers)
echo "admins: $admins, releasers: $releasers"
check "the group admins gets the role admin" grant_to_group admin "$admins"
check "the group releasers gets the role releaser" grant_to_group releaser "$releasers"

pages_answer
check "ada signs in" signs_in ada
check "ada is an admin" may ada access:manage
check "rob signs in" signs_in rob
check "rob can release" may rob submissions:release
refused "rob is no admin" may rob access:manage
check "uma signs in" signs_in uma
refused "uma has no role" may uma submissions:read
check "a wrong password is refused with 400" sign_in_gives_400 rob not-this-one
check "an unknown user is refused with 400" sign_in_gives_400 nobody
check "rob signs in after that" signs_in rob

section "a wrong password of the search account, and the right one again"
changed='password of the search account has changed'
start=$SECONDS
set_search_password wrong-one
check "Packstation notices the new password" log_has_lines 1 "$changed"
echo "(after $((SECONDS - start)) s)"
check "the log says that the directory refuses the account" log_has_lines 1 'refuses the search account'
kubectl -n packstation logs deployment/packstation | grep 'refuses the search account' | tail -1 | cut -c1-400

start=$SECONDS
set_search_password "$password"
check "and the right one again" log_has_lines 2 "$changed"
echo "(after $((SECONDS - start)) s)"
check "uma signs in again" retry 20 4 signs_in uma
check "without a restart" has_not_restarted
echo "($((SECONDS - begin)) s for everything about LDAP)"
finish
