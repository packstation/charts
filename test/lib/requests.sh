# shellcheck shell=bash
# Requests to the API: as ada, the first admin, and as a service account that uploads files

ada_password="a password for the test"
ada_secret= # for the codes of the authenticator app
service_token=pks_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d =)

json_field() { # name. It prints the first value with this name, if it is a text.
  grep -o "\"$1\": *\"[^\"]*\"" | head -1 | cut -d'"' -f4
}

# Ada

as_ada() { # method, path, then more arguments for curl. It sends what a browser would send.
  curl -sS --fail-with-body --cacert "$tmp/tls.crt" -b "$tmp/ada" -c "$tmp/ada" \
    -H 'Origin: https://localhost:8443' -H 'Content-Type: application/json' \
    -X "$1" "https://localhost:18443/api/v1/$2" "${@:3}"
}

ada_code() {
  python3 test/lib/one-time-code.py "$ada_secret"
}

ada_sets_up_account() {
  ada_secret=$(as_ada POST setup -d "{\"setup_code\": \"$setup_code\"}" | json_field secret)
  [ -n "$ada_secret" ] || return
  as_ada POST setup/finish -d "{\"setup_code\": \"$setup_code\", \"password\": \"$ada_password\", \"code\": \"$(ada_code)\"}"
}

ada_signs_in() {
  sleep $((31 - $(date +%s) % 30)) # each code works once, so it waits for the next one
  as_ada POST session -d "{\"username\": \"ada\", \"password\": \"$ada_password\", \"code\": \"$(ada_code)\"}"
}

# The service account

create_service_account() {
  database -v token="$service_token" <test/lib/service-account.sql
}

submissions() { # method, path after /submissions, then more arguments for curl
  curl -sS --fail-with-body --cacert "$tmp/tls.crt" -H "Authorization: Bearer $service_token" \
    -X "$1" "https://localhost:18443/api/v1/submissions$2" "${@:3}"
}

# The EICAR test file, which every scanner finds. It is in two parts so that virus scanners leave this file alone.
eicar='X5O!P%@AP[4\PZX54(P^)7CC)7}$''EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'

# Uploads a file, and waits for the result of its scan.
upload_gives() { # filename, content, verdict, state of the file
  local id
  id=$(submissions POST "" -H 'Content-Type: application/json' -d "{\"filename\": \"$1\"}" | json_field id)
  [ -n "$id" ] || return
  printf %s "$2" | submissions PUT "/$id/content" -H 'Content-Type: application/octet-stream' --data-binary @- || return

  retry 60 2 has_verdict "$id"
  if grep -q "\"verdict\": *\"$3\"" "$tmp/scans" && retry 15 2 has_state "$id" "$4"; then
    return
  fi
  cat "$tmp/scans"
  submissions GET "/$id"
  return 1
}

has_verdict() { # ID of the upload. The scans are in $tmp/scans afterwards.
  submissions GET "/$1/inspections" >"$tmp/scans"
  grep -q '"verdict"' "$tmp/scans"
}

has_state() { # ID of the upload, state
  [ "$(submissions GET "/$1" | json_field state)" = "$2" ]
}
