"""Offline regression tests. No runtime or cluster is needed."""
import hashlib
import argparse
import contextlib
import io
import json
from pathlib import Path
import os
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


CLI = Path(__file__).resolve().parents[1] / "bin" / "etcdduet"
tool = runpy.run_path(str(CLI))
write = tool["write_private"]


class PrivateFiles(unittest.TestCase):
    def test_replace_preserves_previous_reader_and_unrelated_files(self):
        # A reader that already opened the old file must see a complete old version.
        with tempfile.TemporaryDirectory() as d:
            file = Path(d, "secret")
            other = Path(d, "other")
            other.write_text("unrelated")
            for suffix in (".tmp", ".new"):
                Path(str(file) + suffix).symlink_to(other)
            file.write_text("old")
            with file.open() as reader:
                write(str(file), "new")
                self.assertEqual(reader.read(), "old")
            self.assertEqual(other.read_text(), "unrelated")
            self.assertEqual(file.read_text(), "new")
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)

    def test_failed_write_keeps_last_good_file_and_removes_scratch(self):
        with tempfile.TemporaryDirectory() as d:
            file = Path(d, "state.json")
            file.write_text("last good")
            with self.assertRaises(UnicodeError):
                write(str(file), "invalid: \ud800")
            self.assertEqual(file.read_text(), "last good")
            self.assertEqual(list(Path(d).iterdir()), [file])

    def test_existing_symlink_does_not_redirect_a_private_write(self):
        with tempfile.TemporaryDirectory() as d:
            other = Path(d, "other")
            other.write_text("unrelated")
            dest = Path(d, "secret")
            dest.symlink_to(other)
            write(str(dest), "new")
            self.assertFalse(dest.is_symlink())
            self.assertEqual(other.read_text(), "unrelated")

    def test_secret_creation_cannot_replace_a_dangling_link(self):
        with tempfile.TemporaryDirectory() as d:
            dest = Path(d, "shared")
            dest.symlink_to(Path(d, "missing"))
            p = subprocess.run([sys.executable, str(CLI), "secret", "--host", "a", "--host", "b",
                                "--out", str(dest)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(p.returncode, 1)
            self.assertTrue(dest.is_symlink())
            self.assertNotIn(b"PRIVATE KEY", p.stdout + p.stderr)


class CheckOutput(unittest.TestCase):
    def probe(self, *options):
        with tempfile.TemporaryDirectory() as d:
            # No real runtime can be contacted. A broken config/runtime must be
            # representable to an alert rule without copying stderr to a label.
            cmd = [sys.executable, str(CLI), "check"] + ["--conf", d, "--runtime", "docker"] + list(options)
            return subprocess.run(cmd, env={"PATH": d}, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  universal_newlines=True, timeout=10)

    def test_missing_dependency_is_reported_as_degraded(self):
        p = self.probe("--json")
        self.assertEqual(p.returncode, 1, p.stderr)
        result = json.loads(p.stdout)
        self.assertIs(result["healthy"], False)
        self.assertEqual(result["schema"], 1)
        self.assertEqual(result["tool"], "etcdduet")
        self.assertTrue(result["reasons"])
        self.assertFalse(any(result["nodes"].values()))
        self.assertEqual(p.stderr, "")

    def test_failure_emits_scrapable_zero(self):
        p = self.probe("--prometheus")
        self.assertEqual(p.returncode, 1, p.stderr)
        self.assertIn('duet_healthy{tool="etcdduet"} 0', p.stdout.splitlines())
        for family in ("duet_healthy", "duet_node_up", "duet_fault"):
            self.assertIn("# TYPE %s gauge" % family, p.stdout.splitlines())
            self.assertIn("# HELP %s " % family, p.stdout)
        self.assertEqual(p.stderr, "")

    def test_refuses_invalid_limits_and_ambiguous_formats(self):
        for options in (("--json", "--prometheus"), ("--max-lag-entries", "-1"), ("--timeout", "0")):
            self.assertEqual(self.probe(*options).returncode, 2)


class CheckReplication(unittest.TestCase):
    """A learner keeps its last leader and term after the peer link is cut. Only its applied index tells."""

    def check(self, *follow, **options):
        lead = dict(cluster_id="c", member_id=1, role="lead", leader=1, term=3, raft_index=30, applied=30, errors=[])
        reads = [dict(options.get("db", {}), cluster_id="c", member_id=2, role="follow", learner=True, leader=1, term=3,
                      raft_index=n, applied=n, errors=[])
                 if n else None for n in follow]
        self.polls = 0

        def ask(node, where, timeout):
            if where == ("local" if options.get("on") == "lead" else "peer"):
                return lead
            self.polls += 1
            return reads.pop(0) if len(reads) > 1 else reads[0]
        node = mock.Mock(st=dict(initialised=True, peer="b"), mnt="")
        node.member.return_value = "a"
        node.ctl.return_value = dict(members=[dict(ID=1, name="10.0.0.2"), dict(ID=2, isLearner=True)])
        args = argparse.Namespace(json=True, prometheus=False, timeout=1, max_lag_entries=options.get("limit"))
        out = io.StringIO()
        with mock.patch.dict(tool["cmd_check"].__globals__, {
            "Node": lambda *a, **kw: node, "check_endpoint": ask, "cert_end": lambda _: 1e11,
            "gen_record": lambda *a: {"gen": 2, "lead": options.get("record", "a" if options.get("on") == "lead" else "b")},
        }), contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()) as self.stderr:
            rc = tool["cmd_check"](args)
        report = json.loads(out.getvalue())
        self.assertEqual(report["healthy"], rc == 0)
        return report

    def test_a_follow_that_applies_nothing_is_a_fault_below_the_lag_limit(self):
        for on in ("lead", "follow"):
            with self.subTest(on=on):
                report = self.check(20, on=on, limit=100)
                self.assertEqual(report["reasons"], ["replication_stalled"])
                self.assertEqual(report["metrics"]["lag_entries"], 10)

    def test_a_follow_that_stops_answering_while_behind_is_not_healthy(self):
        self.assertEqual(self.check(20, None)["reasons"], ["replication_stalled"])

    def test_a_follow_that_moves_is_healthy_however_far_behind(self):
        for later in (21, 30, 35):
            with self.subTest(later=later):
                report = self.check(20, None, 20, later)
                self.assertEqual(report["reasons"], [])
                self.assertEqual(report["metrics"]["lag_entries"], 10)

    def test_a_record_that_names_another_lead_is_a_fault_on_both_nodes(self):
        for on, record in (("lead", "b"), ("follow", "a")):
            with self.subTest(on=on):
                self.assertEqual(self.check(30, on=on, record=record)["reasons"], ["leader_mismatch"])
        # --peer can be another name for the address that the lead gives itself.
        self.assertEqual(self.check(30, on="follow", record="10.0.0.2")["reasons"], [])

    def test_no_second_look_without_a_gap(self):
        self.assertEqual(self.check(30)["reasons"], [])
        self.assertEqual(self.polls, 1)


    def test_a_follow_with_a_full_file_is_a_warning_beside_the_unchanged_report(self):
        before = self.check(30)
        self.assertEqual(self.stderr.getvalue(), "")
        self.assertEqual(self.check(30, db=FULL), before)
        self.assertIn("database file is 17.0 MB, 300.0 kB of it in use, quota 16.8 MB", self.stderr.getvalue())


FULL = dict(db=17000000, db_in_use=300000, quota=16777216)


class DatabaseQuota(unittest.TestCase):
    """etcd refuses `defrag` on a learner, so a follow keeps a file that reached the quota."""

    def full(self, options=None, lead=None, **facts):
        node = mock.Mock(st={"etcd_options": options})
        return tool["full_of_free_space"](node, dict(dict(FULL, learner=True), **facts), lead or {})

    def test_only_a_follow_that_a_new_copy_would_help_is_reported(self):
        self.assertTrue(self.full())
        self.assertTrue(self.full(db=16100000))
        for facts in (dict(db=15000000), dict(db_in_use=16000000), dict(learner=False), dict(quota=-1),
                      dict(quota=2 * 1024 ** 3), dict(db_in_use=0)):
            with self.subTest(facts=facts):
                self.assertEqual(self.full(**facts), "")

    def test_freed_pages_count_as_in_use_until_the_next_write(self):
        # Seen with etcd 3.7.4 after `compact` and, on the lead, `defrag`, while no client wrote.
        self.assertIn("139.3 kB of it in use", self.full(db=16785408, db_in_use=14274560, lead=dict(db_in_use=139264)))
        self.assertEqual(self.full(db=16785408, db_in_use=14274560, lead=dict(db_in_use=14274560)), "")

    def test_an_etcd_that_does_not_report_its_quota(self):
        self.assertTrue(self.full({"quota-backend-bytes": 16777216}, quota=None))
        self.assertTrue(self.full({"quota-backend-bytes": "16777216"}, quota=None))
        self.assertEqual(self.full(None, quota=None), "")               # etcd's default is 2 GiB
        self.assertTrue(self.full(None, quota=None, db=2 * 1024 ** 3))

    def status(self, me, peer):
        node = mock.Mock(st={"peer": "b", "role": "lead", "had_follower": True}, mnt="")
        node.member.return_value = "a"
        out = io.StringIO()
        with mock.patch.dict(tool["cmd_status"].__globals__, {
            "Node": lambda *a: node, "both": lambda *a: ((me, ""), (peer, "")), "refresh": lambda *a: None,
            "gen_record": lambda *a: {"gen": 1, "lead": "a"}, "canary": lambda *a: (1, 1), "cert_end": lambda _: 1e11,
        }), contextlib.redirect_stdout(out):
            rc = tool["cmd_status"](argparse.Namespace(json=False, timeout=1))
        return rc, out.getvalue()

    def test_status_names_the_follow_and_who_raised_the_alarm(self):
        both = dict(cluster_id="c", leader=11, term=4, version="3.7.4", revision=9, raft_index=9, applied=9, errors=[])
        lead = dict(both, member_id=11, role="lead", learner=False, is_leader=True, db=143400, db_in_use=100000, quota=16777216)
        follow = dict(both, member_id=8, role="follow", learner=True, is_leader=False, **FULL)
        rc, out = self.status(lead, dict(follow, db=400000))
        self.assertEqual((rc, out.splitlines()[-1]), (0, "HEALTHY"))
        rc, out = self.status(lead, follow)
        self.assertEqual((rc, out.splitlines()[-1]), (1, "DEGRADED"))
        self.assertIn("Run `etcdduet rejoin --yes --fresh` on b   <--", out)
        # The new copy would be as large as the file of the lead.
        rc, out = self.status(dict(lead, db=16700000), follow)
        self.assertEqual(rc, 1)
        self.assertIn("Run `etcdduet ctl -- defrag` on this node, then `etcdduet rejoin --yes --fresh` on b   <--", out)
        rc, out = self.status(dict(lead, errors=["memberID:8  alarm:NOSPACE "]), follow)
        self.assertIn("memberID:8 alarm:NOSPACE, raised by b, the follow. See \"Database space exceeded\"", out)
        rc, out = self.status(dict(lead, errors=["memberID:11 alarm:CORRUPT ", "memberID:99 alarm:NOSPACE "]), follow)
        self.assertIn("memberID:11 alarm:CORRUPT, raised by this node, the lead; memberID:99 alarm:NOSPACE, raised by another member.", out)


class ManualSwitch(unittest.TestCase):
    """Never remove a member based on stale, partial or aliased status."""
    def setUp(self):
        self.cmd = tool["cmd_switch"]
        self.node = mock.Mock()
        self.node.running.return_value = True
        self.node.st = {"peer": "b", "gen": 2, "role": "follow"}
        self.node.member.return_value = "a"
        self.args = argparse.Namespace(timeout=0.2)
        self.record = {"gen": 2, "lead": "b"}
        self.me = dict(cluster_id="c", member_id=11, role="follow", learner=True,
                       is_leader=False, leader=22, term=4, errors=[])
        self.peer = dict(cluster_id="c", member_id=22, role="lead", learner=False,
                         is_leader=True, leader=22, term=4, errors=[])
        self.voters = [dict(id=11, learner=False), dict(id=22, learner=False)]
        self.initial = [dict(id=11, learner=True), dict(id=22, learner=False)]
        self.local = dict(self.me, learner=False, role="lead", is_leader=True, leader=11, term=5)
        self.remote = dict(self.peer, role="voter", is_leader=False, leader=11, term=5)
        self.log = {"peer": 10, "local": 10}    # the lead's last entry after the marker, and what this node applied

    def run_switch(self, reads, membership):
        def sample(*args, **kwargs):
            if len(reads)>1:
                return reads.pop(0)
            return reads[0]
        def listing(*args, **kwargs):
            if len(membership)>1:
                return membership.pop(0)
            return membership[0]
        with mock.patch.dict(self.cmd.__globals__, {
            "Node": lambda _: self.node,
            "both": sample,
            "members": listing,
            "gen_record": lambda *args: self.record,
            "say": lambda *args: None,
            "facts": getattr(self, "facts", None) or (
                lambda _, where, *args: dict(self.local, raft_index=self.log[where], applied=self.log[where])),
        }), mock.patch("sys.stderr"):
            return self.cmd(self.args)

    def written(self):
        return [c[0][1:-1] for c in self.node.ctl.call_args_list]

    def test_refuse_a_follow_that_a_new_write_does_not_reach(self):
        # On an idle pair with a cut peer port both show the same revision, and one more vote would stop all writes.
        self.log["local"] = 9
        with self.assertRaises(SystemExit):
            self.run_switch([(self.me, self.peer), (self.local, self.remote)], [self.initial, self.voters])
        self.assertEqual(self.written(), [("put", "--", tool["KEY_MARK"])])
        self.node.save.assert_not_called()

    def test_refuse_a_follow_whose_file_is_at_the_quota_before_any_write(self):
        self.me.update(FULL)
        with self.assertRaises(SystemExit):
            self.run_switch([(self.me, self.peer)], [self.initial])
        self.node.ctl.assert_not_called()
        self.node.save.assert_not_called()

    def test_refuse_when_the_lead_accepts_no_write(self):
        self.node.ctl.side_effect = tool["EtcdError"]("peer", "context deadline exceeded")
        with self.assertRaises(SystemExit):
            self.run_switch([(self.me, self.peer)], [self.initial])
        self.assertEqual(self.written(), [("put", "--", tool["KEY_MARK"])])
        self.node.save.assert_not_called()

    def test_finish_with_two_voters_without_asking_for_the_marker(self):
        # Stopped after the promotion, and stopped after the transfer. This node votes: a refusal would not help it.
        self.log["local"] = 9
        for me, peer in ((dict(self.me, learner=False, role="voter"), self.peer), (self.local, self.remote)):
            self.node.reset_mock()
            with self.subTest(me=me["role"]):
                self.assertEqual(self.run_switch([(me, peer), (self.local, self.remote)], [self.voters]), 0)
                self.assertNotIn(("put", "--", tool["KEY_MARK"]), self.written())
                self.assertEqual(self.node.ctl.call_args_list[-2][0][1:3], ("member", "remove"))

    def test_refuse_unguarded_member_before_recording_intent(self):
        self.node.check_switch_launch.side_effect = SystemExit(1)
        with self.assertRaises(SystemExit):
            self.run_switch([(self.me, self.peer)], [self.initial])
        self.node.ctl.assert_not_called()
        self.node.save.assert_not_called()

    def test_refuse_invalid_pair_before_recording_intent(self):
        for bad, members in [
            (dict(self.peer,member_id=11), self.initial),
            (dict(self.peer,leader=0), self.initial),
            (dict(self.peer,errors=["quota alarm"]), self.initial),
            (self.peer, self.initial + [dict(id=33,learner=False)]),
            (self.peer, [dict(id=55,learner=True),self.initial[1]]),
            (self.peer, self.voters),
        ]:
            self.node.reset_mock()
            with self.subTest(bad=bad, members=members), self.assertRaises(SystemExit):
                self.run_switch([(self.me,bad)], [members])
            self.node.ctl.assert_not_called()
            self.node.save.assert_not_called()

    def test_interrupted_transfer_needs_two_concordant_views(self):
        for bad in [self.peer,dict(self.remote,cluster_id="other"),
                    dict(self.remote,member_id=77),dict(self.remote,term=4)]:
            self.node.reset_mock()
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                self.run_switch([(self.me,self.peer),(self.local,bad)],[self.initial,self.voters])
            self.assertFalse(any("remove" in call[0] for call in self.node.ctl.call_args_list))
            self.node.save.assert_not_called()

    def test_ambiguous_move_is_reconciled_once_without_repeating_membership_change(self):
        def interrupted(where,*cmd,**opts):
            if cmd[0] == "move-leader":
                raise tool["EtcdError"](where, "context deadline exceeded")
        self.node.ctl.side_effect = interrupted
        self.assertEqual(self.run_switch([(self.me,self.peer),(self.local,self.remote)],
                                         [self.initial,self.voters]), 0)
        calls = [c[0] for c in self.node.ctl.call_args_list]
        self.assertEqual(sum(("promote" in x) for x in calls), 1)
        self.assertEqual(sum(("move-leader" in x) for x in calls), 1)
        self.assertEqual(sum(("remove" in x) for x in calls), 1)
        self.node.save.assert_called_once()

    def slow_vote(self, answers):
        """Run a switch while this node answers `endpoint status` with these values of isLearner, the last one for good."""
        asked = []

        def status(_, where, *args):
            if where == "local" and ("member", "promote", "b") in [c[0][1:] for c in self.node.ctl.call_args_list]:
                self.assertFalse(any("move-leader" in c[0] for c in self.node.ctl.call_args_list))
                asked.append(answers.pop(0) if len(answers) > 1 else answers[0])
                if isinstance(asked[-1], Exception):
                    raise asked[-1]
                return dict(self.me, learner=asked[-1], raft_index=10, applied=10)
            return dict(self.local, raft_index=10, applied=10)
        with mock.patch.object(self, "facts", status, create=True):
            try:
                return self.run_switch([(self.me, self.peer), (self.local, self.remote)], [self.initial, self.voters]), asked
            except SystemExit as e:
                return e.code, asked

    def test_ask_for_the_lead_only_after_this_node_applied_its_vote(self):
        # etcd on a member that is still a learner in its own view drops the request to take over.
        rc, asked = self.slow_vote([True, tool["EtcdError"]("local", "context deadline exceeded"), True, False])
        self.assertEqual((rc, len(asked)), (0, 4))
        self.assertEqual(sum("move-leader" in c[0] for c in self.node.ctl.call_args_list), 1)

    def test_do_not_ask_for_the_lead_when_the_vote_is_never_applied(self):
        rc, asked = self.slow_vote([True])
        self.assertEqual(rc, 1)
        self.assertGreater(len(asked), 1)
        self.assertFalse(any("move-leader" in c[0] or "remove" in c[0] for c in self.node.ctl.call_args_list))
        self.node.save.assert_not_called()

    def test_switch_keeps_the_fork_history_of_earlier_promotes(self):
        fork = dict(cluster="c1", gen=2, revision=4)
        for record, forks in ((dict(self.record, forks=[fork]), [fork]),
                              (dict(self.record, how="promote", from_revision=4), [dict(gen=2, revision=4)]),
                              (self.record, None)):
            self.node.reset_mock()
            self.node.st["gen"] = 2
            self.record = record
            with self.subTest(record=record):
                self.assertEqual(self.run_switch([(self.me, self.peer), (self.local, self.remote)],
                                                 [self.initial, self.voters]), 0)
                stored = [json.loads(c[0][-1]) for c in self.node.ctl.call_args_list if tool["KEY_GEN"] in c[0]]
                self.assertEqual([r.get("forks") for r in stored], [forks])
                self.assertEqual((stored[0]["gen"], stored[0]["how"]), (3, "switch"))

    def test_malformed_timeouts_do_not_enter_live_path(self):
        for value in ("nan", "inf", "-1", "0", "100000"):
            p = subprocess.run([sys.executable,str(CLI),"switch","--timeout",value],
                               stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=3)
            self.assertEqual(p.returncode, 2, value)
            self.assertIn(b"--timeout",p.stderr)


class OperatorLock(unittest.TestCase):
    def test_busy_node_refuses_mutations_but_still_reports_health(self):
        with tempfile.TemporaryDirectory() as home:
            env = {"HOME": home, "PATH": home}
            options = ["--name", "test"]  # no container runtime on PATH
            with mock.patch.dict(os.environ, env):
                with tool["operation_lock"]("test"):
                    p = subprocess.run([sys.executable, str(CLI), "down"] + options, env=env,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
                    self.assertEqual(p.returncode, 1, p.stderr)
                    self.assertIn(b"busy", p.stderr)
                    p = subprocess.run([sys.executable, str(CLI), "check", "--json"] + options, env=env,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
                    self.assertIs(json.loads(p.stdout)["healthy"], False)
                    with tool["operation_lock"]("another-node"):
                        pass
                with tool["operation_lock"]("test"):
                    pass


class Snapshots(unittest.TestCase):
    def test_verify_backup_rejects_a_corrupt_or_incomplete_copy(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d, "backup.db")
            data = b"fixture" + b"\0" * (2 * 1024 * 1024 - 7)
            expected = hashlib.sha256(data).digest()
            for content, rc in ((data + expected, 0), (data[1:] + expected, 1),
                                (data + b"?" * 32, 1), (b"", 1), (expected, 1)):
                path.write_bytes(content)
                p = subprocess.run([sys.executable, str(CLI), "verify-backup", str(path)],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={"PATH": d})
                self.assertEqual(p.returncode, rc, p.stderr)
                self.assertNotIn(b"fixture", p.stdout + p.stderr)

    def test_restore_test_checks_integrity_before_using_a_runtime(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d, "bad.db")
            path.write_bytes(b"truncated backup")
            p = subprocess.run([sys.executable, str(CLI), "verify-backup", str(path), "--restore-test"],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={"PATH": d})
            self.assertEqual(p.returncode, 1, p.stderr)
            self.assertIn(b"truncated", p.stderr)
            self.assertNotIn(b"runtime", p.stderr)

    def test_restore_test_uses_only_disposable_networkless_containers(self):
        cid = "a" * 64
        reader = "b" * 64

        def simulate(argv, **kw):
            if argv[1] == "create":
                self.assertIn("--network=none", argv)
                self.assertIn("--pull=never", argv)
                self.assertNotIn("--privileged", argv)
                self.assertNotIn("/private/snapshot.db", argv)
                data = (reader if "--volumes-from" in argv else cid).encode()
            elif argv[1:3] == ["start", "-a"] and argv[3] == reader:
                data = b'{"revision": 32, "totalKey": 42}'
            else:
                data = b""
            return subprocess.CompletedProcess(argv, 0, data, b"")

        with mock.patch.object(subprocess, "run", side_effect=simulate) as run:
            result = tool["test_restore"]("podman", "etcd:local", "/private/snapshot.db")
        self.assertEqual(result["revision"], 32)
        calls = [c[0][0][1:] for c in run.call_args_list]
        self.assertIn(["cp", "/private/snapshot.db", cid + ":/snapshot.db"], calls)
        self.assertIn(["rm", "-f", "-v", reader], calls)
        self.assertIn(["rm", "-f", "-v", cid], calls)

    def test_restore_errors_also_remove_the_container_and_volume(self):
        cid = "b" * 64
        with mock.patch.object(subprocess, "run", side_effect=[
                subprocess.CompletedProcess([], 0, cid.encode(), b""),
                subprocess.CompletedProcess([], 1, b"", b"copy failed"),
                subprocess.CompletedProcess([], 0, b"", b"")]) as run:
            with self.assertRaisesRegex(ValueError, "copy failed"):
                tool["test_restore"]("docker", "etcd:local", "/backup.db")
        self.assertEqual(run.call_args[0][0], ["docker", "rm", "-f", "-v", cid])


class Preview(unittest.TestCase):
    def test_first_up_preview_never_writes_credentials_data_or_removes_the_config_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "conf"
            config.mkdir(mode=0o755)
            saved = config / "keep"
            saved.write_text("unrelated content")
            previous_mode = config.stat().st_mode
            secret = root / "secret"
            secret.write_text(json.dumps(dict(etcdduet=1, cluster="test", hosts=["one", "two"],
                                              tls={f: "fixture" for f in tool["TLS_FILES"]},
                                              root_password="fixture")))
            secret.chmod(0o600)
            args = [sys.executable, str(CLI), "up", "--dry-run", "--role", "lead", "--runtime", "podman",
                    "--peer", "two", "--advertise", "one", "--secret-file", str(secret),
                    "--data", str(root / "data"), "--conf", str(config)]
            p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn(b"--network none", p.stdout)
            self.assertNotIn(b"fixture", p.stdout)
            self.assertIn(b"-p 127.0.0.1:2379:2379", p.stdout)
            self.assertIn(b"-p 127.0.0.1:2380:2380", p.stdout)
            ports = ["--publish", "192.0.2.1:2379:2379", "--publish", "192.0.2.1:2380:2380"]
            explicit = subprocess.check_output(args + ports)
            self.assertNotIn(b"-p 127.0.0.1:", explicit)
            self.assertIn(b"-p 192.0.2.1:2380:2380", explicit)
            self.assertIn(b"-p 192.0.2.1:2379:2379", explicit)
            self.assertTrue(saved.exists(), "a preview removed an existing directory")
            self.assertEqual(saved.read_text(), "unrelated content")
            self.assertEqual(list(config.iterdir()), [saved])
            self.assertEqual(config.stat().st_mode, previous_mode)
            self.assertFalse((root / "data").exists())

    def test_existing_node_wont_ignore_changed_port_mappings(self):
        with tempfile.TemporaryDirectory() as d:
            state = Path(d, "state.json")
            current = dict(name="site", initialised=True, role="lead", data="data",
                           publish=["2379:2379", "2380:2380"], image="fixture")
            state.write_text(json.dumps(current))
            cmd = [sys.executable, str(CLI), "up", "--name", "site", "--conf", d, "--dry-run",
                   "--publish", "192.0.2.1:2379:2379", "--publish", "192.0.2.1:2380:2380"]
            p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
            self.assertNotEqual(p.returncode, 0)
            self.assertIn(b"saved port", p.stderr)
            self.assertEqual(json.loads(state.read_text()), current)

    def test_existing_node_never_ignores_another_image(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp, "state.json")
            state.write_text(json.dumps(dict(name="test", initialised=True, role="lead", data="test-data", publish=[], image="old:1")))
            # A runtime that has this node's container, stopped.
            fake = Path(tmp, "bin", "docker")
            fake.parent.mkdir()
            fake.write_text("#!/bin/sh\n[ \"$1 $3\" = 'image gone:3' ] && exit 1\necho '%s|exited|now|false|[no]'\n" % ("a" * 64))
            fake.chmod(0o755)
            before = state.read_text()

            def up(*more, **env):
                return subprocess.run([sys.executable, str(CLI), "up", "--name", "test", "--runtime", "docker", "--conf", tmp, *more],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=9,
                                      env=dict(os.environ, PATH=str(fake.parent) + ":" + os.environ["PATH"], **env))
            p = up("--dry-run", "--image", "new:2")
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn(b"up --image new:2 --set-image", p.stderr)
            self.assertEqual(up("--dry-run", "--set-image").returncode, 1)
            p = up("--dry-run", "--image", "new:2", "--set-image")
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn(b" new:2 etcd ", p.stdout)
            # The variable is the default of a first start, not an order to change a node.
            self.assertIn(b" old:1 etcd ", up("--dry-run", ETCDDUET_IMAGE="new:2").stdout)
            p = up("--image", "new:2", "--set-image")
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn(b"Run `etcdduet down` first", p.stderr)
            p = up("--image", "gone:3", "--set-image")
            self.assertEqual(p.returncode, 1, p.stdout)
            self.assertIn(b"not on this host", p.stderr)
            self.assertEqual(state.read_text(), before)

    def test_existing_node_preview_does_not_save_a_less_restrictive_boot_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp, "state.json")
            original = dict(name="test", initialised=True, role="lead", data="test-data", publish=[],
                            image="fixture", when_peer_unreachable="refuse")
            state.write_text(json.dumps(original))
            args = [sys.executable, str(CLI), "up", "--name", "test", "--runtime", "podman", "--dry-run",
                    "--conf", tmp, "--when-peer-unreachable", "start", "--peer-fenced", "INC-7"]
            p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(json.loads(state.read_text()), original)


class Shutdown(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.args = argparse.Namespace(runtime="docker", name="sample", conf=directory.name, data="sample-data")
        Path(directory.name, "state.json").write_text(json.dumps(
            dict(name="sample", runtime="docker", data="sample-data", initialised=True)))
        self.changes = []
        self.running = True
        self.missing = False
        self.failure = ""
        self.removed = set()

    def runtime(self, cmd, **opts):
        action = cmd[1]
        rc, data = 0, b""
        if self.failure == "runtime":
            return subprocess.CompletedProcess(cmd, 1, b"", b"unavailable")
        if action == "container" and cmd[2] == "ls":
            return subprocess.CompletedProcess(cmd, 0, b"", b"")
        if action == "container" and cmd[2] == "inspect":
            name = cmd[-1]
            names = {'sample': ['/etc/etcdduet', '/etcd-data']}
            ids = {n: ("%064x" % (i + 1)) for i, n in enumerate(names)}
            name = next((n for n, cid in ids.items() if name == cid), name)
            if self.missing or name in self.removed:
                return subprocess.CompletedProcess(cmd, 1, b"", b"missing")
            mounts = [] if self.failure == "other" else [dict(Destination=p) for p in names[name]]
            data = json.dumps([dict(Id=ids[name], Name="/" + name, Mounts=mounts,
                                   State=dict(Status="running" if self.running else "exited"))]).encode()
        else:
            self.changes.append(cmd[1:])
            rc = int(action == self.failure)
            if action == "stop" and not rc and self.failure != "still running":
                self.running = False
            if action == "rm" and not rc:
                self.removed.add(cmd[-1])
        return subprocess.CompletedProcess(cmd, rc, data, b"error")

    def down(self):
        with mock.patch.object(subprocess, "run", side_effect=self.runtime), \
             mock.patch("shutil.which", return_value="docker"), mock.patch("builtins.print"):
            return tool["cmd_down"](self.args)

    def test_runtime_or_stop_failure_never_reports_success_or_forces_removal(self):
        for failure in ("runtime", "other", "stop", "still running", "rm"):
            with self.subTest(failure=failure):
                self.failure, self.running, self.changes = failure, True, []
                with self.assertRaises(SystemExit) as e:
                    self.down()
                self.assertEqual(e.exception.code, 1)
                if failure in ("runtime", "other"):
                    self.assertEqual(self.changes, [])
                if failure != "rm":
                    self.assertFalse(any(cmd[0] == "rm" for cmd in self.changes))
                for cmd in self.changes:
                    self.assertNotIn("-f", cmd)

    def test_only_a_confirmed_stopped_container_is_removed_by_id(self):
        self.assertEqual(self.down(), 0)
        self.assertTrue(any(cmd[0] == "rm" for cmd in self.changes))
        for cmd in self.changes:
            self.assertRegex(cmd[-1], "^[0-9a-f]{64}$")
            self.assertNotIn("-f", cmd)

    def test_an_already_absent_container_does_not_require_a_stop(self):
        self.missing = True
        self.assertEqual(self.down(), 0)
        self.assertEqual(self.changes, [])

    def test_rejects_path_components_in_node_names_before_opening_state(self):
        with tempfile.TemporaryDirectory() as home:
            cmd = [sys.executable, str(CLI), "down", "--name", "../elsewhere", "--runtime", "docker"]
            p = subprocess.run(cmd, env={"PATH": "", "HOME": home}, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(p.returncode, 2)
            self.assertIn(b"--name", p.stderr)



class UnitSettings(unittest.TestCase):
    def test_multiline_quadlet_values_are_refused_before_opening_the_config_directory(self):
        with tempfile.TemporaryDirectory() as home:
            cmd = [sys.executable, "-B", str(CLI), "quadlet", "--out", "unit\nvalue"] + []
            p = subprocess.run(cmd, env={"HOME": home, "PATH": ""}, cwd=home, timeout=5,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(p.returncode, 2)
            self.assertIn(b"line", p.stderr)
            self.assertFalse(list(Path(home).iterdir()))


class DockerBindMount(unittest.TestCase):
    def node(self, user="1010:1011", data="/srv/test-data", runtime="docker"):
        n = object.__new__(tool["Node"])
        n.name = "test"
        n.rt = runtime
        n.conf = "/test"
        n.mnt = "/test/fixtures"
        n.st = dict(image="etcd", data=data, publish=[], network=[], host_user=user,
                    peer="node-a", client_port=2379)
        n._logdrv = "none"
        n._running = False
        return n

    def test_server_initial_learner_offline_ctl_and_restore_share_identity(self):
        n = self.node()
        with mock.patch.object(subprocess, "run") as run:
            n.util("snapshot", "status", "/test")
        for cmd in (n.run_cmd(), n.run_cmd(isolated=True), n.ctl_argv("peer", ["member", "list"], 2),
                    run.call_args[0][0]):
            self.assertEqual(cmd.count("--user"), 1)
            self.assertEqual(cmd[cmd.index("--user") + 1], "1010:1011")
            self.assertLess(cmd.index("--user"), cmd.index("etcd"))

    def stopped_during_exec(self, cmd, status="exited", where="peer", fails=False, **kw):
        n = self.node()
        n._running = True
        n.container = mock.Mock(return_value=status)
        calls = []

        def run(argv, **options):
            calls.append(argv)
            if argv[1] == "exec" or fails:
                return subprocess.CompletedProcess(argv, 1, b"", b"member is not running")
            return subprocess.CompletedProcess(argv, 0, b"{}", b"")

        with mock.patch.object(subprocess, "run", run):
            if fails:
                with self.assertRaises(tool["EtcdError"]):
                    n.ctl(where, *cmd, **kw)
            else:
                self.assertEqual(n.ctl(where, *cmd, **kw), {})
        return calls

    def test_removed_member_can_exit_during_peer_lookup_with_default_via(self):
        for cmd in (("endpoint", "status"), ("get", "--consistency=s", "--", "gen"),
                    ("member", "list"), ("endpoint", "hashkv", "--rev=2")):
            with self.subTest(cmd=cmd):
                first, second = self.stopped_during_exec(cmd, via=None)
                self.assertEqual([first[1], second[1]], ["exec", "run"])
                self.assertIn("ETCDCTL_ENDPOINTS=https://node-a:2379", second)
                self.assertIn("1010:1011", second)
                self.assertNotIn("/srv/test-data", " ".join(second))
                self.assertEqual(first[first.index("etcdctl"):], second[second.index("etcdctl"):])

    def test_peer_retry_is_bounded_and_requires_an_exited_local_member(self):
        cmd = ("endpoint", "status")
        for args in (dict(via="isolated"), dict(where="local"), dict(status=""),
                     dict(status="paused"), dict(status="running"), dict(status="restarting")):
            with self.subTest(args=args):
                self.assertEqual(len(self.stopped_during_exec(cmd, fails=True, **args)), 1)
        calls = self.stopped_during_exec(cmd, fails=True, via=None)
        self.assertEqual([v[1] for v in calls], ["exec", "run"])

    def test_peer_mutations_are_never_replayed_after_a_lost_reply(self):
        for cmd in (("put", "x", "v"), ("member", "add", "a"), ("member", "remove", "abc"),
                    ("member", "promote", "abc"), ("move-leader", "abc"), ("unknown",)):
            with self.subTest(cmd=cmd):
                self.assertEqual(len(self.stopped_during_exec(cmd, fails=True)), 1)

    def test_previous_setups_keep_their_existing_identity(self):
        n = self.node()
        del n.st["host_user"]
        self.assertNotIn("--user", n.run_cmd())

    def test_invalid_identity_and_unsupported_mount_cannot_start(self):
        for args in (dict(user="root"), dict(user="1:2 --other"), dict(user="0:0"),
                     dict(runtime="podman"), dict(data="named-volume")):
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.node(**args).run_cmd()


if __name__ == "__main__":
    unittest.main()
