#!/bin/bash
# Failure scenarios for etcdduet. Every number printed here was measured by this run.
# Usage: test/scenarios.sh [e01 e02 ...]   (default: all)
# Every scenario builds its own pair, so any of them can be run alone and in any order.
# The numbers follow the design notes (docs/design.md): e00 is the exploration in
# test/explore/e00.sh, e13 and e17 were not run and are listed in docs/scenarios.md.
set -u
cd "$(dirname "$0")/.." || exit 1
# Check the whole selection before creating a sandbox or contacting the runtime.
scenarios=(e01 e02 e03 e04 e05 e06 e07 e08 e09 e10 e11 e12 e14 e15 e16 e19 e20 e21 e22 e23 e24 e25 e26 e27 e28)
[ "$#" -gt 0 ] || set -- "${scenarios[@]}"
for requested in "$@"; do
  found=0
  for available in "${scenarios[@]}"; do
    if [ "$requested" = "$available" ]; then found=1; break; fi
  done
  [ "$found" = 1 ] || { echo "unknown scenario: $requested" >&2; exit 2; }
done
. test/lib.sh

# fresh: a new pair, A lead and B follow (with the options in ETCDDUET_UP_EXTRA, if any)
fresh() { rig_up || { bad "could not build the pair"; return 1; }; }
J() { jf "$2" < "$WORK/$1.json"; }
ind() { sed 's/^/  | /'; }
# line: the one line of etcdctl output that matters, shortened
line() { grep -v '^{"level"' | tail -1 | cut -c1-220; }
# member_id NODE-TO-ASK ADDRESS: the hex ID of the member with that address
member_id() { q "$1" member list | grep "$2" | cut -d, -f1; }
logcount() { $CT logs --since "$2" "${RIG}-$1" 2>&1 | grep -c "$3"; }

# Only a stopped, identifiable member is evidence of a refused runtime start.
blocked_start() {
  local n=$1 before after
  before=$($CT inspect -f '{{.Id}}' "$RIG-$n") || { bad "missing member $n"; return 1; }
  if $CT start "$before" >"$WORK/start-$n.log" 2>&1; then
    bad "unguarded runtime start on $n"
    return 1
  fi
  after=$($CT inspect -f '{{.Id}}' "$RIG-$n")
  case "$(state "$n")" in
    stopped|exited|created)
      if [ -n "$before" ] && [ "$before" = "$after" ]; then
        ok "a direct $CT start left the same member $n stopped"
        return 0
      fi;;
  esac
  bad "could not confirm the stopped member $n"
  return 1
}

# Use the normal guard but hold off the test write, so a learner without a leader
# can be observed even though `up` cannot confirm service.
start_learner() {
  local rc=0
  ETCDDUET_TEST_NO_NUDGE=1 Eb up --wait 0 >"$WORK/start-learner.log" 2>&1 || rc=$?
  if [ "$rc" -gt 1 ] || [ "$(state b)" != running ]; then
    bad "learner did not start (rc=$rc, container $(state b))"; ind < "$WORK/start-learner.log"
    return 1
  fi
}

header() {
  echo "etcdduet scenarios, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  $E version --image "$IMG" | ind
  echo "  | $(bash --version | head -1)"
  echo "  | openssl on the host (used by \`etcdduet secret\`): $(openssl version 2>/dev/null)"
  echo "containers of other projects running on this host when the run started (they share its CPU and disk, so they affect the timings below): $(others)"
}

e01() { echo "== e01 start, join, what the learner answers, how long a write takes to reach it, verify"
  local out rc j i c t0 t n
  fresh || return
  cat "$WORK/up-a.out" "$WORK/up-b.out" | ind
  echo "  the two \`etcdduet up\` commands took $T_UP_A ms (lead: create the cluster in a container without a network, enable authentication, start) and $T_UP_B ms (follow), python and container start included"
  check "status says HEALTHY on the lead" Ea status
  check "status says HEALTHY on the follow" Eb status
  local report probe_rc anchor
  anchor=$(rev a)
  report=$(Ea check --json); probe_rc=$?
  if [ "$probe_rc" = 0 ] && echo "$report" | python3 -c '
import json, sys
r = json.load(sys.stdin)
sys.exit(0 if r["healthy"] and all(r["nodes"].values()) and not r["reasons"]
         and r["metrics"]["lag_entries"] >= 0 else 1)'; then
    ok "read-only check reports both nodes and lag_entries"
  else bad "check --json: $report (rc=$probe_rc)"; fi
  report=$(Eb check --prometheus); probe_rc=$?
  [ "$probe_rc" = 0 ] && echo "$report" | grep -Fxq 'duet_healthy{tool="etcdduet"} 1' && ok "healthy Prometheus sample" || bad "check --prometheus: $report"
  [ -n "$anchor" ] && [ "$anchor" = "$(rev a)" ] && ok "check did not write a canary" || bad "check changed the canary"
  Ea status | ind
  echo "  -- what the learner answers (etcdctl inside its container, root certificate)"
  out=$(q b get --consistency=s "$K_GEN" | line); case "$out" in *'"gen"'*) ok "serializable read on the learner: answered";; *) bad "serializable read on the learner: $out";; esac
  for c in "get x" "put x 1" "lease grant 10" "endpoint hashkv" "member list" "alarm list" "compaction 1" "auth status"; do
    # shellcheck disable=SC2086
    out=$(q b --command-timeout=3s $c | line)
    case "$out" in *"not supported for learner"*) ok "$c on the learner is refused: $out";; *) echo "  note  $c on the learner: $out";; esac
  done
  out=$($P watch b x --seconds 2); case "$out" in *"not supported for learner"*) ok "watch on the learner is refused: $(echo "$out" | jf messages)";; *) bad "watch on the learner: $out";; esac
  out=$(q b snapshot save /etcd-data/e01.db | line); case "$out" in *"Server version"*|*"Snapshot saved"*) ok "snapshot save from the learner works";; *) bad "snapshot from the learner: $out";; esac
  out=$($P try b login); case "$out" in *"not supported for learner"*) ok "a password login (Authenticate) at the learner is refused: $out";; *) bad "login at the learner: $out";; esac
  # B can still be applying the authenticated operation when the first range arrives.
  out=$($P try b get --serializable --token-from a --wait-for-token --key "$K_GEN")
  case "$out" in
    200*'"gen"'*) ok "a token obtained from the lead reads the generation on the learner" ;;
    *) bad "lead's token on the learner: $out" ;;
  esac
  out=$($P try a get --cert root --key "$K_GEN"); echo "  the root certificate through the JSON gateway, without a token: $out"
  out=$($CT exec ${RIG}-a etcdctl --endpoints=https://127.0.0.1:2379 get x 2>&1 | grep -o '"msg":"[^"]*"' | head -1)
  echo "  etcdctl with --endpoints inside the node's container (which sets ETCDCTL_ENDPOINTS): $out"
  echo "  -- how long a write takes to reach the follow"
  j=$($P lag a b 200); echo "$j" > "$WORK/lag.json"
  echo "  200 single writes on the lead through the gateway: the put took $(J lag put_ms.median) ms (median; $(J lag put_ms.min) to $(J lag put_ms.max)); readable in the follow's own copy $(J lag readable_on_follow_ms.median) ms after the put returned (median; $(J lag readable_on_follow_ms.min) to $(J lag readable_on_follow_ms.max), p95 $(J lag readable_on_follow_ms.p95)); the first read already had it in $(J lag first_read_had_it) of 200; one read alone costs $(J lag one_read_ms) ms"
  c=; for i in 1 2 3 4 5; do c="$c $(Ea status | sed -n 's/^a write here reaches the follow *yes, readable there \([0-9]*\) ms.*/\1/p')"; done
  echo "  status on the lead, \"a write here reaches the follow\", 5 runs (ms, each read is one etcdctl in a container):$c"
  echo "  -- 20000 keys, then compare"
  t=$($P fill a 20000 k:); n=$($P until b 60 20000 k:) && ok "20000 keys written on the lead in $t ms (200 transactions of 100); all in the follow's copy $n ms after the last transaction returned" || bad "bulk write did not arrive"
  n=$($P odd a); same_index 10
  t0=$(ms); out=$(Ea verify); rc=$?; [ $rc = 0 ] && ok "verify: $out [$(( $(ms) - t0 )) ms for the command]" || bad "verify: $out"
  t0=$(ms); out=$(Eb verify --keys-only); rc=$?; [ $rc = 0 ] && ok "verify --keys-only on the follow: $out [$(( $(ms) - t0 )) ms]" || bad "verify --keys-only: $out"
  t0=$(ms); out=$(Ea verify --hash); rc=$?; [ $rc = 0 ] && ok "verify --hash: $out [$(( $(ms) - t0 )) ms]" || bad "verify --hash: $out"
  out=$(Ea verify --page 3 --prefix odd/); rc=$?
  [ $rc = 0 ] && case "$out" in *"$n keys under"*) ok "verify with 3 keys per request over $n keys with NUL bytes, bytes that are not UTF-8, a leading dash, a newline, an empty and a 1 MiB value: $out";; *) bad "odd keys: $out";; esac || bad "odd keys: $out"
  echo "  memory of the two containers with 20000 small keys, as the runtime reports it: $($CT stats --no-stream --format '{{.Name}} {{.MemUsage}}' ${RIG}-a ${RIG}-b 2>/dev/null | tr '\n' ';')"
  out=$(Ea backup); echo "$out" | head -1 | ind
  out=$(Eb backup --to "$WORK/e01-backup.db"); rc=$?
  [ $rc = 0 ] && [ "$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$WORK/e01-backup.db")" = 0o600 ] && ok "backup --to on the follow: $(echo "$out" | head -1 | sed "s|$WORK|.work|g")" || bad "backup --to: $out"
  check "offline checksum of the copied snapshot" bin/etcdduet verify-backup "$WORK/e01-backup.db"
  local snapshot_rev
  snapshot_rev=$(echo "$out" | sed -n 's/^backup: revision \([0-9]*\),.*/\1/p')
  out=$(bin/etcdduet verify-backup "$WORK/e01-backup.db" --restore-test 2>&1); rc=$?
  if [ $rc = 0 ] && [ -n "$snapshot_rev" ] && echo "$out" | grep -q "restore ok: revision $snapshot_rev,"; then
    ok "restored the copied learner snapshot in isolation at the original revision $snapshot_rev"
  else bad "isolated restore: $out"; fi
  check "the restore drill kept the source snapshot intact" bin/etcdduet verify-backup "$WORK/e01-backup.db"
  # A correct checksum alone cannot prove the payload is an etcd backend.
  python3 -c 'import hashlib, sys
payload = b"fixture" * 2048
with open(sys.argv[1], "wb") as f:
    f.write(payload + hashlib.sha256(payload).digest())' "$WORK/fake-snapshot.db"
  if bin/etcdduet verify-backup "$WORK/fake-snapshot.db" >/dev/null &&
      ! bin/etcdduet verify-backup "$WORK/fake-snapshot.db" --restore-test >/dev/null 2>&1; then
    ok "a checksummed non-database cannot pass a restore drill"
  else bad "accepted an unrestorable backup"; fi
  rm -f "$WORK/fake-snapshot.db"
  printf 'keep' > "$WORK/last-good.db"
  Ea backup --to "$WORK/last-good.db" >/dev/null 2>&1; rc=$?
  [ "$rc" = 1 ] && [ "$(head -c 4 "$WORK/last-good.db")" = keep ] && ok "backup never overwrites an existing file by default" || bad "backup replaced the last good file"
  check "explicit replacement publishes a checked snapshot" Ea backup --to "$WORK/last-good.db" --replace
  check "the replacement passes its offline checksum" bin/etcdduet verify-backup "$WORK/last-good.db"
  rm -f "$WORK/last-good.db"
  rm -f "$WORK/e01-backup.db"
  echo "  -- an empty follow joins a lead that holds data"
  if ! $CT rm -f "${RIG}-b" >/dev/null || ! reset_test_data b || ! rm -rf "$WORK/conf-b"; then
    bad "could not clear the test follow"; return
  fi
  t0=$(ms); node_up b follow > "$WORK/up-b.out" 2>&1; rc=$?; t=$(( $(ms) - t0 ))
  [ $rc = 0 ] && ok "a new, empty follow joined the lead holding $(( 20000 + n )) keys: \`up\` returned after $t ms ($(cat "$WORK/up-b.out"))" || bad "join with data: $(cat "$WORK/up-b.out")"
  check "verify says IDENTICAL" Ea verify --wait 20
  Ea ctl -- member list -w table | ind
}

e02() { echo "== e02 (control) two voting members instead of a voter and a learner: one of them stops"
  local out rc bid t0 t i lease
  fresh || return
  bid=$(member_id a "$IP_B")
  out=$(q a member promote "$bid" | line); echo "  etcdctl member promote on the lead: $out"
  out=$(Ea status); rc=$?; [ $rc = 1 ] && case "$out" in *"TWO VOTING MEMBERS"*) ok "status calls it what it is and says DEGRADED";; *) bad "status with two voters: $out";; esac || bad "status with two voters (rc=$rc)"
  lease=$(q a lease grant 600 | sed -n 's/^lease \([0-9a-f]*\) granted.*/\1/p'); q a put --lease="$lease" leased 1 >/dev/null
  $P watch a w: --seconds 12 > "$WORK/e02-watch.json" &
  $P load --node a --seconds 10 --prefix w: --out "$WORK/e02.ack" --timeout 3 > "$WORK/e02.json" &
  sleep 3; $CT kill -s KILL ${RIG}-b >/dev/null; t0=$(ms); sleep 2
  out=$(q a --command-timeout=3s put after-kill 1 | line); echo "  a write on the surviving voter: $out"
  out=$(q a get --consistency=s leased | line); [ "$out" = 1 ] && ok "serializable reads still work on the surviving voter" || bad "serializable read: $out"
  out=$(q a --command-timeout=3s get leased | line); echo "  a linearizable read: $out"
  out=$(q a --command-timeout=3s lease keep-alive --once "$lease" | line); echo "  keeping the lease alive: $out"
  out=$(q a --command-timeout=3s member list | line); echo "  member list: $out"
  wait
  echo "  client: $(J e02 acked) writes acknowledged before the other voter stopped, then every write failed: \"$(J e02 first_error)\" (first failure $(J e02 first_error_at_s) s into the load; $(J e02 errors) failures until the load ended)"
  [ "$(J e02 errors)" -gt 0 ] && ok "with two voters, losing either one stops every write: the pair is less available than one node alone" || bad "expected writes to fail with one of two voters gone"
  echo "  a watch that was open on the surviving voter the whole time: $(jf end < "$WORK/e02-watch.json"), $(jf events < "$WORK/e02-watch.json") events delivered"
  blocked_start b || return
  start_learner || return
  t0=$(ms)
  for i in $(seq 100); do q a --command-timeout=1s put back 1 2>/dev/null | grep -q '^OK' && break; sleep 0.1; done
  echo "  writes came back $(( $(ms) - t0 )) ms after the stopped voter's container was started again"
  out=$(Eb switch); rc=$?; echo "$out" | ind
  [ $rc = 0 ] && [ "$(role b)" = lead ] && ok "\`switch\` on the voter that is to lead ends it: B is the only voting member" || bad "switch from two voters (rc=$rc, A=$(role a), B=$(role b))"
  out=$(Ea rejoin --yes 2>&1); rc=$?; [ $rc = 0 ] && [ "$(role a)" = follow ] && ok "and \`rejoin --yes\` on the other makes it the follow" || bad "rejoin after two voters (rc=$rc): $out"
}

