# Dokploy node certificate sync

This repository is a self-contained Compose service that pulls the encrypted
certificate bundle, decrypts it on this node, and places the PEMs where
Dokploy's Traefik can read them. Its scripts are mirrored from the
acme-sops-shared-certificates toolkit; do not edit them here. Run
`./refresh-from-toolkit.sh` to refresh them.

## Prepare the Dokploy host

Create the key and SSH directories:

```bash
mkdir -p /etc/dokploy/certs-sync/keys /etc/dokploy/certs-sync/ssh
age-keygen -o /etc/dokploy/certs-sync/keys/keys.txt
chmod 600 /etc/dokploy/certs-sync/keys/keys.txt
```

Install a read-only deploy key for `ssl-keys` at
`/etc/dokploy/certs-sync/ssh/id_deploy`, with mode `0600`. Pin GitHub's host key
with `ssh-keyscan -H github.com` in
`/etc/dokploy/certs-sync/ssh/known_hosts`, and validate the fingerprints against
GitHub's published fingerprints before trusting them. Create the Traefik
certificate directory:

```bash
mkdir -p /etc/dokploy/traefik/dynamic/wildcard
```

## Register this node

On the issuer host, add this node's `age1...` public key to the `age:` list in
`ssl-keys/.sops.yaml`, then run `sops updatekeys certs.enc.json` and commit/push
the updated files.

## Create the Dokploy service

In Dokploy, open the project, choose **Create Service** -> **Docker Compose**,
set Git source to this repository and branch to `main`. In the Environment tab,
paste the values from `.env.example` (adjust as needed); Dokploy writes `.env`,
which the Compose `env_file` uses.

Create `/etc/dokploy/traefik/dynamic/wildcard-tls.yml` on the host with:

```yaml
tls:
  certificates:
    - certFile: /etc/dokploy/traefik/dynamic/wildcard/fullchain.pem
      keyFile: /etc/dokploy/traefik/dynamic/wildcard/privkey.pem
  stores:
    default:
      defaultCertificate:
        certFile: /etc/dokploy/traefik/dynamic/wildcard/fullchain.pem
        keyFile: /etc/dokploy/traefik/dynamic/wildcard/privkey.pem
```

For each app, configure **Domains** with **HTTPS** on and **Certificate
Provider** set to **None** (not **Custom Resolver**).

## Verify

Compare the certificate fingerprints from the local fullchain and the live
origin:

```bash
openssl x509 -in /etc/dokploy/traefik/dynamic/wildcard/fullchain.pem -noout -fingerprint -sha256
openssl s_client -servername app.xhvpn.net -connect <origin-ip>:443 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256
```

Check the service container logs for `touched:` after a successful sync.

## Troubleshooting

- `WARN: touch target missing`: create
  `/etc/dokploy/traefik/dynamic/wildcard-tls.yml` on the host and check its
  Compose mount.
- Decrypt errors: this node's age public key may not be in `ssl-keys/.sops.yaml`
  or the ciphertext may not have been updated with `sops updatekeys`.
- If Traefik serves its own certificate, an exact-host ACME certificate takes
  precedence over the default wildcard certificate.
- The bundle must contain the production certificate chain. Staging
  certificates are untrusted by clients.
