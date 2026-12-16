#!/usr/bin/env python3
"""Tests for tools/bondtun-tune.py: judging, the ladder, rollback, the fixes."""
import importlib.util
import json
import os
import socket
import tempfile
import threading
import time
from datetime import datetime

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp()
os.environ["BONDTUN_WATCH_DIR"] = os.path.join(TMP, "watch")
os.environ["BONDTUN_TUNE_STATE"] = os.path.join(TMP, "state")
os.environ["BONDTUN_TUNE_LOG"] = os.path.join(TMP, "log")
spec = importlib.util.spec_from_file_location("tune", os.path.join(HERE, "bondtun-tune.py"))
tn = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tn)


class FakeEngine:
    """The engine's control API: get_stats, bondtun_get_cc, bondtun_set_cc."""

    def __init__(self, values=None):
        self.values = dict(values or {"cwnd-gain": 5.0, "min-cwnd": 30.0})
        self.sets = []
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.endpoint = self.sock.getsockname()
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            c, _ = self.sock.accept()
            req = json.loads(c.recv(4096).decode())
            if req["cmd"] == "bondtun_get_cc":
                r = {"ok": True, "value": self.values[req["name"]], "base": 2}
            elif req["cmd"] == "bondtun_set_cc":
                self.values[req["name"]] = req["value"]
                self.sets.append((req["name"], req["value"]))
                r = {"ok": True, "value": req["value"]}
            else:
                r = {"ok": True}
            c.sendall(json.dumps(r).encode())
            c.close()


def rec(t, user="iphone", down=50.0, queue=40, sent=1000, lost=0):
    return {"t": t, "paths": [{"user": user, "path": 0, "down": down, "up": 1.0, "srtt": 30 + queue,
                               "min_rtt": 30, "sent": sent, "lost": lost}]}


