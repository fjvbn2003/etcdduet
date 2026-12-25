"""From a pair to three voting members: which step is next, who may start, and what has to refuse."""

import argparse
import contextlib
import io
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CLI = Path(__file__).resolve().parents[1] / "bin" / "etcdduet"
tool = runpy.run_path(str(CLI))
EtcdError = tool["EtcdError"]
A, B, C = "192.0.2.1", "192.0.2.2", "192.0.2.3"
ROLES = (A, B, C)


def member(host, learner, number=None):
    return dict(id=number or ROLES.index(host) + 1, name=host, peer_urls=["https://%s:2380" % host], learner=learner)


def says(role, cluster="c1", number=1, leader=1, **more):
    return dict(dict(role=role, cluster_id=cluster, member_id=number, leader=leader, learner=role == "follow",
                     is_leader=role == "lead", errors=[], term=2, raft_index=9, applied=9, revision=5,
                     version="3.7.4", db=1), **more)


def patched(name, **values):
    return mock.patch.dict(tool[name].__globals__, values)


def quiet(fn, *args, **kw):
    """(result or exit code, everything printed)"""
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        try:
            rc = fn(*args, **kw)
        except SystemExit as e:
            rc = e.code
    return rc, out.getvalue()


def node(role, me=A, peer=B, **st):
    n = mock.Mock(st=dict(dict(role=role, peer=peer, advertise=me, cluster_id="c1", gen=1, initialised=True,
                               peer_port=2380, client_port=2379), **st))
    n.member.return_value = me
    n.running.return_value = True
    return n


class Stage(unittest.TestCase):
    """The membership decides. The record only says which of the two nodes was prepared."""

    def stage(self, *listing, ready=()):
        return tool["expand_stage"](ROLES, list(listing), dict(ready=list(ready)), 2380)

    def test_each_step(self):
        pair = [member(A, False), member(B, True)]
        self.assertEqual(self.stage(*pair), 0)
        self.assertEqual(self.stage(*pair, ready=[A]), 0)
        self.assertEqual(self.stage(*pair, ready=[B]), 1)
        self.assertEqual(self.stage(*pair, ready=[A, B]), 2)
        self.assertEqual(self.stage(*pair, member(C, True)), 3)
        self.assertEqual(self.stage(member(A, False), member(B, False), member(C, True)), 3)
        self.assertEqual(self.stage(member(A, False), member(B, False), member(C, False)), 3)

    def test_any_other_membership_is_a_message(self):
        stranger = dict(member(C, True), peer_urls=["https://192.0.2.9:2380"])
        for listing in ([member(A, False)], [member(A, True), member(B, False)], [member(A, False), member(B, False)],
                        [member(A, False), member(B, True), stranger],
                        [member(A, False), member(B, True), member(C, False)]):
            self.assertIsInstance(self.stage(*listing), str, listing)


