#!/usr/bin/env python3
# SPDX-License-Identifier: MIT-0
"""The client side of the scenarios: an application that talks to the two rig nodes.

It uses etcd's JSON gateway over HTTPS on the ports the rig publishes on 127.0.0.1, with the
application client certificate (no CN) and root's password, the way an application would log
in. etcdduet itself never does this; it uses etcdctl with the root certificate.

Standard library only. Every number it prints is measured by the call that prints it.
"""
import argparse
import base64
import http.client
import json
import math
import os
import ssl
import statistics
import sys
import time

WORK = os.environ.get("ETCDDUET_TEST_DIR", ".work")
PORTS = {"a": int(os.environ.get("ETCDDUET_TEST_PORT_A", 12379)), "b": int(os.environ.get("ETCDDUET_TEST_PORT_B", 22379)),
         "c": int(os.environ.get("ETCDDUET_TEST_PORT_C", 42379)),
         "m": int(os.environ.get("ETCDDUET_TEST_PORT_M", 32379))}


def b64(s):
    return base64.b64encode(s if isinstance(s, bytes) else s.encode()).decode()


def conf_dir():
    for n in ("a", "b", "m"):
        d = os.path.join(WORK, "conf-" + n)
        if os.path.exists(os.path.join(d, "mount", "ca.crt")):
            return d
    sys.exit("probe: no node config under %s" % WORK)


class Api:
    """One HTTPS connection to one node's gateway. Errors come back as (status, message), never as exceptions."""

    def __init__(self, node, timeout=3, cert="client", conf=None):
        self.node, self.timeout, self.token, self.c = node, timeout, None, None
        d = conf or conf_dir()
        self.ctx = ssl.create_default_context(cafile=os.path.join(d, "mount", "ca.crt"))
        if cert:
            self.ctx.load_cert_chain(os.path.join(d, "mount", cert + ".crt"), os.path.join(d, "mount", cert + ".key"))
        with open(os.path.join(conf_dir(), "root.pw")) as f:
            self.pw = f.read().strip()
        self.user = "root"

    def call(self, path, body, timeout=None):
        h = {"Content-Type": "application/json"}
        if self.token:
            h["Authorization"] = self.token
        try:
            if self.c is None:
                self.c = http.client.HTTPSConnection("127.0.0.1", PORTS[self.node], context=self.ctx, timeout=timeout or self.timeout)
            self.c.request("POST", path, json.dumps(body), h)
            r = self.c.getresponse()
            data = r.read()
        except (OSError, http.client.HTTPException) as e:
            self.close()
            return 0, "%s: %s" % (type(e).__name__, e)
        try:
            j = json.loads(data.decode())
        except ValueError:
            return r.status, data.decode("utf-8", "replace").strip()[:200]
        if r.status != 200:
            return r.status, str(j.get("message") or j.get("error") or j)[:200]
        return 200, j

    def close(self):
        try:
            if self.c:
                self.c.close()
        except OSError:
            pass
        self.c = None

    def login(self, via=None):
        """A token for root. A learner refuses Authenticate, so the token may have to come from the other node."""
        st, j = (via or self).call("/v3/auth/authenticate", {"name": self.user, "password": self.pw})
        if st == 200:
            self.token = j["token"]
        return st, j

    def login_any(self):
        tf = os.environ.get("ETCDDUET_TOKEN_FILE")      # a token saved earlier: for reading a follow whose lead is dead
        if tf and os.path.exists(tf):
            self.token = open(tf).read().strip()
            return 200, {}
        st, j = self.login()
        if st != 200:
            for n in ("a", "b"):
                if n != self.node:
                    other = Api(n, self.timeout)
                    st2, j2 = self.login(via=other)
                    other.close()
                    if st2 == 200:
                        return st2, j2
        return st, j


def prefix_end(p):
    b = bytearray(p.encode())
    b[-1] += 1
    return bytes(b)


