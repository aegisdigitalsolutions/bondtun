#!/usr/bin/env python3
"""Bondtun tune: the exit server tunes and fixes itself.

Runs beside bondtun-watch (the recorder) as one service and does three jobs:

1. Tunes the server's sending (your downloads). It learns, per device and
   per hour of the day, which BBR setting (bbr2 or bbr, whichever server.conf runs) works best on that device's lines,
   from what the recorder saw: speed under load, the queue it built (delay
   over the line's best), and loss. It moves one step at a time along a
   ladder from calm (the engine's own: cwnd-gain 2, min-cwnd 4) to the
   aggressive end (cwnd-gain 6, min-cwnd 40), at most every 15 minutes, only
   while a device is actually busy, and judges each step on the next 5 busy
   minutes: worse by 10% or more and it goes back, and if a step makes the
   line lose or queue badly in its first minutes it goes back at once.
   Changes go in live through the engine's control API (127.0.0.1): phones
   stay connected. It only watches for the first 3 days of recordings, then
   starts changing things by itself.

   What it can't reach: uploads, MTU and line weights are set by the phones'
   own profiles, not the server. Its status says what it saw there.

2. Fixes what breaks, with limits so a fix can't become the problem:
   engine stopped or hung -> restart it (at most 4 an hour); recorder
   stopped or stuck -> restart it; disk nearly full -> drop the oldest
   recordings and trim the journal; the control API switched off in
   server.conf -> back on; socket buffers reset -> back to Bondtun's; a new
   engine that keeps crashing -> the one before it; tuning that coincides
   with engine crashes -> back to the starting numbers and tuning paused for
   a day. What it can't fix goes in needs-you, shown when you log in.

3. Keeps itself current: every 6 hours it fetches its own and the recorder's
   latest version from GitHub (main) and switches only if the new one
   compiles. If the server's engine is too old to take live changes, it
   rebuilds it once (tools/server-engine.sh) at a quiet moment.

  bondtun-tune status      what it's doing, what it changed, what needs you
  bondtun-tune log         every change and fix, in plain words
  bondtun-tune off | on    stop tuning (back to the starting numbers) / resume
  bondtun-tune observe     watch and recommend only, never change

Python standard library only. Every action it takes is in
/var/log/bondtun-tune/actions.log.
"""
import glob
import json
import os
import py_compile
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from datetime import datetime

WATCH_DIR = os.environ.get("BONDTUN_WATCH_DIR", "/var/log/bondtun-watch")
SERVER_CONF = os.environ.get("BONDTUN_SERVER_CONF", "/etc/mqvpn/server.conf")
STATE_DIR = os.environ.get("BONDTUN_TUNE_STATE", "/var/lib/bondtun-tune")
LOG_DIR = os.environ.get("BONDTUN_TUNE_LOG", "/var/log/bondtun-tune")
SYSCTL_FILE = "/etc/sysctl.d/99-bondtun-wide-open.conf"
STOCK_SAVED = "/var/lib/bondtun/stock-engine/.saved"
ENGINE_BIN = "/usr/local/bin/mqvpn"
RAW = os.environ.get("BONDTUN_RAW", "https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools/")
SELF_BIN = "/usr/local/bin/bondtun-tune"
WATCH_BIN = "/usr/local/bin/bondtun-watch"
UNIT = "mqvpn-server"

TICK = 30                    # seconds between looks
WINDOW = 300                 # a judgement covers 5 minutes
COOLDOWN = 900               # at least 15 min between changes
OBSERVE_DAYS = 3             # watch only, until this many days are recorded
BUSY_MBPS = 2.0              # a device counts as busy above this, downloading
MIN_BUSY = 6                 # samples (10 s each) a window needs to be judged
WORSE = 0.90                 # below 90% of before: roll back
BETTER = 1.05                # a learned step must beat the current by 5%
GUARD_LOSS = 10.0            # first minutes after a change: this much loss ...
GUARD_QUEUE = 1500           # ... or this much queue (ms), and it goes back
ENGINE_RESTARTS_PER_HOUR = 4
WATCH_RESTARTS_PER_HOUR = 6
HUNG_CHECKS = 3              # control API silent this many looks in a row
DISK_MIN_FREE = 0.05
UPDATE_EVERY = 6 * 3600

