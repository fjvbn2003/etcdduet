"""Direct member containers can only restart through a short-lived bind source."""
import argparse
import contextlib
import io
import json
import os
import runpy
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CLI = Path(__file__).resolve().parents[1] / "bin" / "etcdduet"
tool = runpy.run_path(str(CLI))


class MemberLaunch(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.base = Path(directory.name).resolve()
        self.path = self.base / ".member-start"
        self.node = tool["Node"](argparse.Namespace(runtime="docker", name="node-a", conf=str(self.base)), False)
        self.node._logdrv = "none"
        self.node.st = dict(image="etcd", publish=[], data="Adata", gen=1)
        self.cid = "5" * 64
        self.process = [self.cid, "exited", "time", "false", "no"]
        self.existing = mock.Mock(return_value=self.process)
        patch = mock.patch.dict(self.node.start.__globals__, recovery_process=self.existing)
        patch.start()
        self.addCleanup(patch.stop)
        self.mount = dict(Destination="/run/etcdduet-start", Source=str(self.path), Type="bind", RW=False)
        self.started = []
        self.node.run = self.runtime
        self.refused = contextlib.redirect_stderr(io.StringIO())

    def runtime(self, *args, **kwargs):
        if args[0] == "container":
            self.assertFalse(self.path.exists())
            self.assertEqual(args[-1], self.cid)
            info = "|".join([self.cid, self.process[1], self.node.launch_label(), json.dumps([self.mount])])
            return subprocess.CompletedProcess(args, 0, info.encode() + b"\n", b"")
        self.assertIn(args[0], ("start", "run"))
        self.started.append(args)
        self.assertTrue(self.path.is_dir())
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o700)
        return subprocess.CompletedProcess(args, 0, b"id\n", b"")

    def test_preview_has_no_side_effects_and_isolated_helpers_have_no_gate(self):
        for rt in ("docker", "podman"):
            self.node.rt = rt
            cmd = self.node.run_cmd()
            self.assertIn("type=bind,src=%s,dst=/run/etcdduet-start,ro" % self.path, cmd)
            self.assertIn(tool["LAUNCH_LABEL"] + "=" + self.node.launch_label(), cmd)
            self.assertNotIn("--mount", self.node.run_cmd("init.json", "helper", isolated=True))
            self.assertFalse(self.path.exists())

    def test_first_start_and_restart_only_enable_the_inspected_id_during_launch(self):
        self.existing.return_value = None
        self.node.start()
        self.assertEqual(self.started[0], tuple(self.node.run_cmd()[1:]))
        self.assertFalse(self.path.exists())
        self.existing.return_value = self.process
        self.node.start()
        self.assertEqual(self.started[1], ("start", self.cid))
        self.assertFalse(self.path.exists())

    def test_binding_survives_a_switch_but_rejects_another_volume_or_name(self):
        initial = self.node.launch_label()
        self.node.st.update(gen=2, role="lead")
        self.assertEqual(initial, self.node.launch_label())
        self.node.name = "second"
        self.assertNotEqual(initial, self.node.launch_label())
        self.node.name = "node-a"
        self.node.st.update(data="data-2")
        self.assertNotEqual(initial, self.node.launch_label())

    def test_failed_launch_disarms_and_replaced_directory_is_preserved(self):
        def interrupt(*args, **kwargs):
            self.assertTrue(self.path.exists())
            raise subprocess.TimeoutExpired("start", 1)

        self.existing.return_value = None
        self.node.run = interrupt
        with self.refused, self.assertRaises(SystemExit):
            self.node.start()
        self.assertFalse(self.path.exists())
        with self.refused, self.assertRaises(SystemExit), self.node.launch():
            self.path.rename(self.base / "old")
            self.path.mkdir()
        self.assertTrue(self.path.exists())

    def test_leftovers_links_and_ambiguous_bind_sources_block_creation(self):
        self.existing.return_value = None
        self.path.mkdir()
        with self.refused, self.assertRaises(SystemExit):
            self.node.start()
        self.path.rmdir()
        self.path.symlink_to(self.base)
        with self.refused, self.assertRaises(SystemExit):
            self.node.start()
        self.assertTrue(self.path.is_symlink())
        for sep in (",", '"', "\r", "\n"):
            self.node.conf = str(self.base / ("bad" + sep))
            with self.refused, self.assertRaises(SystemExit):
                self.node.run_cmd()
        self.assertFalse(self.started)

    def test_inspection_requires_one_current_id_state_label_and_read_only_bind(self):
        good = [self.cid, "exited", self.node.launch_label(), json.dumps([self.mount])]
        rows = []
        for index, value in ((0, "3"*64), (1, "running"), (2, "<no value>"), (3, "[{}]"), (3, "null")):
            parts = good[:]
            parts[index] = value
            rows.append(parts)
        for mounts in ([self.mount, self.mount], [dict(self.mount, Type="volume")],
                       [dict(self.mount, Source="/other")], [dict(self.mount, RW=True)]):
            rows.append(good[:3] + [json.dumps(mounts)])
        for row in rows:
            self.node.run = mock.Mock(return_value=subprocess.CompletedProcess([], 0, "|".join(row).encode(), b""))
            with self.subTest(row=row), self.refused, self.assertRaises(SystemExit):
                self.node.start()
            self.assertEqual(self.node.run.call_count, 1)
            self.assertFalse(self.path.exists())

    def test_switch_requires_direct_launch_binding_or_proven_unit_ownership(self):
        self.process[1] = "running"
        self.node.check_switch_launch()
        self.mount["Source"] = "/other"
        with self.refused, self.assertRaises(SystemExit):
            self.node.check_switch_launch()
        self.process[3] = "true"
        with self.refused, self.assertRaises(SystemExit):
            self.node.check_switch_launch()
        self.node.rt = "podman"
        owner = mock.Mock(return_value="a"*32)
        with mock.patch.dict(self.node.start.__globals__, unit_owner=owner):
            self.node.check_switch_launch()
        owner.assert_called_once_with(self.node, self.process)
        self.path.mkdir()
        with self.refused, self.assertRaises(SystemExit):
            self.node.check_switch_launch()

    def test_auto_restart_active_or_unverified_process_cannot_be_reused(self):
        for index, value in ((1, "running"), (1, "removing"), (3, "true"), (4, "always")):
            self.existing.return_value = self.process[:]
            self.existing.return_value[index] = value
            with self.refused, self.assertRaises(SystemExit):
                self.node.start()
        self.assertFalse(self.started)
        self.assertFalse(os.path.lexists(self.path))


if __name__ == "__main__":
    unittest.main()
