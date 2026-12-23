#!/usr/bin/env python3
"""Bondtun watch: an always-on flight recorder for the exit server.

Slowness that only shows up when nobody is testing can't be caught by spot
tests. This samples every 10 s, all day, and keeps 10 days:

  - every phone's every line, as the server sees it: download/upload Mbit/s,
    delay (srtt), the line's best delay (min_rtt), the queue between them
    (srtt - min_rtt: bufferbloat), packets lost, path state
  - reconnects, lines dropping or coming back, the engine restarting
  - the box: CPU, steal (a noisy neighbour on the same Vultr host), UDP
    socket drops, kernel packet drops, and a ping to 1.1.1.1 (the server's
    own internet)

Then, when it was bad:

  bondtun-watch report               bad moments in the last 24 h, and what they had in common
  bondtun-watch report --at 14:35    every minute from 14:25 to 14:45, bad or not
  bondtun-watch report --last 3h --all
  TZ=America/Chicago bondtun-watch report --at 14:35   (times in your zone)

Needs the engine's control API (127.0.0.1 only); tools/watch-install.sh
turns it on. Python standard library only.
"""
import argparse
import glob
import json
import os
import re
import socket
import subprocess
import sys
import time
from datetime import datetime, timedelta

LOG_DIR = os.environ.get("BONDTUN_WATCH_DIR", "/var/log/bondtun-watch")
SERVER_CONF = os.environ.get("BONDTUN_SERVER_CONF", "/etc/mqvpn/server.conf")
INTERVAL = 10
KEEP_DAYS = 10

# What counts as bad, per minute.
LOSS_PCT = 2.0       # packets the server sent on a line and lost
QUEUE_MS = 300       # srtt over the line's own best: data sitting in a buffer
BUSY_MBPS = 0.5      # a queue only counts when the line is carrying something
CPU_PCT = 85
STEAL_PCT = 10
PING_MS = 80         # the server's own ping to 1.1.1.1 (normally a few ms)


# ---------- sampling (on the server) ----------

def control_endpoint(conf_path=SERVER_CONF):
    """[Control] Listen from server.conf, as (host, port), or None."""
    try:
        text = open(conf_path).read()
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


def get_status(endpoint):
    host, port = endpoint
    with socket.create_connection((host, port), timeout=3) as s:
        s.sendall(b'{"cmd":"get_status"}\n')
        buf = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    return json.loads(buf.decode())


def read_cpu():
    """/proc/stat's cpu line: user nice system idle iowait irq softirq steal."""
    with open("/proc/stat") as f:
        return [int(x) for x in f.readline().split()[1:9]]


def cpu_delta(a, b):
    d = [y - x for x, y in zip(a, b)]
    total = sum(d) or 1
    idle = d[3] + d[4]
    return {"cpu": round(100.0 * (total - idle) / total, 1),
            "steal": round(100.0 * d[7] / total, 1),
            "softirq": round(100.0 * d[6] / total, 1)}


def read_udp():
    with open("/proc/net/snmp") as f:
        rows = [l.split() for l in f if l.startswith("Udp:")]
    head, vals = rows[0][1:], [int(v) for v in rows[1][1:]]
    u = dict(zip(head, vals))
    return {k: u.get(k, 0) for k in ("InErrors", "RcvbufErrors", "SndbufErrors")}


def read_softnet_drops():
    total = 0
    try:
        with open("/proc/net/softnet_stat") as f:
            for line in f:
                total += int(line.split()[1], 16)
    except OSError:
        pass
    return total