# The ladder, calm to aggressive: (cwnd-gain, min-cwnd in packets). Rung 0 is
# the engine's own; rung 5 is what was hand-set on the phones in December.
RUNGS = [(2.0, 4), (2.5, 8), (3.0, 12), (3.5, 16), (4.0, 20), (5.0, 30), (6.0, 40)]
KNOBS = ("cwnd-gain", "min-cwnd")


def now():
    return time.time()


def stamp(t=None):
    return datetime.fromtimestamp(t or now()).strftime("%m-%d %H:%M")


# ---------- the engine's control API ----------

def control_endpoint(conf_path=None):
    try:
        text = open(conf_path or SERVER_CONF).read()
    except OSError:
        return None
    section = None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("["):
            section = s.lower()
            continue
        m = re.match(r"listen\s*=\s*(\S+):(\d+)\s*$", s, re.I)
        if section == "[control]" and m:
            return m.group(1), int(m.group(2))
    return None


def control(cmd, endpoint=None, timeout=3):
    endpoint = endpoint or control_endpoint()
    if not endpoint:
        raise OSError("no [Control] in server.conf")
    with socket.create_connection(endpoint, timeout=timeout) as s:
        s.sendall((json.dumps(cmd) + "\n").encode())
        buf = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    return json.loads(buf.decode())


def server_cc(conf_path=None):
    """[Multipath] CC from server.conf; bbr2 (the engine's own) when unset."""
    try:
        text = open(conf_path or SERVER_CONF).read()
    except OSError:
        return "bbr2"
    section = None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("["):
            section = s.lower()
            continue
        m = re.match(r"cc\s*=\s*(\S+)", s, re.I)
        if section == "[multipath]" and m:
            return m.group(1).lower()
    return "bbr2"


TUNABLE = ("bbr2", "bbr")   # the congestion controls whose numbers it can change


def algo():
    """The congestion control the server runs, if it is one this can tune."""
    a = server_cc()
    return a if a in TUNABLE else None


def get_live(endpoint=None):
    """{knob: value} as the engine runs now, or None (old engine, no API)."""
    out = {}
    for k in KNOBS:
        r = control({"cmd": "bondtun_get_cc", "algo": algo() or "bbr2", "name": k}, endpoint)
        if not r.get("ok"):
            return None
        out[k] = r["value"]
    return out


def set_live(values, endpoint=None):
    for k, v in values.items():
        r = control({"cmd": "bondtun_set_cc", "algo": algo() or "bbr2", "name": k, "value": v}, endpoint)
        if not r.get("ok"):
            raise OSError(f"engine refused {k} = {v}: {r.get('error')}")


def rung_values(i):
    g, c = RUNGS[i]
    return {"cwnd-gain": g, "min-cwnd": c}


def nearest_rung(values):
    if not values:
        return None
    return min(range(len(RUNGS)), key=lambda i: abs(RUNGS[i][0] - values["cwnd-gain"]) * 10
               + abs(RUNGS[i][1] - values["min-cwnd"]) / 4)


# ---------- reading the recorder ----------

def recent(seconds, t=None, watch_dir=None):
    """The recorder's samples from the last `seconds`."""
    t = t or now()
    since = t - seconds
    out = []
    days = {datetime.fromtimestamp(since).strftime("%Y-%m-%d"), datetime.fromtimestamp(t).strftime("%Y-%m-%d")}
    for d in sorted(days):
        try:
            with open(os.path.join(watch_dir or WATCH_DIR, d + ".jsonl")) as f:
                for line in f:
                    try:
                        r = json.loads(line)
                    except ValueError:
                        continue
                    if since <= r.get("t", 0) <= t:
                        out.append(r)
        except OSError:
            pass
    return out


def recorded_days(watch_dir=None):
    files = sorted(glob.glob(os.path.join(watch_dir or WATCH_DIR, "*.jsonl")))
    if not files:
        return 0.0
    try:
        with open(files[0]) as f:
            first = json.loads(f.readline())["t"]
    except (OSError, ValueError, KeyError):
        return 0.0
    return (now() - first) / 86400


