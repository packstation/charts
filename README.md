# Packstation charts

Helm charts for [Packstation](https://github.com/packstation/packstation), a secure file gateway.

| Chart | Installs |
|---|---|
| [packstation](charts/packstation) | The main instance, once |
| `packstation-worker` | Planned: a worker with ClamAV, once for each worker |

> [!NOTE]
> There is no release of Packstation yet. The charts are for a trial, and their values can still change.

## Try Packstation

You need a cluster with Kubernetes 1.25 or newer and a default storage class, `kubectl`, Helm 3.10 or newer, and `openssl`. Run the commands in a copy of this repository.

NetworkPolicies protect Packstation and its database. They only work if the network plugin of your cluster supports them.

1. **Build the image** in a copy of the main repository, and make it available in your cluster. With kind:

    ```bash
    podman build -t localhost/packstation:trial .
    podman save localhost/packstation:trial -o packstation.tar
    kind load image-archive packstation.tar
    ```

2. **Create the namespace and the passwords:**

    ```bash
    kubectl create namespace packstation
    kubectl config set-context --current --namespace packstation

    owner=$(openssl rand -hex 24) runtime=$(openssl rand -hex 24)
    kubectl create secret generic packstation-database \
      --from-literal=owner-password="$owner" \
      --from-literal=password="$runtime" \
      --from-literal=migration-url="postgres://packstation_owner:$owner@postgres/packstation?sslmode=disable" \
      --from-literal=url="postgres://packstation:$runtime@postgres/packstation?sslmode=disable"
    kubectl create secret generic packstation-local-key --from-literal=local-key="$(openssl rand -base64 32)"
    ```

3. **Create a certificate** for `localhost`. Your browser will warn you about it:

    ```bash
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
      -subj /CN=localhost -addext subjectAltName=DNS:localhost -keyout tls.key -out tls.crt
    kubectl create secret tls packstation-tls --cert tls.crt --key tls.key
    rm tls.key tls.crt
    ```

4. **Start a database.** It is for a trial only: it has no backups and no encryption.

    ```bash
    kubectl apply -f examples/postgres.yaml
    kubectl rollout status deployment/postgres
    ```

5. **Install Packstation:**

    ```bash
    helm install packstation charts/packstation -f examples/trial.yaml \
      --set image.repository=localhost/packstation --set image.tag=trial
    kubectl rollout status deployment/packstation
    ```

6. **Create the first admin.** The command prints a setup code:

    ```bash
    kubectl exec deployment/packstation -- packstation init --admin-user ada
    ```

7. **Open Packstation:**

    ```bash
    kubectl port-forward service/packstation 8443:443
    ```

    At `https://localhost:8443/setup`, use the setup code to choose a password and connect an authenticator app.

You can now upload files. They wait for a scan until you add a worker.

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

A change of `config` restarts it automatically. A renewed certificate needs no restart. Every restart stops uploads and downloads that are running.

## Use it in production

### Database

Use a PostgreSQL with backups. Create the two users as in [Getting started](https://packstation.github.io/packstation/getting-started#start-packstation), and use `sslmode=verify-full` in both URLs. If its port is not 5432, change `networkPolicy.egress`.

### Certificate

- **From your CA:** create a Secret with `kubectl create secret tls`, and set its name in `tls.secret`.
- **From cert-manager:** also set `tls.issuerRef`. The host comes from `config.ui.publicUrl`.

    ```yaml
    tls:
      secret: packstation-tls
      issuerRef: {name: company, kind: ClusterIssuer}
    ```

- **At an Ingress:** Packstation then gets plain HTTP, so only the Ingress controller may reach it. This example is for ingress-nginx, where the pods of the cluster have addresses in `10.244.0.0/16`:

    ```yaml
    config:
      trustedProxies: [10.244.0.0/16]

    ingress:
      enabled: true
      className: nginx
      tlsSecret: packstation-tls
      annotations:
        nginx.ingress.kubernetes.io/proxy-body-size: "0"
        nginx.ingress.kubernetes.io/proxy-request-buffering: "off"
        nginx.ingress.kubernetes.io/proxy-buffering: "off"
        nginx.ingress.kubernetes.io/proxy-read-timeout: "600"

    networkPolicy:
      from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ingress-nginx}}
    ```

    Without the first annotation, ingress-nginx refuses uploads above 1 MB.

### CA of your company

If your identity provider, S3 server or database has a certificate from an internal CA, name the Secret or ConfigMap with the CA:

```yaml
trustedCAs:
  - configMap: company-ca
```

The files are in `/etc/packstation/ca/company-ca`. For the database, also add `sslrootcert=/etc/packstation/ca/company-ca/ca.crt` to both URLs.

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

Back up the database, both stores and the volume `packstation-keys`. This volume contains the CA for workers, which Packstation creates at the first start.

| What happened | What to do |
|---|---|
| The pod moved, or you ran `helm upgrade` | Nothing |
| The cluster was rebuilt, or the file `ca.pem` was deleted | Restore the backup |
| The CA was stolen, or there is no backup of it | Run `ca replace`, see below. Then every worker has to join again. |

If `ca.pem` is missing but workers are registered, Packstation does not start. The log of the container `ca` contains the reason. After you restore the database, run `restored --yes` before you start Packstation. See [Restore](https://packstation.github.io/packstation/deployment#restore).

### Run a command

While Packstation runs, use `kubectl exec deployment/packstation -- packstation ...`. For a command that has to run while it is stopped, start a Job with the same settings:

```bash
kubectl scale deployment/packstation --replicas 0
helm get values packstation -o yaml | helm template packstation charts/packstation -f - \
  --set-json 'command=["ca", "replace"]' -s templates/command.yaml | kubectl create -f -
kubectl logs -f job/NAME
kubectl scale deployment/packstation --replicas 1
```

`kubectl create` prints the name of the Job. Don't run `init` like this: the setup code would be in the log.

### Update and uninstall

`helm upgrade` updates the tables before Packstation starts. Update the main instance first, then the workers.

`helm uninstall` keeps the volumes, and an installation with the same name uses them again. If you delete the namespace, the volumes are deleted too. To delete only the files and the CA for good:

```bash
kubectl delete pvc packstation-keys packstation-quarantine packstation-release
```

## License

[Apache License 2.0](LICENSE)
