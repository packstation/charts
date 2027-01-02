# shellcheck shell=bash
# The cluster, and pods that try something in it

export KUBECONFIG=$tmp/kubeconfig # never the cluster of the user
[ "$ENGINE" = docker ] || export KIND_EXPERIMENTAL_PROVIDER=$ENGINE

create_cluster() {
  local namespace
  kind create cluster -q --name "$cluster" --image "$NODE_IMAGE" --wait 120s || return
  if [ -n "$IMAGE" ]; then
    load_image "$IMAGE" || return
  fi
  kubectl apply -f test/lib/storage-class.yaml >/dev/null
  for namespace in packstation packstation-worker other; do
    kubectl create namespace "$namespace" >/dev/null
  done
}

clean_up() {
  [ -n "$KEEP" ] || kind delete cluster -q --name "$cluster"
  rm -rf "${tmp:?}"
}

load_image() { # local image
  $ENGINE save "$1" -o "$tmp/image.tar" &&
    kind load image-archive "$tmp/image.tar" --name "$cluster" &&
    rm "$tmp/image.tar"
}

# Whether a new pod reaches a port. It waits first, because the network plugin has to see the pod.
can_connect() { # name of the pod, its namespace, its labels, host, port
  kubectl -n "$2" run "$1" --restart Never --image "$BUSYBOX" --labels "$3" --command -- \
    sh -c "sleep 5; timeout 20 nc -z -w 4 $4 $5" >/dev/null || return
  exit_of_pod "$2" "$1"
}

# Waits until the pod ends, prints its log and removes it. Returns 0 if it was successful, 1 if not, and 2 if it has not ended.
exit_of_pod() { # namespace, pod
  local phase=
  for _ in $(seq 60); do
    phase=$(kubectl -n "$1" get pod "$2" -o jsonpath='{.status.phase}')
    case $phase in
      Succeeded | Failed) break ;;
    esac
    sleep 1
  done
  kubectl -n "$1" logs "$2"
  kubectl -n "$1" delete pod "$2" --wait >/dev/null
  case $phase in
    Succeeded) return 0 ;;
    Failed) return 1 ;;
    *) return 2 ;;
  esac
}

# Runs a shell command as root. The volume is in /v.
on_volume() { # claim, command
  local status
  sed "s/CLAIM/$1/" test/lib/volume-pod.yaml | kubectl -n packstation apply -f - >/dev/null || return
  kubectl -n packstation wait --for=condition=ready pod/volume --timeout 60s >/dev/null &&
    kubectl -n packstation exec volume -- sh -ec "$2"
  status=$?
  kubectl -n packstation delete pod volume --wait >/dev/null
  return $status
}

# Whether the Pod Security level "restricted" would allow the pods whose names start like this. For others, Kubernetes prints
# a warning with the name and the reason.
fits_restricted() { # namespace, start of the names
  ask_for_restricted "$1" && ! grep "^Warning: $2" "$tmp/restricted"
}

breaks_restricted() { # namespace, start of the names
  ask_for_restricted "$1" && grep "^Warning: $2" "$tmp/restricted"
}

ask_for_restricted() { # namespace. It changes nothing. The answer is in $tmp/restricted afterwards.
  kubectl label --dry-run=server --overwrite namespace "$1" \
    pod-security.kubernetes.io/enforce=restricted >"$tmp/restricted" 2>&1
}

address() { # namespace, service
  kubectl -n "$1" get service "$2" -o jsonpath='{.spec.clusterIP}'
}