e03() { echo "== e03 the follow stops and comes back while a client writes to the lead"
  local out rc t0 t
  fresh || return
  $P load --node a --seconds 14 --prefix w: --rate 300 --out "$WORK/e03.ack" > "$WORK/e03.json" &
  sleep 3; $CT stop -t 10 ${RIG}-b >/dev/null; sleep 5
  out=$(Ea status); rc=$?; [ $rc = 1 ] && ok "status on the lead says DEGRADED while the follow is down" || bad "status with the follow down (rc=$rc)"
  t0=$(ms); out=$(Eb up 2>&1); rc=$?; t=$(( $(ms) - t0 )); echo "$out" | ind
  wait
  [ $rc = 0 ] && ok "\`up\` on the follow passed the guard and returned after $t ms" || bad "follow restart (rc=$rc)"
  echo "  client: $(J e03 acked) writes acknowledged ($(J e03 acked_per_s)/s), errors: $(J e03 errors); the longest gap between two acknowledgements was $(J e03 max_gap_ms) ms (normally $(J e03 median_gap_ms) ms)"
  [ "$(J e03 errors)" = 0 ] && ok "the lead refused no write while the follow was away" || bad "$(J e03 errors) writes failed: $(J e03 first_error)"
  same_index 30; check "verify says IDENTICAL" Ea verify --wait 20
  echo "  the lead sent a database snapshot to the returning follow: $(logcount a 60s 'sent database snapshot') times (0 means it caught up from the log)"
}

# kill_run LABEL CUT [load options]: SIGKILL the lead under load. CUT 0: nothing else happens first.
# CUT N: the link to the follow is cut N seconds before the kill, while the client (next to the lead)
# keeps writing. LOST = writes the client counted as acknowledged that the follow does not have.
kill_run() {
  local label=$1 cut=$2 pr; shift 2
  fresh || return 1
  $P try a login --token-file "$WORK/token" >/dev/null
  $P load --node a --seconds 7 --prefix w: --out "$WORK/kill.ack" --timeout 1 "$@" > "$WORK/kill.json" &
  sleep 3
  [ "$cut" = 0 ] || { linkcut follow || { abandon; return 1; }; sleep "$cut"; }
  $CT kill -s KILL ${RIG}-a >/dev/null; wait; sleep 1
  pr=$($P try b get --serializable --token-file "$WORK/token" --key "$K_GEN") || { echo "  cannot read the follow: $pr"; ports_ok; return 1; }
  pr=$(ETCDDUET_TOKEN_FILE=$WORK/token $P present b w: "$WORK/kill.ack") || { bad "missing or invalid receipts for $label"; return 1; }
  [ "$(echo "$pr" | jf acked)" = "$(J kill acked)" ] || { bad "incomplete receipt file for $label"; return 1; }
  LOST=$(echo "$pr" | jf missing) || { bad "no missing count for $label"; return 1; }
  echo "  $label: $(J kill acked) acknowledged ($(J kill acked_per_s)/s), $LOST of them not on the follow$([ "$LOST" = 0 ] || echo " (the last $(echo "$pr" | jf missing_span_ms) ms of acknowledged writes)")"
}

e04() { echo "== e04 the lead is killed (SIGKILL) while a client writes"
  local i sum out rc t0
  echo "  -- how many acknowledged writes the follow is missing"
  sum=0; for i in 1 2 3 4 5; do kill_run "one write at a time, run $i" 0 || return; sum=$((sum + LOST)); done
  echo "  one write at a time at full speed: $sum acknowledged writes missing on the follow in 5 runs"
  kill_run "link cut 2 s before the kill, 200 writes/s" 2 --rate 200 || return
  # the client's first failed write must not come before the kill (3 s of load, 2 s of cut): until then the lead refused nothing
  [ "$LOST" -gt 0 ] && python3 -c 'import sys; sys.exit(0 if float(sys.argv[1] or 99) >= 4.5 else 1)' "$(J kill first_error_at_s)" \
    && ok "every write the lead acknowledged after the link broke is missing on the follow ($LOST writes); the lead refused none until it was killed (the client's first failed write came $(J kill first_error_at_s) s into the load)" \
    || bad "expected losses after the link broke (lost $LOST, first error at $(J kill first_error_at_s) s)"
  echo "  -- what the orphaned follow answers (the lead stays dead)"
  out=$(Eb status); rc=$?; echo "$out" | ind
  [ $rc = 1 ] && ok "status on the follow says DEGRADED" || bad "status with the lead dead (rc=$rc)"
  echo "  endpoint status on the follow: leader=$(sf b leader) (0 = it knows of none) raftIndex=$(sf b raftIndex) revision=$(rev b) errors=$(sf b errors)"
  out=$(q b get --consistency=s "$K_GEN" | line); case "$out" in *'"gen"'*) ok "serializable reads go on from the follow's copy";; *) bad "serializable read: $out";; esac
  out=$($P try b get --serializable --token-file "$WORK/token" --key "$K_GEN"); case "$out" in 200*) ok "a client keeps reading there with the token it got from the lead before the kill";; *) bad "old token on the orphaned follow: $out";; esac
  out=$($P try b login); echo "  a client that needs a new token (password login) on the orphaned follow: $out"
  out=$(q b --command-timeout=3s put x 1 | line); echo "  a write on the orphaned follow: $out"
  echo "  -- the orphaned follow's container restarts while the lead is still dead"
  $CT stop -t 10 ${RIG}-b >/dev/null
  blocked_start b && start_learner || return
  sleep 10
  out=$(q b --command-timeout=3s get --consistency=s "$K_GEN" | line); echo "  10 s after the restart, a serializable read: $out"
  out=$($CT logs --since 12s ${RIG}-b 2>&1 | grep -o '"msg":"failed to publish[^"]*"' | head -1); echo "  its log: $out"
  out=$(Eb status); rc=$?; [ $rc = 1 ] && case "$out" in *"this node "*DOWN*|*"UNREACHABLE"*) ok "a learner that starts without its lead serves nothing at all, not even stale reads; status says so";; *) bad "status: $out";; esac
  echo "$out" | head -2 | ind
}

e05() { echo "== e05 the link between the two servers is cut while a client writes to the lead"
  local out rc r1 r2 t0 t target applied progress acked result client_pid
  fresh || return
  $P load --node a --seconds 16 --prefix w: --rate 200 --out "$WORK/e05.ack" > "$WORK/e05.json" &
  client_pid=$!
  sleep 3; linkcut follow || { abandon; return; }; sleep 3
  out=$(Eb status); rc=$?; echo "$out" | ind
  [ $rc = 1 ] && ok "status on the follow says DEGRADED during the cut" || bad "follow status during the cut (rc=$rc)"
  out=$(Ea status); rc=$?; [ $rc = 1 ] && ok "status on the lead says DEGRADED during the cut" || bad "lead status during the cut (rc=$rc)"
  t0=$(ms); out=$(q a --command-timeout=3s put e05/direct 1 | line); echo "  a write on the lead from inside its container during the cut (no port forwarding involved): $out, $(( $(ms) - t0 )) ms"
  r1=$(rev b); sleep 2; r2=$(rev b)
  [ -n "$r1" ] && [ "$r1" = "$r2" ] && ok "the follow's revision stands still ($r1) while the lead goes on (now $(rev a))" || bad "follow revision during the cut: $r1 then $r2"
  linkheal || { wait; return 1; }
  t0=$(ms)
  wait "$client_pid" || { bad "the workload failed before producing its receipt file"; return 1; }
  # Record a fixed target after the workload ends. An equal historical
  # prefix of the two databases cannot establish that these writes arrived.
  target=$(sf a raftIndex)
  if ! [[ "$target" =~ ^[1-9][0-9]*$ ]]; then
    bad "cannot establish the lead's final index"
    return 1
  fi
  progress=10000
  while :; do
    applied=$(sf b raftAppliedIndex)
    t=$(( $(ms) - t0 ))
    if [ "$t" -gt 90000 ]; then
      bad "follow failed to apply through index $target within 90 s (last sample: $applied)"
      break
    fi
    if [[ "$applied" =~ ^[1-9][0-9]*$ ]] && [ "$applied" -ge "$target" ]; then
      ok "the follow applied through the final index $target within $t ms of the link coming back"
      break
    fi
    if [ "$t" -ge "$progress" ]; then
      echo "  still behind at $t ms: target $target, applied ${applied:-unknown}, revision $(rev b)"
      progress=$((progress + 10000))
    fi
    sleep 0.25
  done
  acked=$(J e05 acked)
  result=$($P present b w: "$WORK/e05.ack") || { bad "failed to check learner receipts"; return 1; }
  if [ "${acked:-0}" -gt 0 ] && [ "$(echo "$result" | jf acked)" = "$acked" ] &&
     [ "$(echo "$result" | jf missing)" = 0 ] && [ "$(echo "$result" | jf on_node)" = "$acked" ]; then
    ok "all $acked client-acknowledged keys are present on the learner"
  else
    bad "expected all $acked acknowledged writes in the learner's own copy: $result"
  fi
  echo "  client: $(J e05 acked) writes acknowledged, errors: $(J e05 errors); longest gap $(J e05 max_gap_ms) ms; last acknowledgement $(J e05 last_ack_at_s) s into the load"
  if [ "$(J e05 errors)" = 0 ]; then ok "the lead refused no write during the cut"; else
    bad "$(J e05 errors) writes failed: $(J e05 first_error) (first $(J e05 first_error_at_s) s into the load)"
    echo "  the lead's log, warnings and errors of the last minute by kind: $($CT logs --since 60s ${RIG}-a 2>&1 | grep '"level":"\(warn\|error\)"' | grep -o '"msg":"[^"]*"' | sort | uniq -c | sort -rn | head -8 | tr '\n' ' ' | cut -c1-700)"
    echo "  slow requests it logged: $($CT logs --since 60s ${RIG}-a 2>&1 | grep 'apply request took too long\|slow fdatasync\|waiting for ReadIndex' | grep -o '"took":"[^"]*"' | tr '\n' ' ' | cut -c1-300)"
  fi
  check "verify says IDENTICAL" Ea verify --wait 20
}

# For these disposable containers only. Inspect the former lead outside
# the database network before exercising the two operator commands.
recover_node() {
  local candidate=$1 old=$2 plan code rc
  shift 2
  case "$(state "$old")" in
    stopped|exited) ;;
    *) echo "the old lead is not stopped"; return 1 ;;
  esac
  plan=$("$candidate" promote --plan "$@") || return 1
  code=$(echo "$plan" | sed -n 's/^Confirmation code: //p')
  [ -n "$code" ] || return 1
  "$candidate" promote --confirm "$code" --peer-fenced "test-$RIG" --accept-data-loss "$@"
  rc=$?
  return "$rc"
}

e06() { echo "== e06 the lead is gone: promote the follow"
  local out rc t0 t pr r0 r1 lease cid0 i
  echo "  -- promote from a snapshot of the running learner (the usual case)"
  kill_run "lead killed under load" 0 || return
  r0=$(rev b); cid0=$(sf b header.cluster_id)
  Eb promote > "$WORK/promote.out" 2>&1; rc=$?
  [ $rc = 1 ] && [ "$(role b)" = follow ] && ok "promote without --accept-data-loss explains the loss and changes nothing" || bad "promote without the option (rc=$rc)"
  sed -n '1,8p' "$WORK/promote.out" | ind
  t0=$(ms); out=$(recover_node Eb a 2>&1); rc=$?; t=$(( $(ms) - t0 )); echo "$out" | sed -n '/^PROMOTED/,$p' | ind
  [ $rc = 0 ] && [ "$(role b)" = lead ] && [ "$(q b put after-promote 1 | line)" = OK ] && ok "confirmed recovery: the follow is a lead and accepts writes, $t ms after the command was started" || bad "promote (rc=$rc)"
  r1=$(rev b)
  echo "  revision before $r0, after $r1; cluster ID before $cid0, after $(sf b header.cluster_id)"
  pr=$($P present b w: "$WORK/kill.ack") || { bad "failed to read receipts after promotion"; return 1; }
  [ "$(echo "$pr" | jf missing)" = "$LOST" ] && ok "the promoted node holds exactly what the follow had: $(echo "$pr" | jf acked) acknowledged, $LOST missing" || bad "after promote: $pr (the follow was missing $LOST)"
  out=$($P watch b w: --rev "$r0" --seconds 2); echo "  a client that reopens its watch at the old revision $r0: $(echo "$out" | jf messages)"
  out=$($P watch b w: --seconds 2); echo "  a client that opens a new watch without a revision: $(echo "$out" | jf messages)"
  t0=$(ms); out=$($P try b get --serializable --token-file "$WORK/token" --key "$K_GEN" --timeout 8); echo "  a client that still holds its token from the old lead, with 8 s of patience: $out [after $(( $(ms) - t0 )) ms]"
  out=$($P try b get --serializable --token-file "$WORK/token" --key "$K_GEN" --timeout 8); echo "  the same request again: $out (raft index of the new cluster: $(sf b raftIndex))"
  out=$($P try b login); case "$out" in 200*) ok "users and passwords came along: a password login works on the promoted node";; *) bad "login after promote: $out";; esac
  out=$(Eb status); rc=$?; [ $rc = 1 ] && ok "status says DEGRADED: a lead without a follow" || bad "status after promote (rc=$rc)"

  echo "  -- leases, a token from before, and promote with --bump-revision 0"
  fresh || return
  $P try a login --token-file "$WORK/token2" >/dev/null
  lease=$(q a lease grant 120 | sed -n 's/^lease \([0-9a-f]*\) granted.*/\1/p'); q a put --lease="$lease" leased 1 >/dev/null
  $P fill a 1000 base: >/dev/null; same_index 10; sleep 20
  echo "  a lease of 120 s with one key, 20 s old on the lead: $(q a lease timetolive "$lease" --keys | line)"
  r0=$(rev b); $CT kill -s KILL ${RIG}-a >/dev/null; sleep 1
  out=$(recover_node Eb a --bump-revision 0 2>&1); rc=$?
  [ $rc = 0 ] && ok "promote --bump-revision 0: $(echo "$out" | sed -n 's/^\(PROMOTED in [0-9]* ms\).*/\1/p'); revision $r0 before, $(rev b) after (it goes on where the follow was)" || bad "promote --bump-revision 0 (rc=$rc): $out"
  out=$(q b lease timetolive "$lease" --keys | line); echo "  the lease on the promoted node: $out"
  case "$out" in *"remaining(1"[0-2][0-9]s*) ok "the lease and its key came along; its time to live started again at the full 120 s";; *) echo "  note  lease after promote: $out";; esac
  out=$(q b lease keep-alive --once "$lease" | line); echo "  keep-alive with the old lease ID: $out"
  out=$($P try b get --serializable --token-file "$WORK/token2" --key "$K_GEN" --timeout 4); echo "  a token issued by the old lead (the number after the dot in a simple token: $(sed 's/.*\.//' "$WORK/token2")), used on the promoted node at raft index $(sf b raftIndex): $out"
  $P puts b 40 x: >/dev/null
  out=$($P try b get --serializable --token-file "$WORK/token2" --key "$K_GEN" --timeout 4); echo "  the same token after 40 more writes there (raft index $(sf b raftIndex)): $out"
  out=$($P watch b base: --rev "$((r0 - 5))" --seconds 2); echo "  a watch reopened 5 revisions back, without the bump: $(echo "$out" | jf messages)"

  echo "  -- the follow was restarted after the lead died, so it serves nothing: promote from its database file"
  fresh || return
  $P fill a 5000 base: >/dev/null; same_index 10; r0=$(rev b)
  $CT kill -s KILL ${RIG}-a >/dev/null
  $CT stop -t 10 ${RIG}-b >/dev/null
  start_learner || return
  sleep 3
  if Eb promote --plan >"$WORK/restart.log" 2>&1; then
    bad "restarted learner accepted a live recovery plan"
    return 1
  fi
  Eb down >/dev/null || { bad "stop learner before file recovery"; return 1; }
  t0=$(ms); out=$(recover_node Eb a --from-db 2>&1); rc=$?; t=$(( $(ms) - t0 ))
  echo "$out" | grep -E 'does not answer|database file|^PROMOTED|keys as of' | ind
  [ $rc = 0 ] && [ "$(role b)" = lead ] && ok "promote worked from the stopped learner's database file in $t ms" || bad "promote from the database file (rc=$rc): $out"
  out=$($P until b 5 5000 base:) && ok "all 5000 keys are there (revision $r0 before, $(rev b) after)" || bad "keys after promote from the database file"
}

