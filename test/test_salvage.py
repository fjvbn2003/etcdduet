"""Which writes an old data directory alone holds: the fork records and the salvage output."""

import argparse
import base64
import contextlib
import io
import json
import runpy
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CLI = Path(__file__).resolve().parents[1] / "bin" / "etcdduet"
tool = runpy.run_path(str(CLI))
KEY_GEN = tool["KEY_GEN"]


def b64(text):
    return base64.b64encode(text.encode()).decode()


class Salvage(unittest.TestCase):
    """The old directory gen-1 stopped at revision 6. Its cluster was given up at revision 4."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        Path(scratch.name, "etcd.json").write_text("{}")
        self.node = mock.Mock(mnt=scratch.name)
        self.node.name = "sample"
        self.node.st = dict(dir="gen-3", dirs=["gen-1", "gen-2", "gen-3"], advertise="a", peer_port=2380)
        self.node.run_cmd.return_value = ["true"]
        self.node.member.return_value = "a"
        self.node.ctl.side_effect = self.ctl
        self.args = argparse.Namespace(dir="gen-1", since=None, limit=20, json=False, start_timeout=5)
        # A second promote: the current cluster was built from a generation far beyond gen-1.
        self.current = dict(gen=3, lead="a", how="promote", from_revision=1000008, bumped=1000000, forks=[
            dict(cluster="c1", gen=2, revision=4), dict(cluster="c2", gen=3, revision=1000008)])
        self.old = dict(gen=1, lead="a", how="init")
        self.cluster = "c1"
        self.revision = 6
        self.keys = [("__etcdduet__/marker", "x", 6), ("order/2", "only-on-A", 5), ("order/3", "only-on-A", 6)]

    def ctl(self, where, *argv, **kw):
        self.assertEqual(kw["via"], "sample-salvage")
        since = next(int(a.split("=")[1]) for a in argv if a.startswith("--min-mod-rev="))
        rows = [dict(key=b64(k), value=b64(v), mod_revision=r) for k, v, r in self.keys if r >= since]
        return dict(header=dict(revision=self.revision), kvs=rows, count=len(rows))

    def salvage(self):
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.dict(tool["cmd_salvage"].__globals__, {
            "Node": lambda _: self.node,
            "gen_record": lambda node, where, *a, **kw: self.old if kw.get("via") else self.current,
            "try_facts_via": lambda *a: dict(revision=self.revision, cluster_id=self.cluster),
        }), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                rc = tool["cmd_salvage"](self.args)
            except SystemExit as e:
                rc = e.code
        return rc, out.getvalue(), err.getvalue()

    def refused(self):
        rc, out, err = self.salvage()
        self.assertEqual(rc, 1, out)
        self.assertNotIn("keys were written", out + err)
        self.node.stop.assert_called_once_with("sample-salvage", remove=True)
        return err

    def test_an_older_directory_uses_the_revision_at_which_its_own_cluster_was_left(self):
        rc, out, _ = self.salvage()
        self.assertEqual(rc, 0)
        self.assertIn("gen-1: 2 keys were written after revision 4 ", out)
        self.assertIn("order/2 = only-on-A", out)

    def test_a_record_without_history_only_serves_the_generation_before_it(self):
        del self.current["forks"]
        self.current.update(gen=2, from_revision=4)
        rc, out, _ = self.salvage()
        self.assertEqual(rc, 0)
        self.assertIn("2 keys were written after revision 4 ", out)

        self.node.stop.reset_mock()
        self.current.update(gen=3, from_revision=5)
        self.assertIn("--since", self.refused())

    def test_a_directory_of_a_cluster_outside_the_history_needs_an_explicit_revision(self):
        self.cluster = "c9"
        self.assertIn("--since", self.refused())

    def test_a_revision_beyond_the_directory_is_never_reported_as_zero_keys(self):
        self.args.since = 7
        self.assertIn("revision 6", self.refused())
        self.args.since = 6
        rc, out, _ = self.salvage()
        self.assertEqual(rc, 0)
        self.assertIn("gen-1: 0 keys were written after revision 6 ", out)

    def test_json_output_is_one_object_per_line_and_nothing_else(self):
        self.args.json = True
        rc, out, err = self.salvage()
        self.assertEqual(rc, 0)
        rows = [json.loads(line) for line in out.splitlines()]
        self.assertEqual([base64.b64decode(r["key"]) for r in rows], [b"order/2", b"order/3"])
        self.assertEqual(set(rows[0]), {"key", "value", "mod_revision"})
        self.assertIn("2 keys were written after revision 4 ", err)
        self.assertIn("Deletions", err)

        self.args.since = 6
        self.assertEqual(self.salvage()[1], "")


class ForkHistory(unittest.TestCase):
    """Every promote adds one entry. Neither a later promote nor a switch may drop the earlier ones."""

    def promote(self, record):
        st = dict(role="follow", gen=2, cluster_id="c2", dir="gen-2", dirs=["gen-1", "gen-2"], peer="b",
                  advertise="a", peer_port=2380)
        node = mock.MagicMock(st=st)
        node.new_dir.return_value = "gen-3"
        node.member.return_value = "a"
        node.util.return_value.returncode = 0
        node.run.return_value.returncode = 0
        cid = "a" * 64
        view = dict(position=dict(revision=9, member_id=1, applied=3, raft_index=3), unit=None,
                    process=[cid, "running"])
        args = argparse.Namespace(from_db=False, bump_revision=1000, start_timeout=1)

        def ctl(where, command, *argv, **kw):
            self.assertEqual(where, "local")
            if command == "snapshot":
                return
            if command == "get":
                self.assertEqual(argv, ("--", KEY_GEN))
                if isinstance(record, Exception):
                    raise record
                kv = dict(key=b64(KEY_GEN), value=b64(json.dumps(record)), version=1,
                          create_revision=4, mod_revision=7)
                return dict(header=dict(cluster_id=195, member_id=1, revision=1009), count=1, kvs=[kv])
            self.assertEqual(command, "txn")
            return dict(succeeded=True, header=dict(cluster_id=195, member_id=1, revision=1010))

        node.ctl.side_effect = ctl
        with mock.patch.dict(tool["cmd_promote"].__globals__, {
            "Node": lambda _: node,
            "require_peer_down": mock.Mock(),
            "recovery_view": lambda *a: view,
            "promotion_gate": lambda *a: True,
            "snapshot_position": lambda *a: dict(revision=9, totalKey=2, hash=1),
            "recovery_process": lambda *a: [cid, "exited"],
            "wait_member": lambda *a: dict(cluster_id="c3", member_id=1, role="lead", revision=1009),
            "facts": lambda *a: dict(revision=1009),
            "say": mock.Mock(),
        }):
            if isinstance(record, Exception):
                with self.assertRaises(tool["EtcdError"]):
                    tool["cmd_promote"](args)
                self.assertIn("promoting", st)
                self.assertEqual([c.args[1] for c in node.ctl.call_args_list], ["snapshot", "get"])
                return
            self.assertEqual(tool["cmd_promote"](args), 0)
        self.assertEqual(st["cluster_id"], "c3")
        self.assertNotIn("promoting", st)
        self.assertEqual([c.args[1] for c in node.ctl.call_args_list], ["snapshot", "get", "txn"])
        compare, put, failure = node.ctl.call_args.kwargs["stdin"].decode().split("\n\n")
        self.assertEqual(compare, 'mod("%s") = "7"' % KEY_GEN)
        self.assertFalse(failure.strip())
        self.assertTrue(put.startswith("put %s " % KEY_GEN))
        return json.loads(json.loads(put.split(" ", 2)[2]))

    def test_promote_keeps_the_earlier_forks(self):
        first = dict(cluster="c1", gen=2, revision=4)
        rec = self.promote(dict(gen=2, lead="b", forks=[first]))
        self.assertEqual(rec["forks"], [first, dict(cluster="c2", gen=3, revision=9)])
        self.assertEqual((rec["gen"], rec["from_revision"], rec["bumped"]), (3, 9, 1000))

    def test_promote_takes_over_a_record_written_before_there_was_a_history(self):
        rec = self.promote(dict(gen=2, lead="b", how="promote", from_revision=4))
        self.assertEqual(rec["forks"], [dict(gen=2, revision=4), dict(cluster="c2", gen=3, revision=9)])

    def test_an_unreadable_record_never_authorizes_discarding_the_earlier_forks(self):
        self.promote(tool["InvalidReply"]("local", "invalid generation record"))


if __name__ == "__main__":
    unittest.main()