class Start(unittest.TestCase):
    """`guard` after the lead and the third machine turned into voting members behind their own back."""

    def guard(self, n, peer, rec, other=None, record=None):
        def facts(_, where, *a, **kw):
            f = dict(peer=peer, other=other)[where]
            if f is None:
                raise EtcdError(where, "context deadline exceeded")
            return f
        with patched("guard", facts=facts, gen_record=lambda *a, **k: rec, peer_port_probe=lambda *a, **k: None,
                     expansion=lambda *a: record or {}):
            return tool["guard"](n)

    def test_a_recorded_voter_starts_without_asking_anybody(self):
        self.assertTrue(self.guard(node("voter"), None, None)[0])

    def test_a_lead_learns_from_the_peer_that_the_cluster_has_three_voters(self):
        n = node("lead", expand={"other": C}, other=C)
        done = dict(gen=2, lead=A, how="expand", members=list(ROLES))
        self.assertTrue(self.guard(n, says("lead", number=2), done)[0])
        self.assertEqual(n.st["role"], "voter")
        n.save.assert_called_once_with()

    def test_a_lead_starts_between_the_two_promotions(self):
        n = node("lead", expand={"other": C}, other=C)
        self.assertTrue(self.guard(n, says("voter", number=2, leader=0), dict(gen=1, lead=A), record=dict(other=C))[0])
        self.assertEqual(n.st["role"], "voter")

    def test_a_lead_learns_it_from_the_third_member_when_the_peer_is_gone(self):
        n = node("lead", expand={"other": C}, other=C)
        self.assertTrue(self.guard(n, None, None, other=says("voter", number=3, leader=0))[0])

    def test_the_rule_for_a_single_voter_still_holds(self):
        done = dict(gen=2, lead=B, members=list(ROLES))
        for peer, rec, other in (
                (None, None, None),                                             # nobody answers
                (None, None, says("follow", number=3)),                         # the third machine is only a learner
                (None, None, says("voter", cluster="c2", number=3)),            # or belongs to another cluster
                (says("lead", cluster="c2", number=2), done, None),             # the peer was promoted, then expanded
                (says("voter", number=2), dict(gen=1, lead=A), None)):          # two voters of a `switch`
            n = node("lead", expand={"other": C}, other=C)
            self.assertFalse(self.guard(n, peer, rec, other=other)[0], (peer, other))
            self.assertEqual(n.st["role"], "lead")

    def test_the_third_machine_starts_alone_as_a_learner_does(self):
        self.assertTrue(self.guard(node("third", me=C, peer=A), None, None)[0])

    def test_the_third_machine_does_not_start_after_a_rollback(self):
        listing = [member(A, False), member(B, True)]
        with patched("guard", members=lambda *a: listing):
            ok, why = self.guard(node("third", me=C, peer=A), says("lead"), dict(gen=1, lead=A))
            self.assertFalse(ok)
            self.assertIn("rolled back", why)
            listing.append(member(C, True))
            self.assertTrue(self.guard(node("third", me=C, peer=A), says("lead"), dict(gen=1, lead=A))[0])


class Role(unittest.TestCase):
    def after(self, role, live, rec):
        n = node(role)
        tool["refresh"](n, says(live), rec)
        return n.st["role"]

    def test_only_the_generation_record_or_the_member_itself_makes_a_voter(self):
        done = dict(gen=2, lead=A, members=list(ROLES))
        self.assertEqual(self.after("lead", "lead", done), "voter")
        self.assertEqual(self.after("lead", "voter", dict(gen=1, lead=A)), "lead")
        self.assertEqual(self.after("third", "follow", dict(gen=1, lead=A)), "third")
        self.assertEqual(self.after("third", "lead", dict(gen=1, lead=A)), "voter")
        self.assertEqual(self.after("voter", "lead", dict(gen=1, lead=A)), "voter")

    def test_a_last_step_that_changed_nothing_leaves_a_follow(self):
        self.assertEqual(self.after("voter", "follow", dict(gen=1, lead=A)), "follow")

    def test_a_record_of_anything_but_three_names_is_not_an_expansion(self):
        for value in (None, [], [A, B], [A, B, 3], "abc"):
            self.assertFalse(tool["three_voters"](dict(members=value)))