e07() { echo "== e07 the old lead comes back after a promote: guard, rejoin, and what it alone held"
  local out rc t0 t n
  kill_run "lead killed under load" 0 || return
  recover_node Eb a >/dev/null || { bad "promote"; return; }
  q b put after-promote 1 >/dev/null
  out=$(Ea up 2>&1); rc=$?; echo "$out" | ind
  [ $rc = 1 ] && [ "$(state a)" != running ] && ok "\`up\` on the old lead is refused by the guard: the peer leads a newer generation" || bad "up on the old lead (rc=$rc, container $(state a))"
  out=$(Ea rejoin 2>&1); rc=$?
  [ $rc = 1 ] && [ "$(state a)" != running ] && ok "rejoin without --yes shows what would happen and changes nothing" || bad "rejoin without --yes (rc=$rc)"
  t0=$(ms); out=$(Ea rejoin --yes 2>&1); rc=$?; t=$(( $(ms) - t0 )); echo "$out" | sed -n '/^REJOINED/,$p' | ind
  [ $rc = 0 ] && [ "$(role a)" = follow ] && ok "rejoin --yes: the old lead follows the new one, $t ms for the command" || bad "rejoin (rc=$rc): $out"
  echo "  where the time of that join went, from the joining node's own log (time of day, message):"
  $CT logs ${RIG}-a 2>&1 | python3 -c '
import json, sys
want = ("starting an etcd server", "receiving database snapshot", "applied snapshot", "failed to publish local member", "published local member", "ready to serve client requests")
for line in sys.stdin:
    try:
        j = json.loads(line)
    except ValueError:
        continue
    m = j.get("msg", "")
    if any(m.startswith(w) for w in want):
        print("  | %s %s%s" % (j["ts"][11:23], m, " (" + j["error"] + ")" if "error" in j else ""))'
  check "status says HEALTHY" Ea status
  check "verify says IDENTICAL" Ea verify --wait 20
  out=$(Ea status | grep 'old data directories'); echo "  $out"
  out=$(Ea salvage --limit 3 2>&1); rc=$?; echo "$out" | ind
  n=$(echo "$out" | sed -n 's/^[^:]*: \([0-9]*\) keys were written after revision.*/\1/p')
  # one more than the client counted is possible: a write the lead applied but could not acknowledge before it died
  [ $rc = 0 ] && { [ "$n" = "$LOST" ] || [ "$n" = "$((LOST + 1))" ]; } && ok "salvage starts the old directory without a network and finds what never reached the follow: $n keys (the client counted $LOST acknowledged writes as missing)" || bad "salvage found $n keys, the client lost $LOST (rc=$rc)"
  check "the pair is still HEALTHY after salvage" Ea status
}

e08() { echo "== e08 split brain: block a blind promotion, then simulate a false fencing statement"
  local out rc t0
  fresh || return
  $P fill a 1000 base: >/dev/null; same_index 10
  linkcut || { abandon; return; }; sleep 1
  out=$(Eb promote --accept-data-loss 2>&1); rc=$?
  if [ "$rc" = 1 ] && [ "$(role b)" = follow ]; then
    ok "a cut and loss acceptance alone cannot promote"
  else
    bad "unsafe promotion during the cut: $out"
    return 1
  fi
  if Eb promote --force --accept-data-loss >"$WORK/force.log" 2>&1; then
    bad "legacy --force bypassed the operator decision"
    return 1
  fi
  $CT kill -s KILL "$RIG-a" >/dev/null || { bad "fence A"; return 1; }
  out=$(recover_node Eb a 2>&1) || { bad "confirmed recovery: $out"; return 1; }
  blocked_start a || return
  # Destructive negative control on this disposable pair only. Pause the peer so
  # its separately published TLS port cannot contradict the false declaration.
  $CT pause "$RIG-b" >/dev/null || { bad "pause B"; return 1; }
  out=$(Ea up --when-peer-unreachable start --peer-fenced "false-$RIG" 2>&1); rc=$?
  $CT unpause "$RIG-b" >/dev/null || { bad "unpause B"; return 1; }
  [ "$rc" = 0 ] || { bad "negative control failed to start A: $out"; return 1; }
  sleep 3
  q a put only-a 1 >/dev/null; q a put both from-a >/dev/null; q a del base:0000007 >/dev/null
  q b put only-b 1 >/dev/null; q b put both from-b >/dev/null
  [ "$(role a)" = lead ] && [ "$(role b)" = lead ] && ok "both nodes are leads and both accepted writes" || bad "roles: A=$(role a), B=$(role b)"
  linkheal; sleep 8
  echo "  8 s after the link came back: containers A=$(state a) B=$(state b); neither joined the other"
  echo "  A's log since then: $($CT logs --since 9s ${RIG}-a 2>&1 | grep -c 'cluster ID mismatch') lines with \"cluster ID mismatch\", for example: $($CT logs --since 9s ${RIG}-a 2>&1 | grep 'cluster ID mismatch' | grep -o '"msg":"[^"]*"' | sort | uniq -c | sort -rn | head -1)"
  echo "  B's log since then: $($CT logs --since 9s ${RIG}-b 2>&1 | grep -c 'cluster ID mismatch') such lines; panics on either: $($CT logs ${RIG}-a 2>&1 | grep -c '^panic')/$($CT logs ${RIG}-b 2>&1 | grep -c '^panic')"
  out=$(Ea status); rc=$?; echo "$out" | ind
  [ $rc = 1 ] && case "$out" in *"TWO CLUSTERS"*) ok "status says TWO CLUSTERS";; *) bad "status: no TWO CLUSTERS line";; esac || bad "status (rc=$rc)"
  local degraded check_rc
  degraded=$(Ea check --json); check_rc=$?
  if [ "$check_rc" = 1 ] && echo "$degraded" | python3 -c '
import json, sys
r = json.load(sys.stdin)
sys.exit(0 if not r["healthy"] and "cluster_mismatch" in r["reasons"] else 1)'; then
    ok "check reports cluster_mismatch"
  else bad "expected cluster_mismatch: $degraded (rc=$check_rc)"; fi
  out=$(Ea verify); rc=$?; echo "$out" | ind
  [ $rc = 1 ] && case "$out" in *"only here: only-a"*) ok "verify lists what differs between the two clusters";; *) bad "verify: $out";; esac || bad "verify (rc=$rc)"
  out=$(Ea up 2>&1); echo "  \`up\` on A now: $(echo "$out" | head -1 | cut -c1-200)"
  out=$(Ea rejoin --yes 2>&1); rc=$?; echo "$out" | sed -n '/^REJOINED/,$p' | ind
  [ $rc = 0 ] && ok "rejoin --yes on A: A gives up its side" || bad "rejoin (rc=$rc): $out"
  check "verify says IDENTICAL" Ea verify --wait 20
  [ "$(q a get --consistency=s --print-value-only both | line)" = from-b ] && ok "the pair has B's version of the key both wrote" || bad "key both: $(q a get --consistency=s both | line)"
  out=$(Ea salvage 2>&1); echo "$out" | ind
  case "$out" in *"only-a = 1"*"both = from-a"*|*"both = from-a"*"only-a = 1"*) ok "salvage lists A's two writes from its old directory; the key A deleted is not listed (deletions are not)";; *) bad "salvage: $out";; esac
}

e09() { echo "== e09 guard: a node restarts without anybody looking"
  local out rc t0 t
  echo "  -- a lead that never had a follow"
  rig_down; mkdir -p "$WORK"; rig_nets || return
  [ -s "$WORK/secret" ] || $E secret --host "$IP_A" --host "$IP_B" --out "$WORK/secret" >/dev/null
  node_up a lead >/dev/null 2>&1 || { bad "lead up"; return; }
  $CT stop -t 10 ${RIG}-a >/dev/null
  out=$(Ea up 2>&1); rc=$?
  [ "$rc" = 1 ] && ok "even the first restart of an isolated lead is blocked" || bad "unconfirmed restart"
  Ea up --when-peer-unreachable start --peer-fenced "test-$RIG" >/dev/null && ok "explicit isolated start" || bad "isolated start"
  $CT stop -t 10 "$RIG-a" >/dev/null
  Ea guard >/dev/null 2>&1; [ $? = 1 ] && ok "the exception does not survive an isolated start" || bad "persistent override"
  echo "  -- the lead restarts, the follow is running"
  fresh || return
  $CT stop -t 10 ${RIG}-a >/dev/null
  t0=$(ms); out=$(Ea up 2>&1); rc=$?; t=$(( $(ms) - t0 ))
  [ $rc = 0 ] && ok "it may start ($t ms): $(echo "$out" | head -1 | cut -c1-160)" || bad "lead restart (rc=$rc): $out"
  wait_healthy; check "status says HEALTHY afterwards" Ea status
  echo "  -- both servers were off (power loss)"
  $CT stop -t 10 ${RIG}-a ${RIG}-b >/dev/null
  out=$(Ea up 2>&1); rc=$?
  [ $rc = 1 ] && [ "$(state a)" != running ] && ok "the lead first, the follow still off: refused. $(echo "$out" | head -1 | cut -c1-230)" || bad "lead with the peer off (rc=$rc): $out"
  out=$(Eb up --wait 5 2>&1); rc=$?
  [ "$(state b)" = running ] && ok "the follow may always start (alone it accepts no write); its etcd serves nothing yet (exit $rc): $(echo "$out" | head -1 | cut -c1-200)" || bad "follow start with the lead off (rc=$rc): $out"
  t0=$(ms); out=$(Ea up 2>&1); rc=$?; t=$(( $(ms) - t0 ))
  [ $rc = 0 ] && ok "the lead again, now that the follow's container runs ($t ms): $(echo "$out" | head -1 | cut -c1-330)" || bad "lead after the follow started (rc=$rc): $out"
  wait_healthy && ok "the pair is HEALTHY again without anybody deciding anything" || bad "pair after both restarted"
  $CT stop -t 10 ${RIG}-a ${RIG}-b >/dev/null
  ( sleep 6; Eb up --wait 1 >/dev/null 2>&1 ) &
  t0=$(ms); out=$(Ea up --wait-peer 60 2>&1); rc=$?; t=$(( $(ms) - t0 )); wait
  [ $rc = 0 ] && ok "\`up --wait-peer 60\` on the lead, the follow's container started 6 s later: the lead was up after $t ms" || bad "up --wait-peer (rc=$rc): $out"
  echo "  -- the old lead comes back after the follow was promoted"
  wait_healthy; $CT kill -s KILL ${RIG}-a >/dev/null; sleep 1
  recover_node Eb a >/dev/null || { bad "promote"; return; }
  out=$(Ea guard 2>&1); rc=$?
  [ $rc = 1 ] && ok "guard, the new lead reachable: $(echo "$out" | cut -c1-200)" || bad "guard with a promoted peer (rc=$rc): $out"
  $CT pause ${RIG}-b >/dev/null
  out=$(Ea guard 2>&1); rc=$?
  [ $rc = 1 ] && ok "guard, the new lead unreachable (its container is paused): $(echo "$out" | cut -c1-200)" || bad "guard with an unreachable peer (rc=$rc): $out"
  out=$(Ea guard --when-peer-unreachable start 2>&1); rc=$?
  [ "$rc" != 0 ] && ok "guard never authorizes a persistent exception" || bad "guard bypass"
  $CT unpause ${RIG}-b >/dev/null
  blocked_start a || return
  out=$(Ea up 2>&1); rc=$?
  if [ "$rc" = 1 ] && [ "$(state a)" != running ] && [ "$(q b put x 1 | line)" = OK ]; then
    ok "up also refuses the old lead and the promoted member still accepts writes"
  else
    bad "old lead restart (rc=$rc): $out"
  fi
  echo "  -- a lead whose data volume was emptied"
  fresh || return
  $P fill a 1000 base: >/dev/null; same_index 10
  if ! Ea down >/dev/null || ! reset_test_data a; then bad "could not empty the test lead"; return; fi
  out=$(Ea up 2>&1); rc=$?
  [ $rc = 1 ] && ok "etcd refuses to start on the empty directory instead of creating a new, empty cluster: $(echo "$out" | grep -o '"msg":"[^"]*","error":"[^"]*"' | tail -1 | cut -c1-200)" || bad "lead on an emptied volume (rc=$rc): $out"
  out=$(q b get --consistency=s --prefix base: --keys-only --limit 1 -w json | line | jf count); [ "$out" = 1000 ] && ok "the follow still has its 1000 keys" || bad "follow after the lead's volume was emptied: $out"
}