def window(t_end, **kw):
    """5 busy minutes ending at t_end, a sample every 10 s."""
    return [rec(t_end - WIN + 10 * i, **kw) for i in range(1, WIN // 10 + 1)]


WIN = tn.WINDOW


def test_judge_discounts_queue_and_loss():
    clean = tn.judge(tn.per_user(window(1000))["iphone"])
    queued = tn.judge(tn.per_user(window(1000, queue=600))["iphone"])
    lossy = tn.judge(tn.per_user(window(1000, lost=50))["iphone"])
    assert clean["mbps"] == 50.0 and clean["loss"] == 0
    assert queued["score"] < clean["score"] / 2, (queued, clean)
    assert lossy["loss"] == 5.0 and lossy["score"] < clean["score"], lossy


def test_idle_is_not_judged():
    assert tn.judge(tn.per_user(window(1000, down=0.5))["iphone"]) is None
    assert tn.busiest(window(1000, down=0.5)) is None


def test_busiest_picks_the_heavy_device():
    rs = window(1000, user="iphone", down=10) + window(1000, user="s26", down=80)
    assert tn.busiest(rs) == "s26"


def test_guard():
    assert tn.guard_tripped([s for s in tn.per_user(window(1000, queue=2000))["iphone"]])
    assert tn.guard_tripped([s for s in tn.per_user(window(1000, lost=200))["iphone"]])
    assert not tn.guard_tripped([s for s in tn.per_user(window(1000))["iphone"]])


def test_nearest_rung():
    assert tn.nearest_rung({"cwnd-gain": 5.0, "min-cwnd": 30}) == 5
    assert tn.nearest_rung({"cwnd-gain": 2.0, "min-cwnd": 4}) == 0


def fresh(mode="apply"):
    st = tn.fresh_state()
    st["mode"] = mode
    return st


def test_observe_never_changes():
    eng = FakeEngine()
    st = fresh("observe")
    t = 3600 * 30
    for k in range(6):
        t += WIN
        out = tn.tune_step(st, window(t, queue=600), t=t, endpoint=eng.endpoint, live=dict(eng.values))
        assert out in ("observed",), out
    assert eng.sets == []
    assert st["rung"] == 5 and st["start"] == {"cwnd-gain": 5.0, "min-cwnd": 30.0}
    hour = datetime.fromtimestamp(t).hour
    n, _ = st["table"][f"iphone|{hour:02d}"]["5"]
    assert n == 6


def test_queueing_tries_calmer_then_rolls_back_if_worse():
    eng = FakeEngine()
    st = fresh()
    t = 200000
    # three windows on step 5 with a big queue: learned, then it tries step 4
    for k in range(3):
        t += WIN
        out = tn.tune_step(st, window(t, queue=400), t=t, endpoint=eng.endpoint, live=dict(eng.values))
    assert out == "changed", out
    assert st["rung"] == 4 and eng.values == {"cwnd-gain": 4.0, "min-cwnd": 20}, eng.values
    # step 4 is much worse: back to 5
    t += WIN
    out = tn.tune_step(st, window(t, down=10, queue=400), t=t, endpoint=eng.endpoint, live=dict(eng.values))
    assert out == "rolled back", out
    assert st["rung"] == 5 and eng.values["cwnd-gain"] == 5.0
    # and it waits out the cooldown before trying anything else
    t += WIN
    assert tn.tune_step(st, window(t, queue=400), t=t, endpoint=eng.endpoint, live=dict(eng.values)) == "cooling down"


def test_better_step_is_kept_and_learned():
    eng = FakeEngine()
    st = fresh()
    t = 300000
    for k in range(3):
        t += WIN
        tn.tune_step(st, window(t, queue=400), t=t, endpoint=eng.endpoint, live=dict(eng.values))
    assert st["rung"] == 4
    t += WIN
    tn.tune_step(st, window(t, queue=60), t=t, endpoint=eng.endpoint, live=dict(eng.values))
    assert st["rung"] == 4 and st["pending"] is None
    log = open(os.path.join(TMP, "log", "actions.log")).read()
    assert "kept step 4" in log, log


def test_guard_rolls_back_at_once():
    eng = FakeEngine()
    st = fresh()
    t = 400000
    for k in range(3):
        t += WIN
        tn.tune_step(st, window(t, queue=400), t=t, endpoint=eng.endpoint, live=dict(eng.values))
    assert st["rung"] == 4
    # 60 s later the line is losing heavily
    bad = [rec(t + 10 * i, lost=300) for i in range(1, 7)]
    out = tn.tune_step(st, window(t, queue=400) + bad, t=t + 60, endpoint=eng.endpoint, live=dict(eng.values))
    assert out == "rolled back (guard)", out
    assert st["rung"] == 5


def test_learned_best_is_used_for_that_hour():
    eng = FakeEngine({"cwnd-gain": 2.0, "min-cwnd": 4})
    st = fresh()
    t = 3600 * 140   # the top of an hour: all three windows in it
    hour = datetime.fromtimestamp(t + WIN).hour
    st["table"][f"iphone|{hour:02d}"] = {"3": [5, 80.0]}
    for k in range(3):
        t += WIN
        out = tn.tune_step(st, window(t, down=30), t=t, endpoint=eng.endpoint, live=dict(eng.values))
    assert out == "changed" and st["rung"] == 3, (out, st["rung"])
    assert "has done best" in open(os.path.join(TMP, "log", "actions.log")).read()


def test_off_and_pause():
    st = fresh()
    st["paused_until"] = time.time() + 100
    assert tn.tune_step(st, [], live={"cwnd-gain": 2.0, "min-cwnd": 4}) == "paused"


def test_old_engine_is_still_analysed_never_changed():
    eng = FakeEngine()
    st = fresh()              # even in apply mode
    t = 3600 * 50
    for k in range(5):
        t += WIN
        out = tn.tune_step(st, window(t, queue=600), t=t, endpoint=eng.endpoint, live=None)
        assert out == "observed", out
    assert eng.sets == [] and st["rung"] == 0   # bondtun.conf absent: the engine's own numbers
    hour = datetime.fromtimestamp(t).hour
    assert st["table"][f"iphone|{hour:02d}"]["0"][0] == 5


def test_tunes_bbr_too():
    p = os.path.join(TMP, "bbr.conf")
    open(p, "w").write("[Multipath]\nCC = bbr\n[Control]\nListen = 127.0.0.1:9\n")
    tn.SERVER_CONF = p
    try:
        assert tn.algo() == "bbr"
        eng = FakeEngine({"cwnd-gain": 2.5, "min-cwnd": 4.0})
        seen = []
        real = tn.control
        tn.control = lambda cmd, endpoint=None, timeout=3: (seen.append(cmd.get("algo")), real(cmd, eng.endpoint))[1]
        assert tn.get_live() == {"cwnd-gain": 2.5, "min-cwnd": 4.0}
        tn.set_live(tn.rung_values(3))
        assert eng.values == {"cwnd-gain": 3.5, "min-cwnd": 16} and set(seen) == {"bbr"}
        assert tn.conf_values(os.path.join(TMP, "none")) == {"cwnd-gain": 2.5, "min-cwnd": 4.0}
        open(p, "w").write("[Multipath]\nCC = cubic\n")
        assert tn.algo() is None
    finally:
        tn.control = real
        tn.SERVER_CONF = "/nonexistent/server.conf"


def test_conf_values():
    p = os.path.join(TMP, "bondtun.conf")
    open(p, "w").write("[BBR2]\n# cwnd-gain = 2\nmin-cwnd = 30\n[BBR]\ncwnd-gain = 9\n")
    assert tn.conf_values(p) == {"cwnd-gain": 2.0, "min-cwnd": 30.0}


def test_control_comes_back_in_server_conf():
    p = os.path.join(TMP, "server.conf")
    open(p, "w").write("[Interface]\nListen = 0.0.0.0:443\n\n# [Control]\n# Listen = 127.0.0.1:9090\n")
    assert tn.ensure_control(p)
    assert tn.control_endpoint(p) == ("127.0.0.1", 9090)
    assert not tn.ensure_control(p)
    open(p, "w").write("[Interface]\nListen = 0.0.0.0:443\n")
    assert tn.ensure_control(p) and tn.control_endpoint(p) == ("127.0.0.1", 9090)


def test_server_cc():
    p = os.path.join(TMP, "cc.conf")
    open(p, "w").write("[Multipath]\nScheduler = wlb\n")
    assert tn.server_cc(p) == "bbr2"
    open(p, "w").write("[Multipath]\nCC = cubic\n")
    assert tn.server_cc(p) == "cubic"


def test_sysctl_drift():
    p = os.path.join(TMP, "sysctl.conf")
    have = open("/proc/sys/kernel/ostype").read().strip()
    open(p, "w").write(f"# comment\nkernel.ostype = {have}\n")
    assert tn.sysctl_drift(p) == []
    open(p, "w").write("kernel.ostype = NotThis\n")
    assert tn.sysctl_drift(p) == ["kernel.ostype"]


def test_disk_full_drops_oldest_but_keeps_three_days():
    d = os.path.join(TMP, "disk")
    os.makedirs(d)
    for day in range(1, 8):
        open(os.path.join(d, f"2026-12-0{day}.jsonl"), "w").write("{}\n")
    real, calls = tn.shutil.disk_usage, []

    class U:
        total, free = 100, 1
    tn.shutil.disk_usage = lambda path: U
    tn.sh = lambda *a, **k: (calls.append(a), (0, ""))[1]
    try:
        gone = tn.free_disk(d)
    finally:
        tn.shutil.disk_usage = real
    assert gone == [f"2026-12-0{d_}.jsonl" for d_ in range(1, 5)], gone
    assert sorted(os.listdir(d)) == ["2026-12-05.jsonl", "2026-12-06.jsonl", "2026-12-07.jsonl"]
    assert ("journalctl", "--vacuum-size=200M") in calls


def test_update_only_when_it_compiles():
    dest = os.path.join(TMP, "bin")
    open(dest, "w").write("print(1)\n")
    tn.fetch = lambda name: b"print(2)\n"
    assert tn.update_file("x.py", dest) and open(dest).read() == "print(2)\n"
    assert not tn.update_file("x.py", dest)            # same: nothing to do
    tn.fetch = lambda name: b"def broken(:\n"
    assert not tn.update_file("x.py", dest) and open(dest).read() == "print(2)\n"


def test_budget():
    times = [time.time() - 4000, time.time() - 10, time.time() - 5]
    assert tn.budget(times, 3) and len(times) == 2
    times.append(time.time())
    assert not tn.budget(times, 3)


def test_needs_you_file():
    st = tn.fresh_state()
    tn.needs_you(st, "disk", "disk full")
    tn.save_state(st)
    assert "disk full" in open(os.path.join(TMP, "state", "needs-you.txt")).read()
    tn.fixed(st, "disk")
    tn.save_state(st)
    assert open(os.path.join(TMP, "state", "needs-you.txt")).read() == ""


def test_recent_reads_the_recorder():
    os.makedirs(os.environ["BONDTUN_WATCH_DIR"], exist_ok=True)
    t = time.time()
    day = datetime.fromtimestamp(t).strftime("%Y-%m-%d")
    with open(os.path.join(os.environ["BONDTUN_WATCH_DIR"], day + ".jsonl"), "w") as f:
        f.write(json.dumps(rec(int(t) - 30)) + "\nnot json\n" + json.dumps(rec(int(t) - 9000)) + "\n")
    rs = tn.recent(600, t)
    assert len(rs) == 1


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
            n += 1
            print("ok", name)
    print(f"{n} tests passed")
