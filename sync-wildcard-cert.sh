#!/usr/bin/env bash
#
# sync-wildcard-cert.sh
#
# Node side of the wildcard certificate pipeline.
#
# Pulls the shared certificates repository, decrypts the SOPS+age bundle into
# /etc/ssl/internal, adjusts ownership/permissions, atomically replaces the
# installed files and reloads every web server that is running.
#
# Run by sync-wildcard-cert.timer (see sync-wildcard-cert.service/.timer).

set -euo pipefail

# Decrypted temp files must never be briefly world-readable; the explicit chmod
# calls below set the final modes.
umask 077

# Every host keeps its own age identity here; only the public half is listed in
# the repository's .sops.yaml.
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-/etc/sops/age/keys.txt}"

REPO_DIR="${REPO_DIR:-/opt/internal-certs}"
OUT_DIR="${OUT_DIR:-/etc/ssl/internal}"
STATE_FILE="${STATE_FILE:-/var/lib/wildcard-cert.sha256}"
BUNDLE_NAME="${BUNDLE_NAME:-certs.enc.json}"
GIT_REMOTE="${GIT_REMOTE:-origin}"

BUNDLE_PATH="$REPO_DIR/$BUNDLE_NAME"

log() { printf '[sync-cert] %s\n' "$*"; }
die() { printf '[sync-cert] ERROR: %s\n' "$*" >&2; exit 1; }

command -v sops >/dev/null 2>&1 || die "sops not found"
command -v git >/dev/null 2>&1 || die "git not found"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found"
[ -f "$SOPS_AGE_KEY_FILE" ] || die "age key file not found: $SOPS_AGE_KEY_FILE"
[ -d "$REPO_DIR/.git" ] || die "not a git repository: $REPO_DIR"

mkdir -p "$OUT_DIR"

cd "$REPO_DIR"
git pull --quiet --ff-only "$GIT_REMOTE"

[ -r "$BUNDLE_PATH" ] || die "bundle not found: $BUNDLE_PATH (run the issuer first)"
NEW_HASH="$(sha256sum "$BUNDLE_PATH" | awk '{print $1}')"
OLD_HASH=""
[ -r "$STATE_FILE" ] && OLD_HASH="$(cat "$STATE_FILE")"

if [ "$NEW_HASH" = "$OLD_HASH" ]; then
  log "bundle unchanged ($NEW_HASH), nothing to do"
  exit 0
fi

log "bundle changed, deploying to $OUT_DIR"

FULLCHAIN_TMP="$OUT_DIR/fullchain.pem.tmp"
PRIVKEY_TMP="$OUT_DIR/privkey.pem.tmp"
COMBINED_TMP="$OUT_DIR/combined.pem.tmp"

# Never leave partial temp files behind on failure.
cleanup() {
  rm -f "$FULLCHAIN_TMP" "$PRIVKEY_TMP" "$COMBINED_TMP"
}
trap cleanup EXIT

sops decrypt --extract '["fullchain"]' "$BUNDLE_PATH" > "$FULLCHAIN_TMP"
sops decrypt --extract '["privkey"]' "$BUNDLE_PATH" > "$PRIVKEY_TMP"
sops decrypt --extract '["combined"]' "$BUNDLE_PATH" > "$COMBINED_TMP"

grep -q "BEGIN CERTIFICATE" "$FULLCHAIN_TMP" || die "decrypted fullchain looks invalid"
# Accept RSA / EC / PKCS#8 headers ("BEGIN RSA PRIVATE KEY",
# "BEGIN EC PRIVATE KEY", "BEGIN PRIVATE KEY").
grep -qE "BEGIN (RSA |EC )?PRIVATE KEY" "$PRIVKEY_TMP" || die "decrypted privkey looks invalid"
grep -q "BEGIN CERTIFICATE" "$COMBINED_TMP" || die "decrypted combined bundle looks invalid"

# Safer defaults than 640: only root can read the key material.
chmod 644 "$FULLCHAIN_TMP"
chmod 600 "$PRIVKEY_TMP"
chmod 600 "$COMBINED_TMP"

# Services that run as a dedicated non-root user need group read access. Grant
# it only when that group exists on this host (see README for the chgrp/chmod
# 640 requirement).
if getent group caddy >/dev/null 2>&1; then
  chgrp caddy "$PRIVKEY_TMP"
  chmod 640 "$PRIVKEY_TMP"
  log "privkey group-readable by 'caddy'"
fi

# HAProxy reads a combined fullchain+key PEM file.
if getent group haproxy >/dev/null 2>&1; then
  chgrp haproxy "$COMBINED_TMP"
  chmod 640 "$COMBINED_TMP"
  log "combined bundle group-readable by 'haproxy'"
fi

# Atomic replacement within the same directory.
mv -f "$FULLCHAIN_TMP" "$OUT_DIR/fullchain.pem"
mv -f "$PRIVKEY_TMP" "$OUT_DIR/privkey.pem"
mv -f "$COMBINED_TMP" "$OUT_DIR/combined.pem"

log "installed certs in $OUT_DIR"

# Conditional reloads. Each block first verifies the service is active, then
# validates its configuration before reloading. With `set -e` a failed config
# test aborts the script; the STATE_FILE is only written after every reload
# succeeded, so the next run retries the whole deployment.
if systemctl is-active --quiet nginx; then
  log "reloading nginx"
  nginx -t
  systemctl reload nginx
fi

if systemctl is-active --quiet apache2; then
  log "reloading apache2"
  apachectl configtest
  systemctl reload apache2
elif systemctl is-active --quiet httpd; then
  log "reloading httpd"
  apachectl configtest
  systemctl reload httpd
fi

if systemctl is-active --quiet haproxy; then
  log "reloading haproxy"
  haproxy -c -f /etc/haproxy/haproxy.cfg
  systemctl reload haproxy
fi

if systemctl is-active --quiet caddy; then
  log "reloading caddy"
  # --force is required when the Caddyfile sets an explicit `tls` directive:
  # plain `caddy reload` refuses to replace a config that manages certificates
  # outside Caddy's own ACME flow.
  caddy reload --config /etc/caddy/Caddyfile --force
fi

# Record the deployed bundle hash only after all reloads succeeded.
umask 022
printf '%s\n' "$NEW_HASH" > "$STATE_FILE"

trap - EXIT
log "OK: wildcard certificate deployed from $NEW_HASH"
