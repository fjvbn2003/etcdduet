# Test rig: two etcd nodes on one container host, each on its own network plus a shared "link"
# network that stands in for the wire between two servers. Cutting the link is the partition.
# The nodes are started with the real `etcdduet up`, so the scenarios exercise the same path an
# operator uses.
#
# Written for bash 3.2 and BSD tools as well as GNU: no `date +%N`, no `timeout`, no `sed -i`,
# no associative arrays. Clocks come from python3.
# shellcheck shell=bash
if [ -z "${ETCDDUET_RUNTIME:-}" ]; then
  if command -v podman >/dev/null 2>&1; then ETCDDUET_RUNTIME=podman; else ETCDDUET_RUNTIME=docker; fi
fi
CT=$ETCDDUET_RUNTIME
IMG=${ETCDDUET_IMAGE:-gcr.io/etcd-development/etcd:v3.7.4}
PA=${ETCDDUET_TEST_PORT_A:-12379}
PB=${ETCDDUET_TEST_PORT_B:-22379}
PC=${ETCDDUET_TEST_PORT_C:-42379}      # the third machine, in e24 and e25 only
LINK_SUBNET=${ETCDDUET_TEST_SUBNET:-10.112.7.0/24}
IP_A=${ETCDDUET_TEST_IP_A:-10.112.7.11}
IP_B=${ETCDDUET_TEST_IP_B:-10.112.7.12}
IP_C=${ETCDDUET_TEST_IP_C:-10.112.7.13}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# A fresh name and a private child directory are allocated even if KEEP=1.
WORK=$(python3 "$ROOT/test/sandbox.py" new "$CT" "$$") || exit 2
RIG=${WORK##*/}
readonly RIG WORK
echo "Test run $RIG" >&2
finish_sandbox() {
  if [ "${KEEP:-0}" = 1 ]; then
    echo "Retained $RIG. After this shell exits, run make clean RUN=$RIG" >&2
  else
    python3 "$ROOT/test/sandbox.py" finish "$WORK" "$$"
  fi
}
sandbox_exit() {
  local result=$?
  finish_sandbox || result=1
  exit "$result"
}
trap sandbox_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Prove that load restores a missing tag without removing any of the
# developer's tags or requiring an empty image cache.
sandbox_image() {
  local tag="localhost/$RIG:offline"
  "$CT" tag "$IMG" "$tag" >/dev/null || return 1
  echo "$tag"
}
E="python3 $ROOT/bin/etcdduet"
P="env ETCDDUET_TEST_DIR=$WORK python3 $ROOT/test/probe.py"
UP_EXTRA=${ETCDDUET_UP_EXTRA:-}
export ETCDDUET_RUNTIME ETCDDUET_IMAGE=$IMG ETCDDUET_TEST_PORT_A=$PA ETCDDUET_TEST_PORT_B=$PB ETCDDUET_TEST_PORT_C=$PC

# Scope scenario resets to this run's containers, volumes and networks.
rig_down() {
  local c
  for c in ${RIG}-a ${RIG}-b ${RIG}-c ${RIG}-a-init ${RIG}-b-init ${RIG}-a-salvage ${RIG}-b-salvage ${RIG}-m ${RIG}-m-init; do $CT rm -f $c >/dev/null 2>&1; done
  $CT volume rm ${RIG}-a-data ${RIG}-b-data ${RIG}-c-data ${RIG}-m-data >/dev/null 2>&1
  for c in ${RIG}-link ${RIG}-lan-a ${RIG}-lan-b ${RIG}-lan-c; do $CT network rm $c >/dev/null 2>&1; done
  rm -rf "$WORK/conf-a" "$WORK/conf-b" "$WORK/conf-c" "$WORK/conf-m" "$WORK/data-a" "$WORK/data-b" "$WORK/data-c" 2>/dev/null
  return 0
}
rig_clean() { rig_down; rm -f "$WORK/secret" "$WORK/secret-c"; }

# A test that needs an empty data store must reset the active backend.
# Only use after stopping and removing the fixture container.
reset_test_data() {
  case "$1" in a|b) ;; *) return 2 ;; esac
  if [ "${RIG_DATA:-}" = host ]; then
    local data="$WORK/data-$1"
    [ -d "$data" ] && [ ! -L "$data" ] && rm -rf "$data" && [ ! -e "$data" ]
  else
    "$CT" volume rm "$RIG-$1-data" >/dev/null
  fi
}