e10() { echo "== e10 planned switch (always run on the node that takes over)"
  local out rc c i t0 f l t
  fresh || return
  $P fill a 2000 base: >/dev/null; same_index 10; sleep 5
  out=$(Ea switch 2>&1); rc=$?
  [ $rc = 1 ] && [ "$(role a)" = lead ] && ok "switch on the lead is refused and changes nothing: $(echo "$out" | head -1 | cut -c1-160)" || bad "switch on the lead (rc=$rc): $out"
  $P load --node a --follow --seconds 10 --prefix w1: --timeout 2 --out "$WORK/e10a.ack" > "$WORK/e10a.json" &
  sleep 3; out=$(Eb switch); rc=$?; wait
  echo "$out" | ind
  [ $rc = 0 ] && [ "$(role b)" = lead ] && ok "switch on the follow under load: B leads" || bad "switch on the follow (rc=$rc, A=$(role a), B=$(role b))"
  echo "  client (it retries a refused write on the other node): $(J e10a acked) writes acknowledged, $(J e10a errors) refused: \"$(J e10a first_error)\"; longest gap between two acknowledgements $(J e10a max_gap_ms) ms (normally $(J e10a median_gap_ms) ms)"
  out=$($P present b w1: "$WORK/e10a.ack") || { bad "failed to check the new lead"; return 1; }
  if [ "$(echo "$out" | jf acked)" = "$(J e10a acked)" ] && [ "$(echo "$out" | jf missing)" = 0 ]; then
    ok "all $(echo "$out" | jf acked) acknowledged writes are on the new lead"
  else bad "missing or incomplete receipts on the new lead: $out"; fi
  for i in $(seq 50); do [ "$(state a)" != running ] && break; sleep 0.2; done
  [ "$(state a)" != running ] && ok "the old lead was removed and its etcd stopped by itself (container: $(state a)): $($CT logs ${RIG}-a 2>&1 | grep -o '"msg":"[^"]*removed[^"]*"' | tail -1 | cut -c1-150)" || bad "the old lead's container is still $(state a)"
  out=$(Eb status); rc=$?; [ $rc = 1 ] && ok "status on the new lead says DEGRADED until the other node rejoins" || bad "status (rc=$rc)"
  out=$(Ea up 2>&1); rc=$?; [ $rc = 1 ] && [ "$(state a)" != running ] && ok "\`up\` on the old lead is refused: $(echo "$out" | head -1 | cut -c1-220)" || bad "up on the removed node (rc=$rc): $out"
  blocked_start a || return
  t0=$(ms); out=$(Ea rejoin --yes 2>&1); rc=$?; echo "$out" | sed -n '/^REJOINED/p' | ind
  [ $rc = 0 ] && [ "$(role a)" = follow ] && ok "rejoin --yes on the old lead brings it back as the follow ($(( $(ms) - t0 )) ms for the command)" || bad "rejoin after switch (rc=$rc): $out"
  check "verify says IDENTICAL" Ea verify --wait 20
  echo "  -- switch back straight after that join (etcd calls the cluster unhealthy for the first seconds), under load"
  $P load --node b --follow --seconds 10 --prefix w2: --timeout 2 --out "$WORK/e10b.ack" > "$WORK/e10b.json" &
  sleep 1; out=$(Ea switch); rc=$?; wait
  echo "$out" | head -1 | ind
  [ $rc = 0 ] && [ "$(role a)" = lead ] && ok "switch on A: A leads again" || bad "switch back (rc=$rc, A=$(role a))"
  echo "  client: $(J e10b acked) acknowledged, $(J e10b errors) refused; longest gap $(J e10b max_gap_ms) ms"
  out=$($P present a w2: "$WORK/e10b.ack") || { bad "failed to check the new lead"; return 1; }
  if [ "$(echo "$out" | jf acked)" = "$(J e10b acked)" ] && [ "$(echo "$out" | jf missing)" = 0 ]; then
    ok "all $(echo "$out" | jf acked) acknowledged writes are on the new lead"
  else bad "missing or incomplete receipts on the new lead: $out"; fi
  Eb rejoin --yes >/dev/null 2>&1 || bad "rejoin of B"
  check "verify says IDENTICAL" Ea verify --wait 20
  echo "  -- four more round trips' worth, no client writing: the follow switches, the old lead rejoins, 6 s later the other way"
  c=; f=b; l=a
  for i in 1 2 3 4; do
    sleep 6
    if [ "$f" = b ]; then out=$(Eb switch 2>&1); else out=$(Ea switch 2>&1); fi
    rc=$?
    if [ "$rc" != 0 ]; then
      bad "switch $i to $f stopped (rc=$rc): $out"
      Ea status 2>&1 | ind
      return
    fi
    c="$c $(echo "$out" | sed -n 's/^switched in \([0-9]*\) ms.*two voting members for \([0-9]*\) ms.*/\1(\2)/p')"
    if [ "$l" = b ]; then out=$(Eb rejoin --yes 2>&1); else out=$(Ea rejoin --yes 2>&1); fi
    rc=$?
    if [ "$rc" != 0 ]; then
      bad "rejoin $i of $l stopped (rc=$rc): $out"
      Ea status 2>&1 | ind
      return
    fi
    t=$f; f=$l; l=$t
  done
  echo "  time from the command until the old lead was removed, and in brackets how long there were two voting members (ms):$c"
  wait_healthy; check "the pair is HEALTHY after six switches" Ea status
  out="A=$(role a) B=$(role b)"
  $CT stop -t 10 ${RIG}-b >/dev/null && Eb up >/dev/null && wait_healthy || { bad "restart B"; return; }
  $CT stop -t 10 ${RIG}-a >/dev/null && Ea up >/dev/null && wait_healthy || { bad "restart A"; return; }
  [ "A=$(role a) B=$(role b)" = "$out" ] && ok "both members restarted through up: the roles are as they were ($out)" || bad "roles after a restart: A=$(role a) B=$(role b), before $out"
  echo "  -- switch when the two nodes cannot see each other"
  linkcut || { abandon; return; }; sleep 1
  if [ "$(role a)" = follow ]; then out=$(Ea switch --timeout 3 2>&1); rc=$?; else out=$(Eb switch --timeout 3 2>&1); rc=$?; fi
  echo "$out" | head -2 | cut -c1-200 | ind
  [ $rc = 1 ] && ok "switch on the follow refuses and changes nothing" || bad "switch with the link cut (rc=$rc)"
  linkheal
}

e11() { echo "== e11 the learner is behind: etcd refuses to make it a voter"
  local out rc bid
  fresh || return
  bid=$(member_id a "$IP_B")
  linkcut || { abandon; return; }; $P puts a 3000 s: >/dev/null
  out=$(q a member promote "$bid" | line); echo "  member promote, the learner cut off and 3000 entries behind: $out"
  case "$out" in *"in sync with leader"*) ok "the refusal is the one the documentation gives";; *) echo "  note  another answer than the documented one";; esac
  linkheal; sleep 0.3
  out=$(q a member promote "$bid" | line); echo "  the same 0.3 s after the link came back: $out"
  $P puts a 300 t: >/dev/null &
  out=$(Eb switch 2>&1); rc=$?; wait
  echo "$out" | head -1 | ind
  [ $rc = 0 ] && [ "$(role b)" = lead ] && ok "switch on the follow, started while it was still catching up and the lead was taking writes: it waited and went through" || bad "switch after heal (rc=$rc): $out"
}

e12() { echo "== e12 the follow is away for a long time; the lead compacts and defragments meanwhile"
  local out rc t0 t r
  fresh || return
  $CT stop -t 10 ${RIG}-b >/dev/null
  t=$($P puts a 12000 s:); r=$(rev a)
  echo "  12000 single writes on the lead while the follow was down took $t ms; revision $r"
  out=$(q a compaction "$r" | line); echo "  compaction: $out"
  out=$(q a defrag | line); echo "  defrag: $out"
  t0=$(ms); out=$(Eb up 2>&1); rc=$?
  same_index 60; t=$(( $(ms) - t0 ))
  [ $rc = 0 ] && ok "the follow was started and at the lead's raft index $t ms later" || bad "follow restart (rc=$rc): $out"
  echo "  the lead sent a database snapshot: $(logcount a 60s 'sent database snapshot') times; the follow's log says: $($CT logs --since 60s ${RIG}-b 2>&1 | grep -o '"msg":"[^"]*snapshot[^"]*"' | sort | uniq -c | tr '\n' ' ' | cut -c1-300)"
  check "verify says IDENTICAL" Ea verify --wait 20
  out=$(Ea verify --hash); rc=$?; echo "  verify --hash right after the compaction (exit $rc): $out"
  Ea status >/dev/null
  out=$(Ea verify --hash); rc=$?; [ $rc = 0 ] && ok "verify --hash after one more write (the marker of \`status\`): $out" || bad "verify --hash: $out"
}

e14() { echo "== e14 (control) two independent clusters and etcdctl make-mirror instead of a learner"
  local out rc lease pid i r
  rig_down; mkdir -p "$WORK"; rig_nets || return
  [ -s "$WORK/secret" ] || $E secret --host "$IP_A" --host "$IP_B" --out "$WORK/secret" >/dev/null
  node_up a lead >/dev/null 2>&1 && node_up b lead >/dev/null 2>&1 || { bad "two leads"; return; }
  # Stop only the mirror client. B is deliberately an independent cluster.
  mirror() {
    local mode=ro
    if [ "$CT" = podman ] && [ "$(uname -s)" = Linux ]; then mode=ro,z; fi
    $CT run --rm --name "$RIG-m" --network "container:$RIG-b" -v "$WORK/conf-b/mount:/etc/etcdduet:$mode" \
      -e "ETCDCTL_ENDPOINTS=https://$IP_A:2379" -e ETCDCTL_CACERT=/etc/etcdduet/ca.crt \
      -e ETCDCTL_CERT=/etc/etcdduet/root.crt -e ETCDCTL_KEY=/etc/etcdduet/root.key \
      "$IMG" etcdctl make-mirror --dest-cacert=/etc/etcdduet/ca.crt --dest-cert=/etc/etcdduet/root.crt \
      --dest-key=/etc/etcdduet/root.key --dest-insecure-transport=false "https://127.0.0.1:2379" \
      >"$WORK/mirror.out" 2>&1 & pid=$!
  }
  kv() { qs "$1" get "$2" -w json | python3 -c 'import json, sys
k = (json.load(sys.stdin).get("kvs") or [{}])[0]
print("version %s, mod_revision %s, lease %s" % (k.get("version"), k.get("mod_revision"), k.get("lease", 0)) if k else "no such key")'; }
  q a put m/k1 v1 >/dev/null; q a put m/k1 v2 >/dev/null; q a put m/gone 1 >/dev/null
  lease=$(q a lease grant 600 | sed -n 's/^lease \([0-9a-f]*\) granted.*/\1/p'); q a put --lease="$lease" m/leader node-1 >/dev/null
  mirror; sleep 3
  echo "  m/k1 on the source: $(kv a m/k1); on the mirror: $(kv b m/k1)"
  echo "  m/leader (written with a lease) on the source: $(kv a m/leader); on the mirror: $(kv b m/leader)"
  case "$(kv b m/leader)" in *"lease 0") ok "a key that has a lease on the source (a leader key) arrives on the mirror without one: it will never expire there";; *) bad "lease on the mirror: $(kv b m/leader)";; esac
  echo "  -- the mirror client is away for a while"
  $CT stop -t 5 "$RIG-m" >/dev/null || { bad "stop mirror"; return; }
  wait "$pid" 2>/dev/null
  for i in $(seq 50); do q b --command-timeout=1s get x >/dev/null 2>&1 && break; sleep 0.2; done
  q a del m/gone >/dev/null; q a put m/k2 v >/dev/null
  mirror; sleep 3
  [ "$(q b get --print-value-only m/k2 | line)" = v ] && [ "$(q b get --print-value-only m/gone | line)" = 1 ] && ok "started again it copies what exists, but the key deleted on the source in the meantime stays on the mirror" || bad "mirror after a pause: k2=$(q b get --print-value-only m/k2 | line) gone=$(q b get --print-value-only m/gone | line)"
  echo "  -- the link is cut for 20 s; the source takes 5 writes and compacts; the link comes back"
  linkcut || { kill $pid 2>/dev/null; abandon; return; }; sleep 1; for i in 1 2 3 4 5; do q a put m/during-cut-$i v >/dev/null; done
  r=$(rev a); q a compaction "$r" >/dev/null; sleep 19
  linkheal; sleep 10; q a put m/after-heal v >/dev/null; sleep 3
  if kill -0 $pid 2>/dev/null; then out="still running"; else wait $pid; out="ended with exit $?"; fi
  echo "  the make-mirror process: $out; what it printed last: $(grep -v '^{"level":"info"' "$WORK/mirror.out" | tail -1 | cut -c1-260)"
  echo "  on the mirror: m/during-cut-1 = '$(q b get --print-value-only m/during-cut-1 | line)', m/after-heal = '$(q b get --print-value-only m/after-heal | line)'"
  $CT stop -t 5 "$RIG-m" >/dev/null 2>&1
  wait "$pid" 2>/dev/null
  unset -f mirror kv
}

e15() { local n=${E15_KEYS:-100000}
  echo "== e15 verify and backup with $n keys"
  local out rc t0 t i
  fresh || return
  t=$($P fill a "$n" k: --value-size 100); $P until b 300 "$n" k: >/dev/null; same_index 30
  echo "  $n keys with 100-byte values written on the lead in $t ms; database $(sf a dbSize) bytes on the lead, $(sf b dbSize) on the follow"
  for i in 1 2 3; do t0=$(ms); out=$(Ea verify); rc=$?; t=$(( $(ms) - t0 )); [ $rc = 0 ] && ok "verify, run $i: $out [$t ms]" || bad "verify: $out"; done
  t0=$(ms); out=$(Ea verify --keys-only); rc=$?; [ $rc = 0 ] && ok "verify --keys-only: $out [$(( $(ms) - t0 )) ms]" || bad "verify --keys-only: $out"
  t0=$(ms); out=$(Eb verify --hash); rc=$?; [ $rc = 0 ] && ok "verify --hash (run on the follow): $out [$(( $(ms) - t0 )) ms]" || bad "verify --hash: $out"
  t0=$(ms); out=$(Ea verify --page 20000); rc=$?; [ $rc = 0 ] && ok "verify --page 20000: $out [$(( $(ms) - t0 )) ms]" || bad "verify --page 20000: $out"
  $P load --node a --seconds 6 --prefix w: --out "$WORK/e15.ack" > "$WORK/e15.json" &
  sleep 1; out=$(Ea verify); rc=$?; wait
  [ $rc = 0 ] && ok "verify while a client writes $(J e15 acked_per_s) keys/s: $out" || bad "verify under load: $out"
  t0=$(ms); out=$(Ea backup --to "$WORK/e15-backup.db"); rc=$?; [ $rc = 0 ] && ok "$(echo "$out" | head -1 | sed "s|$WORK|.work|g") [$(( $(ms) - t0 )) ms]" || bad "backup: $out"
  rm -f "$WORK/e15-backup.db"
  echo "  memory of the two containers, as the runtime reports it: $($CT stats --no-stream --format '{{.Name}} {{.MemUsage}}' ${RIG}-a ${RIG}-b 2>/dev/null | tr '\n' ';')"
}

