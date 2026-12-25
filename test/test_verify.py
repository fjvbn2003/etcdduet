"""Verification must include writes visible at the start of the check."""

import argparse
import base64
import contextlib
import io
import json
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CLI = Path(__file__).resolve().parents[1] / "bin" / "etcdduet"
tool = runpy.run_path(str(CLI))
EtcdError = tool["EtcdError"]


def endpoint(member, revision, cluster="a"):
    return dict(
        member_id=member,
        revision=revision,
        cluster_id=cluster,
        role="lead" if member == 1 else "follow",
        leader=1,
        learner=member != 1,
        term=3,
        errors=[],
    )


def header(member, revision):
    return dict(member_id=member, revision=revision, cluster_id=10, raft_term=3)


def kv(key=b"a", revision=5):
    return dict(
        key=base64.b64encode(key).decode(),
        value="MQ==",
        create_revision=1,
        mod_revision=revision,
        version=1,
    )


class EndpointReply(unittest.TestCase):
    def setUp(self):
        self.node = mock.Mock()
        self.node.name = "test-lead"
        self.node.st = {"image": "fixture", "cluster_id": "a", "initialised": True, "role": "lead"}
        self.status = dict(header=header(1, 11), leader=1, raftIndex=12, raftAppliedIndex=12, raftTerm=3)

    def test_invalid_status_cannot_become_a_role(self):
        self.node.ctl.return_value = [{"Status": self.status}]
        self.assertEqual(tool["facts"](self.node, "local")["role"], "lead")
        for reply in ([], "error", [None], [{"Status": 5}], [{"Status": self.status}] * 2):
            self.node.ctl.return_value = reply
            with self.subTest(reply=reply), self.assertRaises(EtcdError):
                tool["facts"](self.node, "local")
        for invalid in (
            dict(header=None),
            dict(header=header(True, 11)),
            dict(header=header(0, 11)),
            dict(header=header(1, 0)),
            dict(isLearner="false"),
            dict(isLearner=True),
            dict(leader=1.5),
            dict(errors=""),
            dict(raftAppliedIndex=-1),
            dict(raftTerm=False),
        ):
            self.node.ctl.return_value = [{"Status": dict(self.status, **invalid)}]
            with self.subTest(invalid=invalid), self.assertRaises(EtcdError):
                tool["facts"](self.node, "peer")

    def test_bad_client_response_cannot_be_bypassed_by_a_raft_probe(self):
        guard = tool["guard"]
        self.node.ctl.return_value = [{"Status": {"isLearner": "true"}}]
        with mock.patch.dict(guard.__globals__, peer_port_probe=lambda _: "a"):
            self.assertFalse(guard(self.node)[0])

    def test_unreadable_generation_is_an_error(self):
        for reply in ([], {"kvs": [False]}, {"kvs": [{"value": "??"}]}, {"kvs": [{"value": "W10="}]}):
            self.node.ctl.return_value = reply
            with self.subTest(reply=reply), self.assertRaises(EtcdError):
                tool["gen_record"](self.node, "peer")

    def test_history_verification_uses_only_private_scratch_and_the_selected_members(self):
        with tempfile.TemporaryDirectory() as home:
            path = Path(home)
            self.node.conf = home
            self.node.z.return_value = ""
            self.node.container_user.return_value = []
            self.node.mounts.return_value = ["-v", "/certs:ro"]
            self.node.ctl_env.return_value = []
            self.node.endpoint.return_value = "https://peer.invalid:2379"
            side = dict(hash=1234, hash_revision=11, compact_revision=-1)
            first, second = endpoint(1, 11), endpoint(2, 11)
            authority = dict(side, header=header(1, 11))
            self.node.ctl.return_value = [{"HashKV": authority}]
            self.scratch = None
            self.response = json.dumps(side).encode()

            def invoke(*args, **kwargs):
                self.assertEqual(args[0], "run")
                self.assertNotIn(":/etcd-data", " ".join(args))
                self.assertIn("--rm", args)
                if "snapshot" in args:
                    root = next(a.split(":")[0] for a in args if a.startswith(home + "/"))
                    self.scratch = Path(root)
                    self.assertEqual(self.scratch.stat().st_mode & 0o777, 0o700)
                    (self.scratch / "verify.db").write_bytes(b"private contents")
                    return subprocess.CompletedProcess(args, 0, b"", b"")
                self.assertIn("none", args)
                self.assertNotIn("/certs:ro", args)
                return subprocess.CompletedProcess(args, 0, self.response, b"")

            self.node.run.side_effect = invoke
            command = tool["verify_hash"]
            read = mock.Mock(return_value=second)
            patch = mock.patch.dict(command.__globals__, facts=read)
            patch.start()
            self.addCleanup(patch.stop)
            result = command(self.node, first, second, 11)
            self.assertEqual(result["lead"], result["follow"])
            self.assertIsNone(result["file"])
            self.assertFalse(self.scratch.exists())
            for change in (dict(role="lead"), dict(member_id=7), dict(cluster_id="c"), dict(revision=10)):
                read.return_value = dict(second, **change)
                with self.subTest(change=change), self.assertRaises(EtcdError):
                    command(self.node, first, second, 11)
                self.assertEqual(list(path.iterdir()), [])
            read.return_value = second
            for reply in ([], [None], [{"HashKV": 5}], [{"HashKV": dict(side, header=header(7, 11))}]):
                self.node.ctl.return_value = reply
                with self.subTest(reply=reply), self.assertRaises(EtcdError):
                    command(self.node, first, second, 11)
                self.assertEqual(list(path.iterdir()), [])
            self.node.ctl.return_value = [{"HashKV": authority}]
            for response in (b"null", b"[]", b"not-json", b'["bad"]'):
                self.response = response
                with self.subTest(response=response), self.assertRaises(EtcdError):
                    command(self.node, first, second, 11)
                self.assertEqual(list(path.iterdir()), [])