def read_range(api, request, wait_for_token=False, **kwargs):
    """Allow a learner to apply a recent auth entry without changing peers or credentials."""
    delays = (0, 0.05, 0.1, 0.2, 0.4, 0.8) if wait_for_token and request["serializable"] else (0,)
    for delay in delays:
        if delay:
            time.sleep(delay)
        st, j = api.call("/v3/kv/range", request, **kwargs)
        if st != 401 or j != "etcdserver: invalid auth token":
            break
    return st, j


def list_keys(api, prefix, serializable=True):
    """All keys under a prefix as {key: mod_revision}, read in pages."""
    out, start, end = {}, prefix.encode(), prefix_end(prefix)
    while True:
        request = {"key": b64(start), "range_end": b64(end), "serializable": serializable,
                   "keys_only": True, "limit": "5000"}
        st, j = read_range(api, request, wait_for_token=serializable, timeout=30)
        if st != 200:
            return None, j
        for kv in j.get("kvs") or []:
            out[base64.b64decode(kv["key"]).decode()] = int(kv["mod_revision"])
        if not j.get("more"):
            return out, None
        start = base64.b64decode(j["kvs"][-1]["key"]) + b"\0"


def stats(xs):
    xs = sorted(xs)
    return {"median": round(statistics.median(xs), 2), "min": round(xs[0], 2), "max": round(xs[-1], 2),
            "p95": round(xs[int(len(xs) * 0.95) - 1], 2)} if xs else {}


def cmd_load(a):
    """Write PREFIX0, PREFIX1, ... one at a time for some seconds. A write counts as acknowledged when the gateway
    answered 200; its key, revision and time go to --out. With --follow a refused write is retried on the other node.
    With --nodes a,b,c it goes to the next of these, as a client with three endpoints does; the first is where it starts."""
    nodes = a.nodes.split(",") if a.nodes else ["a", "b"] if a.follow else [a.node]
    api = Api(nodes[0] if a.nodes else a.node, a.timeout)
    api.login_any()
    acked, errors, first_error, refused, gaps, moved = 0, 0, "", 0, [], []
    first_err_at = last_ack_at = None
    t_end = time.time() + a.seconds
    t_start = last = time.time()
    i = 0
    with open(a.out, "w") as f:
        while time.time() < t_end and not (a.stop_file and os.path.exists(a.stop_file)):
            key = "%s%d" % (a.prefix, i)
            st, j = api.call("/v3/kv/put", {"key": b64(key), "value": b64(str(i).ljust(a.value_size, "x"))})
            now = time.time()
            if st == 200:
                f.write("%s %s %.3f\n" % (key, j["header"]["revision"], now))
                gaps.append((now - last) * 1000)
                last = now
                last_ack_at = round(now - t_start, 2)
                acked += 1
                i += 1
            else:
                errors += 1
                if not first_error:
                    first_error, first_err_at = "%s %s" % (st, j), round(now - t_start, 2)
                if "auth token" in str(j) or st == 401:
                    api.login_any()
                elif len(nodes) > 1:
                    api.close()
                    api = Api(nodes[(nodes.index(api.node) + 1) % len(nodes)], a.timeout)
                    api.login_any()
                    moved.append(round(now - t_start, 2))
                    time.sleep(0.02)
                else:
                    refused += 1
                    time.sleep(0.05)
            if a.rate:
                time.sleep(max(0, 1.0 / a.rate - (time.time() - now)))
    el = time.time() - t_start
    print(json.dumps({"acked": acked, "acked_per_s": round(acked / el), "errors": errors, "refused": refused,
                      "first_error": first_error, "first_error_at_s": first_err_at, "last_ack_at_s": last_ack_at, "moved_at_s": moved[:6],
                      "median_gap_ms": round(statistics.median(gaps), 2) if gaps else None,
                      "max_gap_ms": round(max(gaps), 1) if gaps else None, "last_node": api.node}))


def cmd_ping(a):
    """Does the node's published client port answer at all? Any HTTP answer counts: this tests the path from the
    host into the container, not etcd's opinion of the request."""
    api = Api(a.node, a.timeout)
    t0 = time.time()
    st, j = api.call("/v3/maintenance/status", {})
    api.close()
    print("%s %s [%.0f ms]" % ("alive" if st else "dead", "HTTP %s" % st if st else j, (time.time() - t0) * 1000))
    return 0 if st else 1


