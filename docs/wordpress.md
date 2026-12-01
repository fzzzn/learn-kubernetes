# WordPress

`workloads/wordpress/` runs WordPress and MariaDB in a `wordpress` namespace,
each on its own Cinder volume (`workloads/wordpress/wordpress.yaml`) with
credentials in `workloads/wordpress/sealed-secret.yaml`
(`SealedSecret/wordpress`), and publishes the site at
`https://wordpress.local.my.id` through the shared `public` Gateway
(`workloads/wordpress/gateway-route.yaml`). In GitOps mode, Argo CD
(`manifests/argocd/apps/wordpress.yaml`) reconciles this directory from
`origin/main`.

`manifests/argocd/apps/wordpress.yaml` (wave `4`) reconciles
`workloads/wordpress/` from `origin/main` after `Gateway/public`,
`cert-manager`, and `sealed-secrets-controller` are ready:

```bash
kubectl -n argocd get application wordpress
kubectl -n wordpress get pods,pvc,httproute
```

The routes in `workloads/wordpress/gateway-route.yaml` attach to the
`wordpress-http` and `wordpress-https` listeners on `Gateway/public`, and
`wordpress-tls` uses the `letsencrypt-prod` ClusterIssuer in `monitoring`.

## DNS

Point an `A` record for `wordpress.local.my.id` at the Gateway floating IP:

```bash
kubectl -n monitoring get service cilium-gateway-public
```

The certificate issues only after the name resolves, because HTTP-01 validates
from inside the cluster. Watch it settle:

```bash
kubectl -n monitoring get certificate wordpress-tls
kubectl -n monitoring get gateway public     # wordpress-https must be Programmed
```

While the challenge is pending, `wordpress-https` reports
`Invalid CertificateRef` and HTTPS answers `404` from Cilium. That is expected;
the listener recovers on its own once the Secret exists.

## Only wp-content is on the volume

The PVC mounts at `/var/www/html/wp-content`, not at `/var/www/html`. Core
WordPress files come from the image, so changing the image tag really upgrades
the site on the next rollout. Keeping the whole webroot on the volume looks
equivalent but is not: the official entrypoint only copies core into an
**empty** directory, so a volume that already holds a webroot freezes WordPress
at whichever version first filled it, and a new image tag changes nothing.

The volume carries themes, plugins, and uploads only.

## siteurl and home

`siteurl` and `home` in `wp_options` hold the public hostname. They are not
derived from anything, so a fresh install keeps whatever URL you used
(`localhost:8080`) until you change it, and `port-forward` redirects to the
domain instead of serving locally. Test locally by overriding the Host header:

```bash
kubectl -n wordpress port-forward svc/wordpress 8080:80 &
curl -H 'Host: wordpress.local.my.id' http://127.0.0.1:8080/
```

To change them:

```bash
kubectl -n wordpress exec deploy/wordpress-mariadb -- sh -c \
  'mariadb -u root -p"$MARIADB_ROOT_PASSWORD" -D wordpress -e \
   "update wp_options set option_value=\"https://wordpress.local.my.id\" where option_name in (\"siteurl\",\"home\");"'
```

## Upgrade

1. Bump the pinned `image` tag in `workloads/wordpress/wordpress.yaml` (currently
   `wordpress:7.1.5-apache`), commit, and push to `origin/main` so Argo CD rolls
   out the Deployment.
2. `kubectl -n wordpress rollout status deploy/wordpress`
3. Run the database upgrade if the new version needs one. WordPress reports
   `Database Update Required` in `/wp-admin/` and refuses to serve until it runs:

```bash
kubectl -n wordpress exec deploy/wordpress -- sh -c \
  'su -s /bin/sh www-data -c "php -r \"require \\\"/var/www/html/wp-load.php\\\"; require_once ABSPATH . \\\"wp-admin/includes/upgrade.php\\\"; wp_upgrade(); echo get_option(\\\"db_version\\\"), PHP_EOL;\""'
```

The undefined `HTTP_HOST` warning it prints is harmless: WP-CLI style calls have
no request context.

Back up first. The database dump and `wp-content` are the only state:

```bash
kubectl -n wordpress exec deploy/wordpress-mariadb -- \
  mariadb-dump -u root -p"$MARIADB_ROOT_PASSWORD" --single-transaction --databases wordpress \
  > wordpress.sql
kubectl -n wordpress exec deploy/wordpress -- tar -czf - -C /var/www/html wp-content > wp-content.tar.gz
```

## Constraints

- One replica each. Both volumes are `ReadWriteOnce`, so the strategy is
  `Recreate`; more replicas need `ReadWriteMany` storage for `wp-content`.
- Credentials live in `workloads/wordpress/sealed-secret.yaml`
  (`SealedSecret/wordpress`). Rotate them with `kubeseal`, commit, and push to
  `origin/main` rather than editing `Secret/wordpress` in place (see
  [gitops.md](gitops.md#sealing-and-rotating-secrets)).
- TLS terminates at the Gateway, so `WORDPRESS_CONFIG_EXTRA` maps
  `X-Forwarded-Proto: https` back to `$_SERVER['HTTPS']`. Without it WordPress
  writes `http://` URLs into the database and redirects in a loop.
- `siteurl` and `home` are not automatic; see [siteurl and home](#siteurl-and-home).
- The `wordpress` namespace enforces the `baseline` Pod Security standard, and
  the bundled `wordpress-mariadb` `CiliumNetworkPolicy` restricts TCP `3306`
  ingress to pods labelled `app: wordpress` (see [security.md](security.md)).