class Verify(unittest.TestCase):
    def setUp(self):
        self.command = tool["cmd_verify"]
        self.node = mock.Mock()
        self.node.running.return_value = True
        self.args = argparse.Namespace(
            prefix=None, wait=0, keys_only=False, page=2000, limit=10, hash=False, json=True, min_keys=0
        )
        self.lead, self.follow = endpoint(1, 10), endpoint(2, 10)
        self.read = mock.Mock(return_value=(self.lead, self.follow))
        self.compare = mock.Mock(
            return_value=dict(keys=2, only_here=0, only_peer=0, differ=0, examples=[])
        )
        self.side = dict(hash=1, compact_revision=-1, hash_revision=10)
        self.hash = mock.Mock(
            return_value=dict(lead=self.side, follow=dict(self.side), snapshot_s=0.01, file="test.db")
        )
        patches = mock.patch.dict(
            self.command.__globals__,
            Node=lambda args: self.node,
            both=self.read,
            compare=self.compare,
            verify_hash=self.hash,
        )
        patches.start()
        self.addCleanup(patches.stop)

    def invoke(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            status = self.command(self.args)
        return status, json.loads(out.getvalue())

    def test_earlier_shared_history_cannot_pass(self):
        for reverse in (True, False):
            for self.args.hash in (False, True):
                with self.subTest(reverse=reverse, hash=self.args.hash):
                    pair = (self.lead, endpoint(2, 4))
                    self.read.return_value = pair[::-1] if reverse else pair
                    status, result = self.invoke()
                    self.assertEqual(status, 1)
                    self.assertFalse(result["identical"])
                    self.assertEqual(result["reason"], "lag")
                    self.assertEqual(result["target_revision"], 10)
                    self.assertIsNone(result["revision"])
                    self.compare.assert_not_called()
                    self.hash.assert_not_called()

    def test_waits_for_initial_target_without_chasing_new_writes(self):
        self.args.wait = 2
        self.read.side_effect = [(self.lead, endpoint(2, 5)), (endpoint(1, 30), endpoint(2, 12))]
        status, result = self.invoke()
        self.assertEqual(status, 0)
        self.assertEqual(result["target_revision"], 10)
        self.assertGreaterEqual(result["revision"], 10)
        self.assertLessEqual(result["revision"], 12)
        self.assertEqual(self.compare.call_count, 1)
        self.assertEqual(self.compare.call_args.args[2], result["revision"])

    def reject(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises((SystemExit, EtcdError)):
            self.invoke()

    def test_invalid_identity_or_zero_revision_cannot_match(self):
        for bad in [
            dict(cluster_id="0"),
            dict(revision=0),
            dict(member_id=0),
            dict(member_id=1),
            dict(errors=["alarm"]),
        ]:
            with self.subTest(bad=bad):
                self.read.return_value = (self.lead, dict(self.follow, **bad))
                self.reject()
        self.compare.assert_not_called()

    def test_abort_if_target_identity_changes_during_lag(self):
        self.args.wait = 2
        self.read.side_effect = [(self.lead, endpoint(2, 5)), (self.lead, endpoint(3, 10))]
        self.reject()
        self.compare.assert_not_called()

    def test_separate_clusters_still_get_a_diagnostic_but_never_pass(self):
        self.read.return_value = (self.lead, endpoint(2, 19, "b"))
        status, result = self.invoke()
        self.assertEqual(status, 1)
        self.assertFalse(result["same_cluster"])
        self.assertFalse(result["identical"])
        self.assertEqual(self.compare.call_count, 1)

    def test_an_empty_match_fails_when_a_minimum_is_given(self):
        self.compare.return_value["keys"] = 0
        self.assertEqual(self.invoke()[0], 0)
        self.args.min_keys = 1
        status, result = self.invoke()
        self.assertEqual(status, 2)
        self.assertEqual(result, dict(identical=False, error="below_min_keys", minimum=1, keys=0))
        self.compare.return_value["keys"] = 1
        self.assertEqual(self.invoke()[0], 0)

    def test_invalid_hashes_cannot_agree(self):
        self.args.hash = True
        for bad in [
            dict(hash=None),
            dict(hash=False),
            dict(hash_revision=9),
            dict(hash_revision=None),
            dict(compact_revision=None),
        ]:
            self.hash.return_value.update(lead=dict(self.side, **bad), follow=dict(self.side, **bad))
            with self.subTest(bad=bad):
                self.reject()

    def test_strict_input_validation_precedes_container_access(self):
        for flags in [
            "--page 0",
            "--page -1",
            "--limit -1",
            "--wait nan",
            "--wait inf",
            "--wait -1",
            "--hash --keys-only",
            "--hash --prefix hello",
            "--hash --min-keys 1",
            "--min-keys -1",
        ]:
            with self.subTest(flags=flags):
                p = subprocess.run(
                    [sys.executable, str(CLI), "verify", "--name", "verify-test", *flags.split()],
                    env={"PATH": "/nonexistent"},
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(p.returncode, 2)
                self.assertIn("usage:", p.stderr)


class RangePages(unittest.TestCase):
    def read(self, *responses, prefix=b"", page=3):
        node = mock.Mock()
        node.ctl.side_effect = list(responses)
        return [
            item[0]
            for pg in tool["pages"](node, "peer", prefix, 10, False, page, endpoint(2, 10))
            for item in pg
        ]

    def test_omitted_empty_list_on_real_etcd_is_valid(self):
        self.assertEqual(self.read(dict(header=header(2, 10))), [])

    def test_rejects_partial_reordered_future_and_wrong_source_records(self):
        for body in [
            {},
            dict(header=header(1, 10)),
            dict(header=header(2, 5)),
            dict(header=dict(header(2, 10), cluster_id=11)),
            dict(kvs=[kv(), kv()], count=2),
            dict(kvs=[kv(b"b"), kv()], count=2),
            dict(kvs=[kv(revision=11)]),
            dict(kvs=[dict(kv(), key="!!")]),
            dict(kvs=[dict(kv(), value="!!")]),
            dict(kvs=[dict(kv(), version=0)]),
            dict(kvs=[kv()], count=2),
            dict(kvs=[], count=3, more=True),
            dict(more="false"),
            dict(count=2, kvs=[]),
        ]:
            with self.subTest(body=body):
                response = {"header": header(2, 10), "kvs": [kv()], "count": 1}
                response.update(body)
                with self.assertRaises(EtcdError):
                    self.read(response if body else {})

    def test_reaches_non_utf8_keys_across_overlapping_boundaries(self):
        def reply(keys, count):
            return dict(
                header=header(2, 11), kvs=[kv(k) for k in keys], more=len(keys) < count, count=count
            )

        keys = [b"a", b"a\0", b"a\xff", b"z"]
        self.assertEqual(self.read(reply(keys[:2], 4), reply(keys[:2], 4), reply(keys, 4), page=2), keys)

    def test_prefix_with_non_utf8_exclusive_end_never_includes_a_neighbor(self):
        prefix = "ÿ".encode("utf-8")
        data = [kv(prefix + b"/x"), kv(b"\xff")]
        self.assertEqual(
            self.read(dict(header=header(2, 10), kvs=data, count=2), prefix=prefix), [prefix + b"/x"]
        )


if __name__ == "__main__":
    unittest.main()
