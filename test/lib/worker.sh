# shellcheck shell=bash
# The worker in the namespace packstation-worker

worker_labels() { # part of the chart: worker, gate, clamav or scanner
  echo "app.kubernetes.io/name=packstation-worker,app.kubernetes.io/instance=packstation-worker,app.kubernetes.io/component=$1"
}

# Registers a worker as the page "Workers" does, and saves its join token in a Secret.
register_worker() { # name, its scanner
  local token
  token=$(new_join_token)
  database -v name="$1" -v scanner="$2" -v token="$token" <test/lib/register-worker.sql || return
  kubectl -n packstation-worker create secret generic packstation-join-token --from-literal=join-token="$token" >/dev/null
}

new_join_token() { # It contains the fingerprint of the CA and 32 random bytes.
  local content
  content=$({
    on_volume packstation-keys 'cat /v/ca.pem' | openssl x509 -outform DER | openssl dgst -sha256 -binary
    openssl rand 32
  } | base64 -w0 | tr '+/' '-_' | tr -d =)
  echo "pkj_$content"
}

now() {
  date -u +%FT%TZ
}

scanner_works() { # since when, see now
  retry 120 2 worker_log_says_so "$1" && return
  kubectl -n packstation-worker get pods
  kubectl -n packstation-worker logs -l app.kubernetes.io/instance=packstation-worker --prefix --tail 5
  return 1
}

worker_log_says_so() { # since when
  kubectl -n packstation-worker logs deployment/packstation-worker --since-time "$1" >"$tmp/worker-log" 2>/dev/null
  grep -q 'the scanner works' "$tmp/worker-log"
}
