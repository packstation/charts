# Packstation charts

[![Test](https://github.com/packstation/charts/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/packstation/charts/actions/workflows/test.yml?query=branch%3Amain)
[![License](https://img.shields.io/github/license/packstation/charts)](LICENSE)

Helm charts for [Packstation](https://github.com/packstation/packstation), a secure file gateway.

| Chart | Installs |
|---|---|
| [packstation](charts/packstation) | Central Packstation, once |
| [packstation-worker](charts/packstation-worker) | A worker with ClamAV, once for each worker |

> [!NOTE]
> There is no release of Packstation yet. The charts are for a trial, and their values can still change.

## Try Packstation

You need a cluster with Kubernetes 1.25 or newer and a default storage class, `kubectl`, Helm 3.10 or newer, and `openssl`. Run the commands in a copy of this repository.

NetworkPolicies protect Packstation and its database. They only work if the network plugin of your cluster supports them, and they never limit the traffic between a pod and its own node.

> [!NOTE]
> No image is published yet. Until then, [build it yourself](#build-the-image) first.

1. **Create the namespace and the passwords:**

    ```bash
    kubectl create namespace packstation
    kubectl config set-context --current --namespace packstation

    owner=$(openssl rand -hex 24) runtime=$(openssl rand -hex 24)
    kubectl create secret generic packstation-database \
      --from-literal=owner-password="$owner" \
      --from-literal=password="$runtime" \
      --from-literal=migration-url="postgres://packstation_owner:$owner@postgres/packstation?sslmode=disable" \
      --from-literal=url="postgres://packstation:$runtime@postgres/packstation?sslmode=disable"
    ```

2. **Create a certificate** for `localhost`. Your browser will warn you about it:

    ```bash
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
      -subj /CN=localhost -addext subjectAltName=DNS:localhost -keyout tls.key -out tls.crt
    kubectl create secret tls packstation-tls --cert tls.crt --key tls.key
    rm tls.key tls.crt
    ```

3. **Start a database.** It is for a trial only: it has no backups and no encryption.

    ```bash
    kubectl apply -f examples/postgres.yaml
    kubectl rollout status deployment/postgres
    ```

4. **Install Packstation:**

    ```bash
    helm install packstation charts/packstation -f examples/trial.yaml
    kubectl rollout status deployment/packstation
    ```

5. **Create the first admin.** The command prints a setup code:

    ```bash
    kubectl exec deployment/packstation -- packstation init --admin-user ada
    ```

6. **Open Packstation:**

    ```bash
    kubectl port-forward service/packstation 8443:443
    ```

    At `https://localhost:8443/setup`, use the setup code to choose a password and connect an authenticator app.

You can now upload files. They wait for a scan until you add a worker.

## Add a worker

A worker scans the files. It has a namespace of its own, because it processes files from people you may not trust. Its node needs 6 GB of free memory and 10 GB of free disk space.

1. **Register the worker** at **Administration > Workers** with the scanner `clamav`, and copy the join token.

2. **Save the token** in a Secret. Paste it, press Enter and then Ctrl+D:

    ```bash
    kubectl create namespace packstation-worker
    kubectl -n packstation-worker create secret generic packstation-join-token --from-file=join-token=/dev/stdin
    ```

3. **Install the worker:**

    ```bash
    helm install packstation-worker charts/packstation-worker -n packstation-worker \
      --set config.worker.url=https://packstation-internal.packstation.svc:9443 \
      --set secrets.joinToken=packstation-join-token
    ```

4. **Check the log.** While ClamAV starts, it contains the error `the scanner does not work`. After one to two minutes, it contains `the scanner works`:

    ```bash
    kubectl -n packstation-worker logs -f deployment/packstation-worker
    ```

The token works once and for one hour. The worker then has a certificate on its volume.

**For more workers,** repeat the steps with another name for the worker, the Secret and the Helm release. To let one worker scan more files at the same time, set `config.worker.parallel`. The chart gives ClamAV the [memory and disk space](https://packstation.github.io/packstation/clamav#files-at-the-same-time) for it.

**Without `examples/trial.yaml`,** first add the namespace of the worker to `internal.namespaces` of Central Packstation, or the worker can't connect. For a worker in another cluster, use `internal.networks` and `internal.service`. This is not tested yet.

**ClamAV has no connection to other networks.** Only the pod `signatures` does, to download new signatures from port 443. To limit the addresses it can reach, set `networkPolicy.signatures`. For a mirror or a proxy, see [Network without internet](#network-without-internet). If the signatures are older than yesterday, ClamAV waits up to 3 minutes for new ones before it starts.

**After `helm uninstall`,** register the worker again: its certificate is deleted.

### Build the images

Only needed until the images are published. Run this in a copy of the main repository, here for a cluster with kind. The second image is [scanner-clamav](https://github.com/packstation/scanner-clamav), for the worker:

```bash
podman build -t localhost/packstation:trial .
scripts/scanner-clamav.sh
podman save -m localhost/packstation:trial "$(scripts/image.sh scanner-clamav)" -o packstation.tar
kind load image-archive packstation.tar
```

Then add `--set image.repository=localhost/packstation --set image.tag=trial` to `helm install`. The values of the worker already contain the name of the second image.

## Settings

`config` is the same as `packstation.yaml`, so the [configuration guide](https://packstation.github.io/packstation/configuration) applies:

```yaml
config:
  ui:
    publicUrl: https://packstation.example.org
  auth:
    oidc:
      issuer: https://sso.example.org
      apiAudiences: [packstation]
      clientId: packstation

secrets:
  database: packstation-database
  oidcClient: packstation-oidc
```

All other values are about Kubernetes. [values.yaml](charts/packstation/values.yaml) describes them. The chart sets addresses and directories itself, and refuses them in `config`.

**Secrets:** the chart never contains a password or key, only names of Secrets that you have created. After you change one, restart Packstation:

```bash
kubectl rollout restart deployment/packstation
```

A change of `config` restarts it automatically. A renewed certificate and a new password for LDAP need no restart. Every restart stops uploads and downloads that are running.

## Use it in production

### Secrets

Write each value into a file, so that it is not in the history of your shell. Then create the Secrets that you need:

```bash
kubectl create secret generic packstation-database --from-file=url --from-file=migration-url
kubectl create secret generic packstation-oidc --from-file=client-secret
kubectl create secret generic packstation-quarantine-s3 --from-file=access-key --from-file=secret-key
```

Delete the files afterwards. You can also use a tool such as External Secrets, if it creates Secrets with the same keys.

For [additional identity providers](https://packstation.github.io/packstation/several-providers), set the Secret for each `id`. The chart sets `clientSecretFile`:

```yaml
secrets:
  additionalProviders:
    partner: packstation-partner
```

### Database

Use PostgreSQL 16 or newer, with backups. Create the database and its two users as in [Database](https://packstation.github.io/packstation/configuration#database), and use `sslmode=verify-full` in both URLs.

### Memory for ClamAV

ClamAV requests 3 GB of memory and can use up to 6 GB. For production, request all 6 GB, because on a full node a large file can otherwise stop ClamAV. In the values of the worker:

```yaml
clamav:
  resources: # replaces all defaults, so set all four
    requests: {cpu: 500m, memory: 6Gi, ephemeral-storage: 6Gi}
    limits: {memory: 6Gi}
```

If you increase `config.worker.parallel`, also increase [memory and disk space](https://packstation.github.io/packstation/clamav#files-at-the-same-time) here.

### Your own scanner

A worker can run [your own scanner](https://packstation.github.io/packstation/custom-scanners) instead of ClamAV. Register it with the name of your scanner, and set the name and the image in the values of the worker:

```yaml
clamav:
  enabled: false

scanners:
  - name: acme
    image: {repository: registry.example.org/acme-scanner, tag: "1.0"}
```

Your service must listen on port 8000. It runs as the user `65532`, can only write to `/tmp`, and has no connection to other networks. For a license key, use `env` with a Secret. To use ClamAV too, install the chart a second time with another name.

### Other ports

Packstation can only connect to the ports 5432 and 443. If your database, identity provider, LDAP server or S3 server uses another port, add it to `networkPolicy.egress`. For a server in the same cluster, use the port of its pod, not the one of its Service. The list replaces the default one:

```yaml
networkPolicy:
  egress:
    - ports: [{port: 5432}, {port: 443}, {port: 9000}]
```

### LDAP

Save the password of the [search account](https://packstation.github.io/packstation/ldap) in a Secret:

```bash
kubectl create secret generic packstation-ldap --from-file=password
```

Then set the directory, and open the port of its servers. The chart sets `searchPasswordFile`:

```yaml
config:
  auth:
    ldap:
      type: activeDirectory
      addresses: [ldaps://dc1.example.org, ldaps://dc2.example.org]
      searchAccount: packstation@example.org
      baseDn: dc=example,dc=org

secrets:
  ldapSearch: packstation-ldap

networkPolicy:
  egress:
    - ports: [{port: 5432}, {port: 443}, {port: 636}] # 389 for ldap://
```

If the servers have a certificate from a private CA, also set [`trustedCAs`](#ca-of-your-company). You can change the password in the Secret at any time. Packstation uses it after about two minutes.

### Load balancer

Packstation ends TLS itself:

```yaml
service:
  type: LoadBalancer
  externalTrafficPolicy: Local

tls:
  secret: packstation-tls
```

Create the Secret with `kubectl create secret tls`, or let cert-manager create it. The host comes from `config.ui.publicUrl`:

```yaml
tls:
  secret: packstation-tls
  issuerRef: {name: company, kind: ClusterIssuer}
```

Without `externalTrafficPolicy: Local`, Packstation can see the address of a node instead of the client. Then audit events contain the wrong address, tokens that are limited to networks are refused, and failed sign-ins of one user can block others. After the installation, sign in and check the address in the [audit event](https://packstation.github.io/packstation/audit-events).

### Ingress

With an Ingress, Packstation gets plain HTTP, so only the Ingress controller may reach it. This example is for Traefik in the namespace `traefik`, in a cluster where pods have addresses in `10.244.0.0/16`:

```yaml
config:
  trustedProxies: [10.244.0.0/16]

ingress:
  enabled: true
  className: traefik
  tlsSecret: packstation-tls

networkPolicy:
  from:
    - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: traefik}}
```

Traefik stops every request that takes longer than 60 seconds, so also large uploads. Change this in the values of its own chart, and let it see the address of the client:

```yaml
ports:
  websecure:
    transport:
      respondingTimeouts:
        readTimeout: 0

service:
  spec:
    externalTrafficPolicy: Local
```

With another controller, check three things: the largest upload, the longest time of a request, and that it passes uploads on without storing them first.

### HSTS

With HSTS, browsers only use HTTPS for your host name. Start with a day, and read [HSTS](https://packstation.github.io/packstation/reverse-proxy#hsts) before you increase it:

```yaml
config:
  tls:
    hstsMaxAge: 24h
```

If your Ingress controller already sends the header `Strict-Transport-Security`, leave it out.

### CA of your company

If your identity provider, S3 server or database has a certificate from an internal CA, name the Secret or ConfigMap with the CA:

```yaml
trustedCAs:
  - configMap: company-ca
    key: ca.crt
```

The chart uses only this key. The public CAs stay trusted. For the database, also add `sslrootcert=/etc/packstation/ca/company-ca/ca.crt` to both URLs.

Packstation reads the certificates only at the start. After a change in the Secret or ConfigMap, restart it with `kubectl rollout restart deployment/packstation`.

### Network without internet

**Images:** copy them into your registry, and set `image.repository` and `imagePullSecrets`. For the worker, also set `clamav.image.repository` and `clamav.scannerImage.repository`.

**Signatures:** ClamAV needs new signatures every day. In the values of the worker, set a mirror, a proxy, or both. With both, the connection to the mirror uses the proxy. This example has a proxy with a password and a mirror with a certificate from an internal CA:

```yaml
clamav:
  mirror: https://mirror.example.org/clamav

secrets:
  proxy: packstation-proxy

trustedCAs:
  - configMap: company-ca

networkPolicy:
  signatures:
    - ports: [{port: 3128}] # the port of the proxy, or of the mirror if there is no proxy
```

- The mirror needs the current `main.cvd`, `daily.cvd` and `bytecode.cvd`, see [Signatures](https://packstation.github.io/packstation/closed-networks#signatures).
- If the proxy needs no password, set `httpsProxy: http://proxy.example.org:3128` instead of `secrets.proxy`.
- With a password, create the Secret. Paste the URL, for example `http://user:password@proxy.example.org:3128`, press Enter and then Ctrl+D. Write special characters in the password as in a URL, for example `%23` for `#`:

    ```bash
    kubectl -n packstation-worker create secret generic packstation-proxy --from-file=proxy=/dev/stdin
    ```

Check the log with `kubectl -n packstation-worker logs deployment/packstation-worker-signatures`. After `the download failed`, it tries again every 5 minutes. After a change in the Secret or the CA, restart it with `kubectl -n packstation-worker rollout restart deployment/packstation-worker-signatures`.

**Sign-in:** if Packstation can reach the identity provider only through a proxy, set `httpsProxy` or `secrets.proxy` in the values of Packstation in the same way, and add the port of the proxy to `networkPolicy.egress`. List the hosts to connect to directly in `noProxy`.

### S3

Set the bucket in `config.storage`, and the name of the Secret with the keys `access-key` and `secret-key`. The store then needs no volume:

```yaml
config:
  storage:
    quarantine:
      s3: {endpoint: https://s3.example.org, bucket: packstation-quarantine}

secrets:
  quarantineS3: packstation-quarantine-s3
```

### Backup

Back up the database first, then both stores and the volume `packstation-keys`. It contains the CA for workers (`ca.pem`) and the key for local users (`local.key`), which Packstation creates at the first start. To copy the volumes with `kubectl`, use the pod in [volumes.yaml](examples/volumes.yaml).

> [!WARNING]
> Keep the backup of `packstation-keys` in another place than the one of the database. Together they contain the second factor of every local user.

**To keep the key in a Secret instead,** create one with the key `local-key`, for example from `openssl rand -base64 32`, and set `secrets.localKey` before the first start. Then it is not in the backup of the volume. Save it separately.

| What happened | What to do |
|---|---|
| The pod moved, or you ran `helm upgrade` | Nothing |
| The cluster was rebuilt, or a file in `packstation-keys` was deleted | Restore the backup |
| The CA was stolen, or there is no backup of it | Run `ca replace`, see below. Then every worker has to join again. |
| There is no backup of `local.key` | Every local user needs a new setup code, see [If the key is lost](https://packstation.github.io/packstation/local-users#if-the-key-is-lost) |

**After you restore volumes,** other users can often read the files, and Packstation refuses them. Its log then contains the path and `other users can read`. Repair the volumes while Packstation is stopped:

```bash
kubectl apply -f examples/repair-volumes.yaml
kubectl wait --for=condition=complete job/repair-volumes
kubectl delete job repair-volumes
```

The Job runs as root. If the namespace enforces the Pod Security level `restricted`, an admin has to allow root there until the Job has finished. Packstation itself runs with `restricted`.

If `ca.pem` is missing but workers are registered, or `local.key` is missing but local users have an authenticator app, Packstation does not start. The log of the container `ca` contains the reason. After you restore the database, install Packstation with `--set 'command={restored,--yes}'` first. See [Restore](https://packstation.github.io/packstation/backup#restore).

### Run a command

While Packstation runs, use `kubectl exec deployment/packstation -- packstation ...`. If it does not start, or must not start yet, set `command`. It runs once instead of Packstation:

```bash
helm upgrade packstation charts/packstation -f values.yaml --set 'command={ca,replace}'
kubectl logs job/packstation-command
helm upgrade packstation charts/packstation -f values.yaml
```

The last line starts Packstation again. The command can start before a running Packstation has stopped. Before `restored`, stop it with `kubectl scale deployment/packstation --replicas 0`. Always use `-f values.yaml`: without it, Helm keeps `command` and runs it again. If a command can take longer than 5 minutes, add `--timeout 30m`, or Helm fails while the Job goes on. Don't run `init` like this, because the setup code would be in the log.

### Update and uninstall

`helm upgrade` updates the tables before Packstation starts. Update Central Packstation first, then the workers.

Each chart has its own version. It installs the version of Packstation in its `appVersion`: `helm show chart charts/packstation` shows it before the installation, and `helm list` after it.

`helm uninstall` keeps the volumes, and an installation with the same name uses them again. If you delete the namespace, the volumes are deleted too. To delete only the files, the CA and the key for good:

```bash
kubectl delete pvc packstation-keys packstation-quarantine packstation-release
```

## License

[Apache License 2.0](LICENSE)