class Refusals(unittest.TestCase):
    def refuse(self, n, command, live, peer=None, rec=None, record=None):
        with patched("refuse_expanded", try_facts=lambda *a, **k: (live, ""), gen_record=lambda *a, **k: rec or {},
                     expansion=lambda *a: record or {}):
            return quiet(tool["refuse_expanded"], n, command, peer)

    def test_a_voter_is_refused_also_when_it_is_stopped(self):
        # This is what keeps `promote --from-db` from making a second cluster out of one of three members.
        n = node("voter", me=B, peer=A)
        n.running.return_value = False
        for command in ("promote", "switch", "rejoin"):
            rc, out = self.refuse(n, command, None)
            self.assertEqual(rc, 1)
            self.assertIn("three voting members", out)

    def test_the_third_machine_may_only_rejoin(self):
        n = node("third", me=C, peer=A)
        for command, want in (("promote", 1), ("switch", 1), ("rejoin", None)):
            self.assertEqual(self.refuse(n, command, says("follow"))[0], want)

    def test_a_follow_that_never_got_its_vote_can_be_promoted(self):
        n = node("voter", me=B, peer=A)
        self.assertIsNone(self.refuse(n, "promote", says("follow", number=2))[0])
        self.assertEqual(n.st["role"], "follow")

    def test_a_lead_without_the_note_does_not_rejoin_three_voters(self):
        rc, _ = self.refuse(node("lead"), "rejoin", says("voter"), peer=says("lead", number=2),
                            rec=dict(gen=2, lead=A, members=list(ROLES)))
        self.assertEqual(rc, 1)

    def test_the_third_machine_does_not_rejoin_once_it_votes(self):
        # It used to be stopped first and refused afterwards, which took one of three voting members away.
        rc, _ = self.refuse(node("third", me=C, peer=A), "rejoin", says("voter", number=3), peer=says("lead"),
                            rec=dict(gen=2, lead=A, members=list(ROLES)))
        self.assertEqual(rc, 1)

    def test_the_follow_does_not_rejoin_while_an_expansion_is_under_way(self):
        rc, out = self.refuse(node("follow", me=B, peer=A), "rejoin", says("follow", number=2), peer=says("lead"), record=dict(other=C))
        self.assertEqual(rc, 1)
        self.assertIn("--rollback", out)

    def test_promote_stops_when_the_third_member_votes(self):
        n = node("follow", me=B, peer=A, expand={"other": C}, other=C)
        with patched("cmd_promote", Node=lambda a: n, require_peer_down=mock.Mock(), recovery_view=mock.Mock(),
                     try_facts=lambda *a, **k: (says("voter", number=3), "")):
            rc, out = quiet(tool["cmd_promote"], argparse.Namespace())
        self.assertEqual(rc, 1)
        self.assertIn("voting member of this cluster already", out)


class Checks(unittest.TestCase):
    def setUp(self):
        self.me, self.peer = says("follow", number=2), says("lead")
        self.other = says("follow", number=3)
        self.args = argparse.Namespace(secret_file=None, wait=0)
        self.values = dict(gen_record=lambda *a: dict(gen=1, lead=A), get_key=lambda *a: None, cert_end=lambda p: 4e9,
                           cert_covers=lambda *a: True, peer_port_probe=lambda *a, **k: "c1", caught_up=lambda *a: True,
                           marked=lambda *a: 9)
        self.listing = [member(A, False), member(B, True), member(C, True)]

    def refused(self, stage=3, **values):
        n = node("follow", me=B, peer=A)
        n.mnt = "/nonexistent"
        with patched("expand_checks", **dict(self.values, **values)):
            rows = tool["expand_checks"](n, self.args, self.me, self.peer, self.other, ROLES, self.peer, "peer",
                                         self.listing, stage)
        return [text for good, text in rows if not good]

    def test_nothing_is_refused_when_all_three_are_well(self):
        self.assertEqual(self.refused(), [])

    def test_each_problem_is_named(self):
        for values, text in ((dict(caught_up=lambda *a: False), "behind"),
                             (dict(peer_port_probe=lambda *a, **k: None), "peer port"),
                             (dict(peer_port_probe=lambda *a, **k: "c2"), "peer port"),
                             (dict(cert_covers=lambda *a: False), "certificates are not valid"),
                             (dict(cert_end=lambda p: 1), "30 days"),
                             (dict(get_key=lambda *a: "{}"), "switch"),
                             (dict(gen_record=lambda *a: dict(gen=1, lead=B)), "generation record")):
            found = self.refused(**values)
            self.assertEqual(len(found), 1, (text, found))
            self.assertIn(text, found[0])

    def test_alarms_versions_leaders_and_a_silent_third_member(self):
        self.peer["errors"] = ["NOSPACE"]
        self.assertIn("NOSPACE", self.refused()[0])
        self.peer["errors"] = []
        self.other["version"] = "3.6.0"
        self.assertIn("different etcd versions", self.refused()[0])
        self.other.update(version="3.7.4", term=1)
        self.assertIn("agree", self.refused()[0])
        self.other = None
        self.assertIn("%s does not answer" % C, self.refused()[0])

    def test_the_copies_have_to_show_what_is_written_during_the_check(self):
        # On an idle pair with a cut link every copy "has all entries", and one more vote would stop all writes.
        asked = []
        self.assertEqual(self.refused(marked=lambda *a: 10, caught_up=lambda _, places, index, wait: asked.append(index) or True), [])
        self.assertEqual(asked, [10])

        def dead(*a):
            raise EtcdError("peer", "etcdserver: request timed out")
        self.assertIn("accepts no write", self.refused(marked=dead)[0])

    def test_a_secret_file_is_read_before_it_is_called_good(self):
        self.args.secret_file = "/some/file"
        self.assertEqual(self.refused(third_ca=lambda *a: ("", False, "")), [])
        self.assertEqual(self.refused(third_ca=lambda *a: (None, False, "not made from")), ["not made from"])
        self.assertIn("not the file this node was prepared with", self.refused(third_ca=lambda *a: ("", True, ""))[0])

    def test_a_copy_counts_as_caught_up_only_with_all_the_leader_had(self):
        with patched("caught_up", try_facts=lambda *a: (dict(applied=8), "")):
            self.assertFalse(tool["caught_up"](None, ["local"], 9, 0))
            self.assertTrue(tool["caught_up"](None, ["local"], 8, 0))