def per_user(records):
    """{user: [sample, ...]}: per 10 s sample, the device's lines summed."""
    out = {}
    for r in records:
        users = {}
        for p in r.get("paths", []):
            if "sent" not in p:
                continue
            u = users.setdefault(p.get("user"), {"down": 0.0, "up": 0.0, "sent": 0, "lost": 0, "queue": 0})
            u["down"] += p.get("down", 0)
            u["up"] += p.get("up", 0)
            u["sent"] += p.get("sent", 0)
            u["lost"] += p.get("lost", 0)
            if p.get("srtt") is not None and p.get("min_rtt") is not None and p.get("down", 0) >= 0.5:
                u["queue"] = max(u["queue"], p["srtt"] - p["min_rtt"])
        for name, s in users.items():
            s["t"] = r["t"]
            out.setdefault(name, []).append(s)
    return out


def busiest(records):
    """The device that downloaded most, if it was busy enough to judge."""
    best, most = None, 0.0
    for u, ss in per_user(records).items():
        busy = [s for s in ss if s["down"] >= BUSY_MBPS]
        total = sum(s["down"] for s in ss)
        if len(busy) >= MIN_BUSY and total > most:
            best, most = u, total
    return best


def judge(samples):
    """How well a device did over a window, or None if it wasn't busy.

    Speed under load (the 90th percentile, so a pause in demand doesn't
    count against it), discounted for the queue it built and the loss.
    """
    busy = [s for s in samples if s["down"] >= BUSY_MBPS]
    if len(busy) < MIN_BUSY:
        return None
    downs = sorted(s["down"] for s in busy)
    queues = sorted(s["queue"] for s in busy)
    sent = sum(s["sent"] for s in busy)
    loss = 100.0 * sum(s["lost"] for s in busy) / sent if sent else 0.0
    p90 = downs[min(len(downs) - 1, int(len(downs) * 0.9))]
    queue = queues[len(queues) // 2]
    score = p90 / (1 + queue / 300.0) * max(0.0, 1 - min(loss, 10.0) / 10.0)
    return {"score": round(score, 2), "mbps": round(p90, 1), "queue": round(queue), "loss": round(loss, 1),
            "n": len(busy)}


def guard_tripped(samples):
    """A change that made a line lose or queue badly: half the busy samples."""
    busy = [s for s in samples if s["down"] >= BUSY_MBPS]
    if len(busy) < 3:
        return False
    bad = [s for s in busy if s["queue"] >= GUARD_QUEUE or (s["sent"] and 100.0 * s["lost"] / s["sent"] >= GUARD_LOSS)]
    return len(bad) * 2 >= len(busy)


# ---------- state ----------

def fresh_state():
    return {"mode": "observe", "rung": None, "start": None, "table": {}, "pending": None,
            "last_change": 0, "paused_until": 0, "engine_pid": 0, "engine_restarts": [],
            "watch_restarts": [], "hung": 0, "needs_you": {}, "last_update": 0,
            "engine_rebuild_tried": 0, "last_window": 0, "last_set": 0, "crashes_after_set": [],
            "last_judgement": None}


def load_state():
    st = fresh_state()
    try:
        st.update(json.load(open(os.path.join(STATE_DIR, "state.json"))))
    except (OSError, ValueError):
        pass
    return st


def save_state(st):
    os.makedirs(STATE_DIR, exist_ok=True)
    tmp = os.path.join(STATE_DIR, "state.json.tmp")
    with open(tmp, "w") as f:
        json.dump(st, f, indent=1)
    os.replace(tmp, os.path.join(STATE_DIR, "state.json"))
    with open(os.path.join(STATE_DIR, "needs-you.txt"), "w") as f:
        for key, (t, text) in sorted(st["needs_you"].items(), key=lambda kv: kv[1][0]):
            f.write(f"{stamp(t)}  {text}\n")


def say(text):
    """One plain-words line in the actions log (and the service's journal)."""
    line = f"{stamp()}  {text}"
    print(line, flush=True)
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        with open(os.path.join(LOG_DIR, "actions.log"), "a") as f:
            f.write(line + "\n")
    except OSError:
        pass


def needs_you(st, key, text):
    if key not in st["needs_you"]:
        st["needs_you"][key] = [now(), text]
        say("NEEDS YOU: " + text)


def fixed(st, key):
    if st["needs_you"].pop(key, None):
        say(f"cleared: {key} is fine again")


def budget(times, per_hour):
    """Room for one more action this hour? Drops entries older than an hour."""
    cutoff = now() - 3600
    times[:] = [t for t in times if t > cutoff]
    return len(times) < per_hour


def record(st, bucket, rung, score):
    row = st["table"].setdefault(bucket, {})
    n, mean = row.get(str(rung), [0, 0.0])
    n += 1
    mean += (score - mean) / min(n, 10)   # the last ~10 windows count most
    row[str(rung)] = [n, round(mean, 2)]


def learned(st, bucket):
    """{rung: (n, mean)} for a device and hour."""
    return {int(k): tuple(v) for k, v in st["table"].get(bucket, {}).items()}


# ---------- 1. tuning ----------

def tune_mode(st):
    """observe, apply or off: a file /etc/mqvpn/tune-mode overrides."""
    try:
        forced = open("/etc/mqvpn/tune-mode").read().strip()
        if forced in ("observe", "apply", "off"):
            return forced
    except OSError:
        pass
    return st["mode"]


def apply_rung(st, i, why, endpoint=None):
    set_live(rung_values(i), endpoint)
    old = st["rung"]
    st["rung"] = i
    st["last_change"] = st["last_set"] = now()
    g, c = RUNGS[i]
    say(f"set cwnd-gain {g}, min-cwnd {c} (was step {old}, now {i}): {why}")


def conf_values(path=None):
    """cwnd-gain and min-cwnd as the engine started: bondtun.conf [BBR2], or the engine's own."""
    a = algo() or "bbr2"
    out = {"cwnd-gain": 2.0 if a == "bbr2" else 2.5, "min-cwnd": 4.0}
    try:
        text = open(path or os.path.join(os.path.dirname(SERVER_CONF), "bondtun.conf")).read()
    except OSError:
        return out
    section = None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("["):
            section = s.lower()
            continue
        m = re.match(r"(cwnd-gain|min-cwnd)\s*=\s*([\d.]+)\s*$", s)
        if section == f"[{a}]" and m:
            out[m.group(1)] = float(m.group(2))
    return out


def tune_step(st, records, t=None, endpoint=None, live=None):
    """One look. Returns what it decided, in words (also logged)."""
    t = t or now()
    mode = tune_mode(st)
    if mode == "off" or t < st.get("paused_until", 0):
        return "paused"
    if live is None:
        # An engine that can't change live still gets analysed: its numbers
        # are bondtun.conf's, and nothing is changed until it can.
        live = conf_values()
        mode = "observe"
        st["rung"] = nearest_rung(live)
    elif st["start"] is None:
        st["start"] = dict(live)
        say(f"starting numbers: cwnd-gain {live['cwnd-gain']}, min-cwnd {live['min-cwnd']}")
    if st["rung"] is None:
        st["rung"] = nearest_rung(live)

    # The first minutes after a change: back at once if it went badly.
    p = st["pending"]
    if p and mode == "apply":
        after = per_user([r for r in records if r["t"] > p["t"]]).get(p["user"], [])
        if guard_tripped(after):
            apply_rung(st, p["from"], f"{p['user']} lost or queued badly right after the change: rolled back", endpoint)
            record(st, p["bucket"], p["to"], 0.0)
            st["pending"] = None
            st["last_change"] = t
            return "rolled back (guard)"

    if t - st.get("last_window", 0) < WINDOW:
        return "waiting"
    window = [r for r in records if r["t"] > t - WINDOW]
    st["last_window"] = t
    user = busiest(window)
    if not user:
        return "idle"
    j = judge(per_user(window)[user])
    if not j:
        return "idle"
    hour = datetime.fromtimestamp(t).hour
    bucket = f"{user}|{hour:02d}"
    st["last_judgement"] = dict(j, user=user, t=t, rung=st["rung"])

    if p and mode == "apply":
        st["pending"] = None
        if p["user"] == user and j["score"] < p["before"] * WORSE:
            record(st, bucket, p["to"], j["score"])
            apply_rung(st, p["from"], f"{user}: worse ({j['score']} vs {p['before']} before; "
                       f"{j['mbps']} Mbit/s, queue +{j['queue']} ms, loss {j['loss']}%): rolled back", endpoint)
            return "rolled back"
        say(f"kept step {st['rung']}: {user} scored {j['score']} (was {p['before']}), "
            f"{j['mbps']} Mbit/s, queue +{j['queue']} ms, loss {j['loss']}%")

    record(st, bucket, st["rung"], j["score"])
    if mode != "apply":
        return "observed"
    if t - st["last_change"] < COOLDOWN:
        return "cooling down"

    cur = st["rung"]
    table = learned(st, bucket)
    cur_n, cur_mean = table.get(cur, (0, 0.0))
    known = {i: m for i, (n, m) in table.items() if n >= 3}
    best = max(known, key=known.get) if known else None
    nxt, why = None, None
    if best is not None and best != cur and cur_n >= 3 and known[best] > cur_mean * BETTER:
        nxt, why = best, f"step {best} has done best for {user} at {hour:02d}:00 ({known[best]} vs {cur_mean})"
    elif cur_n >= 3:
        # Learn a neighbour: calmer when it queues, bolder when it doesn't.
        down, up = cur - 1, cur + 1
        calm_first = j["queue"] >= 250 and j["loss"] < 2
        order = [down, up] if calm_first else [up, down]
        for i in order:
            if 0 <= i < len(RUNGS) and table.get(i, (0, 0))[0] < 3:
                nxt = i
                why = (f"{user} queued +{j['queue']} ms at {j['mbps']} Mbit/s: trying calmer" if i < cur
                       else f"{user} at {j['mbps']} Mbit/s, queue +{j['queue']} ms: trying bolder")
                break
    if nxt is None:
        return "holding"
    st["pending"] = {"from": cur, "to": nxt, "t": t, "user": user, "before": j["score"], "bucket": bucket}
    apply_rung(st, nxt, why, endpoint)
    return "changed"


def recommend(st):
    """Plain words: per device and hour, what it learned and would do."""
    out = []
    for bucket in sorted(st["table"]):
        table = learned(st, bucket)
        best = max(table, key=lambda i: table[i][1])
        parts = ", ".join(f"step {i}: {m} ({n}x)" for i, (n, m) in sorted(table.items()))
        g, c = RUNGS[best]
        out.append(f"  {bucket.replace('|', ' at ')}:00  {parts}  -> best so far cwnd-gain {g}, min-cwnd {c}")
    return out


# ---------- 2. fixing ----------

def sh(*cmd, timeout=30):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout + r.stderr).strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, str(e)


