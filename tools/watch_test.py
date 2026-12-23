#!/usr/bin/env python3
"""Tests for tools/bondtun-watch.py: rates, events, minute flags, the report."""
import importlib.util
import io
import json
import os
import socket
import tempfile
import threading
import time
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp()
os.environ["BONDTUN_WATCH_DIR"] = TMP
spec = importlib.util.spec_from_file_location("watch", os.path.join(HERE, "bondtun-watch.py"))
w = importlib.util.module_from_spec(spec)
spec.loader.exec_module(w)


def path(pid, sent, lost, tx, rx, srtt=40, min_rtt=30, state="active"):
    return {"path_id": pid, "srtt_ms": srtt, "min_rtt_ms": min_rtt, "cwnd": 1, "in_flight": 0,
            "bytes_tx": tx, "bytes_rx": rx, "pkt_sent": sent, "pkt_recv": 0, "pkt_lost": lost,
            "state_label": state}


def status(*clients):
    return {"ok": True, "clients": [{"user": u, "endpoint": "1.2.3.4:5", "connected_sec": sec, "paths": ps}
                                    for u, sec, ps in clients]}


def test_rates_and_loss():
    a = status(("iphone", 100, [path(0, 1000, 0, 0, 0)]))
    b = status(("iphone", 110, [path(0, 2000, 50, 12_500_000, 1_250_000)]))
    (r,) = w.path_rows(a, b, 10)
    assert (r["down"], r["up"], r["sent"], r["lost"]) == (10.0, 1.0, 1000, 50), r


def test_new_line_and_counter_reset_get_no_rates():
    a = status(("iphone", 100, [path(0, 5000, 0, 0, 0)]))
    b = status(("iphone", 5, [path(0, 10, 0, 0, 0), path(1, 10, 0, 0, 0)]))
    assert all("sent" not in r for r in w.path_rows(a, b, 10))


def test_events():
    a = status(("iphone", 100, [path(0, 1, 0, 0, 0), path(1, 1, 0, 0, 0)]), ("ipad", 50, []))
    b = status(("iphone", 110, [path(0, 1, 0, 0, 0, state="standby"), path(2, 1, 0, 0, 0)]))
    ev = w.events(a, b, 10, 10)
    assert ev == ["ipad: disconnected", "iphone: line 1 gone", "iphone: line 2 added",
                  "iphone: line 0 active -> standby"], ev
    assert w.events(status(("iphone", 100, [])), status(("iphone", 3, [])), 10, 11) == \
        ["engine restarted", "iphone: reconnected"]


def gstatus(*clients):
    """Phones on the server's shared key: all named (global), told apart by vpn_ip."""
    return {"ok": True, "clients": [{"user": "(global)", "vpn_ip": ip, "endpoint": "1.2.3.4:5",
                                     "connected_sec": sec, "paths": ps} for ip, sec, ps in clients]}


def test_shared_key_phones_are_told_apart():
    iphone = lambda sec, ps: ("10.0.0.2", sec, ps)
    s26 = lambda sec, ps: ("10.0.0.3", sec, ps)
    a = gstatus(iphone(100, [path(0, 1000, 0, 0, 0)]), s26(500, [path(0, 1000, 0, 0, 0), path(1, 1, 0, 0, 0)]))
    # Same phones, same lines, listed the other way round: nothing happened.
    b = gstatus(s26(510, [path(0, 2000, 0, 0, 0), path(1, 1, 0, 0, 0)]), iphone(110, [path(0, 1500, 30, 0, 0)]))
    assert w.events(a, b, 10, 10) == [], w.events(a, b, 10, 10)
    rows = {(r["user"], r["path"]): r for r in w.path_rows(a, b, 10)}
    assert rows[("phone-10.0.0.2", 0)]["lost"] == 30 and rows[("phone-10.0.0.2", 0)]["sent"] == 500
    assert rows[("phone-10.0.0.3", 0)]["lost"] == 0 and rows[("phone-10.0.0.3", 0)]["sent"] == 1000
    # A real reconnect is still one.
    c = gstatus(s26(520, [path(0, 2000, 0, 0, 0), path(1, 1, 0, 0, 0)]), iphone(2, []))
    assert w.events(b, c, 10, 10) == ["phone-10.0.0.2: reconnected"], w.events(b, c, 10, 10)
    # A named user keeps its name.
    assert w.who({"user": "buddy", "vpn_ip": "10.0.0.9"}) == "buddy"