def ping_ms(host="1.1.1.1"):
    try:
        out = subprocess.run(["ping", "-n", "-c", "1", "-W", "1", host],
                             capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    m = re.search(r"time=([\d.]+)", out)
    return round(float(m.group(1)), 1) if m else None


def engine_pid():
    try:
        out = subprocess.run(["systemctl", "show", "-p", "MainPID", "--value", "mqvpn-server"],
                             capture_output=True, text=True, timeout=3).stdout.strip()
        return int(out or 0)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return 0


def who(c):
    """Which phone this is. Every phone that logs in with the server's shared
    key is named "(global)", so the name alone folds them all into one (and
    turns them taking turns in the list into fake reconnects and line
    changes); the tunnel address the server gave it tells them apart."""
    user = c.get("user")
    if user in (None, "", "(global)") and c.get("vpn_ip"):
        return "phone-" + c["vpn_ip"]
    return user


def path_rows(prev, cur, dt):
    """One row per (phone, line) from two get_status answers dt seconds apart.

    Counters are totals since the line started; a line new since the last
    sample (or whose counters went backwards: a reconnect) gets no rates.
    """
    old = {}
    for c in (prev or {}).get("clients", []):
        for p in c.get("paths", []):
            old[(who(c), p.get("path_id"))] = p
    rows = []
    for c in cur.get("clients", []):
        for p in c.get("paths", []):
            key = (who(c), p.get("path_id"))
            row = {"user": who(c), "path": p.get("path_id"),
                   "state": p.get("state_label"), "srtt": p.get("srtt_ms"),
                   "min_rtt": p.get("min_rtt_ms"), "cwnd": p.get("cwnd"),
                   "in_flight": p.get("in_flight")}
            o = old.get(key)
            if o and dt > 0 and p.get("pkt_sent", 0) >= o.get("pkt_sent", 0):
                sent = p.get("pkt_sent", 0) - o.get("pkt_sent", 0)
                lost = max(p.get("pkt_lost", 0) - o.get("pkt_lost", 0), 0)
                row.update(
                    down=round((p.get("bytes_tx", 0) - o.get("bytes_tx", 0)) * 8 / dt / 1e6, 2),
                    up=round((p.get("bytes_rx", 0) - o.get("bytes_rx", 0)) * 8 / dt / 1e6, 2),
                    sent=sent, lost=lost)
            rows.append(row)
    return rows


def events(prev, cur, prev_pid, pid):
    """Reconnects, phones and lines coming and going, the engine restarting."""
    ev = []
    if prev_pid and pid and pid != prev_pid:
        ev.append("engine restarted")
    if prev is None:
        return ev
    was = {who(c): c for c in prev.get("clients", [])}
    now = {who(c): c for c in cur.get("clients", [])}
    for u in sorted(set(was) - set(now), key=str):
        ev.append(f"{u}: disconnected")
    for u in sorted(set(now) - set(was), key=str):
        ev.append(f"{u}: connected")
    for u in sorted(set(was) & set(now), key=str):
        a, b = was[u], now[u]
        if b.get("connected_sec", 0) < a.get("connected_sec", 0):
            ev.append(f"{u}: reconnected")
            continue
        pa = {p["path_id"]: p.get("state_label") for p in a.get("paths", [])}
        pb = {p["path_id"]: p.get("state_label") for p in b.get("paths", [])}
        for pid_ in sorted(set(pa) - set(pb)):
            ev.append(f"{u}: line {pid_} gone")
        for pid_ in sorted(set(pb) - set(pa)):
            ev.append(f"{u}: line {pid_} added")
        for pid_ in sorted(set(pa) & set(pb)):
            if pa[pid_] != pb[pid_]:
                ev.append(f"{u}: line {pid_} {pa[pid_]} -> {pb[pid_]}")
    return ev


def prune(log_dir, keep_days=KEEP_DAYS, today=None):
    today = today or datetime.now()
    cutoff = (today - timedelta(days=keep_days)).strftime("%Y-%m-%d")
    for f in glob.glob(os.path.join(log_dir, "*.jsonl")):
        if os.path.basename(f)[:10] < cutoff:
            os.remove(f)


def run():
    endpoint = control_endpoint()
    if not endpoint:
        sys.exit(f"No [Control] Listen in {SERVER_CONF}: run tools/watch-install.sh")
    os.makedirs(LOG_DIR, exist_ok=True)
    prev_status, prev_cpu, prev_udp = None, read_cpu(), read_udp()
    prev_drops, prev_pid, prev_t = read_softnet_drops(), engine_pid(), time.time()
    last_prune = ""
    while True:
        time.sleep(max(0.0, INTERVAL - (time.time() - prev_t)))
        t = time.time()
        rec = {"t": round(t)}
        cpu, udp, drops, pid = read_cpu(), read_udp(), read_softnet_drops(), engine_pid()
        rec.update(cpu_delta(prev_cpu, cpu))
        rec["load1"] = float(open("/proc/loadavg").read().split()[0])
        rec["udp_drops"] = sum(udp[k] - prev_udp[k] for k in udp)
        rec["kernel_drops"] = drops - prev_drops
        rec["ping"] = ping_ms()
        try:
            status = get_status(endpoint)
        except (OSError, ValueError) as e:
            status = None
            rec["control_error"] = str(e)
        if status is not None:
            rec["paths"] = path_rows(prev_status, status, t - prev_t)
            ev = events(prev_status, status, prev_pid, pid)
        else:
            ev = events(None, {}, prev_pid, pid)
        if ev:
            rec["events"] = ev
        day = datetime.fromtimestamp(t).strftime("%Y-%m-%d")
        with open(os.path.join(LOG_DIR, day + ".jsonl"), "a") as f:
            f.write(json.dumps(rec, separators=(",", ":")) + "\n")
        if day != last_prune:
            prune(LOG_DIR)
            last_prune = day
        prev_status = status if status is not None else prev_status
        prev_cpu, prev_udp, prev_drops, prev_pid, prev_t = cpu, udp, drops, pid or prev_pid, t


# ---------- reading it back ----------

def load(log_dir, since, until):
    out = []
    for f in sorted(glob.glob(os.path.join(log_dir, "*.jsonl"))):
        day = os.path.basename(f)[:10]
        # Files are named by the server's own day; a day's margin covers TZ=.
        if day < datetime.fromtimestamp(since - 86400).strftime("%Y-%m-%d"):
            continue
        with open(f) as fh:
            for line in fh:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if since <= r.get("t", 0) <= until:
                    out.append(r)
    return out


def minutes(records):
    """Fold 10 s samples into one summary per minute."""
    by_min = {}
    for r in records:
        by_min.setdefault(r["t"] // 60 * 60, []).append(r)
    out = []
    for m in sorted(by_min):
        rs = by_min[m]
        lines = {}
        for r in rs:
            for p in r.get("paths", []):
                k = (p.get("user"), p.get("path"))
                a = lines.setdefault(k, {"down": 0.0, "up": 0.0, "sent": 0, "lost": 0,
                                         "queue": 0, "srtt": 0, "min_rtt": None,
                                         "n": 0, "state": p.get("state")})
                if "sent" in p:
                    a["down"] += p["down"]; a["up"] += p["up"]
                    a["sent"] += p["sent"]; a["lost"] += p["lost"]; a["n"] += 1
                if p.get("srtt") is not None and p.get("min_rtt") is not None:
                    busy = p.get("down", 0) + p.get("up", 0) >= BUSY_MBPS
                    q = p["srtt"] - p["min_rtt"]
                    if busy and q > a["queue"]:
                        a["queue"] = q
                    a["srtt"] = max(a["srtt"], p["srtt"])
                    a["min_rtt"] = p["min_rtt"] if a["min_rtt"] is None else min(a["min_rtt"], p["min_rtt"])
                a["state"] = p.get("state")
        for a in lines.values():
            n = max(a.pop("n"), 1)
            a["down"] = round(a["down"] / n, 1)
            a["up"] = round(a["up"] / n, 1)
            a["loss"] = round(100.0 * a["lost"] / a["sent"], 1) if a["sent"] else 0.0
        pings = [r["ping"] for r in rs if r.get("ping") is not None]
        mn = {"t": m, "lines": lines,
              "cpu": max(r.get("cpu", 0) for r in rs),
              "steal": max(r.get("steal", 0) for r in rs),
              "udp_drops": sum(r.get("udp_drops", 0) for r in rs),
              "kernel_drops": sum(r.get("kernel_drops", 0) for r in rs),
              "ping": max(pings) if pings else None,
              "ping_lost": len(rs) - len(pings),
              "events": [e for r in rs for e in r.get("events", [])],
              "control_down": any("control_error" in r for r in rs)}
        mn["flags"] = flags(mn)
        out.append(mn)
    return out


def event_kind(e):
    if e == "engine restarted":
        return "ENGINE-RESTART"
    if " line " in e:
        return "LINE-CHANGE"
    return "RECONNECT"


def flags(mn):
    """(kind, text) for everything wrong in one minute."""
    f = []
    for (user, path), a in sorted(mn["lines"].items(), key=lambda kv: str(kv[0])):
        if a["loss"] >= LOSS_PCT and a["sent"] >= 200:
            f.append(("LOSS", f"LOSS {user}/{path} {a['loss']}%"))
        if a["queue"] >= QUEUE_MS:
            f.append(("QUEUE", f"QUEUE {user}/{path} +{a['queue']}ms"))
    if mn["cpu"] >= CPU_PCT:
        f.append(("CPU", f"CPU {mn['cpu']}%"))
    if mn["steal"] >= STEAL_PCT:
        f.append(("STEAL", f"STEAL {mn['steal']}%"))
    if mn["udp_drops"] or mn["kernel_drops"]:
        f.append(("DROPS", f"DROPS udp={mn['udp_drops']} kernel={mn['kernel_drops']}"))
    # No answer at all all minute is a server that can't ping (ICMP blocked),
    # not a verdict: a real outage shows up on the lines anyway.
    if mn["ping"] is not None and (mn["ping_lost"] >= 2 or mn["ping"] >= PING_MS):
        f.append(("SERVER-NET", f"SERVER-NET ping {mn['ping']}ms, {mn['ping_lost']} lost"))
    if mn["control_down"]:
        f.append(("ENGINE-UNREACHABLE", "ENGINE-UNREACHABLE"))
    f += [(event_kind(e), e) for e in mn["events"]]
    return f


def fmt_minute(mn, tz_label):
    ts = datetime.fromtimestamp(mn["t"]).strftime("%m-%d %H:%M")
    head = (f"{ts}{tz_label}  cpu {mn['cpu']:>4}%  steal {mn['steal']:>4}%  "
            f"ping {mn['ping'] if mn['ping'] is not None else '-'}ms")
    out = [head]
    flagged = {t for _, t in mn["flags"]}
    idle = 0
    for (user, path), a in sorted(mn["lines"].items(), key=lambda kv: str(kv[0])):
        name = f"{user}/{path}"
        if a["down"] + a["up"] < 0.1 and not any(name + " " in t for t in flagged):
            idle += 1  # an idle line, or a session the server is still holding
            continue
        out.append(f"    {user}/{path:<3} {str(a['state']):<9} down {a['down']:>6} up {a['up']:>5} Mbit/s  "
                   f"delay {a['srtt']:>4}ms (best {a['min_rtt']}, queue +{a['queue']})  loss {a['loss']}%")
    if idle:
        out.append(f"    ({idle} idle lines not shown)")
    if mn["flags"]:
        out.append("    >> " + "; ".join(text for _, text in mn["flags"]))
    return "\n".join(out)


# Lines coming and going (Wi-Fi on/off, a borrowed line, a handoff) and a
# phone connecting are what multipath does; they are listed, not counted as
# trouble. Trouble is what a person feels: loss, queues, a dropped connection,
# the server itself.
INFO_KINDS = {"LINE-CHANGE"}


def trouble(m):
    return [(k, t) for k, t in m["flags"] if k not in INFO_KINDS]


def verdict(mins):
    """What the bad minutes had in common, worst first, and on which phone."""
    if not mins:
        return "No samples in that window. Is the watcher running?  systemctl status bondtun-watch"
    bad = [m for m in mins if trouble(m)]
    changes = sum(1 for m in mins if any(k in INFO_KINDS for k, _ in m["flags"]))
    if not bad:
        return (f"All {len(mins)} minutes clean: no loss, queues, CPU, steal, drops or reconnects."
                + (f"\n({changes} minutes had lines coming or going; that alone is not trouble.)" if changes else ""))
    kinds, phones = {}, {}
    for m in bad:
        for k in {k for k, _ in trouble(m)}:
            kinds[k] = kinds.get(k, 0) + 1
        for k, t in trouble(m):
            if k in ("LOSS", "QUEUE"):
                who_ = t.split()[1].rsplit("/", 1)[0]
                phones.setdefault(who_, set()).add((k, m["t"]))
    lines = [f"{len(bad)} of {len(mins)} minutes had trouble:"]
    hint = {"QUEUE": "data sat in a buffer on a busy line: sending faster than the line carries, or a congested tower",
            "LOSS": "a busy line dropped packets: overfilled buffer, weak signal, handoff, or a congested tower",
            "CPU": "the server ran out of CPU", "STEAL": "another customer on the Vultr host took the CPU",
            "DROPS": "the server's kernel dropped packets (socket buffers full)",
            "SERVER-NET": "the server's own internet was slow (Vultr's network)",
            "ENGINE-UNREACHABLE": "the engine didn't answer: hung or restarting",
            "RECONNECT": "a phone connected, dropped its connection, or came back (includes turning Bondtun on)",
            "ENGINE-RESTART": "the server engine restarted: every phone reconnected"}
    for k, n in sorted(kinds.items(), key=lambda kv: -kv[1]):
        lines.append(f"  {k:<18} {n:>4} min  {hint.get(k, '')}")
    if phones:
        lines.append("Loss and queue minutes by phone:")
        for p_, ev in sorted(phones.items(), key=lambda kv: -len(kv[1])):
            q = len({t for k, t in ev if k == "QUEUE"})
            l_ = len({t for k, t in ev if k == "LOSS"})
            lines.append(f"  {p_:<20} queue {q:>4} min  loss {l_:>4} min")
    if changes:
        lines.append(f"({changes} minutes had lines coming or going; that alone is not trouble.)")
    return "\n".join(lines)


def report(argv):
    ap = argparse.ArgumentParser(prog="bondtun-watch report")
    ap.add_argument("--last", default="24h", help="how far back: 30m, 6h, 2d (default 24h)")
    ap.add_argument("--at", help="HH:MM (today, server time) or 'YYYY-MM-DD HH:MM': 10 min each side")
    ap.add_argument("--all", action="store_true", help="every minute, not only bad ones")
    a = ap.parse_args(argv)
    now = time.time()
    if a.at:
        fmt = "%Y-%m-%d %H:%M" if "-" in a.at else "%H:%M"
        at = datetime.strptime(a.at, fmt)
        if fmt == "%H:%M":
            at = datetime.now().replace(hour=at.hour, minute=at.minute, second=0, microsecond=0)
        since, until, show_all = at.timestamp() - 600, at.timestamp() + 660, True
    else:
        n, unit = int(a.last[:-1]), a.last[-1]
        since = now - n * {"m": 60, "h": 3600, "d": 86400}[unit]
        until, show_all = now, a.all
    mins = minutes(load(LOG_DIR, since, until))
    tz = " " + time.strftime("%Z")
    shown = [m for m in mins if show_all or trouble(m)]
    for m in shown[-120:]:
        print(fmt_minute(m, tz))
    if len(shown) > 120:
        print(f"(only the last 120 of {len(shown)} shown)")
    print()
    print(verdict(mins))
    if any(k[0] == "(global)" for m in mins for k in m["lines"]):
        print("\nNote: minutes recorded before Dec 20 lump every phone on the shared key together as"
              " (global), so their RECONNECT and LINE-CHANGE counts are not real. Newer minutes"
              " name each phone (phone-<tunnel address>).")


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "report"
    if cmd == "run":
        run()
    elif cmd == "report":
        report(sys.argv[2:])
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