def read_receipts(path, prefix):
    rows = []
    with open(path) as f:
        for index, line in enumerate(f):
            key, revision, written = line.split()
            revision, written = int(revision), float(written)
            if (key != prefix + str(index) or revision <= (rows[-1][1] if rows else 0)
                    or not math.isfinite(written) or written < 0):
                raise ValueError("invalid receipt for acknowledged write %d" % index)
            rows.append((key, revision, written))
    if not rows:
        raise ValueError("no acknowledged writes")
    return rows


def cmd_present(a):
    """Which of the acknowledged writes in ACKFILE does NODE hold (read from its own copy)?"""
    api = Api(a.node, 10)
    st, j = api.login_any()
    if st != 200:
        sys.exit("probe present: cannot log in: %s" % j)
    have, err = list_keys(api, a.prefix)
    if have is None:
        sys.exit("probe present: %s" % err)
    try:
        acked = read_receipts(a.ackfile, a.prefix)
    except (ValueError, OSError) as e:
        sys.exit("probe present: %s" % e)
    # A client that moved on after a timeout can have written the key twice: the first request was applied late.
    if any(k in have and (have[k] < revision if getattr(a, "retried", False) else have[k] != revision) for k, revision, _ in acked):
        sys.exit("probe present: an acknowledged key has a different revision")
    missing = [k for k, _, _ in acked if k not in have]
    last_present = max([float(t) for k, _, t in acked if k in have] or [0])
    first_missing = min([float(t) for k, _, t in acked if k not in have] or [0])
    print(json.dumps({"acked": len(acked), "missing": len(missing), "on_node": len(have),
                      "first_missing": missing[0] if missing else None,
                      "missing_span_ms": round((max(float(t) for _, _, t in acked) - first_missing) * 1000) if missing else 0,
                      "last_present_at": last_present}))


def cmd_lag(a):
    """N single writes on the lead; after each, read the follow's own copy until it shows the write."""
    lead, follow = Api(a.lead), Api(a.follow)
    lead.login()
    follow.token = lead.token
    put_ms, seen_ms, polls = [], [], []
    st, _ = follow.call("/v3/kv/range", {"key": b64("lag/x"), "serializable": True})
    t0 = time.perf_counter()
    for _ in range(20):
        follow.call("/v3/kv/range", {"key": b64("lag/x"), "serializable": True})
    one = (time.perf_counter() - t0) * 1000 / 20
    for i in range(a.count):
        key = b64("lag/%d" % i)
        t0 = time.perf_counter()
        st, j = lead.call("/v3/kv/put", {"key": key, "value": b64("v")})
        t1 = time.perf_counter()
        if st != 200:
            sys.exit("probe lag: put failed: %s %s" % (st, j))
        rev, n = j["header"]["revision"], 0
        while True:
            n += 1
            st, r = follow.call("/v3/kv/range", {"key": key, "serializable": True})
            if st == 200 and r.get("kvs") and r["kvs"][0]["mod_revision"] == rev:
                break
            if time.perf_counter() - t1 > 10:
                sys.exit("probe lag: write %d not on the follow after 10 s (%s %s)" % (i, st, r))
        seen_ms.append((time.perf_counter() - t1) * 1000)
        put_ms.append((t1 - t0) * 1000)
        polls.append(n)
    print(json.dumps({"writes": a.count, "put_ms": stats(put_ms), "readable_on_follow_ms": stats(seen_ms),
                      "first_read_had_it": sum(1 for n in polls if n == 1), "one_read_ms": round(one, 2)}))