e16() { echo "== e16 TLS and authentication: what is refused, and where the secrets are"
  local out rc pw f bad_files before o
  fresh || return
  out=$($P try a get --cert none --key x); echo "  a client without a certificate: $out"
  case "$out" in 200*) bad "a client without a certificate was let in";; *) ok "refused in the TLS handshake";; esac
  out=$($P try a get --key x); case "$out" in *"permission denied"*|*"user name is empty"*|40[13]*) ok "the application certificate alone, without a login: $out";; *) bad "certificate without login: $out";; esac
  out=$($P try a login --password wrong-password); case "$out" in 200*) bad "wrong password accepted";; *) ok "a wrong password: $out";; esac
  out=$($P try a put --token-from a --key app/x); case "$out" in 200*) ok "certificate and root's password: $out";; *) bad "login and put: $out";; esac
  echo "  -- the peer port (2380)"
  out=$($P peerport b node); case "$out" in 200*) ok "the node certificate is let in, also from an address that is not in the certificate (this host, through the runtime's port forwarding): $out";; *) bad "node certificate on the peer port: $out";; esac
  out=$($P peerport b client); case "$out" in 200*) bad "the application certificate was let in on the peer port";; *) ok "the application certificate is refused there: $out";; esac
  out=$($P peerport b root); case "$out" in 200*) bad "the root client certificate was let in on the peer port";; *) ok "and so is root's client certificate: $out";; esac
  echo "  the follow's log about it: $($CT logs --since 10s ${RIG}-b 2>&1 | grep 'rejected connection on peer endpoint' | grep -o '"error":"[^"]*"' | sort | uniq -c | tr '\n' ' ')"
  echo "  -- an application user that may only touch app/ (its password goes to etcdctl on standard input)"
  ( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(24))' > "$WORK/app.pw" )
  out=$(Ea ctl -- user add app --interactive=false < "$WORK/app.pw" 2>&1 | line); echo "  etcdduet ctl -- user add app --interactive=false < FILE: $out"
  q a role add app-rw >/dev/null; q a role grant-permission --prefix=true app-rw readwrite app/ >/dev/null; q a user grant-role app app-rw >/dev/null
  out=$($P try a put --user app --password-file "$WORK/app.pw" --key app/y); case "$out" in 200*) ok "user app writes under app/: $out";; *) bad "app user: $out";; esac
  out=$($P try a put --user app --password-file "$WORK/app.pw" --key other/y); case "$out" in *"permission denied"*) ok "and nowhere else: $out";; *) bad "app user outside its prefix: $out";; esac
  out=$($P try a get --user app --password-file "$WORK/app.pw" --key "$K_GEN"); case "$out" in *"permission denied"*) ok "it cannot read the tool's own keys: $out";; *) bad "app user reads the tool's keys: $out";; esac
  rm -f "$WORK/app.pw"
  mkdir -p "$WORK/other"; rm -f "$WORK/other/secret"; $E secret --host "$IP_A" --host "$IP_B" --out "$WORK/other/secret" >/dev/null
  python3 - "$WORK/other" <<'PY'
import json, os, sys
d = sys.argv[1]
b = json.load(open(os.path.join(d, "secret")))
os.makedirs(os.path.join(d, "mount"), exist_ok=True)
for n, text in b["tls"].items():
    with open(os.open(os.path.join(d, "mount", n), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(text)
PY
  out=$(ETCDDUET_TEST_PORT_A=$PA $P try a get --cert root --conf "$WORK/other" --key x); echo "  a root certificate from another \`etcdduet secret\` (another CA): $out"
  case "$out" in 200*) bad "a foreign certificate was let in";; *) ok "refused";; esac
  echo "  -- a follow that was given another secret file"
  if ! $CT rm -f "${RIG}-b" >/dev/null || ! reset_test_data b || ! rm -rf "$WORK/conf-b"; then
    bad "could not clear the test follow"; return
  fi
  before=$(q a member list | sort)
  read -ra o <<< "$(node_opts b | sed "s|$WORK/secret|$WORK/other/secret|")"
  out=$($E up --name ${RIG}-b --conf "$WORK/conf-b" --role follow "${o[@]}" 2>&1); rc=$?
  [ $rc != 0 ] && [ "$(q a member list | sort)" = "$before" ] && ok "it cannot join, and the lead's member list is unchanged: $(echo "$out" | tail -1 | cut -c1-200)" || bad "follow with a foreign secret (rc=$rc): $out"
  rm -rf "$WORK/conf-b" "$WORK/other"
  read -ra o <<< "$(node_opts b)"
  chmod 644 "$WORK/secret"; out=$($E up --name ${RIG}-b --conf "$WORK/conf-b" --role follow "${o[@]}" 2>&1); rc=$?; chmod 600 "$WORK/secret"
  [ $rc = 2 ] && ok "a secret file that others can read is not used: $(echo "$out" | cut -c1-140 | sed "s|$WORK|.work|g")" || bad "secret file mode 644 accepted (rc=$rc)"
  rm -rf "$WORK/conf-b"
  node_up b follow > "$WORK/up-b.out" 2>&1 || bad "follow with the right secret: $(cat "$WORK/up-b.out")"
  echo "  -- where the secrets are"
  bad_files=$(find "$WORK/conf-a" "$WORK/conf-b" "$WORK/secret" -type f ! -perm 600 | wc -l | tr -d ' ')
  [ "$bad_files" = 0 ] && ok "every file under the two config directories and the secret file has mode 0600 ($(find "$WORK/conf-a" "$WORK/conf-b" -type f | wc -l | tr -d ' ') files); the directories: $(python3 -c 'import os, sys; print(" ".join(oct(os.stat(p).st_mode & 0o777) for p in sys.argv[1:]))' "$WORK/conf-a" "$WORK/conf-a/mount")" || bad "$bad_files files are not 0600"
  pw=$(cat "$WORK/conf-a/root.pw")
  Ea status > "$WORK/leak.txt" 2>&1; Ea verify >> "$WORK/leak.txt" 2>&1; Ea backup >> "$WORK/leak.txt" 2>&1; node_up a lead --dry-run >> "$WORK/leak.txt" 2>&1
  $CT inspect ${RIG}-a ${RIG}-b >> "$WORK/leak.txt" 2>&1; $CT logs ${RIG}-a >> "$WORK/leak.txt" 2>&1; $CT logs ${RIG}-b >> "$WORK/leak.txt" 2>&1; cat "$WORK"/up-*.out >> "$WORK/leak.txt"
  if grep -q -F "$pw" "$WORK/leak.txt" || grep -q "PRIVATE KEY" "$WORK/leak.txt"; then bad "a secret shows up in command output, container settings or logs"; else ok "root's password and the private keys appear in no command output, not in \`$CT inspect\` (command line, environment) and not in the containers' logs ($(wc -l < "$WORK/leak.txt" | tr -d ' ') lines searched)"; fi
  rm -f "$WORK/leak.txt"
  out=$(Ea quadlet --dry-run); case "$out" in *"ExecStartPre="*" guard "*) ok "quadlet --dry-run prints a unit whose start runs the guard first (the unit itself was never started: no Podman here)";; *) bad "quadlet: $out";; esac
}

e19() { echo "== e19 bundle and load: the image and the tool as one file, for a server without a registry"
  local out rc id0 id1 t0 f=$WORK/etcdduet-bundle.tar
  rig_down; mkdir -p "$WORK"; rm -f "$f"
  local offline
  offline=$(sandbox_image) || { bad "cannot create test image tag"; return; }
  local IMG=$offline
  local -x ETCDDUET_IMAGE=$offline
  id0=$($CT image inspect -f '{{.Id}}' "$IMG")
  t0=$(ms); out=$($E bundle --out "$f"); rc=$?; echo "$out" | sed "s|$WORK|.work|g" | ind
  [ $rc = 0 ] && ok "bundle wrote $(python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$f") bytes in $(( $(ms) - t0 )) ms; it holds: $(tar -tf "$f" | tr '\n' ' ')" || { bad "bundle (rc=$rc)"; return; }
  python3 - "$f" "$f.bad" <<'PY'
import sys
data = bytearray(open(sys.argv[1], "rb").read())
data[len(data) // 2] ^= 0xff
open(sys.argv[2], "wb").write(data)
PY
  out=$($E load --in "$f.bad" 2>&1); rc=$?
  [ $rc = 1 ] && ok "a bundle with one byte changed is refused: $(echo "$out" | cut -c1-150 | sed "s|$WORK|.work|g")" || bad "damaged bundle (rc=$rc): $out"
  rm -f "$f.bad"
  $CT image rm "$IMG" >/dev/null 2>&1
  if $CT image inspect "$IMG" >/dev/null 2>&1; then bad "could not remove the test image tag"; return; fi
  mkdir -p "$WORK/bin"
  t0=$(ms); out=$($E load --in "$f" --install "$WORK/bin"); rc=$?; echo "$out" | sed "s|$WORK|.work|g" | ind
  id1=$($CT image inspect -f '{{.Id}}' "$IMG" 2>/dev/null)
  [ $rc = 0 ] && [ -n "$id0" ] && [ "$id0" = "$id1" ] && ok "the missing test image tag was restored from the bundle in $(( $(ms) - t0 )) ms (id before $(echo "$id0" | cut -c8-19), after $(echo "$id1" | cut -c8-19))" || bad "load (rc=$rc)"
  [ "$("$WORK/bin/etcdduet" --version)" = "$($E --version)" ] && ok "the etcdduet from the bundle runs: $("$WORK/bin/etcdduet" --version)" || bad "bundled tool"
  rm -rf "${WORK:?}/bin" "$f"
  fresh && ok "a pair starts from the loaded image" || bad "pair from the loaded image"
}

e20() { echo "== e20 the data in a directory of the host instead of a named volume"
  local out rc
  RIG_DATA=host fresh; rc=$?
  [ $rc = 0 ] || { rig_down; return; }
  $P fill a 2000 base: >/dev/null; same_index 10
  check "a pair on two host directories starts, and verify says IDENTICAL" Ea verify --wait 20
  echo "  what etcd made of the directory: $(ls "$WORK/data-a" | tr '\n' ' '); mode of gen-1 as the host sees it: $(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$WORK/data-a/gen-1")"
  out=$(Eb switch 2>&1); rc=$?; [ $rc = 0 ] && ok "switch: $(echo "$out" | grep '^switched' | cut -c1-120)" || bad "switch on host directories (rc=$rc): $out"
  out=$(Ea rejoin --yes 2>&1); rc=$?; [ $rc = 0 ] && ok "rejoin: $(echo "$out" | grep '^REJOINED' | cut -c1-120)" || bad "rejoin on host directories (rc=$rc): $out"
  $CT kill -s KILL ${RIG}-b >/dev/null; sleep 1
  out=$(recover_node Ea b 2>&1); rc=$?; [ $rc = 0 ] && ok "promote: $(echo "$out" | grep '^PROMOTED' | cut -c1-120)" || bad "promote on host directories (rc=$rc): $out"
  out=$(Eb rejoin --yes 2>&1); rc=$?; [ $rc = 0 ] && ok "rejoin: $(echo "$out" | grep '^REJOINED' | cut -c1-120)" || bad "rejoin on host directories (rc=$rc): $out"
  echo "  directories on the host afterwards: A: $(ls "$WORK/data-a" | tr '\n' ' ') B: $(ls "$WORK/data-b" | tr '\n' ' ')"
  out=$(Eb backup 2>&1); rc=$?; [ $rc = 0 ] && ok "$(echo "$out" | head -1 | sed "s|$WORK|.work|g")" || bad "backup (rc=$rc): $out"
  rig_down
  [ ! -e "$WORK/data-a" ] && [ ! -e "$WORK/data-b" ] && ok "the caller removed both host trees" || bad "host tree cleanup"
}

K_GEN=__etcdduet__/gen
main() {
e21() { echo "== e21 a new follow joins through a database snapshot while nobody writes"
  local out rc t0 t n i b k seen
  fresh || return
  t=$($P puts a 12000 s:); same_index 30
  echo "  12000 writes: the lead is at raft index $(sf a raftIndex). etcd takes a raft snapshot every 10000 entries and then drops the older entries from its log, so a member that joins now cannot be sent entries: it is sent the database."
  echo "  -- the join without the write that etcdduet gives the lead while a node joins (ETCDDUET_TEST_NO_NUDGE=1): up to 6 attempts, 6 s of patience each"
  echo "     (whether it happens depends on what the new member does first: announce itself, or receive the database)"
  k=0; seen=0
  while [ $k -lt 6 ] && [ $seen -lt 2 ]; do
    k=$(( k + 1 )); same_index 30
    t0=$(ms); out=$(ETCDDUET_TEST_NO_NUDGE=1 Eb rejoin --yes --fresh --wait 6 2>&1); rc=$?
    if [ $rc = 0 ]; then echo "  attempt $k: $(echo "$out" | sed -n 's/^REJOINED in \([0-9]* ms\).*caught up to revision [0-9]* \([0-9]* ms\).*/joined in \1, answering \2 after its container started/p')"; continue; fi
    seen=$(( seen + 1 )); sleep 4; t=$(( $(ms) - t0 ))
    n=$($CT logs ${RIG}-b 2>&1 | grep -c 'too many requests'); b=$($CT logs ${RIG}-b 2>&1 | wc -c | tr -d ' ')
    echo "  attempt $k: no answer. The new follow's log $t ms after the command started: $n lines 'failed to publish local member to cluster through raft ... etcdserver: too many requests', $b bytes in all; role as it answers: '$(role b)'"
    [ $seen = 1 ] && echo "  what it had logged before that: $($CT logs ${RIG}-b 2>&1 | grep -v 'too many requests' | grep -o '"msg":"[^"]*\(applied snapshot\|elected leader\|published local member\|ready to serve\)[^"]*"' | cut -c1-90 | tr '\n' ' ')"
    t0=$(ms); q a put e21/one-write "$k" >/dev/null
    for i in $(seq 100); do [ "$(role b)" = follow ] && break; sleep 0.1; done
    [ "$(role b)" = follow ] && ok "attempt $k: one write on the lead, and the follow answers $(( $(ms) - t0 )) ms later" || bad "attempt $k: the follow does not answer after a write on the lead"
  done
  [ $seen -gt 0 ] && ok "seen in $seen of $k joins: with nothing to commit on the lead, the new follow does not answer and fills its log" || echo "  note  not seen in $k joins this time"
  echo "  -- the same join the way etcdduet does it (a key under __etcdduet__/ is written on the lead once a second until the follow answers)"
  same_index 30
  out=$(Eb rejoin --yes --fresh 2>&1); rc=$?; echo "$out" | sed -n '/^REJOINED/p' | ind
  n=$($CT logs ${RIG}-b 2>&1 | grep -c 'too many requests')
  [ $rc = 0 ] && [ "$(role b)" = follow ] && ok "rejoin --fresh went through; lines with 'too many requests' in the follow's log: $n" || bad "rejoin on an idle pair (rc=$rc): $out"
  echo "  -- a follow returns after 12000 writes, with the nudge disabled and no new writes"
  $CT stop -t 10 ${RIG}-b >/dev/null; t=$($P puts a 12000 u:)
  blocked_start b && start_learner || return
  sleep 10
  n=$($CT logs --since 12s ${RIG}-b 2>&1 | grep -c 'too many requests')
  echo "  10 s after the start: the follow answers as '$(role b)'; lines with 'too many requests' in its log since then: $n"
  out=$(Eb settle 2>&1); rc=$?; echo "$out" | ind
  [ $rc = 0 ] && [ "$(role b)" = follow ] && ok "\`etcdduet settle\` (the unit runs it after every start) leaves the follow answering" || bad "settle (rc=$rc): $out"
  check "verify says IDENTICAL" Ea verify --wait 20
}

# peer_cert node|root: the certificate B shows on the peer port. A refuses root's there in both directions,
# while B's client port keeps the node certificate. etcd reads the files again for every new connection.
peer_cert() {
  cp "$WORK/conf-b/mount/$1.crt" "$WORK/conf-b/mount/peer.crt" && cp "$WORK/conf-b/mount/$1.key" "$WORK/conf-b/mount/peer.key"
}
# expect_check NODE EXIT REASON|- [options]: `check` on this node has this exit status and exactly this reason
expect_check() {
  local n=$1 want=$2 reason=$3 report rc; shift 3
  report=$("E$n" check --json "$@"); rc=$?
  if [ "$rc" = "$want" ] && echo "$report" | python3 -c '
import json, sys
sys.exit(json.load(sys.stdin)["reasons"] != [r for r in sys.argv[1:] if r != "-"])' "$reason"; then
    ok "check${*:+ $*} on $n: exit $rc, reasons: $reason, lag_entries $(echo "$report" | jf metrics.lag_entries)"
  else bad "check${*:+ $*} on $n: $report (rc=$rc)"; fi
}

# own_peer_cert: B's etcd reads the certificate for its peer port from files of their own, for cut_peer_port.
own_peer_cert() {
  Eb down >/dev/null || { bad "stop the follow"; return 1; }
  peer_cert node && python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))
