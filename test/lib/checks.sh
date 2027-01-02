# shellcheck shell=bash
# Checks and their report. Each check prints one line, which starts with "ok" or "FAILED".

any_failed=no

section() { # title
  printf '\n== %s (%ds)\n' "$1" "$SECONDS"
}

ok() { # what
  echo "ok      $1"
}

bad() { # what
  echo "FAILED  $1"
  any_failed=yes
}

# The command has to succeed. Its output is in $tmp/out afterwards. For a check that all others need: check ... || finish
check() { # what, command
  local what=$1
  shift
  if "$@" >"$tmp/out" 2>&1; then
    ok "$what"
  else
    bad "$what"
    tail -40 "$tmp/out" | awk 1 # with a line break at the end, for the next check
    return 1
  fi
}

# The command has to fail with exit code 1. Another code means that it could not find out.
refused() { # what, command
  local what=$1
  shift
  "$@" >"$tmp/out" 2>&1
  if [ $? = 1 ]; then
    ok "$what"
  else
    bad "$what"
    tail -5 "$tmp/out" | awk 1
  fi
}

# Runs the command until it succeeds.
retry() { # how many times, seconds between them, command
  local times=$1 pause=$2
  shift 2
  for _ in $(seq "$times"); do
    "$@" && return
    sleep "$pause"
  done
  return 1
}

# The last line of every test
finish() {
  stop_forwarding
  echo
  if [ "$any_failed" = no ]; then
    echo "all passed (${SECONDS}s)"
    exit 0
  fi
  echo "something failed (${SECONDS}s)"
  kubectl -n packstation get pods,events | tail -30
  exit 1
}