def active(unit):
    return sh("systemctl", "is-active", "--quiet", unit)[0] == 0


def engine_pid():
    rc, out = sh("systemctl", "show", "-p", "MainPID", "--value", UNIT)
    try:
        return int(out or 0)
    except ValueError:
        return 0


def restart_engine(st, why):
    if not budget(st["engine_restarts"], ENGINE_RESTARTS_PER_HOUR):
        needs_you(st, "engine", f"the engine keeps failing ({why}); {ENGINE_RESTARTS_PER_HOUR} restarts this hour "
                  "didn't hold. Run: journalctl -u mqvpn-server -n 50")
        return False
    st["engine_restarts"].append(now())
    sh("systemctl", "reset-failed", UNIT)
    rc, out = sh("systemctl", "restart", UNIT)
    say(f"restarted the engine: {why}" + ("" if rc == 0 else f" (failed: {out[-200:]})"))
    return rc == 0


def net_mbps(seconds=5):
    """The server's whole traffic now, both ways, from /proc/net/dev."""
    def total():
        n = 0
        with open("/proc/net/dev") as f:
            for line in f.readlines()[2:]:
                name, data = line.split(":", 1)
                if name.strip() == "lo":
                    continue
                v = data.split()
                n += int(v[0]) + int(v[8])
        return n
    a = total()
    time.sleep(seconds)
    return (total() - a) * 8 / seconds / 1e6