def cmd_fill(a):
    """COUNT keys PREFIX000000.. in transactions of --batch puts."""
    api = Api(a.node, 30)
    st, j = api.login()
    if st != 200:
        sys.exit("probe fill: cannot log in: %s" % j)
    t0 = time.time()
    val = b64("v".ljust(a.value_size, "x"))
    for base in range(0, a.count, a.batch):
        ops = [{"request_put": {"key": b64("%s%07d" % (a.prefix, i)), "value": val}} for i in range(base, min(a.count, base + a.batch))]
        st, j = api.call("/v3/kv/txn", {"success": ops})
        if st != 200:
            if "auth token" in str(j):
                api.login()
                st, j = api.call("/v3/kv/txn", {"success": ops})
            if st != 200:
                sys.exit("probe fill: %s %s" % (st, j))
    print(int((time.time() - t0) * 1000))


def cmd_puts(a):
    """COUNT single puts (one raft entry each), as fast as one connection goes. Prints the milliseconds it took."""
    api = Api(a.node, 30)
    api.login()
    t0 = time.time()
    for i in range(a.count):
        st, j = api.call("/v3/kv/put", {"key": b64("%s%d" % (a.prefix, i % a.keys)), "value": b64(str(i))})
        if st != 200:
            if "auth token" in str(j):
                api.login()
                continue
            sys.exit("probe puts: %s %s" % (st, j))
    print(int((time.time() - t0) * 1000))


ODD = [b"odd/\x00nul", b"odd/\x00\x00", b"odd/\xff\xfe-not-utf8", b"odd/\xff", b"odd/-starts-with-dash", b"odd/--rev=1",
       b"odd/sp ace", b"odd/new\nline", b"odd/tab\there", "odd/\ud55c\uae00".encode(), b"odd/quote'\"", b"odd/\xc3\x28",
       b"odd/z" + b"\x00" * 3 + b"\xff" * 3, b"odd/empty-value", b"odd/big-value", b"odd/a", b"odd/b", b"odd/c"]


def cmd_odd(a):
    """Keys that are hard to pass on a command line: NUL bytes, bytes that are not UTF-8, a leading dash,
    a newline; plus an empty value and a 1 MiB value. Prints how many were written."""
    api = Api(a.node, 30)
    api.login()
    for k in ODD:
        v = b"" if k.endswith(b"empty-value") else (b"x" * (1 << 20) if k.endswith(b"big-value") else b"v:" + k)
        st, j = api.call("/v3/kv/put", {"key": b64(k), "value": b64(v)})
        if st != 200:
            sys.exit("probe odd: %s %s" % (st, j))
    print(len(ODD))


def cmd_peerport(a):
    """One request to a node's *peer* port (published at the client port + 1) with the given certificate.
    Prints `200 cluster ID` or what went wrong; exit 0 when it was let in."""
    d = conf_dir()
    try:
        ctx = ssl.create_default_context(cafile=os.path.join(d, "mount", "ca.crt"))
        ctx.load_cert_chain(os.path.join(d, "mount", a.cert + ".crt"), os.path.join(d, "mount", a.cert + ".key"))
        c = http.client.HTTPSConnection("127.0.0.1", PORTS[a.node] + 1, context=ctx, timeout=3)
        c.request("GET", "/members")
        r = c.getresponse()
        r.read()
        print("%s cluster %s" % (r.status, (r.getheader("X-Etcd-Cluster-ID") or "?").lstrip("0")))
        sys.exit(0 if r.status == 200 else 1)
    except (OSError, http.client.HTTPException) as e:
        print("%s: %s" % (type(e).__name__, e))
        sys.exit(1)


def cmd_until(a):
    """Wait until NODE holds COUNT keys under PREFIX in its own copy. Prints the milliseconds waited."""
    api = Api(a.node, 10)
    t0 = time.time()
    while time.time() - t0 < a.seconds:
        if not api.token:
            api.login_any()
        st, j = api.call("/v3/kv/range", {"key": b64(a.prefix), "range_end": b64(prefix_end(a.prefix)), "serializable": True, "count_only": True})
        if st == 200 and int(j.get("count", 0)) == a.count:
            print(int((time.time() - t0) * 1000))
            return
        if st != 200:
            api.token = None
        time.sleep(0.02)
    sys.exit(1)


