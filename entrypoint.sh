#!/usr/bin/env bash
#
# entrypoint.sh
#
# Container entrypoint for the OPTIONAL container-based node sync.
#
# The host/systemd path (sync-wildcard-cert.service + .timer) remains the
# default and recommended setup for services running directly on the host.
# This image exists for nodes whose services themselves run in containers and
# that want the decrypted certificates in a shared volume instead of on the
# host filesystem.
#
# All configuration arrives through the environment (env_file in compose);
# nothing secret is baked into the image. node/sync-wildcard-cert.sh is
# expected at /usr/local/bin/sync-wildcard-cert.sh (bind-mounted read-only);
# it is never modified by this script, only supplied with environment
# variables. Its `systemctl is-active` reload blocks no-op inside the
# container because no systemd units are active there.
#
# Subcommands:
#   oneshot    (default) run one sync pass and exit with its status
#   daemon     run a sync pass every SYNC_INTERVAL seconds, never exit on error
#   shell      drop into an interactive bash

set -euo pipefail

REPO_DIR="${REPO_DIR:-/opt/internal-certs}"
OUT_DIR="${OUT_DIR:-/etc/ssl/internal}"
STATE_FILE="${STATE_FILE:-/var/lib/wildcard-cert.sha256}"
BUNDLE_NAME="${BUNDLE_NAME:-certs.enc.json}"
GIT_REMOTE="${GIT_REMOTE:-origin}"
SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-/etc/sops/age/keys.txt}"

# Comma-separated absolute paths to touch after a successful sync, for example
# Traefik's dynamic config file to trigger a file-provider reload.
POST_SYNC_TOUCH="${POST_SYNC_TOUCH:-}"

# Plain number of seconds between daemon passes (default 6 hours).
SYNC_INTERVAL="${SYNC_INTERVAL:-21600}"

# none   -> do not reload service containers (services pick up the new files
#           themselves, e.g. by watching the shared volume)
# socket -> reload the containers listed in RELOAD_CONTAINERS through the
#           mounted podman socket (root-equivalent on the host, opt-in only)
RELOAD_MODE="${RELOAD_MODE:-none}"
RELOAD_CONTAINERS="${RELOAD_CONTAINERS:-}"
PODMAN_SOCKET="${PODMAN_SOCKET:-/run/podman/podman.sock}"

SYNC_SCRIPT=/usr/local/bin/sync-wildcard-cert.sh
SSH_DIR=/root/.ssh

log() { printf '[node-docker] %s\n' "$*"; }
die() { printf '[node-docker] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat >&2 <<'EOF'
Usage: entrypoint.sh <command>

Commands:
  oneshot   Run one sync pass (git pull, sops decrypt, install certs) and exit
            with its status (default).
  daemon    Run a sync pass every SYNC_INTERVAL seconds; failures are logged
            and retried on the next pass.
  shell     Start an interactive bash shell.

Configuration is read from the environment; see node/.env.example.
EOF
}

# Pick the SSH deploy key: the first id_* file that is not a .pub, known_hosts
# or config; fall back to id_deploy when nothing matches.
export_git_ssh() {
  local key="" candidate
  if [ -d "$SSH_DIR" ]; then
    for candidate in "$SSH_DIR"/id_*; do
      [ -f "$candidate" ] || continue
      case "$candidate" in
        *.pub) continue ;;
      esac
      key="$candidate"
      break
    done
  fi
  [ -n "$key" ] || key="$SSH_DIR/id_deploy"

  export GIT_SSH_COMMAND="ssh -i $key -o UserKnownHostsFile=$SSH_DIR/known_hosts -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes"
  log "git ssh key: $key"
}

# Run the (bind-mounted) sync script with the same environment the compose file
# provides. The script itself is the single source of truth for pull/decrypt/
# install logic.
run_sync() {
  [ -x "$SYNC_SCRIPT" ] || die "sync script not found or not executable: $SYNC_SCRIPT"
  export_git_ssh
  exec "$SYNC_SCRIPT"
}

# Touch configured files after a successful sync to notify file watchers.
post_sync_touch() {
  [ -n "$POST_SYNC_TOUCH" ] || return 0

  local IFS=',' path
  local -a paths
  read -r -a paths <<< "$POST_SYNC_TOUCH"
  for path in "${paths[@]}"; do
    path="${path#"${path%%[![:space:]]*}"}"
    path="${path%"${path##*[![:space:]]}"}"
    [ -n "$path" ] || continue

    if [ -e "$path" ]; then
      if touch "$path"; then
        log "touched: $path"
      else
        log "WARN: touch failed: $path"
      fi
    else
      log "WARN: touch target missing: $path"
    fi
  done
}

# Reload the service containers listed in RELOAD_CONTAINERS through the podman
# or docker socket. Only used when RELOAD_MODE=socket. The container CLI is
# auto-detected from the socket path unless CONTAINER_CLI is set. Each reload
# runs in its own subshell so one broken service does not abort the others.
socket_reload() {
  [ "$RELOAD_MODE" = "socket" ] || return 0
  [ -n "$RELOAD_CONTAINERS" ] || { log "RELOAD_MODE=socket but RELOAD_CONTAINERS is empty, skipping"; return 0; }
  [ -S "$PODMAN_SOCKET" ] || { log "WARN: podman socket not found at $PODMAN_SOCKET, skipping reload"; return 0; }

  export DOCKER_HOST="unix://$PODMAN_SOCKET"

  local CLI="${CONTAINER_CLI:-}"
  [ -n "$CLI" ] || case "$PODMAN_SOCKET" in *docker.sock) CLI=docker ;; *) CLI=podman ;; esac
  log "socket reload via $CLI at $PODMAN_SOCKET"

  local name cmd
  local IFS=','
  for name in $RELOAD_CONTAINERS; do
    name="${name// /}"
    [ -n "$name" ] || continue
    case "$name" in
      nginx*)
        cmd='nginx -t && nginx -s reload'
        ;;
      apache2*|httpd*)
        cmd='apachectl configtest && apachectl -k graceful'
        ;;
      haproxy*)
        cmd='haproxy -c -f /etc/haproxy/haproxy.cfg && kill -HUP $(pidof haproxy)'
        ;;
      caddy*)
        cmd='caddy reload --config /etc/caddy/Caddyfile --force'
        ;;
      *)
        log "reload FAILED: $name (unknown service type, expected nginx/apache2/httpd/haproxy/caddy)"
        continue
        ;;
    esac

    if ( "$CLI" exec "$name" sh -lc "$cmd" ); then
      log "reload ok: $name"
    else
      log "reload FAILED: $name"
    fi
  done
}

daemon() {
  log "starting daemon: every ${SYNC_INTERVAL}s, reload mode ${RELOAD_MODE}"
  while true; do
    # Run in a subshell: run_sync execs the script, so a failure (die, git
    # error, missing bundle) must only abort this pass, not the daemon.
    if ( run_sync ); then
      log "sync pass ok"
      post_sync_touch
    else
      log "WARN: sync pass failed; retrying in ${SYNC_INTERVAL}s"
    fi

    socket_reload

    sleep "$SYNC_INTERVAL"
  done
}

case "${1:-oneshot}" in
  oneshot)
    if ( run_sync ); then
      post_sync_touch
      exit 0
    else
      status=$?
      exit "$status"
    fi
    ;;
  daemon)
    daemon
    ;;
  shell)
    exec bash
    ;;
  none)
    usage
    exit 1
    ;;
  *)
    printf '[node-docker] ERROR: unknown command: %s\n' "${1:-}" >&2
    usage
    exit 1
    ;;
esac