def ensure_control(conf_path=None):
    """[Control] Listen back in server.conf if it went missing. True if changed."""
    path = conf_path or SERVER_CONF
    if control_endpoint(path):
        return False
    try:
        lines = open(path).read().splitlines()
    except OSError:
        return False
    for i, l in enumerate(lines):
        if l.strip() == "# [Control]" and i + 1 < len(lines) and re.match(r"#\s*Listen\s*=", lines[i + 1].strip()):
            lines[i], lines[i + 1] = "[Control]", "Listen = 127.0.0.1:9090"
            break
    else:
        lines += ["", "[Control]", "Listen = 127.0.0.1:9090"]
    open(path, "w").write("\n".join(lines) + "\n")
    return True


def sysctl_drift(path=SYSCTL_FILE):
    """Settings in Bondtun's sysctl file that the kernel no longer has."""
    out = []
    try:
        text = open(path).read()
    except OSError:
        return out
    for line in text.splitlines():
        m = re.match(r"\s*([\w.]+)\s*=\s*(.+?)\s*$", line)
        if not m:
            continue
        try:
            have = open("/proc/sys/" + m.group(1).replace(".", "/")).read().split()
        except OSError:
            continue
        if have != m.group(2).split():
            out.append(m.group(1))
    return out


def free_disk(watch_dir=None):
    d = watch_dir or WATCH_DIR
    try:
        u = shutil.disk_usage(d)
    except OSError:
        return []
    if u.free / u.total >= DISK_MIN_FREE and u.free >= 500e6:
        return []
    gone = []
    files = sorted(glob.glob(os.path.join(d, "*.jsonl")))
    for f in files[:-3]:          # keep the last 3 days whatever happens
        os.remove(f)
        gone.append(os.path.basename(f))
        u = shutil.disk_usage(d)
        if u.free / u.total >= DISK_MIN_FREE * 2:
            break
    sh("journalctl", "--vacuum-size=200M")
    return gone