def rec(t, paths, **kw):
    r = {"t": t, "cpu": 5, "steal": 0, "udp_drops": 0, "kernel_drops": 0, "ping": 2.0, "paths": paths}
    r.update(kw)
    return r


def test_minute_flags():
    busy = {"user": "iphone", "path": 0, "state": "active", "srtt": 900, "min_rtt": 40,
            "down": 20.0, "up": 1.0, "sent": 1000, "lost": 40}
    idle_bloat = dict(busy, path=1, down=0.0, up=0.0, lost=0)  # a queue on an idle line is stale srtt
    mins = w.minutes([rec(600, [busy, idle_bloat]), rec(610, [busy, idle_bloat], steal=22)])
    kinds = {k for k, _ in mins[0]["flags"]}
    assert kinds == {"LOSS", "QUEUE", "STEAL"}, mins[0]["flags"]
    clean = w.minutes([rec(1200, [dict(busy, srtt=50, lost=0)])])
    assert clean[0]["flags"] == [], clean[0]["flags"]


def test_report_reads_log():
    t = int(time.time()) - 120
    day = time.strftime("%Y-%m-%d", time.localtime(t))
    p = {"user": "s26", "path": 3, "state": "active", "srtt": 60, "min_rtt": 40,
         "down": 5.0, "up": 0.5, "sent": 1000, "lost": 100}
    with open(os.path.join(TMP, day + ".jsonl"), "w") as f:
        f.write(json.dumps(rec(t, [p], events=["s26: reconnected"])) + "\n")
    out = io.StringIO()
    with redirect_stdout(out):
        w.report(["--last", "1h"])
    s = out.getvalue()
    assert "LOSS s26/3 10.0%" in s and "RECONNECT" in s and "1 of 1 minutes" in s, s


def test_line_changes_are_not_trouble_and_idle_lines_hidden():
    busy = {"user": "phone-10.8.0.43", "path": 0, "state": "active", "srtt": 900, "min_rtt": 40,
            "down": 20.0, "up": 1.0, "sent": 1000, "lost": 200}
    held = {"user": "phone-10.8.0.25", "path": 7, "state": "closed", "srtt": 127, "min_rtt": 30,
            "down": 0.0, "up": 0.0, "sent": 0, "lost": 0}
    mins = w.minutes([rec(600, [held], events=["phone-10.8.0.44: line 2 added"]),
                      rec(660, [busy, held])])
    v = w.verdict(mins)
    assert v.startswith("1 of 2 minutes had trouble") and "LINE-CHANGE" not in v.split("(")[0], v
    assert "phone-10.8.0.43" in v and "lines coming or going" in v, v
    shown = w.fmt_minute(mins[1], "")
    assert "phone-10.8.0.43/0" in shown and "phone-10.8.0.25/7" not in shown and "1 idle lines" in shown, shown


def test_control_endpoint_and_get_status():
    conf = os.path.join(TMP, "server.conf")
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    port = srv.getsockname()[1]
    open(conf, "w").write(f"[Interface]\nListen = 0.0.0.0:443\n\n[Control]\nListen = 127.0.0.1:{port}\n")
    assert w.control_endpoint(conf) == ("127.0.0.1", port)
    open(os.path.join(TMP, "none.conf"), "w").write("[Interface]\nListen = 0.0.0.0:443\n# [Control]\n# Listen = 127.0.0.1:9090\n")
    assert w.control_endpoint(os.path.join(TMP, "none.conf")) is None

    def serve():
        c, _ = srv.accept()
        assert b"get_status" in c.recv(100)
        c.sendall(json.dumps(status(("iphone", 1, []))).encode() + b"\n")
        c.close()
    threading.Thread(target=serve, daemon=True).start()
    assert w.get_status(("127.0.0.1", port))["clients"][0]["user"] == "iphone"


def test_prune():
    from datetime import datetime
    open(os.path.join(TMP, "2000-01-01.jsonl"), "w").close()
    w.prune(TMP, today=datetime(2000, 1, 20))
    assert not os.path.exists(os.path.join(TMP, "2000-01-01.jsonl"))


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
