"""Export the snapshot without re-creating a member's launch mount."""

import hashlib
import json
import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import probe

tool = runpy.run_path(str(Path(__file__).resolve().parents[1] / "bin" / "etcdduet"))
publish = tool["publish_backup"]
IMAGE = "sha256:" + "c" * 64
READER = "d" * 64
INSIDE = "/etcd-data/etcdduet-backup.db"
CONTENT = b"fixture"
SNAPSHOT = CONTENT + hashlib.sha256(CONTENT).digest()


class Export(unittest.TestCase):
    def setUp(self):
        stage = tempfile.TemporaryDirectory()
        self.addCleanup(stage.cleanup)
        self.dest = Path(stage.name) / "snapshot.db"
        self.marker = Path(stage.name) / ".member-start"
        self.rt = "docker"
        self.name = "member"
        self.st = {"data": "v1-data"}
        self.mount = {"Type": "volume", "Destination": "/etcd-data", "Name": "v1-data", "RW": True}
        self.mounts = [self.mount]
        self.reader = READER
        self.calls = []
        self.failure = ""
        self.image = IMAGE
        self.node = SimpleNamespace(name=self.name, rt=self.rt, st=self.st, run=self.call_runtime)

    def call_runtime(self, *args, **options):
        self.calls.append(args)
        self.assertFalse(self.marker.exists())
        result = b""
        if args[0] == "container":
            self.assertEqual(args[1], "inspect")
            self.assertEqual(args[-1], "member")
            result = (self.image + "|running|" + json.dumps(self.mounts)).encode()
        elif args[0] == "create":
            result = (self.reader + "\n").encode()
        elif args[0] == "cp":
            if self.failure == "symlink":
                os.symlink(self.dest, args[-1])
            else:
                Path(args[-1]).write_bytes(b"bad" if self.failure == "hash" else SNAPSHOT)
        elif args[0] == "rm":
            self.assertEqual(args, ("rm", "-v", READER))
        else:
            self.fail(str(args))
        return subprocess.CompletedProcess(args, int(self.failure == args[0]), result, b"failure")

    def test_verified_exact_read_only_volume_on_unstarted_reader(self):
        publish(self.node, INSIDE, str(self.dest), False)
        self.assertEqual([a[0] for a in self.calls], ["container", "create", "cp", "rm"])
        create = self.calls[1]
        self.assertIn("--network=none", create)
        self.assertIn("--pull=never", create)
        self.assertIn("--read-only", create)
        self.assertIn("v1-data:/etcd-data:ro", create)
        self.assertIn(IMAGE, create)
        self.assertEqual(self.calls[2][1], READER + ":" + INSIDE)
        self.assertEqual(self.dest.read_bytes(), SNAPSHOT)
        self.assertEqual(self.dest.stat().st_mode & 0o777, 0o600)

    def test_host_directory_and_podman(self):
        self.st["data"] = os.path.realpath(self.dest.parent)
        self.mount.update(Type="bind", Source=self.st["data"])
        publish(self.node, INSIDE, str(self.dest), False)
        self.assertIn(self.st["data"] + ":/etcd-data:ro", self.calls[1])
        self.calls.clear()
        self.node.rt = "podman"
        publish(self.node, INSIDE, str(self.dest), True)
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(self.calls[0][1], self.name + ":" + INSIDE)

    def test_unproven_source_never_creates_reader(self):
        for mounts in (
            [],
            [self.mount, self.mount],
            [dict(self.mount, Name="other")],
            [dict(self.mount, Destination="/other")],
            [{}],
            [{"Type": "tmpfs"}],
        ):
            self.mounts = mounts
            self.calls.clear()
            with self.assertRaises(ValueError):
                publish(self.node, INSIDE, str(self.dest), False)
            self.assertEqual([a[0] for a in self.calls], ["container"])
        self.mounts = [self.mount]
        self.image = "etcd:latest"
        with self.assertRaises(ValueError):
            publish(self.node, INSIDE, str(self.dest), False)

    def test_refuse_short_or_ambiguous_ids(self):
        for bad in ("", "member", READER[:12], READER + "\n" + READER):
            self.reader = bad
            self.calls.clear()
            with self.assertRaises(ValueError):
                publish(self.node, INSIDE, str(self.dest), False)
            self.assertEqual([a[0] for a in self.calls], ["container", "create"])

    def test_failure_preserves_last_good_snapshot(self):
        self.dest.write_bytes(b"last good")
        self.dest.chmod(0o640)
        for operation in ("container", "create", "cp", "rm", "hash", "symlink"):
            self.failure = operation
            self.calls.clear()
            with self.subTest(operation=operation), self.assertRaises(ValueError):
                publish(self.node, INSIDE, str(self.dest), True)
            self.assertEqual(self.dest.read_bytes(), b"last good")
            self.assertEqual(self.dest.stat().st_mode & 0o777, 0o640)
            self.assertEqual(list(self.dest.parent.iterdir()), [self.dest])
            if operation not in ("container", "create"):
                self.assertEqual(self.calls[-1], ("rm", "-v", READER))