def heal(st):
    """One look at everything that can break. Returns the engine's pid."""
    # The engine.
    if not active(UNIT):
        restart_engine(st, "it was stopped")
        crash_check(st)
        return engine_pid()
    if not [t for t in st["engine_restarts"] if t > now() - 3600]:
        fixed(st, "engine")

    # The control API: switched off (drift), or the engine hung.
    if not control_endpoint():
        # Turning it back on takes a restart; wait for a quiet moment.
        if net_mbps() < 2:
            ensure_control()
            restart_engine(st, "the control API had been switched off in server.conf; switched it back on")
        return engine_pid()
    try:
        control({"cmd": "get_stats"})
        st["hung"] = 0
    except (OSError, ValueError):
        st["hung"] += 1
        if st["hung"] >= HUNG_CHECKS:
            st["hung"] = 0
            restart_engine(st, f"it stopped answering for {HUNG_CHECKS * TICK} s (hung)")

    # The recorder.
    today = os.path.join(WATCH_DIR, datetime.now().strftime("%Y-%m-%d") + ".jsonl")
    stale = not os.path.exists(today) or now() - os.path.getmtime(today) > 120
    if os.path.exists(WATCH_BIN) and (not active("bondtun-watch") or (stale and datetime.now().minute > 2)):
        if budget(st["watch_restarts"], WATCH_RESTARTS_PER_HOUR):
            st["watch_restarts"].append(now())
            sh("systemctl", "reset-failed", "bondtun-watch")
            sh("systemctl", "restart", "bondtun-watch")
            say("restarted the recorder: " + ("it was stopped" if not active("bondtun-watch") else "it stopped writing"))
        else:
            needs_you(st, "watch", "the recorder keeps stopping. Run: journalctl -u bondtun-watch -n 30")
    else:
        fixed(st, "watch")

    # Disk.
    gone = free_disk()
    if gone:
        say(f"disk nearly full: removed the oldest recordings ({', '.join(gone)}) and trimmed the journal")
    try:
        u = shutil.disk_usage(WATCH_DIR)
        if u.free / u.total < DISK_MIN_FREE:
            needs_you(st, "disk", f"disk still {100 - 100 * u.free // u.total}% full after cleaning: run  du -xh / | sort -h | tail")
        else:
            fixed(st, "disk")
    except OSError:
        pass

    # Socket buffers (UDP drops when they shrink back).
    drift = sysctl_drift()
    if drift:
        sh("sysctl", "-q", "-p", SYSCTL_FILE)
        say(f"socket buffers had been reset ({', '.join(drift)}): set back to Bondtun's")

    crash_check(st)
    return engine_pid()