class AfterARollback(unittest.TestCase):
    def read(self, value, cluster="c1"):
        with patched("expansion", get_key=lambda *a: value):
            return tool["expansion"](None, "peer", cluster), tool["had_two_learners"](None, "peer", cluster)

    def test_a_new_follow_learns_that_the_log_holds_two_learners(self):
        note = json.dumps(dict(cluster="c1", rolled_back="2026-12-25T00:00:00Z"))
        self.assertEqual(self.read(note), ({}, True))
        self.assertEqual(self.read(note, "c2"), ({}, False))        # a promote made another cluster with a new log
        self.assertEqual(self.read(None), ({}, False))
        running = dict(cluster="c1", lead=A, follow=B, other=C, ready=[])
        self.assertEqual(self.read(json.dumps(running)), (running, False))


class LastStep(unittest.TestCase):
    def test_the_role_is_written_before_the_vote_and_taken_back_when_etcd_refuses(self):
        n = node("follow", me=B, peer=A)
        seen = []

        def change(*a):
            seen.append(n.st["role"])
            raise EtcdError("peer", "can only promote a learner member which is in sync with leader")
        with patched("expand_commit", facts=lambda *a, **k: says("follow", number=2), change_members=change,
                     members=lambda *a: [member(A, False), member(B, True), member(C, True)]):
            rc, out = quiet(tool["expand_commit"], n, argparse.Namespace(wait=0), ROLES)
        self.assertEqual((rc, seen, n.st["role"]), (1, ["voter"], "follow"))
        self.assertIn("nothing changed", out)

    def test_the_role_stays_when_the_answer_was_lost(self):
        n = node("follow", me=B, peer=A)
        with patched("expand_commit", facts=lambda *a, **k: says("follow", number=2),
                     change_members=mock.Mock(side_effect=EtcdError("peer", "timed out")),
                     members=mock.Mock(side_effect=EtcdError("peer", "timed out"))):
            rc, _ = quiet(tool["expand_commit"], n, argparse.Namespace(wait=0), ROLES)
        self.assertEqual((rc, n.st["role"]), (1, "voter"))


