#!/bin/bash
# e00 (exploration, run before the tool existed): can a learner whose only voter is gone be
# turned into a one-member cluster, and by which road?
#
#   P1  start the learner's own data directory with --force-new-cluster
#   P2  etcdutl snapshot restore, from (a) a snapshot the orphaned learner still serves and
#       (b) the member/snap/db file of the stopped learner
#
# Plain HTTP and no authentication on purpose: this run answers one question only. The tool
# and the scenarios (test/scenarios.sh) run with TLS and authentication.
# The experiment uses the random run prefix for its own containers, volumes and network.
#
# Usage: test/explore/e00.sh [image]
set -u
CT=${ETCDDUET_RUNTIME:-docker}
IMG=${1:-${ETCDDUET_IMAGE:-gcr.io/etcd-development/etcd:v3.7.4}}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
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
NET=${RIG}-x-link; SUB=10.112.9.0/24; A=10.112.9.11; B=10.112.9.12; C=10.112.9.13
ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
say() { echo "$*"; }
run() { echo "\$ $*"; "$@" 2>&1 | sed 's/^/  | /'; return "${PIPESTATUS[0]}"; }
ctl() { local n=$1; shift; $CT exec "${RIG}-x-$n" etcdctl "$@"; }
down() {
  local c
  for c in ${RIG}-x-a ${RIG}-x-b ${RIG}-x-p1 ${RIG}-x-p2a ${RIG}-x-p2b ${RIG}-x-tool; do $CT rm -f $c >/dev/null 2>&1; done
  $CT volume rm ${RIG}-x-a-data ${RIG}-x-b-data ${RIG}-x-bak >/dev/null 2>&1
  $CT network rm $NET >/dev/null 2>&1
  return 0
}
wait_ok() { # wait_ok CONTAINER SECONDS: until `endpoint status` answers
  local i
  # the short timeouts matter: against a member that never opens for clients, etcdctl's default is 5 s a try
  local t0; t0=$(ms)
  while [ $(( $(ms) - t0 )) -lt $(( $2 * 1000 )) ]; do
    $CT exec "$1" etcdctl --dial-timeout=1s --command-timeout=1s endpoint status >/dev/null 2>&1 && return 0; sleep 0.2
  done
  return 1
}
field() { python3 -c 'import json, sys
v = json.load(sys.stdin)
v = v[0] if isinstance(v, list) else v
for k in sys.argv[1].split("."):
    v = v.get(k) if isinstance(v, dict) else None
print("" if v is None else v)' "$1"; }
st() { $CT exec "$1" etcdctl endpoint status -w json 2>/dev/null; }
show() { # show CONTAINER: the identity and position of one member
  local j; j=$(st "$1")
  echo "  $1: cluster_id=$(echo "$j" | field Status.header.cluster_id) member_id=$(echo "$j" | field Status.header.member_id) leader=$(echo "$j" | field Status.leader) learner=$(echo "$j" | field Status.isLearner) revision=$(echo "$j" | field Status.header.revision) raft_index=$(echo "$j" | field Status.raftIndex) raft_term=$(echo "$j" | field Status.raftTerm) db=$(echo "$j" | field Status.dbSize)"
}

echo "== e00 exploration: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "host: $(uname -s) $(uname -r) $(uname -m); runtime: $CT $($CT version --format '{{.Server.Version}}' 2>/dev/null)"
echo "image: $IMG  $($CT image inspect "$IMG" --format '{{index .RepoDigests 0}}' 2>/dev/null)"
$CT run --rm "$IMG" etcd --version | sed 's/^/  /'
echo "containers of other projects running on this host meanwhile: $($CT ps --format '{{.Names}}' | grep -v -c "^${RIG}-")"

down
$CT network create --subnet $SUB $NET >/dev/null || exit 1
common="--listen-peer-urls http://0.0.0.0:2380 --listen-client-urls http://0.0.0.0:2379 --initial-cluster-token ${RIG}-e00"

echo; echo "== build: A is the only voter, B joins as a learner"
$CT run -d --name ${RIG}-x-a --network $NET --ip $A -v ${RIG}-x-a-data:/etcd-data "$IMG" etcd --name a --data-dir /etcd-data/gen-1 $common \
  --advertise-client-urls http://$A:2379 --initial-advertise-peer-urls http://$A:2380 \
  --initial-cluster a=http://$A:2380 --initial-cluster-state new >/dev/null
wait_ok ${RIG}-x-a 20 || { echo "A did not start"; $CT logs ${RIG}-x-a 2>&1 | tail -5; exit 1; }
run ctl a member add b --learner --peer-urls=http://$B:2380
$CT run -d --name ${RIG}-x-b --network $NET --ip $B -v ${RIG}-x-b-data:/etcd-data -v ${RIG}-x-bak:/bak "$IMG" etcd --name b --data-dir /etcd-data/gen-1 $common \
  --advertise-client-urls http://$B:2379 --initial-advertise-peer-urls http://$B:2380 \
  --initial-cluster a=http://$A:2380,b=http://$B:2380 --initial-cluster-state existing >/dev/null
wait_ok ${RIG}-x-b 20 || { echo "B did not start"; $CT logs ${RIG}-x-b 2>&1 | tail -5; exit 1; }
run ctl a member list -w table

echo; echo "== data: 2000 keys, one lease with a key, then the last write before the kill"
# one txn of 100 puts per call keeps this short; etcdctl txn reads compares, success, failure from stdin
i=0; while [ $i -lt 20 ]; do
  python3 -c "
import sys
b = int(sys.argv[1]) * 100
print()
print('\n'.join('put k/%05d v%d' % (b + j, b + j) for j in range(100)))
print()
print()" $i | $CT exec -i ${RIG}-x-a etcdctl txn >/dev/null 2>&1
  i=$((i+1))
done
LEASE=$(ctl a lease grant 600 | sed -n 's/^lease \([0-9a-f]*\) granted.*/\1/p')
echo "  lease $LEASE granted with TTL 600"
run ctl a put --lease="$LEASE" leased/one with-lease
run ctl a put last-before-kill yes
sleep 1
show ${RIG}-x-a; show ${RIG}-x-b
echo "  keys on A (linearizable count): $(ctl a get --prefix '' --keys-only -w json --limit 1 | field count)"
echo "  keys on B (serializable count): $(ctl b get --prefix '' --keys-only --consistency=s -w json --limit 1 | field count)"

echo; echo "== what the learner answers while its voter is alive"
run ctl b get last-before-kill --consistency=s
run ctl b get last-before-kill
run ctl b put x 1
run ctl b endpoint hashkv
run ctl b lease grant 10
run ctl b snapshot save /bak/alive.db

echo; echo "== the voter is killed (SIGKILL)"
$CT kill -s KILL ${RIG}-x-a >/dev/null; sleep 3
show ${RIG}-x-b
run ctl b get last-before-kill --consistency=s
run ctl b member list
t0=$(ms); run ctl b snapshot save /bak/orphan.db; echo "  snapshot save on the orphaned learner: exit $?, $(( $(ms) - t0 )) ms"
run $CT run --rm --name ${RIG}-x-tool -v ${RIG}-x-bak:/bak "$IMG" etcdutl snapshot status /bak/orphan.db -w json

echo; echo "== P2b first (it only reads): restore from the stopped learner's member/snap/db"
$CT stop -t 10 ${RIG}-x-b >/dev/null
t0=$(ms)
run $CT run --rm --name ${RIG}-x-tool -v ${RIG}-x-b-data:/etcd-data "$IMG" etcdutl snapshot restore /etcd-data/gen-1/member/snap/db --skip-hash-check \
  --data-dir /etcd-data/gen-p2b --name b --initial-cluster b=http://$C:2380 --initial-advertise-peer-urls http://$C:2380 --initial-cluster-token ${RIG}-e00-p2b
echo "  restore: exit $?, $(( $(ms) - t0 )) ms"
t0=$(ms)
$CT run -d --name ${RIG}-x-p2b --network $NET --ip $C -v ${RIG}-x-b-data:/etcd-data "$IMG" etcd --name b --data-dir /etcd-data/gen-p2b \
  --listen-peer-urls http://0.0.0.0:2380 --listen-client-urls http://0.0.0.0:2379 --advertise-client-urls http://$C:2379 >/dev/null
if wait_ok ${RIG}-x-p2b 20; then
  echo "  P2b member answered $(( $(ms) - t0 )) ms after \`run\`"
  show ${RIG}-x-p2b
  run $CT exec ${RIG}-x-p2b etcdctl member list -w table
  run $CT exec ${RIG}-x-p2b etcdctl get last-before-kill
  echo "  keys: $($CT exec ${RIG}-x-p2b etcdctl get --prefix '' --keys-only --limit 1 -w json | field count)"
  run $CT exec ${RIG}-x-p2b etcdctl lease list
  run $CT exec ${RIG}-x-p2b etcdctl lease timetolive "$LEASE" --keys
  run $CT exec ${RIG}-x-p2b etcdctl put after-p2b 1
else
  echo "  P2b member did not answer"; $CT logs ${RIG}-x-p2b 2>&1 | tail -8 | sed 's/^/  | /'
fi
$CT rm -f ${RIG}-x-p2b >/dev/null

echo; echo "== P2a: restore from the snapshot the orphaned learner served, with --bump-revision"
if $CT run --rm --name ${RIG}-x-tool -v ${RIG}-x-bak:/bak "$IMG" etcdutl snapshot status /bak/orphan.db >/dev/null 2>&1; then
  t0=$(ms)
  run $CT run --rm --name ${RIG}-x-tool -v ${RIG}-x-b-data:/etcd-data -v ${RIG}-x-bak:/bak "$IMG" etcdutl snapshot restore /bak/orphan.db \
    --bump-revision 1000000 --mark-compacted \
    --data-dir /etcd-data/gen-p2a --name b --initial-cluster b=http://$C:2380 --initial-advertise-peer-urls http://$C:2380 --initial-cluster-token ${RIG}-e00-p2a
  echo "  restore: exit $?, $(( $(ms) - t0 )) ms"
  $CT run -d --name ${RIG}-x-p2a --network $NET --ip $C -v ${RIG}-x-b-data:/etcd-data "$IMG" etcd --name b --data-dir /etcd-data/gen-p2a \
    --listen-peer-urls http://0.0.0.0:2380 --listen-client-urls http://0.0.0.0:2379 --advertise-client-urls http://$C:2379 >/dev/null
  if wait_ok ${RIG}-x-p2a 20; then
    show ${RIG}-x-p2a
    run $CT exec ${RIG}-x-p2a etcdctl get last-before-kill -w json
    run $CT exec ${RIG}-x-p2a etcdctl lease timetolive "$LEASE" --keys
    run $CT exec ${RIG}-x-p2a etcdctl put after-p2a 1
  else
    echo "  P2a member did not answer"; $CT logs ${RIG}-x-p2a 2>&1 | tail -8 | sed 's/^/  | /'
  fi
  $CT rm -f ${RIG}-x-p2a >/dev/null
else
  echo "  no usable snapshot from the orphaned learner: skipped"
fi

echo; echo "== P1: the learner's own data directory with --force-new-cluster"
t0=$(ms)
$CT run -d --name ${RIG}-x-p1 --network $NET --ip $B -v ${RIG}-x-b-data:/etcd-data "$IMG" etcd --name b --data-dir /etcd-data/gen-1 $common \
  --advertise-client-urls http://$B:2379 --initial-advertise-peer-urls http://$B:2380 \
  --initial-cluster a=http://$A:2380,b=http://$B:2380 --initial-cluster-state existing --force-new-cluster >/dev/null
P1=no
if wait_ok ${RIG}-x-p1 30; then
  echo "  the member answered $(( $(ms) - t0 )) ms after \`run\`"
  show ${RIG}-x-p1
  run $CT exec ${RIG}-x-p1 etcdctl member list -w table
  run $CT exec ${RIG}-x-p1 etcdctl get last-before-kill
  echo "  keys: $($CT exec ${RIG}-x-p1 etcdctl get --prefix '' --keys-only --limit 1 -w json | field count)"
  run $CT exec ${RIG}-x-p1 etcdctl lease timetolive "$LEASE" --keys
  t1=$(ms); i=0
  while [ $i -lt 100 ]; do $CT exec ${RIG}-x-p1 etcdctl put after-p1 1 >/dev/null 2>&1 && break; sleep 0.2; i=$((i+1)); done
  run $CT exec ${RIG}-x-p1 etcdctl put after-p1 2 && P1=yes
  echo "  first accepted write $(( $(ms) - t0 )) ms after \`run\` (tried for $(( $(ms) - t1 )) ms)"
  show ${RIG}-x-p1
else
  echo "  the member did not answer within 30 s"
fi
echo "  -- log lines of the --force-new-cluster start (warnings, errors, membership)"
$CT logs ${RIG}-x-p1 2>&1 | grep -E '"level":"(warn|error|fatal|panic)"|force|learner|promot|became leader|added member|removed member|panic' | cut -c1-400 | head -40 | sed 's/^/  | /'
echo "  container state: $($CT inspect -f '{{.State.Status}} exit={{.State.ExitCode}}' ${RIG}-x-p1)"
$CT logs ${RIG}-x-p1 2>&1 | grep -A12 '^panic' | cut -c1-200 | sed 's/^/  | /'

if [ $P1 = no ]; then
  echo; echo "== after the failed --force-new-cluster: is the learner's directory still usable?"
  $CT rm -f ${RIG}-x-p1 >/dev/null
  $CT run -d --name ${RIG}-x-p1 --network $NET --ip $B -v ${RIG}-x-b-data:/etcd-data -v ${RIG}-x-bak:/bak "$IMG" etcd --name b --data-dir /etcd-data/gen-1 $common \
    --advertise-client-urls http://$B:2379 --initial-advertise-peer-urls http://$B:2380 \
    --initial-cluster a=http://$A:2380,b=http://$B:2380 --initial-cluster-state existing >/dev/null
  if wait_ok ${RIG}-x-p1 12; then
    show ${RIG}-x-p1
    run $CT exec ${RIG}-x-p1 etcdctl get last-before-kill --consistency=s
  else
    echo "  started as a learner again, it answers no client in 12 s (container: $($CT inspect -f '{{.State.Status}}' ${RIG}-x-p1)); its voter is dead, and"
    echo "  a learner that starts without its voter never opens for clients:"
    $CT logs ${RIG}-x-p1 2>&1 | grep -o '"msg":"[^"]*publish[^"]*"[^}]*' | tail -1 | cut -c1-300 | sed 's/^/  | /'
  fi
  echo "  -- the same restore as P2b, from that directory, after the panic"
  $CT rm -f ${RIG}-x-p1 >/dev/null
  run $CT run --rm --name ${RIG}-x-tool -v ${RIG}-x-b-data:/etcd-data "$IMG" etcdutl snapshot restore /etcd-data/gen-1/member/snap/db --skip-hash-check \
    --data-dir /etcd-data/gen-after-p1 --name b --initial-cluster b=http://$C:2380 --initial-advertise-peer-urls http://$C:2380 --initial-cluster-token ${RIG}-e00-after-p1
  echo "  restore: exit $?"
  $CT run -d --name ${RIG}-x-p1 --network $NET --ip $C -v ${RIG}-x-b-data:/etcd-data "$IMG" etcd --name b --data-dir /etcd-data/gen-after-p1 \
    --listen-peer-urls http://0.0.0.0:2380 --listen-client-urls http://0.0.0.0:2379 --advertise-client-urls http://$C:2379 >/dev/null
  if wait_ok ${RIG}-x-p1 20; then
    show ${RIG}-x-p1
    run $CT exec ${RIG}-x-p1 etcdctl get last-before-kill
    echo "  keys: $($CT exec ${RIG}-x-p1 etcdctl get --prefix '' --keys-only --limit 1 -w json | field count)"
  else
    echo "  the restored member did not answer"; $CT logs ${RIG}-x-p1 2>&1 | tail -5 | cut -c1-300 | sed 's/^/  | /'
  fi
fi

if [ $P1 = yes ]; then
  echo; echo "== P1, restart without the flag: does the one-member cluster stay?"
  $CT rm -f ${RIG}-x-p1 >/dev/null
  $CT run -d --name ${RIG}-x-p1 --network $NET --ip $B -v ${RIG}-x-b-data:/etcd-data "$IMG" etcd --name b --data-dir /etcd-data/gen-1 $common \
    --advertise-client-urls http://$B:2379 --initial-advertise-peer-urls http://$B:2380 \
    --initial-cluster a=http://$A:2380,b=http://$B:2380 --initial-cluster-state existing >/dev/null
  wait_ok ${RIG}-x-p1 20 && show ${RIG}-x-p1
  run $CT exec ${RIG}-x-p1 etcdctl member list -w table
  run $CT exec ${RIG}-x-p1 etcdctl put after-restart 1

  echo; echo "== the old voter comes back alone with its old data (nothing stops it)"
  $CT start ${RIG}-x-a >/dev/null; sleep 3
  show ${RIG}-x-a; show ${RIG}-x-p1
  run ctl a put only-on-old-voter 1
  run ctl a member list -w table
  echo "  -- A's log after it came back"
  $CT logs --since 5s ${RIG}-x-a 2>&1 | grep -E '"level":"(warn|error|fatal|panic)"' | cut -c1-300 | sort | uniq -c | sort -rn | head -6 | sed 's/^/  | /'
  echo "  -- the promoted member's log in the same seconds"
  $CT logs --since 5s ${RIG}-x-p1 2>&1 | grep -E '"level":"(warn|error|fatal|panic)"' | cut -c1-300 | sort | uniq -c | sort -rn | head -6 | sed 's/^/  | /'
  echo "  states: A=$($CT inspect -f '{{.State.Status}}' ${RIG}-x-a) promoted=$($CT inspect -f '{{.State.Status}}' ${RIG}-x-p1)"
fi

echo; echo "== a member started with --initial-cluster-state existing on an empty directory (a wiped lead)"
$CT rm -f ${RIG}-x-a >/dev/null
$CT run -d --name ${RIG}-x-a --network $NET --ip $A -v ${RIG}-x-a-data:/etcd-data "$IMG" etcd --name a --data-dir /etcd-data/gen-empty $common \
  --advertise-client-urls http://$A:2379 --initial-advertise-peer-urls http://$A:2380 \
  --initial-cluster a=http://$A:2380 --initial-cluster-state existing >/dev/null
sleep 4
echo "  container state: $($CT inspect -f '{{.State.Status}} exit={{.State.ExitCode}}' ${RIG}-x-a)"
$CT logs ${RIG}-x-a 2>&1 | grep -E '"level":"(warn|error|fatal|panic)"' | cut -c1-300 | tail -3 | sed 's/^/  | /'

down
echo; echo "== done, everything named ${RIG}-x-* removed"
