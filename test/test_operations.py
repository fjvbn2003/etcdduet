"""Offline regression tests. No runtime or cluster is needed."""
import hashlib
import argparse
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
            self.assertTrue(saved.exists(), "a preview removed an existing directory")
            self.assertEqual(saved.read_text(), "unrelated content")
            self.assertEqual(list(config.iterdir()), [saved])
            self.assertEqual(config.stat().st_mode, previous_mode)
            self.assertFalse((root / "data").exists())

    def test_existing_node_preview_does_not_save_a_less_restrictive_boot_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp, "state.json")
            original = dict(name="test", initialised=True, role="lead", data="test-data", publish=[],
                            image="fixture", when_peer_unreachable="refuse")
            state.write_text(json.dumps(original))
            args = [sys.executable, str(CLI), "up", "--name", "test", "--runtime", "podman", "--dry-run",
                    "--conf", tmp, "--when-peer-unreachable", "start"]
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


if __name__ == "__main__":
    unittest.main()