def cmd_try(a):
    """One request unless explicitly waiting for a new token. Exit 0 for status 200."""
    if a.wait_for_token and (a.what != "get" or not a.serializable or not a.token_from
                             or a.token_from == a.node or a.user or a.token_file or a.password is not None):
        sys.exit("--wait-for-token requires a serializable read with a new token from the other node")
    api = Api(a.node, a.timeout, cert=None if a.cert == "none" else a.cert, conf=a.conf)
    if a.token_from:
        other = Api(a.token_from, a.timeout)
        st, j = api.login(via=other)
        if st != 200:
            print("%s %s (login on %s)" % (st, j, a.token_from))
            sys.exit(1)
    if a.token_file:
        if os.path.exists(a.token_file):
            api.token = open(a.token_file).read().strip()
    if a.password is not None:
        api.pw = a.password
    if a.user:      # another user than root: its password is read from a file, as an application would
        api.user, api.pw = a.user, open(a.password_file).read().strip()
        st, j = api.login()
        if st != 200:
            print("%s %s (login as %s)" % (st, j, a.user))
            sys.exit(1)
    k = b64(a.key)
    if a.what == "login":
        st, j = api.login()
        if st == 200 and a.token_file:
            with open(os.open(a.token_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                f.write(j["token"])
            j = "token received"
    elif a.what == "get":
        st, j = read_range(api, {"key": k, "serializable": a.serializable}, wait_for_token=a.wait_for_token)
        if st == 200:
            kvs = j.get("kvs") or []
            j = "revision %s, %s" % (j["header"]["revision"], "value %s (mod_revision %s)" % (base64.b64decode(kvs[0].get("value", "")).decode(), kvs[0]["mod_revision"]) if kvs else "no such key")
    elif a.what == "put":
        st, j = api.call("/v3/kv/put", {"key": k, "value": b64(a.value)})
        if st == 200:
            j = "revision %s" % j["header"]["revision"]
    elif a.what == "grant":
        st, j = api.call("/v3/lease/grant", {"TTL": str(a.ttl)})
        if st == 200:
            lid = j["ID"]
            st, j2 = api.call("/v3/kv/put", {"key": k, "value": b64(a.value), "lease": lid})
            j = "lease %x ttl %s" % (int(lid), j["TTL"]) if st == 200 else j2
    elif a.what == "status":
        st, j = api.call("/v3/maintenance/status", {})
        if st == 200:
            j = "leader %s raftIndex %s revision %s isLearner %s errors %s" % (j.get("leader"), j.get("raftIndex"), j["header"].get("revision"), j.get("isLearner", False), j.get("errors"))
    else:
        sys.exit("probe try: login, get, put, grant or status")
    print("%s %s" % (st, j))
    sys.exit(0 if st == 200 else 1)


def cmd_watch(a):
    """Open a watch on KEY from --rev through the gateway and print what arrives for some seconds.
    After a second of silence nothing more is read. With --first it waits all the time for one event and ends with it."""
    api = Api(a.node, a.seconds + 2)
    st, j = api.login_any()
    h = {"Content-Type": "application/json", "Authorization": api.token or ""}
    body = {"create_request": {"key": b64(a.key), "range_end": b64(prefix_end(a.key))}}
    if a.rev:
        body["create_request"]["start_revision"] = str(a.rev)
    events, lines, t0, end = 0, [], time.time(), "open until the time was up"
    try:
        c = http.client.HTTPSConnection("127.0.0.1", PORTS[a.node], context=api.ctx, timeout=a.seconds if a.first else 1)
        c.request("POST", "/v3/watch", json.dumps(body), h)
        r = c.getresponse()
        while time.time() - t0 < a.seconds:
            try:
                ln = r.readline()
            except OSError as e:
                if "timed out" in str(e):
                    continue
                end = "broken: %s" % e
                break
            if not ln:
                end = "closed by the server after %.1f s" % (time.time() - t0)
                break
            try:
                m = json.loads(ln.decode())
            except ValueError:
                continue
            res = m.get("result") or {}
            if "error" in m:
                lines.append("error: %s" % str(m["error"].get("message"))[:160])
            elif res.get("created"):
                lines.append("created" + (", canceled: %s" % res.get("cancel_reason") if res.get("canceled") else ""))
            elif res.get("canceled"):
                lines.append("canceled: %s (compact_revision %s)" % (res.get("cancel_reason", ""), res.get("compact_revision", "")))
            ev = res.get("events") or []
            events += len(ev)
            if ev and len(lines) < 6:
                lines.append("events up to revision %s" % ev[-1]["kv"]["mod_revision"])
            if ev and a.first:
                end = "ended after the first event"
                break
    except (OSError, http.client.HTTPException) as e:
        end = "failed: %s: %s" % (type(e).__name__, e)
    print(json.dumps({"events": events, "messages": lines[:8], "end": end}))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd")
    p = sub.add_parser("load")
    p.add_argument("--node", default="a")
    p.add_argument("--seconds", type=float, default=10)
    p.add_argument("--prefix", default="w:")
    p.add_argument("--out", required=True)
    p.add_argument("--rate", type=float, default=0)
    p.add_argument("--value-size", type=int, default=0)
    p.add_argument("--timeout", type=float, default=3)
    p.add_argument("--follow", action="store_true")
    p.add_argument("--nodes", help="the client's endpoints in order, e.g. a,b,c")
    p.add_argument("--stop-file", help="end early once this file exists")
    p.set_defaults(fn=cmd_load)
    p = sub.add_parser("ping")
    p.add_argument("node")
    p.add_argument("--timeout", type=float, default=1.5)
    p.set_defaults(fn=cmd_ping)
    p = sub.add_parser("present")
    p.add_argument("node")
    p.add_argument("prefix")
    p.add_argument("ackfile")
    p.add_argument("--retried", action="store_true", help="the client retried on other members: a key may be newer than its receipt")
    p.set_defaults(fn=cmd_present)
    p = sub.add_parser("lag")
    p.add_argument("lead")
    p.add_argument("follow")
    p.add_argument("count", type=int)
    p.set_defaults(fn=cmd_lag)
    p = sub.add_parser("fill")
    p.add_argument("node")
    p.add_argument("count", type=int)
    p.add_argument("prefix")
    p.add_argument("--value-size", type=int, default=0)
    p.add_argument("--batch", type=int, default=100)
    p.set_defaults(fn=cmd_fill)
    p = sub.add_parser("puts")
    p.add_argument("node")
    p.add_argument("count", type=int)
    p.add_argument("prefix")
    p.add_argument("--keys", type=int, default=1000)
    p.set_defaults(fn=cmd_puts)
    p = sub.add_parser("peerport")
    p.add_argument("node")
    p.add_argument("cert", choices=["node", "client", "root"])
    p.set_defaults(fn=cmd_peerport)
    p = sub.add_parser("odd")
    p.add_argument("node")
    p.set_defaults(fn=cmd_odd)
    p = sub.add_parser("until")
    p.add_argument("node")
    p.add_argument("seconds", type=float)
    p.add_argument("count", type=int)
    p.add_argument("prefix")
    p.set_defaults(fn=cmd_until)
    p = sub.add_parser("try")
    p.add_argument("node")
    p.add_argument("what")
    p.add_argument("--key", default="probe/k")
    p.add_argument("--value", default="v")
    p.add_argument("--ttl", type=int, default=600)
    p.add_argument("--serializable", action="store_true")
    p.add_argument("--token-from")
    p.add_argument("--wait-for-token", action="store_true",
                   help="allow a brief auth propagation delay on the same serializable range read")
    p.add_argument("--token-file")
    p.add_argument("--password")
    p.add_argument("--user")
    p.add_argument("--password-file")
    p.add_argument("--cert", default="client")
    p.add_argument("--conf")
    p.add_argument("--timeout", type=float, default=3)
    p.set_defaults(fn=cmd_try)
    p = sub.add_parser("watch")
    p.add_argument("node")
    p.add_argument("key")
    p.add_argument("--rev", type=int, default=0)
    p.add_argument("--first", action="store_true")
    p.add_argument("--seconds", type=float, default=3)
    p.set_defaults(fn=cmd_watch)
    a = ap.parse_args()
    if not a.cmd:
        ap.print_help()
        return 2
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())