c["peer-transport-security"].update({"cert-file": "/etc/etcdduet/peer.crt", "key-file": "/etc/etcdduet/peer.key"})
json.dump(c, open(sys.argv[1], "w"))' "$WORK/conf-b/mount/etcd.json" || { bad "prepare the peer certificate"; return 1; }
  Eb up >/dev/null || { bad "start the follow"; return 1; }
  wait_healthy; same_index 10
}
# Query port 2379 from the opposite container, using its normal client
# certificate. A successful local probe alone says nothing about this route.
client_reaches_member() {
  local reply
  reply=$("$CT" exec -e "ETCDCTL_ENDPOINTS=https://$2:2379" "$RIG-$1" \
    etcdctl --dial-timeout=1s --command-timeout=2s endpoint status -w json 2>/dev/null) || return 1
  python3 -c '
import json, sys
try:
    reply, = json.load(sys.stdin)
    member = reply["Status"]["header"]["member_id"]
except (ValueError, KeyError, TypeError):
    sys.exit(1)
sys.exit(not sys.argv[1].isdigit() or int(sys.argv[1]) == 0 or str(member) != sys.argv[1])' "$3" <<< "$reply"
}

# After replacing the interface, client routes can lag behind the IPs
# reported by inspect. Wait for both reads without writing a test key,
# catching up the learner or retrying any assertion about the cut.
wait_client_routes() {
  local a b started=$SECONDS
  a=$(sf a header.member_id); b=$(sf b header.member_id)
  if [ -z "$a" ] || [ -z "$b" ] || [ "$a" = "$b" ]; then
    bad "cannot identify both members after reconnecting B"
    return 1
  fi
  while [ "$((SECONDS - started))" -lt 60 ]; do
    if client_reaches_member b "$IP_A" "$a" && client_reaches_member a "$IP_B" "$b"; then
      echo "  both client ports answer across the link after $((SECONDS - started)) s"
      return 0
    fi
    sleep 0.5
  done
  bad "client ports did not reach both expected members after reconnecting B"
  return 1
}

# cut_peer_port: only B's peer port is cut. New peer connections are refused from here on. The open ones outlive a
# network that was away for 30 s, so another container takes B's address for a moment: its kernel answers A's next
# segment with a reset. It needs B's MAC address too. Docker derives that from the IP address, Podman does not, and
# A still has the old one cached.
cut_peer_port() {
  local mac
  peer_cert root || { bad "replace the peer certificate"; return 1; }
  mac=$($CT container inspect -f "{{(index .NetworkSettings.Networks \"$RIG-link\").MacAddress}}" "$RIG-b")
  [ -n "$mac" ] && $CT network disconnect "$RIG-link" "$RIG-b" || { bad "disconnect the follow"; return 1; }
  $CT run -d --name "$RIG-m" --network "$RIG-link" --ip "$IP_B" --mac-address "$mac" "$IMG" etcd >/dev/null || { bad "start the stand-in"; return 1; }
  sleep 5
  $CT rm -f "$RIG-m" >/dev/null || { bad "remove the stand-in"; return 1; }
  linkheal || return 1
  wait_client_routes
}

e22() { echo "== e22 only the peer port is cut: both nodes still answer their clients"
  local i n client_pid out gen
  fresh || return
  own_peer_cert || return 1
  expect_check a 0 -
  $P load --node a --seconds 15 --prefix w: --rate 200 --out "$WORK/e22.ack" > "$WORK/e22.json" &
  client_pid=$!
  n=0; for _ in 1 2 3 4 5 6; do Ea check >/dev/null || n=$((n + 1)); Eb check >/dev/null || n=$((n + 1)); done
  wait "$client_pid"
  [ $n = 0 ] && ok "12 checks while a client wrote $(J e22 acked) keys: no false alarm" || bad "$n of 12 checks failed under load"
  same_index 30
  cut_peer_port || return 1
  [ "$(role a)" = lead ] && [ "$(role b)" = follow ] && ok "both client ports answer, and the learner still names its leader (term $(sf b raftTerm), the lead's $(sf a raftTerm))" || bad "roles after the cut: A=$(role a), B=$(role b)"
  expect_check a 0 -
  echo "  (nothing was written since the cut: the follow lacks nothing, and check cannot see the cut. \`switch\` writes its marker and waits for it)"
  gen=$(q a get --print-value-only "$K_GEN" | line)
  expect b 1 "a write on the lead did not arrive here" switch --timeout 3
  out=$(q a --command-timeout=5s put cut/1 v | line); n=$(q a get __etcdduet__/switch --count-only -w fields | sed -n 's/^"Count" : //p')
  [ "$out $n $(role a) $(role b)" = "OK 0 lead follow" ] && [ "$(q a get --print-value-only "$K_GEN" | line)" = "$gen" ] && ok "and nothing was changed: A leads and takes writes, B follows, no trace of a switch" || bad "after the refused switch: a write on A: $out; switch keys: $n; A=$(role a) B=$(role b)"
  for i in 1 2 3 4 5 6 7 8 9 10; do q a put "stranded/$i" 1 >/dev/null; done
  sleep 2
  n=$(q b get --consistency=s --prefix stranded/ --count-only -w fields | sed -n 's/^"Count" : //p')
  [ "$n" = 0 ] && ok "none of ten acknowledged writes is on the follow" || bad "the peer port was not cut (count: $n)"
  expect_check a 1 replication_stalled
  expect_check b 1 replication_stalled --max-lag-entries 100
  if Ea status >/dev/null; then bad "status is HEALTHY during the cut"; else ok "status says DEGRADED too"; fi
  peer_cert node; same_index 30
  expect_check a 0 -
  expect_check b 0 -
  check "verify says IDENTICAL" Ea verify --wait 20
  expect b 0 "leads generation 2 now" switch
}

e23() { echo "== e23 salvage a directory that two promotes left behind"
  local out rc
  fresh || return
  q a put order/1 both >/dev/null; same_index 10
  $CT network disconnect "$RIG-link" "$RIG-b"
  q a put order/2 only-on-a >/dev/null; q a put order/3 only-on-a >/dev/null
  $CT kill -s KILL "$RIG-a" >/dev/null
  $CT network connect --ip "$IP_B" "$RIG-link" "$RIG-b" >/dev/null 2>&1
  { recover_node Eb a && Ea rejoin --yes; } >/dev/null || { bad "first promote and rejoin"; return 1; }
  out=$(Ea salvage --dir gen-1 2>&1); rc=$?; echo "$out" | ind
  case "$rc $out" in "0 gen-1: 2 keys "*order/2*order/3*) ok "after one promote, salvage lists the two writes only gen-1 has";; *) bad "salvage after the first promote (rc=$rc)";; esac
  q b put order/4 both >/dev/null; same_index 10
  $CT kill -s KILL "$RIG-b" >/dev/null
  { recover_node Ea b && Eb rejoin --yes; } >/dev/null || { bad "second promote and rejoin"; return 1; }
  echo "  the generation record now: $(q a get --print-value-only "$K_GEN" | grep -v '^{"level"')"
  out=$(Ea salvage --dir gen-1 2>&1); rc=$?; echo "$out" | ind
  case "$rc $out" in "0 gen-1: 2 keys "*order/2*order/3*) ok "after a second promote it still lists them";; *) bad "salvage after the second promote (rc=$rc)";; esac
  out=$(Ea salvage --dir gen-1 --since 1000008 2>&1); rc=$?; echo "$out" | ind
  [ $rc = 1 ] && ok "a revision beyond the directory is refused, not answered with 0 keys" || bad "salvage --since 1000008 (rc=$rc)"
  out=$(Ea salvage --dir gen-1 --since 4 --json 2>/dev/null | python3 -c '
import base64, json, sys
print(" ".join(base64.b64decode(json.loads(line)["key"]).decode() for line in sys.stdin))' 2>&1 | tail -1)
  [ "$out" = "order/2 order/3" ] && ok "every line of salvage --json is a JSON object" || bad "salvage --json: $out"
  echo "  -- a planned switch afterwards keeps the history"
  { Eb switch && Ea rejoin --yes; } >/dev/null || { bad "switch and rejoin"; return 1; }
  out=$(Ea salvage --dir gen-1 2>&1); rc=$?
  case "$rc $out" in "0 gen-1: 2 keys "*) ok "after a switch it still lists them";; *) bad "salvage after the switch (rc=$rc): $out";; esac
  out=$(Ea salvage --dir gen-3 --start-timeout 10 2>&1); rc=$?
  case "$rc $out" in "1 "*"did not start as a member"*"left by \`switch\`"*) ok "the directory that the switch left cannot be started alone, and salvage says so";; *) bad "salvage of the switched directory (rc=$rc): $out";; esac
  check "status says HEALTHY" Ea status
}

# ---- three members. The third machine is node c: on the link and on a network of its own.
third_net() { local iso=""; [ "$CT" = docker ] || iso="--opt isolate=true"; $CT network create $iso "$RIG-lan-c" >/dev/null; }
# expect NODE EXIT TEXT COMMAND...: this exit status, and this text in the output
expect() {
  local n=$1 want=$2 text=$3 out rc; shift 3
  out=$("E$n" "$@" 2>&1); rc=$?
  if [ "$rc" = "$want" ]; then case "$out" in *"$text"*) ok "$1 on $n: exit $rc, $(echo "$out" | grep -F -- "$text" | head -1 | sed 's/^ *//' | cut -c1-230)"; return 0;; esac; fi
  bad "$* on $n: expected exit $want and '$text', got exit $rc"; echo "$out" | ind; return 1
}
# refused NODE TEXT OTHER COMMAND...: exit 1 with either text, judged on one run
refused() {
  local n=$1 text=$2 other=$3 either="'$2' or '$3'" out rc; shift 3
  out=$("E$n" "$@" 2>&1); rc=$?
  case "$out" in *"$text"*) ;; *) text=$other;; esac
  if [ $rc = 1 ]; then case "$out" in *"$text"*) ok "$1 on $n: exit 1, $(echo "$out" | grep -F -- "$text" | head -1 | cut -c1-230)"; return 0;; esac; fi
  bad "$* on $n: expected exit 1 and $either, got exit $rc"; echo "$out" | ind; return 1
}
# stopped NODE POINT COMMAND...: the command ends at this point as if it had been killed
stopped() {
  local n=$1 point=$2 rc; shift 2
  ETCDDUET_TEST_STOP_AT=$point "E$n" "$@" >"$WORK/stopped.out" 2>&1; rc=$?
  [ $rc = 99 ] && return 0
  bad "$* on $n did not reach $point (exit $rc)"; ind < "$WORK/stopped.out"; return 1
}
leader3() { local n; for n in a b c; do [ "$(role $n)" = lead ] && { echo $n; return 0; }; done; return 1; }
healthy3() { for _ in $(seq 60); do Ea status >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "not healthy:"; Ea status; return 1; }
# acks FILE PREFIX NODES: how many acknowledged writes each of these nodes lacks
acks() {
  local n pr total=0
  for n in $3; do
    pr=$($P present "$n" "$2" "$1" --retried) || { echo "node $n: $pr"; return 1; }
    [ "$(echo "$pr" | jf missing)" = 0 ] || total=1
    echo "$n: $(echo "$pr" | jf missing) of $(echo "$pr" | jf acked) missing"
  done
  return $total
}
load3() { rm -f "$WORK/stop"; $P load --nodes "$1" --prefix "$2" --seconds 900 --stop-file "$WORK/stop" --timeout 3 --rate 200 --out "$WORK/$3.ack" >"$WORK/$3.json" & LOAD=$!; }
load3_stop() { : > "$WORK/stop"; wait "$LOAD"; rm -f "$WORK/stop"; }

e24() { echo "== e24 from the pair to three voting members under load, interrupted at every step"
  local out rc id cid point via before
  echo "  -- why both nodes are prepared before the third machine is added"
  fresh || return; third_net
  out=$(q a member add x --learner "--peer-urls=https://$IP_C:2380" | line)
  case "$out" in *"too many learner"*) ok "etcd as it is refuses a second learner: $out";; *) bad "second learner: $out";; esac
  Ea down >/dev/null
  python3 -c '
