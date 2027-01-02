# shellcheck shell=bash
# Central Packstation in the namespace packstation: installation, start and stop, its log, certificate and database

packstation_pods=app.kubernetes.io/instance=packstation
forwarding= # the process of kubectl port-forward

# Empty for the image that the charts name
image_options=()
if [ -n "$IMAGE" ]; then
  image_options=(--set image.repository="${IMAGE%:*}" --set image.tag="${IMAGE##*:}")
fi

# Installation

helm_packstation() { # install or upgrade, then more options for helm
  helm "$1" packstation charts/packstation -n packstation -f examples/trial.yaml \
    --set storage.className=test "${image_options[@]}" "${@:2}"
}

# Runs a command of Packstation instead of the server, and prints its log.
helm_command() { # install or upgrade, the command with commas, then more options for helm
  helm_packstation "$1" --set "command={$2}" "${@:3}" &&
    kubectl -n packstation logs job/packstation-command
}

create_database_passwords() {
  local owner runtime
  owner=$(openssl rand -hex 24)
  runtime=$(openssl rand -hex 24)
  kubectl -n packstation create secret generic packstation-database \
    --from-literal=owner-password="$owner" \
    --from-literal=password="$runtime" \
    --from-literal=migration-url="postgres://packstation_owner:$owner@postgres/packstation?sslmode=disable" \
    --from-literal=url="postgres://packstation:$runtime@postgres/packstation?sslmode=disable" >/dev/null
}

# Creates or replaces the certificate for browsers. It is for localhost, and the name only tells two of them apart.
create_certificate() { # name
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -subj "/CN=$1" -addext subjectAltName=DNS:localhost -keyout "$tmp/tls.key" -out "$tmp/tls.crt" 2>/dev/null
  kubectl -n packstation create secret tls packstation-tls --cert "$tmp/tls.crt" --key "$tmp/tls.key" --dry-run=client -o yaml |
    kubectl -n packstation apply -f - >/dev/null
}

# Start and stop

is_ready() { # time limit, by default 90 seconds
  kubectl -n packstation rollout status deployment/packstation --timeout "${1:-90s}" && return
  show_why_not_ready
  return 1
}

show_why_not_ready() {
  local pod container
  pod=$(kubectl -n packstation get pod -l "$packstation_pods" -o jsonpath='{.items[0].metadata.name}')
  kubectl -n packstation get pods -o wide
  kubectl -n packstation get events --field-selector "involvedObject.name=$pod"
  for container in migrate ca packstation; do
    echo "log of $container:"
    kubectl -n packstation logs "$pod" -c "$container" --timestamps --tail 5
  done
}

is_gone() {
  kubectl -n packstation wait --for=delete pod -l "$packstation_pods" --timeout 90s
}

stop_packstation() {
  kubectl -n packstation scale deployment/packstation --replicas 0 && is_gone
}

start_packstation() { # time limit, see is_ready
  kubectl -n packstation scale deployment/packstation --replicas 1 && is_ready "$@"
}

packstation_pod() { # It prints the name of the pod that runs, or nothing.
  kubectl -n packstation get pod -l "$packstation_pods" -o name
}

has_not_restarted() {
  [ "$(kubectl -n packstation get pod -l "$packstation_pods" \
    -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" = 0 ]
}

# What is in it

# Waits until the log contains the text. The end of the log is in $tmp/log afterwards.
log_says() { # container, regular expression
  retry 40 1.5 log_contains "$1" "$2" && return
  cat "$tmp/log"
  return 1
}

log_contains() { # container, regular expression
  kubectl -n packstation logs -l "$packstation_pods" -c "$1" --tail 20 >"$tmp/log" 2>/dev/null
  grep -q -- "$2" "$tmp/log"
}

ca_checksum() { # of the CA for workers
  on_volume packstation-keys 'sha256sum /v/ca.pem | cut -c1-64'
}

database() { # options of psql, for example -c QUERY. Without one, it reads the queries from standard input.
  kubectl -n packstation exec -i deployment/postgres -- \
    psql -qtA -v ON_ERROR_STOP=1 -U postgres packstation "$@"
}

# Connection from this computer

# Connects port 18443 with the pod that runs now.
forward_port() {
  stop_forwarding
  kubectl -n packstation port-forward service/packstation 18443:443 >/dev/null 2>&1 &
  forwarding=$!
  sleep 2.5
}

stop_forwarding() {
  [ -n "$forwarding" ] || return 0
  kill "$forwarding" 2>/dev/null
  wait "$forwarding" 2>/dev/null # until it has given back the port
  forwarding=
}

pages_answer() {
  retry 10 0 forward_and_ask
}

forward_and_ask() {
  forward_port
  curl -sf --cacert "$tmp/tls.crt" -o /dev/null https://localhost:18443/readyz
}