# The peer port is published on 127.0.0.1 too (client port + 1) and given to the node as --peer-probe:
# `guard` asks the peer's peer port from the host, and the host cannot reach the link network's addresses
# where the runtime keeps its networks inside a virtual machine (Docker Desktop).
node_opts() { # the options that describe node a|b on the rig, or c, the third machine of e24 and e25
  local n=$1 port ip pip link lan pport data secret=$WORK/secret other=
  case "$n" in
    a) port=$PA ip=$IP_A pip=$IP_B pport=$PB;;
    b) port=$PB ip=$IP_B pip=$IP_A pport=$PA;;
    c) port=$PC ip=$IP_C pip=$IP_A pport=$PA secret=$WORK/secret-c other="--other-probe 127.0.0.1:$((PB + 1))";;
  esac
  # RIG_DATA=host: a directory of the host instead of a named volume
  local ownership=
  if [ "${RIG_DATA:-}" = host ]; then
    data=$WORK/data-$n
    # A rootful Linux Docker daemon would otherwise leave mode 0700
    # directories owned by root inside an unprivileged checkout.
    if [ "$CT" = docker ] && [ "$(uname -s)" = Linux ] && [ "$(id -u)" != 0 ]; then
      case "$($CT info --format '{{json .SecurityOptions}}')" in
        *rootless*|*userns*) ;;
        *) ownership=--host-user ;;
      esac
    fi
  else
    data=${RIG}-$n-data
  fi
  # podman and docker spell "this network, this address" differently
  if [ "$CT" = docker ]; then link="name=${RIG}-link,ip=$ip"; else link="${RIG}-link:ip=$ip"; fi
  # With Docker the node's own network is given the higher gateway priority, so that the published ports do not
  # hang on the link network. That alone was not enough (docs/scenarios.md, "A note on the rig"): the link
  # network is also created --internal in rig_nets.
  if [ "$CT" = docker ]; then lan="name=${RIG}-lan-$n,gw-priority=1"; else lan="${RIG}-lan-$n"; fi
  echo "--advertise $ip --peer $pip --secret-file $secret $other --data $data $ownership --network $lan --network $link --publish 127.0.0.1:$port:2379 --publish 127.0.0.1:$((port + 1)):2380 --peer-probe 127.0.0.1:$((pport + 1)) $UP_EXTRA"
}
# node_up a|b lead|follow [more options]: the real `etcdduet up`
node_up() { local n=$1 r=$2 o; shift 2; read -ra o <<< "$(node_opts "$n")"; $E up --name "${RIG}-$n" --conf "$WORK/conf-$n" --role "$r" "${o[@]}" "$@"; }
Ea() { local c=$1; shift; $E "$c" --name ${RIG}-a --conf "$WORK/conf-a" "$@"; }
Eb() { local c=$1; shift; $E "$c" --name ${RIG}-b --conf "$WORK/conf-b" "$@"; }
Ec() { local c=$1; shift; $E "$c" --name ${RIG}-c --conf "$WORK/conf-c" "$@"; }