import json, sys
c = json.load(open(sys.argv[1])); c["max-learners"] = 2; json.dump(c, open(sys.argv[1], "w"))' "$WORK/conf-a/mount/etcd.json"
  Ea up >/dev/null || { bad "restart the lead"; return 1; }
  for _ in $(seq 40); do out=$(q a member add x --learner "--peer-urls=https://$IP_C:2380" | line); case "$out" in *unhealthy*) sleep 0.5;; *) break;; esac; done
  sleep 1
  out=$($CT logs "$RIG-b" 2>&1 | grep -o '"error":"membership: too many learner members in cluster"' | head -1)
  id=$(member_id a "$IP_B"); q a member promote "$id" >/dev/null; sleep 1
  rc="$(q a member list | grep -c "$IP_C") $(q b member list | grep -c "$IP_C")"
  [ "$rc" = "1 0" ] && [ -n "$out" ] && ok "with only the lead set to two, the lead lists the third member and the follow does not. The follow logged $out and nothing else happened" || bad "member lists (lead, follow): $rc; log: $out"

  echo "  -- refusals"
  fresh || return; third_net
  own_peer_cert || return 1
  $E secret --extend "$WORK/secret" --host "$IP_C" --out "$WORK/secret-c" | ind
  expect b 1 "not valid for $IP_C" expand --other "$IP_C"
  expect a 1 "the next step runs on $IP_B" expand --other "$IP_C" --secret-file "$WORK/secret-c" --yes
  out=$(node_up c third 2>&1); rc=$?
  [ $rc = 1 ] && case "$out" in *"does not expect $IP_C"*) ok "the third machine cannot join an unprepared pair: $out";; *) false;; esac || bad "early join (rc=$rc): $out"
  $E secret --host "$IP_A" --host "$IP_C" --out "$WORK/secret-x" >/dev/null
  expect b 1 "was not made from this pair's secret file" expand --other "$IP_C" --secret-file "$WORK/secret-x"
  expect b 0 "Nothing to take back" expand --rollback
  cut_peer_port || return 1
  expect_check b 0 -
  expect b 1 "still behind the leader" expand --other "$IP_C" --secret-file "$WORK/secret-c" --yes --wait 3
  echo "  (nothing had been written since the cut. \`check\` cannot see it then; \`expand\` writes its marker and waits for it)"
  $P fill a 500 behind: >/dev/null
  expect b 1 "still behind the leader" expand --other "$IP_C" --secret-file "$WORK/secret-c" --yes --wait 3
  [ "$(q a get __etcdduet__/expand --count-only -w fields | sed -n 's/^"Count" : //p')" = 0 ] && ok "and nothing was changed" || bad "a refused step left a record"
  peer_cert node; same_index 30

  echo "  -- a learner on C, nobody writes, and the link of the follow is cut before the last step"
  via="--other $IP_C --secret-file $WORK/secret-c --other-probe 127.0.0.1:$((PC + 1))"
  for n in b a; do
    # shellcheck disable=SC2086
    expect $n 0 "PREPARED" expand $via --yes || return 1
  done
  node_up c third | sed -n 1p | ind
  expect a 0 "an expansion is under way" status
  same_index 30; cut_peer_port || return 1
  expect b 1 "still behind the leader" expand --commit --wait 3
  out=$(q a --command-timeout=5s put cut/1 v | line); [ "$out" = OK ] && ok "the lead goes on accepting writes" || bad "a write on the lead: $out"
  peer_cert node; same_index 30

  echo "  -- the follow is lost on the way: back to the pair from the lead, then another try with another file"
  expect b 1 "an expansion to three members is under way" rejoin --yes --fresh
  [ "$(state b)" = running ] && ok "and the follow was not stopped" || bad "B is $(state b)"
  $CT kill -s KILL "$RIG-b" >/dev/null
  expect a 0 "ROLLED BACK" expand --rollback
  expect c 1 "is not a member of the peer's cluster" up
  # The raft log holds two learners now, and a new member replays it. First without the note that the rollback leaves.
  new_b() { $CT rm -f "$RIG-b" >/dev/null; reset_test_data b; rm -rf "$WORK/conf-b"; node_up b follow 2>&1; }
  before=$(q a get __etcdduet__/expand --print-value-only | line); q a del __etcdduet__/expand >/dev/null
  new_b >/dev/null
  out=$($CT logs "$RIG-b" 2>&1 | grep -o '"level":"panic".*"msg":"[^"]*"' | sed 's/.*"msg"://' | head -1)
  [ "$(state b)" = exited ] && [ -n "$out" ] && ok "a new follow with etcd's default limit of one learner ends with a panic: $out" || bad "expected a panic: B is $(state b)"
  q a put __etcdduet__/expand "$before" >/dev/null
  out=$(new_b); rc=$?
  [ $rc = 0 ] && wait_healthy && ok "with the note, a new follow with an empty disk takes the place of the lost one, and status says HEALTHY" || { bad "a new follow after the rollback (rc=$rc)"; echo "$out" | ind; }
  $E secret --extend "$WORK/secret" --host 192.0.2.44 --out "$WORK/secret-d" >/dev/null
  expect b 0 "PREPARED" expand --other 192.0.2.44 --secret-file "$WORK/secret-d" --yes
  rm -f "$WORK/secret-d" "$WORK/secret-x"
  fresh || return; third_net

  echo "  -- the steps, each stopped at every point as a killed process would, and run again. A client writes all the while"
  cid=$(sf a header.cluster_id)
  q a put mark/1 before >/dev/null; before=$(q a get mark/1 -w json | grep -v '^{"level"' | jf header.revision)
  load3 a,b,c w: e24; sleep 1
  for n in b a; do
    for point in prepare-written prepare-recorded prepare-stopped prepare-started; do
      # shellcheck disable=SC2086
      stopped $n $point expand $via --yes || { load3_stop; return 1; }
      echo "  $n stopped at $point: its container is $(state $n)"
    done
    # shellcheck disable=SC2086
    expect $n 0 "PREPARED" expand $via --yes || { load3_stop; return 1; }
  done
  expect b 1 "an expansion to three members is under way" switch
  ETCDDUET_TEST_STOP_AT=join-added node_up c third >"$WORK/stopped.out" 2>&1; rc=$?
  [ $rc = 99 ] && ok "the third machine stopped after it was added to the member list; the lead goes on" || bad "join-added (rc=$rc)"
  ETCDDUET_TEST_STOP_AT=join-recorded node_up c third >"$WORK/stopped.out" 2>&1; rc=$?
  [ $rc = 99 ] && ok "the same command again removed that entry and made a new one, then stopped before its container" || bad "join-recorded (rc=$rc)"
  expect c 0 "node up as third member" up || { load3_stop; return 1; }
  stopped c join-started rejoin --yes --fresh
  expect c 0 "this node answers as follow" settle
  expect c 1 "this is the third machine of an expansion" promote --plan
  for _ in $(seq 60); do Ec verify --wait 5 >/dev/null 2>&1 && break; sleep 0.5; done
  expect c 0 "IDENTICAL" verify --wait 20
  expect_check a 1 membership_mismatch
  $CT pause "$RIG-c" >/dev/null
  expect b 1 "$IP_C does not answer" expand --commit
  $CT unpause "$RIG-c" >/dev/null

  echo "  -- back to the pair, and forward again"
  expect b 0 "ROLLED BACK" expand --rollback
  wait_healthy && ok "status says HEALTHY: the pair is what it was" || bad "the pair after the rollback"
  expect_check a 0 -
  out=$($CT inspect -f '{{.State.StartedAt}}' "$RIG-a" "$RIG-b")
  for n in b a; do expect $n 0 "PREPARED" expand --other "$IP_C" --yes; done
  [ "$out" = "$($CT inspect -f '{{.State.StartedAt}}' "$RIG-a" "$RIG-b")" ] && ok "neither of them had to be restarted again" || bad "a second restart"
  for _ in $(seq 30); do case "$(state c)" in exited|stopped) break;; esac; sleep 0.5; done
  echo "  the third machine's container after the rollback: $(state c)"
  expect c 0 "REJOINED" rejoin --yes || { load3_stop; return 1; }

  echo "  -- the last step"
  expect a 1 "the last step runs on $IP_B" expand --commit
  stopped b commit-recorded expand --commit
  [ "$(role b)" = follow ] && ok "stopped after it wrote its own new role: B is still a learner" || bad "B is $(role b)"
  stopped b commit-two expand --commit
  echo "  stopped between the two promotions: A is $(role a), B is $(role b), C is $(role c)"
  expect a 1 "TWO VOTING MEMBERS" status
  expect b 1 "expansion to three voting members is not finished" status
  expect b 1 "one of three voting members" promote --plan
  $CT kill -s KILL "$RIG-a" >/dev/null
  out=$(q b --command-timeout=3s put x 1 | line); case "$out" in OK) bad "a write succeeded with one of two voters gone";; *) ok "with the lead killed now, two voters are one too few: $out";; esac
  expect b 1 "the peer does not answer" expand --commit
  expect a 0 "more than one voting member" up
  stopped b commit-three expand --commit
  $CT kill -s KILL "$RIG-c" >/dev/null
  stopped b commit-noted expand --commit && ok "all three vote. With C killed before that was recorded, the same command still records it"
  expect c 0 "more than one voting member" up
  expect b 0 "is recorded as one" expand --commit
  expect a 0 "is recorded as one" expand
  expect c 0 "is recorded as one" expand
  sleep 1; load3_stop
  for n in a b c; do expect $n 0 "HEALTHY" status; expect_check $n 0 -; done
  out=$(acks "$WORK/e24.ack" w: "a b c") && ok "no acknowledged write is missing. $(echo "$out" | tr '\n' ';')" || bad "acknowledged writes: $out"
  echo "  the client: $(J e24 acked) acknowledged, $(J e24 errors) failed requests, longest gap $(J e24 max_gap_ms) ms (the lead was stopped and started several times and killed once, on purpose)"
  [ "$cid" = "$(sf a header.cluster_id)" ] && [ "$(sf c header.cluster_id)" = "$cid" ] && ok "the cluster ID did not change" || bad "cluster ID"
  out=$(q c get mark/1 -w json | grep -v '^{"level"' | python3 -c 'import json, sys; print(json.load(sys.stdin)["kvs"][0]["mod_revision"])')
  [ -n "$out" ] && [ "$out" -le "$before" ] && ok "a key from before is on C at its old revision $out" || bad "revision of an old key: $out, was at most $before"
  expect a 0 "IDENTICAL" verify --wait 20
  expect c 0 "IDENTICAL" verify --wait 20
  # The rig cannot close one port between two containers, so B is given a wrong address for C's peer port instead.
  Eb expand --other-probe 127.0.0.1:1 >/dev/null
  expect b 1 "not reached from this host" status
  expect_check b 1 other_port_unreachable
  Eb expand --other-probe "127.0.0.1:$((PC + 1))" >/dev/null; expect_check b 0 -
  expect b 1 "there is no way back" expand --rollback
  expect a 1 "one of three voting members" switch
  expect a 1 "one of three voting members" rejoin --yes
}

e25() { echo "== e25 three members: the leader is lost, two are lost, all are lost"
  local out rc i n l id watch_pid first kills=${E25_KILLS:-4} m t0 wait_s
  rm -f "$WORK/secret"
  $E secret --host "$IP_A" --host "$IP_B" --host "$IP_C" --out "$WORK/secret" >/dev/null && cp -p "$WORK/secret" "$WORK/secret-c" || { bad "secret"; return 1; }
  fresh || { rm -f "$WORK/secret"; return 1; }; third_net
  cp "$WORK/conf-a/mount/ca.crt" "$WORK/ca-before"
  $P try a login --token-file "$WORK/token" >/dev/null
  id=$($P try a grant --key lease/k --ttl 3600 --token-file "$WORK/token" | sed -n 's/^200 lease \([0-9a-f]*\) ttl.*/\1/p')
  echo "  -- the whole way once without interruption, one client writing one key after the other as fast as it can"
  $P load --node a --prefix w: --seconds 900 --stop-file "$WORK/stop" --out "$WORK/e25.ack" >"$WORK/e25.json" & LOAD=$!
  sleep 2
  for n in b a; do Eb expand --other "$IP_C" >/dev/null; out=$("E$n" expand --other "$IP_C" --other-probe "127.0.0.1:$((PC + 1))" --yes) || { bad "prepare $n"; echo "$out" | ind; load3_stop; return 1; }; echo "$out" | grep 'was down' | sed "s/^/  $n: /"; done
  node_up c third | sed -n 1p | ind
  sleep 2; load3_stop
  echo "  the client during these three steps: $(J e25 acked) acknowledged, $(J e25 errors) failed requests, longest gap $(J e25 max_gap_ms) ms (the restart of the lead), median gap $(J e25 median_gap_ms) ms"
  out=$(acks "$WORK/e25.ack" w: "a b c") && ok "no acknowledged write is missing. $(echo "$out" | tr '\n' ';')" || bad "acknowledged writes: $out"
  out=$($P try a get --key mark/1 --token-file "$WORK/token"); case "$out" in 401*) ok "a token from before the lead's restart is refused; the client logs in again: $out";; *) bad "old token after the restart: $out";; esac
  $P watch a mark/ --seconds 30 --first > "$WORK/watch.json" & watch_pid=$!
  $P load --node a --prefix c: --seconds 900 --stop-file "$WORK/stop" --out "$WORK/e25c.ack" >"$WORK/e25c.json" & LOAD=$!
  sleep 2; expect b 0 "EXPANDED" expand --commit; sleep 2; load3_stop
  q c put mark/2 after >/dev/null; wait "$watch_pid"
  [ "$(J watch events)" = 1 ] && ok "a watch opened on A before the last step got a key written on C after it" || bad "watch: $(cat "$WORK/watch.json")"
  out=$(q c lease timetolive "$id" --keys | line); case "$out" in *"$id granted with TTL(3600s)"*lease/k*) ok "a lease and its key from before are on C: $out";; *) bad "lease: $out";; esac
  echo "  the client during the last step: $(J e25c acked) acknowledged, $(J e25c errors) failed requests, longest gap $(J e25c max_gap_ms) ms, median gap $(J e25c median_gap_ms) ms"
  [ "$(J e25c errors)" = 0 ] && ok "no request failed while the two learners became voting members" || bad "$(J e25c errors) failed requests"
  out=$(acks "$WORK/e25c.ack" c: "a b c") && ok "no acknowledged write is missing. $(echo "$out" | tr '\n' ';')" || bad "acknowledged writes: $out"
  cmp -s "$WORK/ca-before" "$WORK/conf-a/mount/ca.crt" && ok "the certificates were made for three machines from the start: ca.crt is unchanged" || bad "ca.crt changed"
  expect c 1 "a cluster of three voting members" rejoin --yes
  [ "$(state c)" = running ] && ok "and C, which does not know yet that it votes, was not stopped" || bad "C is $(state c)"
  echo "  -- A and C do not know yet that they vote among three. They are killed and started again"
  $CT kill -s KILL "$RIG-a" >/dev/null; expect a 0 "more than one voting member" up
  $CT kill -s KILL "$RIG-c" >/dev/null; expect c 0 "more than one voting member" up
  healthy3 || { bad "three members"; return 1; }

  echo "  -- planned work on a member that does not lead"
  l=$(leader3); case "$l" in a) n=c;; b) n=c;; c) n=a;; esac
  $P load --nodes "$l" --prefix p: --seconds 900 --stop-file "$WORK/stop" --out "$WORK/p.ack" >"$WORK/p.json" & LOAD=$!
  sleep 1; "E$n" down >/dev/null; sleep 1; "E$n" up >/dev/null; sleep 1; load3_stop; healthy3
  [ "$(J p errors)" = 0 ] && ok "\`down\` and \`up\` on $n: $(J p acked) writes acknowledged on $l, none failed, longest gap $(J p max_gap_ms) ms" || bad "planned work: $(cat "$WORK/p.json")"

  echo "  -- the leader is killed: how long do writes stop? One client with three endpoints, one write at a time"
  for first in leader another another-1s; do
    m=; wait_s=3; [ "$first" = another-1s ] && wait_s=1
    for i in $(seq "$kills"); do
      l=$(leader3) || { bad "no leader"; return 1; }
      case "$l" in a) n=b,c,a;; b) n=c,a,b;; c) n=a,b,c;; esac
      [ "$first" = leader ] && n=$l,${n%,"$l"}
      $P load --nodes "$n" --prefix "k$first$i:" --seconds 8 --timeout "$wait_s" --out "$WORK/k.ack" >"$WORK/k.json" & LOAD=$!
      sleep 3; $CT kill -s KILL "$RIG-$l" >/dev/null; wait "$LOAD"
      m="$m $(J k max_gap_ms)"
      out=$(acks "$WORK/k.ack" "k$first$i:" "$(echo "$n" | tr , '\n' | grep -v "$l" | tr '\n' ' ')") || bad "run $i: $out"
      echo "  run $i: leader $l killed, client first at ${n%%,*}, now at $(J k last_node); $(J k acked) acknowledged, longest gap $(J k max_gap_ms) ms; new leader $(leader3)"
      "E$l" up >"$WORK/up3.out" 2>&1 || { bad "restart $l"; ind < "$WORK/up3.out"; return 1; }
      healthy3 || { bad "after run $i"; return 1; }
    done
    echo "  writes stopped, client connected to $([ "$first" = leader ] && echo "the leader that was killed" || echo "a member that stayed"), which gives up on a request after $wait_s s: $(python3 -c '
