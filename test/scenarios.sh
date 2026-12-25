#!/bin/bash
# Failure scenarios for etcdduet. Every number printed here was measured by this run.
# Usage: test/scenarios.sh [e01 e02 ...]   (default: all)
# Every scenario builds its own pair, so any of them can be run alone and in any order.
# The numbers follow the design notes (docs/design.md): e00 is the exploration in
# test/explore/e00.sh, e13 and e17 were not run and are listed in docs/scenarios.md.
set -u
cd "$(dirname "$0")/.." || exit 1
# Check the whole selection before creating a sandbox or contacting the runtime.
scenarios=(e01 e02 e03 e04 e05 e06 e07 e08 e09 e10 e11 e12 e14 e15 e16 e19 e20 e21 e22 e23)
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
    bad "learner did not start (rc=$rc)"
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

e22() { echo "== e22 only the peer port is cut: both nodes still answer their clients"
  local i n client_pid mac
  fresh || return
  Eb down >/dev/null || { bad "stop the follow"; return 1; }
  peer_cert node && python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))
c["peer-transport-security"].update({"cert-file": "/etc/etcdduet/peer.crt", "key-file": "/etc/etcdduet/peer.key"})
json.dump(c, open(sys.argv[1], "w"))' "$WORK/conf-b/mount/etcd.json" || { bad "prepare the peer certificate"; return 1; }
  Eb up >/dev/null || { bad "start the follow"; return 1; }
  wait_healthy; same_index 10
  expect_check a 0 -
  $P load --node a --seconds 15 --prefix w: --rate 200 --out "$WORK/e22.ack" > "$WORK/e22.json" &
  client_pid=$!
  n=0; for _ in 1 2 3 4 5 6; do Ea check >/dev/null || n=$((n + 1)); Eb check >/dev/null || n=$((n + 1)); done
  wait "$client_pid"
  [ $n = 0 ] && ok "12 checks while a client wrote $(J e22 acked) keys: no false alarm" || bad "$n of 12 checks failed under load"
  same_index 30
  # New peer connections are refused from here on. The open ones outlive a network that was away for 30 s, so
  # another container takes B's address for a moment: its kernel answers A's next segment with a reset. It needs
  # B's MAC address too. Docker derives that from the IP address, Podman does not, and A still has the old one cached.
  peer_cert root
  mac=$($CT container inspect -f "{{(index .NetworkSettings.Networks \"$RIG-link\").MacAddress}}" "$RIG-b")
  $CT network disconnect "$RIG-link" "$RIG-b"
  $CT run -d --name "$RIG-m" --network "$RIG-link" --ip "$IP_B" --mac-address "$mac" "$IMG" etcd >/dev/null || { bad "start the stand-in"; return 1; }
  sleep 5; $CT rm -f "$RIG-m" >/dev/null; linkheal || return 1
  sleep 2
  [ "$(role a)" = lead ] && [ "$(role b)" = follow ] && ok "both client ports answer, and the learner still names its leader (term $(sf b raftTerm), the lead's $(sf a raftTerm))" || bad "roles after the cut: A=$(role a), B=$(role b)"
  expect_check a 0 -
  echo "  (nothing was written since the cut: the follow lacks nothing, and check cannot see the cut)"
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
