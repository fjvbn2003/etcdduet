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
  local result=$?
  python3 test/sandbox.py detach "$WORK" "$$" || exit 1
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
  "$cmd" down && "$cmd" quadlet --out "$WORK/quadlet" || return 1
  python3 test/sandbox.py link "$WORK" "$$" "$name" || return 1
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
# A stopped unit has removed its container. A plan on the surviving
# learner must still require confirmation and retain the live snapshot.
echo "Handing off the stopped lead and managed learner for manual recovery"
systemctl --user stop "$RIG-a.service" || fail "stop old lead"
podman container exists "$RIG-a"; [ "$?" = 1 ] || fail "old lead container not absent"
systemctl --user is-active --quiet "$RIG-b.service" || fail "learner unit stopped"
if Eb promote --plan >"$WORK/unmanaged.out" 2>&1; then fail "accepted unmanaged recovery"; fi
grep -q -- '--quadlet' "$WORK/unmanaged.out" || fail "missing handoff instructions"
plan=$(Eb promote --plan --quadlet) || fail "review candidate"
code=$(printf '%s\n' "$plan" | sed -n 's/^Confirmation code: //p')
[ -n "$code" ] && grep -q 'Recovery source: live learner' <<< "$plan" || fail "live snapshot plan"
podman container exists "$RIG-a"; [ "$?" = 1 ] || fail "old lead returned"
Eb promote --quadlet --confirm "$code" --peer-fenced "test-$RIG" --accept-data-loss || fail "recover managed learner"
[ "$(q b get --print-value-only quadlet-test)" = after-restart ] || fail "lost earlier value"
q b put operator-write from-b >/dev/null || fail "write after recovery"
Ea rejoin --yes || fail "return previous lead"
[ "$(q a get --consistency=s --print-value-only operator-write)" = from-b ] || fail "read on new learner"
Ea check --json && Eb verify --hash --wait 60 || fail "verify recovered pair"
for node in "$RIG-a" "$RIG-b"; do
  [ "$(systemctl --user show -p NRestarts --value "$node.service")" = 0 ] || fail "unexpected unit restart"
  [ "$(systemctl --user show -p ActiveState --value "$node.service")" = inactive ] || fail "active old unit"
done
echo "Quadlet integration passed"