class ReadReceipt(unittest.TestCase):
    def test_receipts_need_contiguous_keys_real_revisions_and_a_nonempty_run(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "trial.ack"
            for data in (
                "",
                "w:0 4 nan",
                "w:0 -1 1.0",
                "w:0 3",
                "w:1 8 0.1",
                "w:0 1 0.1\nw:0 2 0.2",
                "w:0 3 0.1\nw:1 3 0.2",
                "z:0 3 1.0",
            ):
                path.write_text(data)
                with self.assertRaises(ValueError):
                    probe.read_receipts(path, "w:")
            path.write_text("w:0 3 0.1\nw:1 10 0.2\n")
            self.assertEqual(probe.read_receipts(path, "w:"), [("w:0", 3, 0.1), ("w:1", 10, 0.2)])

    def test_present_rejects_a_rewritten_receipt_key(self):
        with tempfile.TemporaryDirectory() as root, mock.patch.object(probe, "Api") as fake:
            fake.return_value.login_any.return_value = 200, {}
            args = SimpleNamespace(node="b", prefix="w:", ackfile=Path(root) / "trial.ack")
            args.ackfile.write_text("w:0 3 0.1\n")
            with mock.patch.object(probe, "list_keys", return_value=({"w:0": 9}, None)):
                with self.assertRaisesRegex(SystemExit, "revision"):
                    probe.cmd_present(args)

    @mock.patch.object(probe.time, "sleep")
    def test_allow_bounded_propagation_on_the_same_learner(self, pause):
        api = mock.Mock()
        api.call.side_effect = [
            (401, "etcdserver: invalid auth token"),
            (200, {"kvs": [{"key": probe.b64("w:1"), "mod_revision": "23"}]}),
        ]
        self.assertEqual(probe.list_keys(api, "w:"), ({"w:1": 23}, None))
        self.assertEqual(api.call.call_args_list[0], api.call.call_args_list[1])
        self.assertEqual(api.call.call_args[0][0], "/v3/kv/range")
        self.assertTrue(api.call.call_args[0][1]["serializable"])
        pause.assert_called_once()
        api.login_any.assert_not_called()

    @mock.patch.object(probe.time, "sleep")
    def test_never_accept_persistent_or_unrelated_failures(self, pause):
        for status, reason, count in (
            (401, "etcdserver: invalid auth token", 6),
            (403, "permission denied", 1),
            (401, "other", 1),
            (0, "timeout", 1),
        ):
            api = mock.Mock()
            api.call.return_value = (status, reason)
            self.assertEqual(probe.list_keys(api, "w:"), (None, reason))
            self.assertEqual(api.call.call_count, count)


class FirstLearnerRead(unittest.TestCase):
    def setUp(self):
        self.args = SimpleNamespace(
            node="b", what="get", key="__etcdduet__/gen", cert="client", timeout=3, conf=None,
            serializable=True, token_from="a", user=None, password=None, token_file=None,
            wait_for_token=True, value="v",
        )
        self.api, self.lead = mock.Mock(), mock.Mock()
        self.api.login.return_value = (200, {"token": "must-not-be-displayed"})

    def run_probe(self):
        with mock.patch.object(probe, "Api", side_effect=[self.api, self.lead]), \
                mock.patch.object(probe.time, "sleep") as pause, \
                mock.patch("builtins.print") as output, self.assertRaises(SystemExit) as end:
            probe.cmd_try(self.args)
        self.assertNotIn("must-not-be-displayed", str(output.call_args_list))
        return end.exception.code, pause.call_count, output

    def test_first_serializable_read_can_lag_one_auth_entry(self):
        self.api.call.side_effect = [
            (401, "etcdserver: invalid auth token"),
            (200, {"header": {"revision": "6"}, "kvs": [
                {"value": probe.b64('{"gen":1}'), "mod_revision": "4"}
            ]}),
        ]
        code, pauses, output = self.run_probe()
        self.assertEqual((code, pauses), (0, 1))
        self.api.login.assert_called_once_with(via=self.lead)
        self.api.login_any.assert_not_called()
        self.lead.call.assert_not_called()
        self.assertIn('"gen"', str(output.call_args))
        request = mock.call("/v3/kv/range", {"key": probe.b64(self.args.key), "serializable": True})
        self.assertEqual(self.api.call.call_args_list, [request, request])

    def test_first_read_does_not_retry_other_errors_or_hide_persistent_rejection(self):
        for status, message, count in (
            (401, "etcdserver: invalid auth token", 6),
            (401, "unrelated", 1),
            (403, "permission denied", 1),
            (0, "timeout", 1),
        ):
            self.api.reset_mock()
            self.api.call.return_value = (status, message)
            code, pauses, _ = self.run_probe()
            self.assertEqual((code, pauses, self.api.call.call_count), (1, count - 1, count))
            self.api.login.assert_called_once_with(via=self.lead)

    def test_normal_probe_is_one_shot_even_on_401(self):
        self.args.wait_for_token = False
        self.api.call.return_value = (401, "etcdserver: invalid auth token")
        code, pauses, _ = self.run_probe()
        self.assertEqual((code, pauses, self.api.call.call_count), (1, 0, 1))

    def test_reject_wait_for_mutations_saved_credentials_or_a_local_login(self):
        for update in ({"what": "put"}, {"what": "grant"}, {"token_file": "old"}, {"user": "app"},
                       {"serializable": False}, {"token_from": "b"}, {"token_from": None}):
            original = self.args
            self.args = SimpleNamespace(**dict(vars(original), **update))
            with self.subTest(update=update), mock.patch.object(probe, "Api") as constructor, \
                    self.assertRaisesRegex(SystemExit, "wait-for-token"):
                probe.cmd_try(self.args)
            constructor.assert_not_called()
            self.args = original


if __name__ == "__main__":
    unittest.main()
