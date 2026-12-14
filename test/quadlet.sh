#!/bin/bash
# Opt-in on a disposable Linux host with rootless Podman and a user systemd session.
# Move the running test pair under Quadlet, restart each side and verify replication.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export ETCDDUET_RUNTIME=podman
. test/lib.sh

fail() { echo "quadlet test: $*" >&2; exit 1; }
[ "$(id -u)" != 0 ] || fail "use an unprivileged account"
[ "$(podman info -f '{{.Host.Security.Rootless}}')" = true ] || fail "requires rootless Podman"
systemctl --user is-active --quiet default.target || fail "requires a running user systemd manager"
[ -n "${XDG_RUNTIME_DIR:-}" ] || fail "XDG_RUNTIME_DIR is missing"
# The Podman 4.9 user generator does not search the runtime directory.
# Follow the same per-user location as the CLI, also supported by Podman 5.
units="${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd"
[[ "$units" = /* ]] || fail "use an absolute user config directory"
nodes=("${RIG}-a" "${RIG}-b")
# Refuse a collision before writing any systemd units.
for item in ${RIG}-a ${RIG}-b ${RIG}-a-init ${RIG}-b-init ${RIG}-a-salvage ${RIG}-b-salvage ${RIG}-m ${RIG}-m-init; do
  if podman container exists "$item"; then fail "$item already exists"; fi
done
for item in ${RIG}-a-data ${RIG}-b-data ${RIG}-m-data; do
  if podman volume exists "$item"; then fail "volume $item already exists"; fi
done
for item in ${RIG}-lan-a ${RIG}-lan-b ${RIG}-link; do
  if podman network exists "$item"; then fail "network $item already exists"; fi
done
for item in "${nodes[@]}"; do
  [ ! -e "$units/$item.container" ] && [ ! -L "$units/$item.container" ] || fail "$item.container already exists"
  if systemctl --user cat "$item.service" >/dev/null 2>&1; then fail "$item.service already exists"; fi
done
mkdir -p "$units" || exit 1

cleanup() {
  local result=$? item
  for item in "${nodes[@]}"; do
    systemctl --user stop "$item.service" >/dev/null 2>&1
    rm -f "$units/$item.container"
  done
  systemctl --user daemon-reload
  rig_down
  finish_sandbox || result=1
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
rig_up || fail "initial setup"

move_node() {
  local cmd=$1 name=$2
  echo "Starting $name with systemd"
  "$cmd" down && "$cmd" quadlet --out "$units" || return 1
  systemctl --user daemon-reload || return 1
  systemctl --user start "$name.service" || return 1
  wait_healthy
}
move_node Eb ${RIG}-b && move_node Ea ${RIG}-a || fail "move to Quadlet"
for node in ${RIG}-b ${RIG}-a; do
  systemctl --user restart "$node.service" && wait_healthy || fail "restart $node"
done
q a put quadlet-test after-restart >/dev/null && same_index || fail "write on voter"
[ "$(q b get --consistency=s --print-value-only quadlet-test)" = after-restart ] || fail "read on learner"
Ea check --json && Ea verify --wait 60 || fail "verification"
echo "Quadlet integration passed"