import statistics, sys
x = sorted(float(v) for v in sys.argv[1:])
print("median %.0f ms, %.0f to %.0f ms, %d runs" % (statistics.median(x), x[0], x[-1], len(x)))' $m)"
  done
  [ "$FAIL" = "${_f0:-0}" ] && ok "no acknowledged write was missing on the two members that stayed, in $((kills * 3)) kills" || echo "  (see the failures above)"

  echo "  -- two members are lost"
  l=$(leader3); case "$l" in a) n="b c";; b) n="c a";; c) n="a b";; esac
  # shellcheck disable=SC2086
  set -- $n
  $CT kill -s KILL "$RIG-$1" "$RIG-$2" >/dev/null
  $P load --nodes "$l" --prefix two: --seconds 10 --timeout 3 --out "$WORK/two.ack" >"$WORK/two.json"
  [ "$(J two acked)" = 0 ] && ok "$l is left alone: 0 writes acknowledged in 10 s ($(J two first_error))" || bad "$(J two acked) writes acknowledged by one of three"
  out=$(q "$l" get --consistency=s "$K_GEN" | line); case "$out" in *'"members"'*) ok "it still answers serializable reads, from its own copy";; *) bad "serializable read: $out";; esac
  expect "$l" 1 "one of three voting members" promote --plan
  expect "$1" 1 "one of three voting members" promote --plan --from-db
  "E$l" check --json | ind
  t0=$(ms); expect "$1" 0 "node up as" up
  for _ in $(seq 100); do [ "$(q "$1" --command-timeout=2s put two/1 v | line)" = OK ] && break; sleep 0.1; done
  echo "  writes were back $(( $(ms) - t0 )) ms after the start of one of the two"
  "E$2" up >/dev/null; healthy3 && ok "all three are back" || bad "after two were lost"

  echo "  -- power loss: all three are killed"
  $CT kill -s KILL "$RIG-a" "$RIG-b" "$RIG-c" >/dev/null
  expect a 1 "until it reaches a second one" up --wait 5
  expect b 0 "node up as" up
  expect c 0 "node up as" up
  healthy3 && ok "all three are back, without an order that matters" || bad "after the power loss"
  expect a 0 "IDENTICAL" verify --wait 20
  expect c 0 "IDENTICAL" verify --wait 20
  rm -f "$WORK/secret" "$WORK/secret-c"
}

# promoted_until POINT: A is lost, and `promote` on B ends at this point as if it had been killed
promoted_until() {
  local code
  fresh || return 1
  q a put order/1 both >/dev/null; same_index 10
  $CT network disconnect "$RIG-link" "$RIG-b"
  q a put order/2 only-on-a >/dev/null
  $CT kill -s KILL "$RIG-a" >/dev/null
  $CT network connect --ip "$IP_B" "$RIG-link" "$RIG-b" >/dev/null 2>&1
  code=$(Eb promote --plan | sed -n 's/^Confirmation code: //p')
  stopped b "$1" promote --confirm "$code" --peer-fenced "test-$RIG" --accept-data-loss
}
# restarted: B, the new lead, restarts next to its follow, and the history of the old directory is still there
restarted() {
  expect a 0 "REJOINED" rejoin --yes
  Eb down >/dev/null; expect b 0 "node up as lead" up
  for _ in $(seq 60); do Ea status >/dev/null 2>&1 && break; sleep 0.5; done
  expect a 0 "HEALTHY" status
  expect b 0 '"healthy": true' check --json
}

e26() { echo "== e26 a promote that stops half way"
  echo "  -- stopped before the new lead starts"
  promoted_until promote-saved || return
  [ "$(state b)" = running ] && bad "the container runs" || ok "B is stopped"
  expect b 1 "stopped half way" promote --plan
  expect b 1 "this node was to lead generation 2" status
  expect b 1 "the peer cannot confirm the generation" up
  # A is taken into service again.
  expect a 0 "node up as lead" up --when-peer-unreachable start --peer-fenced "test-$RIG"
  expect b 1 "the peer is a lead too" up
  # B loses the client link to A, whose etcd still runs. B must stay down whatever A's peer port does.
  $CT network disconnect "$RIG-link" "$RIG-a"
  local reply forwarded="the old lead's peer port still answers"
  reply=$($P peerport a node); echo "  A's peer port from this host: $reply"
  if [ "$CT" = docker ]; then
    expect b 1 "$forwarded" up
    expect b 1 "$forwarded" up --when-peer-unreachable start --peer-fenced "test-$RIG"
  else
    # Rootless Podman 4.9.3 forwards the published port or resets it, and both can happen within seconds.
    # A reset is not proof that A stopped.
    refused b "$forwarded" "the peer cannot confirm the generation" up
    refused b "$forwarded" "cannot validate the peer port" up --when-peer-unreachable start --peer-fenced "test-$RIG"
  fi
  [ "$(state b)" = running ] && bad "both nodes accept writes" || ok "B is still stopped"
  $CT kill -s KILL "$RIG-a" >/dev/null
  expect b 0 "It is complete now: generation 2" up --when-peer-unreachable start --peer-fenced "test-$RIG"
  restarted; expect a 0 "gen-1: 1 keys" salvage --dir gen-1

  echo "  -- stopped after the new lead started, before its generation record"
  promoted_until promote-started || return
  [ "$(role b)" = lead ] && ok "B leads" || bad "role of B: $(role b)"
  expect b 1 "STOPPED HALF WAY" status
  expect a 1 "Run \`etcdduet up\` on $IP_B first" rejoin --yes
  expect b 0 "It is complete now: generation 2" up
  restarted; expect a 0 "gen-1: 1 keys" salvage --dir gen-1

  echo "  -- stopped after the record"
  promoted_until promote-written || return
  expect b 0 "is already running" up
  grep -q promoting "$WORK/conf-b/state.json" && bad "the note about the promotion is left" || ok "no note is left"
  restarted; expect a 0 "gen-1: 1 keys" salvage --dir gen-1

  echo "  -- stopped by a version that did not save what it was doing"
  promoted_until promote-started || return
  python3 - "$WORK/conf-b/state.json" <<'EOF'
import json, sys
st = json.load(open(sys.argv[1]))
del st["promoting"]
json.dump(st, open(sys.argv[1], "w"))
EOF
  expect b 0 "It is complete now: generation 2" up
  restarted; expect a 1 "give --since REVISION" salvage --dir gen-1

  echo "  -- promoted from a stopped database with a record that this node did not expect"
  local out rc
  fresh || return
  Ea ctl put -- "$K_GEN" "{\"gen\": 3, \"lead\": \"$IP_A\"}" >/dev/null; same_index 10
  $CT kill -s KILL "$RIG-a" >/dev/null; Eb down >/dev/null
  out=$(recover_node Eb a --from-db 2>&1); rc=$?
  case "$rc $out" in "0 "*"NOTE: the restored copy names $IP_A as the lead of generation 3"*"this node leads generation 4"*) ok "the promotion ends, says what the copy held and goes past it";; *) bad "promote --from-db: exit $rc"; echo "$out" | ind; return;; esac
  restarted

  echo "  -- the record was changed by something else"
  promoted_until promote-started || return
  Eb ctl put -- "$K_GEN" broken >/dev/null
  expect b 1 "invalid generation record" up
  Eb ctl del -- "$K_GEN" >/dev/null
  expect b 0 "It is complete now: generation 2" up
  restarted; expect a 0 "gen-1: 1 keys" salvage --dir gen-1
}

# The second image is another tag of the same one, or a real older version in ETCDDUET_TEST_OLD_IMAGE.
e27() { echo "== e27 change the image of a pair"
  local old=${ETCDDUET_TEST_OLD_IMAGE:-} new=$IMG n
  [ -n "$old" ] || old=$(sandbox_image) || { bad "tag a second image"; return 1; }
  used() { $CT inspect -f '{{.Config.Image}}' "$RIG-$1"; }
  ETCDDUET_IMAGE=$old fresh || return
  q a put order/1 before >/dev/null
  echo "  the pair starts with $old, etcd $(q a version | sed -n 's/^etcdctl version: //p')"
  expect b 1 "this node uses the image $old" up --image "$new"
  expect b 1 "is not on this host" up --image "localhost/$RIG:missing" --set-image
  expect b 1 "Run \`etcdduet down\` first" up --image "$new" --set-image
  [ "$(used b)" = "$old" ] && ok "B still runs its image" || bad "B runs $(used b)"
  for n in b a; do
    "E$n" down >/dev/null
    expect $n 1 "To change it" up --image "$new"
    expect $n 0 "node up as" up --image "$new" --set-image --wait-peer 20
    [ "$(used $n)" = "$new" ] && ok "$n runs $new, etcd $(q $n version | sed -n 's/^etcdctl version: //p')" || bad "$n runs $(used $n)"
    wait_healthy && ok "the pair is healthy after $n" || bad "status after $n"
  done
  expect a 0 "IDENTICAL" verify --hash --wait 20
  Ea down >/dev/null; expect a 0 "node up as lead" up
  [ "$(used a)" = "$new" ] && ok "a later plain \`up\` keeps the new image" || bad "a runs $(used a)"
}

# writes NODE COUNT: overwrite one key with 120 kB values until one is refused. Prints what happened.
writes() {
  local i o
  for i in $(seq "$2"); do
    o=$(qs "$1" put app/big < "$WORK/value")
    [ "$o" = OK ] || { echo "write $i refused: $o"; return 1; }
  done
  echo "$2 writes of 120 kB accepted"
}

e28() { echo "== e28 the database reaches its quota, and the follow keeps its large file"
  local out
  head -c 90000 /dev/urandom | base64 > "$WORK/value"
  # Each member lays out its file by itself. Take a pair whose follow is as close to the quota as its lead.
  for _ in 1 2 3; do
    UP_EXTRA="$UP_EXTRA --etcd-option quota-backend-bytes=16777216" fresh || return
    out=$(writes a 400) && { bad "400 writes did not reach the quota of 16 MiB"; return 1; }
    [ "$(sf b dbSize)" -ge 15938356 ] && break
  done
  case "$out" in *"database space exceeded"*) ok "$out";; *) bad "$out"; return 1;; esac
  expect a 1 "alarm:NOSPACE, raised by" status
  q a compact "$(rev a)" >/dev/null; sleep 1
  q a alarm disarm >/dev/null           # a write: before it, etcd still counts the freed pages as in use
  for _ in $(seq 60); do [ "$(sf b dbSizeInUse)" -lt 2000000 ] && break; sleep 0.5; done
  expect a 1 "Run \`etcdduet ctl -- defrag\` on this node, then \`etcdduet rejoin --yes --fresh\` on $IP_B" status
  q a defrag >/dev/null
  expect b 1 "not supported for learner" ctl -- defrag
  q a alarm disarm >/dev/null
  echo "  lead: $(sf a dbSize) bytes, follow: $(sf b dbSize) bytes, $(sf b dbSizeInUse) in use"
  expect b 1 "nothing changed: this node's database file is" switch
  [ "$(role a) $(role b)" = "lead follow" ] && ok "A still leads" || bad "roles: A $(role a), B $(role b)"
  expect a 1 "Run \`etcdduet rejoin --yes --fresh\` on $IP_B" status
  expect b 1 "Run \`etcdduet rejoin --yes --fresh\` on this node" status
  out=$(Ea check --json 2>/dev/null) || true
  case "$out" in *database*|"") bad "check --json has a new field or no report: $out";; *) ok "the check report has no new field";; esac
  case "$(Ea check 2>&1 >/dev/null)" in *"WARNING: the follow's database file"*) ok "check warns on standard error";; *) bad "no warning from check";; esac
  echo "  without a new copy on the follow: $(writes a 5)"
  expect b 0 "REJOINED" rejoin --yes --fresh
  q a alarm disarm >/dev/null
  echo "  lead: $(sf a dbSize) bytes, follow: $(sf b dbSize) bytes"
  out=$(writes a 60) && ok "A: $out" || bad "A after the new copy: $out"
  expect a 0 "HEALTHY" status
  expect a 0 "IDENTICAL" verify --wait 20
  expect b 0 "leads generation 2 now" switch
  out=$(writes b 20) && ok "B as the new lead: $out" || bad "B as the new lead: $out"
}

T_START=$(ms)
header
REPEATS=""
for t in "$@"; do
  _n=0
  while :; do
    _n=$((_n + 1)); RIG_FAULT=0; _p0=$PASS; _f0=$FAIL; _t0=$(ms); run_scenario "$t"
    [ "$RIG_FAULT" = 1 ] && [ $_n -lt 3 ] || break
    PASS=$_p0; FAIL=$_f0; REPEATS="$REPEATS $t"
    echo "  ($t is repeated: the rig failed, not what the scenario tests. The checks of this attempt are not counted.)"
  done
  echo "  ($t took $(( ($(ms) - _t0) / 1000 )) s)"
done
rig_clean
echo
echo "passed $PASS, failed $FAIL, in $(( ($(ms) - T_START) / 1000 )) s"
echo "scenarios repeated because the runtime's port forwarding failed after a network change:${REPEATS:- none}"
echo "containers of other projects running on this host when the run ended: $(others)"
[ "$FAIL" = 0 ]
}
# The log is meant to be kept: the path of this checkout is printed as REPO.
main "$@" 2>&1 | python3 -u -c '
import io, sys
root = sys.argv[1]
for line in io.TextIOWrapper(sys.stdin.buffer, encoding="utf-8", errors="replace"):
    sys.stdout.write(line.replace(root, "REPO"))
    sys.stdout.flush()' "$ROOT"
exit "${PIPESTATUS[0]}"