def crash_check(st):
    """Engine crash loops: undo our tuning first, then a new engine."""
    starts = [t for t in st.get("pid_changes", []) + st["engine_restarts"] if t > now() - 600]
    if len(set(round(t / 20) for t in starts)) < 3:   # one restart can show up twice
        return
    if st.get("last_set") and now() - st["last_set"] < 1800 and st["start"]:
        st["paused_until"] = now() + 86400
        st["pending"] = None
        say("the engine crashed 3 times in 10 min soon after a tuning change: tuning paused for a day")
        needs_you(st, "tune-crash", "the engine crashed right after tuning changes; tuning is paused for a day")
        st["last_set"] = 0
        return
    try:
        fresh = now() - os.path.getmtime(ENGINE_BIN) < 86400
    except OSError:
        fresh = False
    if fresh and os.path.exists(STOCK_SAVED) and not st.get("rolled_back_engine"):
        st["rolled_back_engine"] = now()
        say("the engine installed today keeps crashing: going back to the stock engine")
        rc, out = sh("bash", "-c", f"curl -fsSL {RAW}server-engine.sh | bash -s -- --rollback", timeout=900)
        needs_you(st, "engine-rollback", "today's engine kept crashing, so the server went back to the stock engine. "
                  "Tell Claude; the new engine needs a fix." + ("" if rc == 0 else " The rollback failed too."))


# ---------- 3. keeping current ----------

def fetch(name):
    with urllib.request.urlopen(RAW + name, timeout=30) as r:
        return r.read()


def update_file(name, dest):
    """The latest from GitHub, if it differs and compiles. True if replaced."""
    try:
        new = fetch(name)
    except OSError:
        return False
    try:
        if open(dest, "rb").read() == new:
            return False
    except OSError:
        pass
    with tempfile.NamedTemporaryFile("wb", suffix=".py", delete=False) as f:
        f.write(new)
    try:
        py_compile.compile(f.name, doraise=True)
    except py_compile.PyCompileError:
        os.unlink(f.name)
        return False
    os.chmod(f.name, 0o755)
    shutil.move(f.name, dest)
    return True


def keep_current(st, live):
    if now() - st.get("last_update", 0) < UPDATE_EVERY:
        return
    st["last_update"] = now()
    if update_file("bondtun-watch.py", WATCH_BIN):
        sh("systemctl", "restart", "bondtun-watch")
        say("updated the recorder from GitHub")
    if update_file("bondtun-tune.py", SELF_BIN):
        say("updated myself from GitHub: restarting")
        save_state(st)
        sys.exit(0)  # systemd starts the new one


def rebuild_engine_if_old(st, live):
    """An engine without live changes: rebuilt at the first quiet moment
    (looked at every 30 min), and tried again a day after a failure."""
    if now() - st.get("rebuild_looked", 0) < 1800:
        return
    st["rebuild_looked"] = now()
    if live is None and active(UNIT) and now() - st.get("engine_rebuild_tried", 0) > 86400:
        try:
            r = control({"cmd": "bondtun_get_cc", "name": "cwnd-gain"})
            old = r.get("error") == "unknown cmd"
        except (OSError, ValueError):
            old = False
        if old and net_mbps(10) < 1:
            st["engine_rebuild_tried"] = now()
            save_state(st)
            say("the engine can't take live changes yet: rebuilding it from GitHub (a few minutes; phones reconnect once)")
            rc, out = sh("bash", "-c", f"curl -fsSL {RAW}server-engine.sh | bash", timeout=3600)
            say("engine rebuilt" if rc == 0 else f"engine rebuild failed, old engine kept: {out[-300:]}")
            if rc != 0:
                needs_you(st, "engine-build", "the engine rebuild failed (the old engine is still running). Tell Claude.")


# ---------- the service ----------