# q NODE ARGS...: etcdctl inside the node's container, as root (the container carries the certificate settings)
q() { local n=$1; shift; $CT exec -i "${RIG}-$n" etcdctl "$@" 2>&1; }
# qs: the same, but only the line that matters (etcdctl logs its retries as JSON on stderr)
qs() { q "$@" | grep -v '^{"level"' | tail -1; }
# sf NODE FIELD: one field of `endpoint status`, e.g. header.revision, raftIndex, isLearner, leader
sf() { $CT exec "${RIG}-$1" etcdctl endpoint status -w json 2>/dev/null | python3 -c 'import json, sys
try:
    v = json.load(sys.stdin)[0]["Status"]
except Exception:
    sys.exit(0)
for k in sys.argv[1].split("."):
    v = v.get(k) if isinstance(v, dict) else None
print("" if v is None else v)' "$2"; }
role() { # lead, follow, voter, or nothing when etcd does not answer
  local l m
  [ "$(sf "$1" isLearner)" = True ] && { echo follow; return; }
  l=$(sf "$1" leader); m=$(sf "$1" header.member_id)
  [ -z "$m" ] && return
  if [ "$l" = "$m" ]; then echo lead; else echo voter; fi
}
rev() { sf "$1" header.revision; }
state() { $CT inspect -f '{{.State.Status}}' "${RIG}-$1" 2>/dev/null; }

ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
# jf FIELD[.FIELD]: read one value from JSON on stdin
jf() { python3 -c 'import json, sys
v = json.load(sys.stdin)
for k in sys.argv[1].split("."):
    v = v.get(k) if isinstance(v, dict) else None
print("" if v is None else v)' "$1"; }

# same_index [SECONDS]: wait until both nodes report the same raft index
same_index() {
  local n=$(( ${1:-30} * 5 )) x
  for _ in $(seq $n); do
    x=$(sf a raftIndex)
    [ -n "$x" ] && [ "$x" = "$(sf b raftIndex)" ] && return 0
    sleep 0.2
  done
  return 1
}

wait_healthy() {
  for _ in $(seq 60); do
    Ea status >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  echo "not healthy:" >&2; Ea status >&2; return 1
}

rig_nets() {
  # --internal: a network without a way out, which the runtime therefore cannot use for a published port.
  # Without it, in about one rig in five, taking the link network off a node also cut the host off from that
  # node's published ports until the network was connected again (Docker Desktop 29.7.2).
  # Podman routes between its networks unless they are created isolated (seen with Podman 4.9.3; Docker does
  # not): a node taken off the link would still reach the other through its own network's gateway.
  local iso=""; [ "$CT" = docker ] || iso="--opt isolate=true"
  $CT network create --internal $iso --subnet "$LINK_SUBNET" ${RIG}-link >/dev/null || return 1
  $CT network create $iso ${RIG}-lan-a >/dev/null || return 1
  $CT network create $iso ${RIG}-lan-b >/dev/null || return 1
}

# rig_up: fresh networks, fresh volumes, A lead and B follow. Prints nothing; the times of the two
# `up` commands are left in T_UP_A and T_UP_B (ms).
# shellcheck disable=SC2034  # T_UP_A and T_UP_B are read by test/scenarios.sh, which sources this file
rig_up() {
  local t0
  rig_down; mkdir -p "$WORK"
  rig_nets || return 1
  [ -s "$WORK/secret" ] || $E secret --host "$IP_A" --host "$IP_B" --out "$WORK/secret" >/dev/null || return 1
  t0=$(ms); node_up a lead > "$WORK/up-a.out" 2>&1 || { cat "$WORK/up-a.out" >&2; return 1; }; T_UP_A=$(( $(ms) - t0 ))
  t0=$(ms); node_up b follow > "$WORK/up-b.out" 2>&1 || { cat "$WORK/up-b.out" >&2; return 1; }; T_UP_B=$(( $(ms) - t0 ))
  wait_healthy
}

# The cut takes both nodes off the link network. Taking off only one is not a clean cut on Docker:
# the other one's link address stays reachable through the host's bridges.
#
# After a cut the published client ports are checked. Before the link network was made internal (rig_nets), a
# published port was dead after `network disconnect` in about one rig in five: connections from the host hung in
# the TLS handshake while `docker exec` in the same container was answered by etcd at once, and etcd logged no
# incoming connection. That is the runtime and not what a scenario tests, so should it happen again, linkcut
# reports it (RIG_FAULT=1, status 1), the scenario gives up and the main loop repeats it. The log says so.
RIG_FAULT=0
# shellcheck disable=SC2034  # RIG_FAULT is read by the main loop of test/scenarios.sh, which sources this file
ports_ok() {
  local n out
  for n in a b; do
    [ "$(state "$n")" = running ] || continue
    out=$($P ping "$n") && continue
    sleep 1; out=$($P ping "$n") && continue
    echo "  rig   the published port of ${RIG}-$n does not answer from the host after the network change ($out); inside the container etcd answers: $(q "$n" --command-timeout=2s endpoint status 2>&1 | grep -v '^{"level"' | tail -1 | cut -c1-60)"
    RIG_FAULT=1; return 1
  done
}
# linkcut [follow]: the cut takes both nodes off the link. With "follow", on Podman only the follow leaves it:
# taking the lead off a network closed the open client connections to the lead's published port at that moment
# (e04 and e05 on the CI runner, Podman 4.9.3), which a cut wire does not do. The scenarios that keep a client
# writing to the lead through the cut ask for that. With the rig's networks isolated, taking one node off the link
# is a complete cut on Podman (e05 checks that the follow stands still and both sides see the peer as unreachable).
# It does not last when the follow's container is created again during the cut, as `promote` does: the new
# container is on every network of its node. Docker always takes both off.
linkcut() {
  if [ "${1:-}" != follow ] || [ "$CT" = docker ]; then $CT network disconnect ${RIG}-link ${RIG}-a 2>/dev/null; fi
  $CT network disconnect ${RIG}-link ${RIG}-b 2>/dev/null; sleep 0.2; ports_ok
}
# A promoted member can already be attached. Confirm the exact address on
# the link before treating either a duplicate or a successful connect as healed.
on_link() {
  "$CT" container inspect -f '{{json .NetworkSettings.Networks}}' "${RIG}-$1" 2>/dev/null |
    python3 -c 'import json, sys
try:
    link = json.load(sys.stdin)[sys.argv[1]]
    sys.exit(0 if link["IPAddress"] == sys.argv[2] else 1)
except (KeyError, TypeError, ValueError):
    sys.exit(1)' "${RIG}-link" "$2"
}

linkheal() {
  local n ip rc=0
  for n in b a; do
    if [ "$n" = a ]; then ip=$IP_A; else ip=$IP_B; fi
    on_link "$n" "$ip" && continue
    "$CT" network connect --ip "$ip" "${RIG}-link" "${RIG}-$n" >/dev/null 2>&1
    if ! on_link "$n" "$ip"; then
      bad "the runtime did not restore the link address on node $n"
      rc=1
    fi
  done
  return "$rc"
}
# abandon: what a scenario does when linkcut reports a rig fault: stop its background clients, put the link back
abandon() { local j; j=$(jobs -p); [ -z "$j" ] || kill $j 2>/dev/null; wait 2>/dev/null; linkheal; return 1; }

# others: the containers on this host that do not belong to this rig. Timings are affected by them.
# how many containers that are not this rig's run on the host (their names are nobody's business in a saved log)
others() { $CT ps --format '{{.Names}}' | grep -v -c "^${RIG}-"; }

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ok    $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $*"; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

# An early return or a scenario with no checks must not silently pass.
run_scenario() {
  local before_pass=$PASS before_fail=$FAIL scenario_rc=0
  "$1" || scenario_rc=$?
  [ "$FAIL" = "$before_fail" ] || return 0
  if [ "$scenario_rc" != 0 ]; then
    bad "$1 returned $scenario_rc before completing"
  elif [ "$PASS" = "$before_pass" ]; then
    bad "$1 produced no checks"
  fi
}