class Unfinished(unittest.TestCase):
    """A run that ended after the second promotion, and one member is lost before the next."""

    def commit(self, listing):
        n = node("voter", me=B, peer=A, other=C)
        noted = mock.Mock()
        answers = dict(local=(says("voter", number=2, leader=3), ""), peer=(None, "context deadline exceeded"), other=(None, ""))
        args = argparse.Namespace(commit=True, yes=False, rollback=False, other=None, other_probe=None, secret_file=None, wait=0)
        with patched("cmd_expand", Node=lambda a: n, try_facts=lambda _, where, *a: answers[where], both=lambda fn, n: (answers["local"], answers["peer"]),
                     gen_record=lambda *a: dict(gen=1, lead=A), expansion=lambda *a: dict(lead=A, follow=B, other=C),
                     members=mock.Mock(side_effect=listing), expand_record=noted):
            return quiet(tool["cmd_expand"], args) + (noted.call_count,)

    def test_three_votes_are_recorded_without_the_lost_member(self):
        rc, out, noted = self.commit([[member(h, False) for h in ROLES]])
        self.assertEqual((rc, noted), (0, 1))
        self.assertIn("FINISHED", out)

    def test_two_votes_or_no_leader_are_not(self):
        for listing in ([[member(A, False), member(B, False), member(C, True)]], EtcdError("local", "context deadline exceeded")):
            rc, out, noted = self.commit(listing)
            self.assertEqual((rc, noted), (1, 0))
            self.assertIn("the peer does not answer", out)


class Monitoring(unittest.TestCase):
    def check(self, listing=None, max_lag=None, cut=(), **found):
        up = dict(dict(local=says("voter", number=1, leader=2), peer=says("lead", number=2, leader=2),
                       other=says("voter", number=3, leader=2)), **found)
        n = node("voter", other=C)
        n.mnt = "/nonexistent"
        n.ctl.return_value = dict(members=listing or [dict(ID=i) for i in (1, 2, 3)])
        args = argparse.Namespace(timeout=1, json=True, prometheus=False, max_lag_entries=max_lag)
        reached = lambda *a, **k: None if k["probe"] in cut else "c1"
        with patched("cmd_check", Node=lambda *a, **k: n, check_endpoint=lambda _, where, t: up[where],
                     cert_end=lambda p: 4e9, peer_port_probe=reached):
            rc, out = quiet(tool["cmd_check"], args)
        return rc, json.loads(out)

    def test_three_voters_with_any_leader_are_healthy(self):
        rc, report = self.check()
        self.assertEqual((rc, report["reasons"], report["schema"]), (0, [], 1))
        self.assertEqual(report["nodes"], dict(local=True, peer=True, other=True))
        self.assertEqual(report["metrics"]["local_lead"], 0)

    def test_a_lost_member_is_named(self):
        rc, report = self.check(other=None)
        self.assertEqual((rc, report["reasons"]), (1, ["other_unavailable"]))

    def test_a_peer_port_that_is_closed_between_two_members_is_named(self):
        # All three have a leader, but the loss of that leader would leave two members that cannot elect one.
        self.assertEqual(self.check(cut=("other_probe",))[1]["reasons"], ["other_port_unreachable"])
        self.assertEqual(self.check(cut=("peer_probe",))[1]["reasons"], ["peer_port_unreachable"])
        self.assertEqual(self.check(cut=("other_probe",), other=None)[1]["reasons"], ["other_unavailable"])

    def test_disagreement_membership_and_lag(self):
        self.assertEqual(self.check(other=says("voter", number=3, leader=0))[1]["reasons"], ["leader_mismatch"])
        self.assertEqual(self.check(listing=[dict(ID=1), dict(ID=2)])[1]["reasons"], ["membership_mismatch"])
        self.assertEqual(self.check(other=says("voter", number=3, leader=2, applied=1), max_lag=5)[1]["reasons"],
                         ["lag_exceeded"])