def run():
    os.makedirs(STATE_DIR, exist_ok=True)
    st = load_state()
    say("started")
    while True:
        t0 = now()
        try:
            pid = heal(st)
            live = None
            try:
                live = get_live()
            except (OSError, ValueError):
                pass
            if pid and st["engine_pid"] and pid != st["engine_pid"] and st["rung"] is not None \
                    and live is not None and tune_mode(st) == "apply" and now() >= st.get("paused_until", 0):
                # A restarted engine starts from bondtun.conf: put our step back.
                apply_rung(st, st["rung"], "the engine restarted, so its numbers were back to bondtun.conf's")
            if pid and st["engine_pid"] and pid != st["engine_pid"]:
                st["pid_changes"] = [x for x in st.get("pid_changes", []) if x > now() - 3600] + [now()]
            st["engine_pid"] = pid or st["engine_pid"]
            mode = tune_mode(st)
            if mode == "off" and st["start"] and live and live != st["start"]:
                set_live(st["start"])
                st["rung"] = nearest_rung(st["start"])
                say("tuning off: back to the starting numbers")
            if st["mode"] == "observe" and live is not None and recorded_days() >= OBSERVE_DAYS \
                    and algo() and not os.path.exists("/etc/mqvpn/tune-mode"):
                st["mode"] = "apply"
                say(f"{OBSERVE_DAYS} days recorded: from now on I change settings myself (and undo what doesn't help)")
            if algo() and st.get("algo") != algo():
                # What it learned was for another congestion control: start over.
                if st.get("algo"):
                    say(f"the server now runs {algo()} (was {st['algo']}): learning it from scratch")
                st.update(algo=algo(), start=None, rung=None, table={}, pending=None)
            if algo():
                tune_step(st, recent(WINDOW * 2), live=live)
            rebuild_engine_if_old(st, live)
            keep_current(st, live)
        except Exception as e:  # one bad look must not stop the service
            say(f"error (carrying on): {e!r}")
        save_state(st)
        time.sleep(max(1.0, TICK - (now() - t0)))


def status():
    st = load_state()
    mode = tune_mode(st)
    print(f"mode: {mode}" + (" (changes settings itself, undoes what doesn't help)" if mode == "apply" else
                             f" (watching; changes things itself after {OBSERVE_DAYS} days of recordings,"
                             f" {recorded_days():.1f} so far)" if mode == "observe" else " (not tuning)"))
    if now() < st.get("paused_until", 0):
        print(f"paused until {stamp(st['paused_until'])}")
    try:
        live = get_live()
    except (OSError, ValueError):
        live = None
    if live:
        print(f"now: cwnd-gain {live['cwnd-gain']}, min-cwnd {live['min-cwnd']}"
              + (f"   (started from {st['start']['cwnd-gain']}, {st['start']['min-cwnd']})" if st["start"] else ""))
    else:
        print("now: the engine can't report its numbers yet (it rebuilds itself at a quiet moment)")
    if not algo():
        print(f"server.conf CC is {server_cc()}: tuning works with bbr2 or bbr, so it only watches")
    else:
        print(f"tuning {algo()} (server.conf CC)")
    j = st.get("last_judgement")
    if j:
        print(f"last busy 5 min: {j['user']} {j['mbps']} Mbit/s, queue +{j['queue']} ms, loss {j['loss']}% "
              f"(score {j['score']}) at {stamp(j['t'])}")
    rec = recommend(st)
    if rec:
        print("learned, per device and hour (higher is better):")
        print("\n".join(rec[-24:]))
    print()
    try:
        lines = open(os.path.join(LOG_DIR, "actions.log")).read().splitlines()
        print("last actions:")
        print("\n".join("  " + l for l in lines[-10:]))
    except OSError:
        pass
    if st["needs_you"]:
        print("\nNEEDS YOU:")
        for t, text in st["needs_you"].values():
            print(f"  {stamp(t)}  {text}")
    else:
        print("\nnothing needs you.")


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    if cmd == "run":
        run()
    elif cmd == "status":
        status()
    elif cmd == "log":
        try:
            print(open(os.path.join(LOG_DIR, "actions.log")).read()[-20000:], end="")
        except OSError:
            print("nothing yet")
    elif cmd in ("off", "on", "observe"):
        os.makedirs("/etc/mqvpn", exist_ok=True)
        if cmd == "on":
            try:
                os.remove("/etc/mqvpn/tune-mode")
            except OSError:
                pass
            st = load_state()
            st["paused_until"] = 0
            st["needs_you"].pop("tune-crash", None)
            save_state(st)
        else:
            open("/etc/mqvpn/tune-mode", "w").write(cmd + "\n")
        print({"on": "tuning resumes", "off": "tuning off: back to the starting numbers within 30 s",
               "observe": "watching only"}[cmd])
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
