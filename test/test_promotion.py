"""Recovery must require a fresh, state-bound decision by the operator."""

import argparse
import base64
import json
import contextlib
import io
import os
import re
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CLI = Path(__file__).resolve().parents[1] / "bin" / "etcdduet"
tool = runpy.run_path(str(CLI))


class PromotionConfirmation(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.root = Path(home.name)
        env = mock.patch.dict(os.environ, HOME=home.name)
        env.start()
        self.addCleanup(env.stop)
        self.view = {"name": "node-b", "peer": "node-a", "position": 42, "mode": "standard"}
        self.request = dict(
            name="node-b", plan=True, confirm=None, peer_fenced=None, accept_data_loss=False
        )

    def gate(self, args, state=None, now=10_000):
        gate = tool["promotion_gate"]
        with mock.patch.dict(gate.__globals__, promotion_time=lambda: (now, now)):
            return gate(argparse.Namespace(**args), self.view if state is None else state)

    def plan(self, **changes):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertFalse(self.gate(dict(self.request, **changes)))
        match = re.search(r"^Confirmation code: ([0-9a-f]{24})$", out.getvalue(), re.M)
        self.assertIsNotNone(match)
        return dict(
            self.request, plan=False, peer_fenced="INC-37", accept_data_loss=True, confirm=match[1]
        )

    def refuse(self, *args, **kw):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
            self.gate(*args, **kw)
        self.assertEqual(exc.exception.code, 1)

    def test_cli_removes_the_live_peer_override(self):
        result = subprocess.run(
            [sys.executable, str(CLI), "promote", "--help"], capture_output=True, text=True, check=True
        )
        self.assertNotIn("--force", result.stdout)
        for flag in ("--plan", "--confirm", "--peer-fenced", "--accept-data-loss"):
            self.assertIn(flag, result.stdout)

    def test_manual_examples_keep_planning_and_confirmation_separate(self):
        # Inspect examples as text. Never run contributor-supplied commands.
        root = CLI.parents[1]
        for path in ("README.md", "README.ko.md", "docs/recovery.md",
                     "docs/recovery.ko.md", "examples/README.md"):
            with self.subTest(path=path):
                text = (root / path).read_text(encoding="utf-8")
                blocks = re.findall(r"^```sh\n(.*?)^```$", text, re.MULTILINE | re.DOTALL)
                approvals = [b for b in blocks if ' --confirm "$CODE"' in b]
                self.assertTrue(approvals)
                for block in approvals:
                    self.assertNotIn("--plan", block)
                    self.assertIn("test -t 0", block)
                    self.assertIn("IFS= read -r CODE || exit 1", block)
                    self.assertIn("IFS= read -r RECORD || exit 1", block)
                    self.assertIn('--peer-fenced "$RECORD" --accept-data-loss', block)

    def test_no_plan_is_never_confirmation(self):
        self.refuse(dict(self.request, plan=False, accept_data_loss=True))
        self.refuse(
            dict(self.request, plan=False, accept_data_loss=True, peer_fenced="INC-37", confirm="0" * 24)
        )
        for change in (dict(accept_data_loss=True), dict(peer_fenced="INC-37"), dict(confirm="a" * 24)):
            self.refuse(dict(self.request, **change))
        self.assertFalse(list(self.root.rglob("*.json")))

    def test_confirm_requires_a_separate_fencing_record_and_loss_acceptance(self):
        apply = self.plan()
        self.refuse(dict(apply, accept_data_loss=False))
        for value in (None, "", "yes", "true", "INC 37", "INC-37\n", "a" * 129):
            self.refuse(dict(apply, peer_fenced=value))
        for value in (None, "", "bad", "한글", apply["confirm"][:-1]):
            self.refuse(dict(apply, confirm=value))
        self.assertTrue(self.gate(apply))

    def test_consumed_exactly_once(self):
        apply = self.plan()
        self.assertTrue(self.gate(apply))
        self.assertEqual(list(self.root.rglob("*.json")), [])
        self.refuse(apply)

    def test_second_preview_supersedes_the_first(self):
        first, second = self.plan(), self.plan()
        self.assertNotEqual(first["confirm"], second["confirm"])
        self.refuse(first)
        self.assertTrue(self.gate(second))

    def test_rejects_changed_peer_position_mode_name_and_wrong_target(self):
        for key in self.view:
            self.refuse(self.plan(), state=dict(self.view, **{key: "changed"}))
        self.refuse(dict(self.plan(), name="node-a"))

    def test_expires_after_five_minutes_or_a_clock_rollback(self):
        for now in (9_999, 10_300, 10_301):
            self.refuse(self.plan(), now=now)
        self.assertTrue(self.gate(self.plan(), now=10_299))

    def test_confirmation_compares_the_system_clock_across_separate_processes(self):
        clock = tool["promotion_time"].__globals__["time"]
        # Older Python on macOS counts monotonic() from process start.
        with mock.patch.object(clock, "monotonic", return_value=0.1):
            with mock.patch.object(clock, "clock_gettime_ns", return_value=9_123_999_000_000, create=True) as read:
                self.assertEqual(tool["promotion_time"]()[1], 9123)
                read.assert_called_once_with(clock.CLOCK_MONOTONIC)

    def test_legacy_clock_still_reads_absolute_monotonic_seconds(self):
        sample = tool["promotion_time"]
        old = argparse.Namespace(
            CLOCK_MONOTONIC=7,
            time=lambda: 42.6,
            clock_gettime=mock.Mock(return_value=9_123.75),
            monotonic=mock.Mock(side_effect=AssertionError("process-relative clock")),
        )
        with mock.patch.dict(sample.__globals__, time=old):
            self.assertEqual(sample(), (42, 9123))
        old.clock_gettime.assert_called_once_with(7)
        old.monotonic.assert_not_called()

    def test_clock_failure_refuses_before_publishing_or_consuming_a_confirmation(self):
        gate = tool["promotion_gate"]
        broken = [
            argparse.Namespace(time=lambda: 42),
            argparse.Namespace(CLOCK_MONOTONIC=1, time=lambda: 0, clock_gettime_ns=lambda c: 9),
            argparse.Namespace(CLOCK_MONOTONIC=1, time=lambda: 42, clock_gettime_ns=lambda c: -1),
            argparse.Namespace(CLOCK_MONOTONIC=1, time=lambda: 42),
            argparse.Namespace(CLOCK_MONOTONIC=1, time=lambda: 42,
                               clock_gettime=mock.Mock(return_value=float("inf"))),
            argparse.Namespace(CLOCK_MONOTONIC=1, time=lambda: 42,
                               clock_gettime_ns=mock.Mock(side_effect=OSError("clock failed")),
                               clock_gettime=mock.Mock(side_effect=AssertionError("unexpected fallback"))),
        ]
        apply = self.plan()
        (path,) = self.root.rglob("*.json")
        original = path.read_bytes()
        for clock in broken:
            for request in (self.request, apply):
                with self.subTest(clock=clock, preview=request["plan"]):
                    err = io.StringIO()
                    with mock.patch.dict(gate.__globals__, time=clock), contextlib.redirect_stderr(err):
                        with self.assertRaises(SystemExit) as exc:
                            gate(argparse.Namespace(**request), self.view)
                    self.assertEqual(exc.exception.code, 1)
                    self.assertIn("clock", err.getvalue().lower())
                    self.assertEqual(path.read_bytes(), original)

    def test_either_clock_can_expire_a_plan(self):
        gate = tool["promotion_gate"]
        for clocks in ((10_000, 10_301), (10_301, 10_000), (10_000, 0)):
            args = argparse.Namespace(**self.plan())
            with mock.patch.dict(gate.__globals__, promotion_time=mock.Mock(return_value=clocks)):
                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                    gate(args, self.view)

    def test_private_file_and_no_cleartext_topology(self):
        self.plan()
        (path,) = self.root.rglob("*.json")
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        self.assertNotIn("node-a", path.read_text())
        self.assertNotIn("node-b", path.read_text())

    def test_unsafe_or_unreadable_record_never_grants_permission(self):
        for case in ("link", "hardlink", "group", "damaged", "fifo", "large", "directory"):
            with self.subTest(case=case):
                apply = self.plan()
                (path,) = self.root.rglob("*.json")
                other = self.root / ("other-" + case)
                if case == "link":
                    path.rename(other)
                    path.symlink_to(other)
                elif case == "hardlink":
                    os.link(path, other)
                elif case == "group":
                    path.chmod(0o640)
                elif case == "damaged":
                    path.write_text("[]")
                elif case == "large":
                    path.write_text(path.read_text() + " " * 8192)
                elif case == "directory":
                    path.parent.chmod(0o770)
                else:
                    path.unlink()
                    os.mkfifo(path)
                self.refuse(apply)
                if case == "link":
                    self.assertTrue(other.exists())
                path.parent.chmod(0o700)
                if os.path.lexists(path):
                    path.unlink()

    def test_failed_consumption_cannot_authorize_mutation(self):
        apply = self.plan()
        with mock.patch.object(os, "unlink", side_effect=PermissionError("busy")):
            self.refuse(apply)


class EtcdPromotion(unittest.TestCase):
    def setUp(self):
        self.command = tool["cmd_promote"]
        self.args = argparse.Namespace(
            name="candidate",
            accept_data_loss=True,
            force=False,
            plan=False,
            confirm="a" * 24,
            peer_fenced="INC-27",
            bump_revision=1000,
            from_db=False,
            quadlet=False,
        )
        self.st = dict(
            role="follow",
            initialised=True,
            name="candidate",
            gen=2,
            cluster_id="cafe",
            peer="first",
            dir="gen-2",
            dirs=["gen-2"],
            advertise="second",
            data="data",
            peer_port=2380,
        )
        self.local = dict(
            member_id=17,
            role="follow",
            learner=True,
            revision=8,
            cluster_id="cafe",
            term=2,
            raft_index=21,
            applied=21,
        )
        self.rec = dict(gen=2, lead="first")
        self.node = mock.Mock(st=self.st, rt="podman")
        self.node.name = "candidate"
        self.node.running.return_value = True
        self.node.member.return_value = "second"
        self.node.util.return_value = subprocess.CompletedProcess(
            args=[], returncode=0, stdout=b'{"hash":1234,"revision":8,"totalKey":2}', stderr=b""
        )
        self.snapshot = mock.Mock()
        self.node.ctl = self.snapshot
        self.missing = (
            None,
            "Failed to get the status of endpoint https://first:2379 (context deadline exceeded)",
        )
        self.probe = mock.Mock(return_value=self.missing)
        self.port = mock.Mock(return_value=None)
        self.gate = mock.Mock(return_value=True)
        self.start = mock.Mock(side_effect=AssertionError("unexpected recovery"))
        self.node.start = self.start
        self.factory = mock.Mock(return_value=self.node)
        self.identity = mock.Mock(return_value=["a" * 64, "running", "2026-07-23", "false", "no"])
        self.local_facts = mock.Mock(return_value=self.local)
        patches = mock.patch.dict(
            self.command.__globals__,
            Node=self.factory,
            facts=self.local_facts,
            try_facts=self.probe,
            peer_port_probe=self.port,
            promotion_gate=self.gate,
            gen_record=lambda *a: self.rec,
            recovery_process=self.identity,
            say=mock.Mock(),
            die=mock.Mock(side_effect=SystemExit(1)),
        )
        patches.start()
        self.addCleanup(patches.stop)

    def refuse(self):
        with self.assertRaises((SystemExit, tool["EtcdError"])):
            self.command(self.args)
        self.start.assert_not_called()
        self.node.save.assert_not_called()

    def test_plan_never_stops_or_snapshots_a_running_learner(self):
        self.gate.return_value = False
        self.assertEqual(self.command(self.args), 0)
        self.gate.assert_called_once()
        self.snapshot.assert_not_called()
        self.node.stop.assert_not_called()

    def test_supervised_and_raw_files_are_distinct_recovery_modes(self):
        self.gate.return_value = False
        self.args.quadlet = True
        self.refuse()
        self.args.from_db = True
        self.identity.return_value = None
        self.refuse()
        self.args.from_db = self.args.quadlet = False
        for auto, restart in (("true", "no"), ("false", "always"), ("false", "on-failure")):
            self.identity.return_value = ["a" * 64, "running", "2026-07-23", auto, restart]
            self.refuse()
        self.gate.assert_not_called()

    def test_restart_of_the_unit_between_review_and_confirmation_blocks_mutation(self):
        self.args.quadlet = True
        self.identity.return_value = ["a" * 64, "running", "2026-07-23", "true", "no"]
        owner = mock.Mock(side_effect=["a" * 32, "b" * 32])
        with mock.patch.dict(self.command.__globals__, unit_owner=owner):
            self.refuse()
        self.assertEqual(owner.call_count, 2)
        self.snapshot.assert_not_called()
        self.node.stop.assert_not_called()

    def test_confirmed_quadlet_recovery_requires_unit_and_container_both_stopped(self):
        self.args.quadlet = True
        self.identity.return_value = ["a" * 64, "running", "2026-07-23", "true", "no"]
        self.node.new_dir.return_value = "gen-3"
        manager = mock.Mock()
        with mock.patch.dict(
            self.command.__globals__,
            unit_owner=lambda *args: "a" * 32,
            stop_unit=manager,
            unit_inactive=mock.Mock(),
        ):
            self.refuse()
        manager.assert_called_once()
        self.node.stop.assert_not_called()

    def test_disagreement_on_either_port_or_any_viable_peer_blocks_recovery(self):
        self.port.return_value = "cafe"
        self.refuse()
        self.port.return_value = None
        for result in ((self.local, ""), (None, "permission denied"), (None, "invalid reply")):
            self.probe.return_value = result
            self.refuse()
        self.gate.assert_not_called()

    def test_cannot_replace_a_live_snapshot_with_a_raw_database_on_failure(self):
        self.snapshot.side_effect = tool["EtcdError"]("local", "snapshot failed")
        self.refuse()
        self.node.stop.assert_not_called()
        self.node.util.assert_not_called()

    def test_refuses_restarted_learner_and_new_revision(self):
        self.identity.side_effect = [
            ["a" * 64, "running", "2026-07-23", "false", "no"],
            ["b" * 64, "running", "2026-07-24", "false", "no"],
        ]
        self.refuse()
        self.identity.side_effect = None
        self.local_facts.side_effect = [self.local, dict(self.local, revision=10)]
        self.refuse()
        self.node.stop.assert_not_called()
        self.snapshot.assert_not_called()

    def test_obsolete_generation_or_cluster_cannot_be_promoted(self):
        for changed in (
            dict(role="voter"),
            dict(cluster_id="123"),
            dict(member_id=0),
            dict(learner=False),
            dict(revision=0),
            dict(applied=0),
        ):
            self.local_facts.return_value = dict(self.local, **changed)
            self.refuse()
        self.local_facts.return_value = self.local
        self.rec.update(gen=3)
        self.refuse()
        self.gate.assert_not_called()

    def test_live_mode_requires_a_running_learner_and_disk_mode_requires_a_stopped_one(self):
        self.identity.return_value = None
        self.refuse()
        self.args.from_db = True
        self.identity.return_value = ["a" * 64, "running", "2026-07-23", "false", "no"]
        self.refuse()
        self.gate.assert_not_called()
        self.node.stop.assert_not_called()

    def test_offline_review_binds_the_database_hash_revision_and_bump(self):
        self.identity.return_value = None
        self.node.running.return_value = False
        self.args.from_db = True
        self.gate.return_value = False
        self.assertEqual(self.command(self.args), 0)
        view = self.gate.call_args[0][1]
        messages = [call.args[0] for call in self.command.__globals__["say"].call_args_list]
        self.assertTrue(any("Database hash 1234, 2 keys" in line for line in messages))
        self.assertEqual(view["position"]["hash"], 1234)
        self.assertEqual(view["position"]["revision"], 8)
        self.assertEqual(view["bump"], 1000)
        self.node.stop.assert_not_called()
        self.node.save.assert_not_called()

    def test_the_note_is_saved_before_the_configuration_of_the_new_lead(self):
        self.args.from_db = True
        self.identity.return_value = ["a" * 64, "exited", "2026-07-23", "false", "no"]
        self.node.new_dir.return_value = "gen-3"

        def save():
            self.assertEqual((self.st["role"], self.st["promoting"]["cluster"]), ("lead", "cafe"))
            self.node.write_config.assert_not_called()
            raise SystemExit(1)
        self.node.save.side_effect = save
        with self.assertRaises(SystemExit):
            self.command(self.args)
        self.node.save.assert_called_once()

    def test_peer_reappears_after_snapshot_before_shutdown(self):
        self.probe.side_effect = [self.missing, self.missing, (self.local, "")]
        self.refuse()
        self.snapshot.assert_called_once()
        self.node.stop.assert_not_called()

    def test_refuse_recovery_if_snapshot_has_a_different_revision(self):
        self.node.util.return_value.stdout = b'{"hash":1234,"revision":9,"totalKey":3}'
        self.refuse()
        self.snapshot.assert_called_once()
        self.node.stop.assert_not_called()

    def test_an_unrelated_learner_cannot_be_removed_on_join(self):
        leader = dict(self.local, role="lead", learner=False)
        self.rec.update(lead="first")
        member = dict(name="outsider", learner=True, id=18, peer_urls=["https://outside:2380"])
        with mock.patch.dict(
            self.command.__globals__, members=lambda *a: [dict(id=17), member], facts=lambda *a: leader,
            get_key=lambda *a: None,        # no `expand` in this cluster
        ):
            with self.assertRaises(SystemExit):
                tool["join_as_learner"](self.node, 1, "rejoin")
        self.snapshot.assert_not_called()

    def test_previously_saved_start_override_and_missing_follower_history_do_not_allow_boot(self):
        self.node.st.update(role="lead", when_peer_unreachable="start")
        self.local_facts.side_effect = tool["EtcdError"]("peer", "context deadline exceeded")
        for seen in (True, False):
            self.node.st["had_follower"] = seen
            allowed, _ = tool["guard"](self.node)
            self.assertFalse(allowed)


class QuadletIdentity(unittest.TestCase):
    def setUp(self):
        self.node = mock.Mock(rt="podman")
        self.node.name = "candidate"
        self.process = ["a" * 64, "running", "2026-05-18 00:30:26 +0000 UTC", "true", "no"]
        self.details = dict(
            Id="candidate.service",
            LoadState="loaded",
            ActiveState="active",
            SubState="running",
            MainPID="221",
            UnitFileState="generated",
            InvocationID="1" * 32,
            Restart="no",
            Job="",
        )
        self.node.run.return_value = subprocess.CompletedProcess([], 0, b"221\n", b"")

    def test_only_the_matching_generated_unit_can_be_stopped(self):
        owner = tool["unit_owner"]
        with mock.patch.dict(owner.__globals__, unit_details=lambda _: self.details):
            self.assertEqual(owner(self.node, self.process), self.details["InvocationID"])
            self.assertIn(self.process[0], self.node.run.call_args[0])
        for change in (
            dict(Id="other.service"),
            dict(MainPID="222"),
            dict(ActiveState="inactive"),
            dict(SubState="start"),
            dict(UnitFileState="enabled"),
            dict(LoadState="error"),
            dict(Job="15"),
            dict(InvocationID=""),
            dict(Restart="always"),
        ):
            with (
                self.subTest(change=change),
                mock.patch.dict(owner.__globals__, unit_details=lambda _: dict(self.details, **change)),
                self.assertRaises(SystemExit),
            ):
                owner(self.node, self.process)

    def test_no_rescheduled_job_or_replaced_invocation_after_stop(self):
        check = tool["unit_inactive"]
        stopped = dict(self.details, ActiveState="inactive", SubState="dead", MainPID="0")
        with mock.patch.dict(check.__globals__, unit_details=lambda _: stopped):
            check(self.node, self.details["InvocationID"])
        for change in (
            dict(MainPID="1"),
            dict(Job="2"),
            dict(InvocationID="2" * 32),
            dict(ActiveState="failed"),
            dict(SubState="auto-restart"),
        ):
            with (
                self.subTest(change=change),
                mock.patch.dict(check.__globals__, unit_details=lambda _: dict(stopped, **change)),
                self.assertRaises(SystemExit),
            ):
                check(self.node, self.details["InvocationID"])

    def test_the_runtime_is_rechecked_after_unit_shutdown(self):
        stop = tool["stop_unit"]
        manager = mock.Mock(return_value=subprocess.CompletedProcess([], 0, b"", b""))
        with (
            mock.patch.dict(
                stop.__globals__,
                unit_owner=mock.Mock(return_value="1" * 32),
                unit_inactive=mock.Mock(),
                recovery_process=mock.Mock(return_value=self.process),
            ),
            mock.patch.object(subprocess, "run", manager),
            self.assertRaises(SystemExit),
        ):
            stop(self.node, self.process, "1" * 32)
        self.assertEqual(manager.call_args[0][0], ["systemctl", "--user", "stop", "candidate.service"])

    def test_implicit_podman_policy_only_counts_as_no_when_complete(self):
        inspect = tool["recovery_process"]
        header = "|".join(self.process[:3])
        for runtime, last in (
            ("docker", "|true|[]"),
            ("podman", "|true|"),
            ("podman", "|true|["),
            ("podman", "|true|[on-failure]"),
            ("podman", "|true|[always]"),
            ("podman", "|true|[<no value>]"),
            ("podman", "|true|[]|[]"),
        ):
            self.node.rt = runtime
            self.node.run.return_value.stdout = (header + last + "\n").encode()
            with self.subTest(runtime=runtime, last=last), self.assertRaises(SystemExit):
                inspect(self.node)
        for auto_remove in ("true", "false"):
            self.node.run.return_value.stdout = (header + "|" + auto_remove + "|[]\n").encode()
            self.assertEqual(inspect(self.node), self.process[:3] + [auto_remove, "no"])

    def test_field_parsing_preserves_podman_spaces_and_rejects_incomplete_lookups(self):
        p = tool["recovery_process"]
        self.node.run.return_value.stdout = ("|".join(self.process[:4]) + "|[no]\n").encode()
        self.assertEqual(p(self.node), self.process)
        self.node.run.return_value.stdout = ("|".join(self.process[:3]) + "\n").encode()
        with self.assertRaises(SystemExit):
            p(self.node)


class GenerationAtRestart(unittest.TestCase):
    """A later switch can happen while an interrupted promote still has a local note."""

    def setUp(self):
        self.node = mock.Mock(st={"role": "lead", "gen": 2, "peer": "a", "cluster_id": "a0",
                                  "promoting": {"cluster": "a0", "revision": 42, "bumped": 0}})
        self.node.member.return_value = "b"
        self.lead = {"role": "lead", "cluster_id": "b0", "member_id": 9, "revision": 42}
        self.header = dict(cluster_id=176, member_id=9, revision=43)
        self.record = dict(gen=1, lead="a")
        self.kv = dict(key=self.enc(tool["KEY_GEN"]), value=self.enc(json.dumps(self.record)),
                       version=1, create_revision=7, mod_revision=7)
        self.read = dict(header=self.header, count=1, kvs=[self.kv])

    @staticmethod
    def enc(value):
        return base64.b64encode(value.encode()).decode()

    def resume(self):
        return tool["finish_if_stopped"](self.node, self.lead)

    def test_unverified_revision_or_identity_never_authorizes_a_write(self):
        for reply in (
            dict(self.read, header={}), dict(self.read, count=True),
            dict(self.read, header=dict(self.header, member_id=8)),
            dict(self.read, header=dict(self.header, cluster_id=160)),
            dict(self.read, header=dict(self.header, revision=41)),
            dict(self.read, kvs=[dict(self.kv, key=self.enc("other"))]),
            dict(self.read, kvs=[dict(self.kv, mod_revision=None)]),
            dict(self.read, kvs=[dict(self.kv, mod_revision=0)]),
            dict(self.read, kvs=[dict(self.kv, mod_revision=44)]),
            dict(self.read, kvs=[dict(self.kv, mod_revision="7")]),
            dict(self.read, kvs=[dict(self.kv, mod_revision=True)]),
        ):
            with self.subTest(reply=reply):
                self.node.reset_mock()
                self.node.ctl.return_value = reply
                with self.assertRaises(tool["EtcdError"]):
                    self.resume()
                self.assertIn("promoting", self.node.st)
                self.node.save.assert_not_called()
                self.assertTrue(all(c.args[1] == "get" for c in self.node.ctl.call_args_list))

    def test_reading_a_later_switch_drops_only_the_local_note(self):
        self.kv.update(mod_revision=43, value=self.enc(json.dumps(dict(gen=3, lead="a"))))
        self.node.ctl.return_value = self.read
        self.assertIsNone(self.resume())
        self.assertNotIn("promoting", self.node.st)
        self.node.ctl.assert_called_once()

    def test_a_late_switch_wins_the_race(self):
        def ctl(where, action, *args, **kwargs):
            if action == "get":
                return self.read
            self.assertEqual(action, "txn")
            self.assertIn(('mod("%s") = "7"' % tool["KEY_GEN"]).encode(), kwargs["stdin"])
            return {"header": self.header}     # etcd omits succeeded on compare failure

        self.node.ctl.side_effect = ctl
        with self.assertRaises(tool["EtcdError"]):
            self.resume()
        self.assertIn("promoting", self.node.st)
        self.assertEqual(self.node.ctl.call_count, 2)

    def test_old_cluster_is_not_the_replacement(self):
        self.node.ctl.return_value = self.read
        self.lead.update(cluster_id="a0")
        self.header.update(cluster_id=160)
        with self.assertRaises(tool["EtcdError"]):
            self.resume()
        self.node.save.assert_not_called()
        self.assertIn("promoting", self.node.st)

    def test_the_first_completion_refuses_a_record_written_after_the_restore(self):
        self.node.ctl.return_value = dict(self.read, kvs=[dict(self.kv, mod_revision=43)])
        with self.assertRaises(tool["EtcdError"]):
            tool["finish_promotion"](self.node, self.lead, resume=False)
        self.assertIn("promoting", self.node.st)
        self.node.save.assert_not_called()
        self.assertEqual([c.args[1] for c in self.node.ctl.call_args_list], ["get"])

    def test_an_unexpected_record_in_the_approved_copy_is_reported_and_does_not_stop_the_recovery(self):
        """The new lead runs already. Stopping here left a writable lead that no command could finish."""
        rec = lambda **kw: dict(self.read, kvs=[dict(self.kv, value=self.enc(json.dumps(kw)))])
        for name, reply, revision, gen, note in (
            ("state.json is behind", rec(gen=3, lead="a"), 7, 4, "generation 3"),
            ("the lead under its other name", rec(gen=1, lead="10.0.0.1"), 7, 2, "names 10.0.0.1"),
            ("this node was the lead", rec(gen=1, lead="b"), 7, 2, "names b"),
            ("no record", dict(self.read, count=0, kvs=[]), 0, 2, "no generation record"),
        ):
            for resume in (False, True):
                with self.subTest(name, resume=resume):
                    self.setUp()
                    self.node.ctl.side_effect = [reply, dict(succeeded=True, header=dict(self.header, revision=44))]
                    out = io.StringIO()
                    with contextlib.redirect_stdout(out):
                        self.assertTrue(tool["finish_promotion"](self.node, self.lead, resume=resume))
                    self.assertIn(note, out.getvalue())
                    self.assertNotIn("promoting", self.node.st)
                    self.assertEqual(self.node.st["gen"], gen)
                    compare, put, _ = self.node.ctl.call_args.kwargs["stdin"].decode().split("\n\n")
                    self.assertEqual(compare, 'mod("%s") = "%d"' % (tool["KEY_GEN"], revision))
                    self.assertEqual(json.loads(json.loads(put.split(" ", 2)[2]))["gen"], gen)

    def test_a_lead_without_a_record_or_a_note_is_left_alone(self):
        del self.node.st["promoting"]
        self.node.ctl.return_value = dict(self.read, count=0, kvs=[])
        self.assertIsNone(self.resume())
        self.assertEqual([c.args[1] for c in self.node.ctl.call_args_list], ["get"])

    def test_no_unconditional_write_if_the_first_read_or_write_fails(self):
        failed = tool["EtcdError"]("local", "unavailable")
        for replies in ([failed], [self.read, failed], [self.read, {"header": self.header}]):
            with self.subTest(replies=replies):
                self.node.reset_mock()
                self.node.ctl.side_effect = replies
                with self.assertRaises(tool["EtcdError"]):
                    tool["finish_promotion"](self.node, self.lead, resume=False)
                self.assertIn("promoting", self.node.st)
                self.assertEqual([c.args[1] for c in self.node.ctl.call_args_list], ["get", "txn"][:len(replies)])

    def test_confirm_the_transaction_on_the_member_that_was_read(self):
        for response in ({"succeeded": True},
                         {"succeeded": True, "header": dict(self.header, cluster_id=160)},
                         {"succeeded": True, "header": dict(self.header, member_id=1)},
                         {"succeeded": True, "header": dict(self.header, revision=True)},
                         {"succeeded": True, "header": dict(self.header, revision=42)},
                         {"succeeded": 1, "header": dict(self.header, revision=44)}):
            with self.subTest(response=response):
                self.node.reset_mock()
                self.node.ctl.side_effect = [self.read, response]
                with self.assertRaises(tool["EtcdError"]):
                    self.resume()
                self.assertIn("promoting", self.node.st)
                self.assertEqual([c.args[1] for c in self.node.ctl.call_args_list], ["get", "txn"])

    def test_the_first_write_checks_the_modification_revision_too(self):
        self.node.ctl.side_effect = [self.read, dict(succeeded=True, header=dict(self.header, revision=44))]
        self.assertTrue(tool["finish_promotion"](self.node, self.lead, resume=False))
        self.assertEqual([c.args[1] for c in self.node.ctl.call_args_list], ["get", "txn"])
        self.assertNotIn("promoting", self.node.st)
        compare = self.node.ctl.call_args.kwargs["stdin"].splitlines()[0].decode()
        self.assertEqual(compare, 'mod("%s") = "7"' % tool["KEY_GEN"])

    def test_complete_the_record_under_its_observed_revision(self):
        self.node.ctl.side_effect = [self.read, dict(succeeded=True, header=dict(self.header, revision=44))]
        self.assertIn("generation 2", self.resume())
        self.assertNotIn("promoting", self.node.st)
        call = self.node.ctl.call_args_list[-1]
        self.assertEqual(call.args, ("local", "txn"))
        compare, success, failure = call.kwargs["stdin"].decode().split("\n\n")
        self.assertEqual(compare, 'mod("%s") = "7"' % tool["KEY_GEN"])
        self.assertFalse(failure.strip())
        self.assertTrue(success.startswith("put %s " % tool["KEY_GEN"]))
        rec = json.loads(json.loads(success.split(" ", 2)[2]))
        self.assertEqual((rec["lead"], rec["gen"], rec["from_revision"]), ("b", 2, 42))


class StoppedPromotion(unittest.TestCase):
    """The new cluster is complete before its generation record is. An interruption in between must not stay hidden."""

    def setUp(self):
        self.node = mock.Mock(st={"role": "lead", "gen": 2, "peer": "a", "cluster_id": "old",
                                  "promoting": {"cluster": "old", "revision": 42, "bumped": 1000000}})
        self.node.member.return_value = "b"
        self.record = {"gen": 1, "lead": "a"}
        self.lead = {"role": "lead", "cluster_id": "new", "member_id": 1}
        self.put = mock.Mock()
        self.written = 7        # the revision of the record: up to 42 it came with the restored copy
        self.names = [{"id": 1, "name": "b"}]
        patch = mock.patch.dict(tool["finish_if_stopped"].__globals__, put_gen=self.put, members=lambda *a: self.names,
                                promotion_record=lambda *a: (dict(self.record), self.written))
        patch.start()
        self.addCleanup(patch.stop)

    def test_up_completes_the_record_once(self):
        self.assertIn("generation 2", tool["finish_if_stopped"](self.node, self.lead))
        self.put.assert_called_once_with(self.node, "local", 2, "b", "promote", {
            "from_revision": 42, "bumped": 1000000, "forks": [{"cluster": "old", "gen": 2, "revision": 42}]}, expected=(self.lead, 7))
        self.assertEqual((self.node.st["cluster_id"], "promoting" in self.node.st), ("new", False))
        self.record = {"gen": 2, "lead": "b"}
        self.assertIsNone(tool["finish_if_stopped"](self.node, self.lead))
        self.put.assert_called_once()

    def test_a_note_of_an_earlier_version_is_not_needed_and_the_revision_is_not_invented(self):
        del self.node.st["promoting"]
        self.assertTrue(tool["finish_if_stopped"](self.node, self.lead))
        self.put.assert_called_once_with(self.node, "local", 2, "b", "promote", {}, expected=(self.lead, 7))

    def test_only_a_lead_whose_own_settings_say_so_takes_the_record(self):
        for st, role in (({"role": "follow"}, "lead"), ({"promoting": None, "gen": 1}, "lead"), ({}, "voter"), ({}, "follow")):
            with self.subTest(st=st, role=role):
                self.node.st = dict(self.node.st, role="lead", gen=2, promoting={"cluster": "old", "revision": 42, "bumped": 0}, **{})
                self.node.st.update(st)
                self.assertIsNone(tool["finish_if_stopped"](self.node, dict(self.lead, role=role)))
        self.put.assert_not_called()

    def test_the_old_lead_does_not_join_before_the_record_is_complete(self):
        join = tool["refuse_unrecorded"]
        self.node.st["peer"], self.node.member.return_value = "b", "a"
        with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as stop:
            join(self.node, self.lead, self.record)
        self.assertEqual(stop.exception.code, 1)
        self.assertIn("Run `etcdduet up` on b first", err.getvalue())
        join(self.node, self.lead, {"gen": 2, "lead": "b"})

    def test_another_name_for_the_peer_is_not_a_stopped_promotion(self):
        self.node.st["peer"], self.node.member.return_value = "node-a.example", "b"
        self.names = [{"id": 1, "name": "a"}, {"id": 2, "name": "b"}]
        tool["refuse_unrecorded"](self.node, self.lead, {"gen": 1, "lead": "a"})
        self.assertTrue(tool["unrecorded_lead"](self.node, "peer", self.lead, {"gen": 1, "lead": "b"}))
        # Any of three voting members can lead. The record keeps the first one.
        self.assertFalse(tool["unrecorded_lead"](self.node, "peer", self.lead, {"gen": 3, "lead": "b", "members": ["a", "b", "c"]}))

    def test_a_left_over_note_never_overwrites_a_later_record(self):
        self.written = 1000005
        for record in ({"gen": 2, "lead": "b"}, {"gen": 3, "lead": "b", "members": ["a", "b", "c"]}, {"gen": 3, "lead": "a"}):
            with self.subTest(record=record):
                self.node.st.update(promoting={"cluster": "old", "revision": 42, "bumped": 0})
                self.record = record
                self.assertIsNone(tool["finish_if_stopped"](self.node, self.lead))
                self.assertNotIn("promoting", self.node.st)
        self.put.assert_not_called()

    def guard(self, cid, peer=None, record=None):
        def facts(*a, **kw):
            if peer is None:
                raise tool["EtcdError"]("peer", "context deadline exceeded")
            return peer
        self.node.st["initialised"] = True
        with mock.patch.dict(tool["guard"].__globals__, facts=facts, peer_port_probe=lambda *a, **kw: cid,
                             gen_record=lambda *a, **kw: record, expansion=lambda *a: {"other": "c"}):
            return tool["guard"](self.node)[0]

    def test_the_old_lead_on_its_peer_port_never_lets_the_new_one_start(self):
        self.assertFalse(self.guard("old"))
        # After the new cluster was seen, the same answer means that the peer follows it.
        self.node.st["cluster_id"] = "new"
        self.assertTrue(self.guard("new"))
        self.assertFalse(self.guard("old"))

    def test_an_expansion_of_the_old_cluster_does_not_make_it_a_voter(self):
        self.node.st["expand"] = {"other": "c"}
        old = {"role": "lead", "learner": False, "cluster_id": "old", "member_id": 1}
        self.assertFalse(self.guard("old", old, {"gen": 1, "lead": "a"}))
        self.assertEqual(self.node.st["role"], "lead")


if __name__ == "__main__":
    unittest.main()
