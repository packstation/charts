# Tests

Each test with a cluster creates its own with kind, installs Packstation as in the [README](../README.md), and deletes the cluster at the end. GitHub runs all of them for every pull request.

| Test | What it checks |
|---|---|
| `test/central.sh` | The chart `packstation`: Pod Security, NetworkPolicies, restarts, the rights of the volumes, certificates, a private CA, uninstall, a lost CA, and commands |
| `test/worker.sh` | The chart `packstation-worker` with ClamAV: scans, NetworkPolicies, signatures from a mirror through a proxy. Then a backup and a restore with a released file. |
| `test/scanner.sh` | The chart `packstation-worker` with your own scanner instead of ClamAV |
| `test/ldap.sh openldap`, `test/ldap.sh samba` | Sign-in with an LDAP server |
| `test/release.sh` | The scripts of a release: versions, notes and the upload of the charts. It needs no cluster and publishes nothing. |

## Run a test

You need kind, kubectl, Helm, OpenSSL, Python 3, curl, and Podman or Docker. `test/release.sh` also needs Node.js 22.

```bash
test/central.sh
```

| Variable | Meaning |
|---|---|
| `ENGINE=docker` | Use Docker instead of Podman |
| `IMAGE=localhost/packstation:trial` | Test a local image, not the published one that the charts name |
| `KEEP=1` | Keep the cluster after the test |
| `SCANNER` | For `scanner.sh`: a local image of the example in [scanner-base](https://github.com/packstation/scanner-base) |
| `LDAP_IMAGE` | For `ldap.sh`: a local image of `scripts/ldap` in [packstation](https://github.com/packstation/packstation) |

[test.yml](../.github/workflows/test.yml) shows how to build the last two images.

Each check prints a line with `ok` or `FAILED`. After a failure, the test goes on with the next check. The last line says whether all passed. "(control)" marks a check that proves another one: without it, that one could pass for a wrong reason.

## How the tests are built

Every test with a cluster starts with [lib.sh](lib.sh). It loads the helpers, creates the cluster and installs Packstation:

| File | Helpers for |
|---|---|
| [lib/checks.sh](lib/checks.sh) | Checks and their report |
| [lib/cluster.sh](lib/cluster.sh) | The cluster, connections between pods, commands on a volume |
| [lib/packstation.sh](lib/packstation.sh) | Central Packstation: installation, start and stop, log, certificate, database |
| [lib/requests.sh](lib/requests.sh) | Requests to the API, sign-in of the first admin, uploads |
| [lib/worker.sh](lib/worker.sh) | The worker |

What only one test needs is in that test: first its functions, then the checks in the order of the report. Longer YAML and SQL is in a file of its own in [lib](lib).