@unittest.skipUnless(shutil.which("openssl"), "openssl makes the certificates")
class ExtendedSecret(unittest.TestCase):
    """The files are real ones, made by `etcdduet secret`."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.dir = Path(scratch.name)
        self.cli("--host", A, "--host", B, "--out", self.dir / "pair")

    def cli(self, *argv):
        p = subprocess.run([sys.executable, str(CLI), "secret"] + [str(a) for a in argv], stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT)
        return p.returncode, p.stdout.decode()

    def verify(self, ca, cert):
        for name, text in (("ca", ca), ("cert", cert)):
            (self.dir / name).write_text(text)
        return subprocess.run(["openssl", "verify", "-CAfile", str(self.dir / "ca"), str(self.dir / "cert")],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

    def test_the_new_machine_and_the_pair_trust_each_other_through_one_file(self):
        out = self.dir / "third"
        self.assertEqual(self.cli("--extend", self.dir / "pair", "--host", C, "--out", out)[0], 0)
        old, new = json.loads((self.dir / "pair").read_text()), json.loads(out.read_text())
        self.assertEqual(os.stat(str(out)).st_mode & 0o777, 0o600)
        self.assertEqual((new["cluster"], new["root_password"], new["hosts"]), (old["cluster"], old["root_password"], [C]))
        for name in ("root.crt", "root.key", "client.crt", "client.key"):
            self.assertEqual(new["tls"][name], old["tls"][name])
        for cert in (old["tls"]["node.crt"], new["tls"]["node.crt"], old["tls"]["root.crt"]):
            self.assertTrue(self.verify(new["tls"]["ca.crt"], cert))
        self.assertFalse(self.verify(old["tls"]["ca.crt"], new["tls"]["node.crt"]))
        (self.dir / "node.crt").write_text(new["tls"]["node.crt"])
        self.assertTrue(tool["cert_covers"](str(self.dir / "node.crt"), C))
        self.assertFalse(tool["cert_covers"](str(self.dir / "node.crt"), A))
        self.assertFalse(tool["cert_covers"](str(self.dir / "missing"), C))

    def test_it_refuses_a_covered_host_two_hosts_and_an_existing_file(self):
        pair = self.dir / "pair"
        for argv in (("--host", A, "--out", self.dir / "x"), ("--host", C, "--host", "192.0.2.4", "--out", self.dir / "x"),
                     ("--host", C), ("--host", C, "--out", pair)):
            self.assertNotEqual(self.cli("--extend", pair, *argv)[0], 0, argv)
        self.assertFalse((self.dir / "x").exists())


    def pair_node(self):
        n = node("follow", me=B, peer=A, cluster=json.loads((self.dir / "pair").read_text())["cluster"])
        n.mnt = str(self.dir)
        (self.dir / "ca.crt").write_text(json.loads((self.dir / "pair").read_text())["tls"]["ca.crt"])
        return n

    def test_after_a_rollback_another_file_is_accepted_and_every_ca_is_kept(self):
        n, D = self.pair_node(), "192.0.2.4"
        for host in (C, D):
            self.assertEqual(self.cli("--extend", self.dir / "pair", "--host", host, "--out", self.dir / host)[0], 0)
            text, differs, problem = tool["third_ca"](n, str(self.dir / host), host)
            self.assertEqual((differs, problem), (True, ""))
            (self.dir / "ca.crt").write_text(text)
            self.assertEqual(tool["third_ca"](n, str(self.dir / host), host), (text, False, ""))
        self.assertEqual(len(tool["certificates"](text)), 3)
        for host in (C, D):
            self.assertTrue(self.verify(text, json.loads((self.dir / host).read_text())["tls"]["node.crt"]))

    def test_a_file_of_another_pair_or_for_another_host_is_refused(self):
        n = self.pair_node()
        self.cli("--host", A, "--host", C, "--out", self.dir / "alien")
        self.cli("--extend", self.dir / "pair", "--host", C, "--out", self.dir / "third")
        self.assertIn("not made from this pair", tool["third_ca"](n, str(self.dir / "alien"), C)[2])
        self.assertIn("not made from this pair", tool["third_ca"](n, str(self.dir / "third"), "192.0.2.4")[2])
        (self.dir / "list").write_text("[]")
        os.chmod(str(self.dir / "list"), 0o600)
        self.assertEqual(quiet(tool["third_ca"], n, str(self.dir / "list"), C)[0], 2)

    def test_the_earliest_end_of_two_cas_counts(self):
        self.cli("--extend", self.dir / "pair", "--host", C, "--days", "20", "--out", self.dir / "third")
        n = self.pair_node()
        long = tool["cert_end"](str(self.dir / "ca.crt"))
        (self.dir / "ca.crt").write_text(tool["third_ca"](n, str(self.dir / "third"), C)[0])
        self.assertAlmostEqual((long - tool["cert_end"](str(self.dir / "ca.crt"))) / 86400, 3650 - 20, delta=1)


if __name__ == "__main__":
    unittest.main()
