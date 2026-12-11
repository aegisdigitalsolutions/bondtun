#!/usr/bin/env python3
"""Tests for tools/bondtun-agent.py's super network (POST/GET /v1/network).

Runs the agent on a free local port (BONDTUN_AGENT_ALLOW_LOCAL=1 lets
127.0.0.1 stand in for the tunnel) with a server.conf and network file of its
own, and talks to it the way the apps do.
"""
import importlib.util
import json
import os
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp()
CONF = os.path.join(TMP, "server.conf")
with open(CONF, "w") as f:
    f.write("[Interface]\nListen = 0.0.0.0:443\nSubnet = 10.8.0.0/24\n\n[Auth]\nKey = right-key\n")
PROFILE_FILE = os.path.join(TMP, "bondtun", "profile.conf")
os.environ.update(BONDTUN_SERVER_CONF=CONF, BONDTUN_AGENT_ALLOW_LOCAL="1",
                  BONDTUN_NETWORK_FILE=os.path.join(TMP, "network.json"),
                  BONDTUN_PROFILE_FILE=PROFILE_FILE,
                  BONDTUN_EXITS_DIR=os.path.join(TMP, "exits"))

spec = importlib.util.spec_from_file_location("agent", os.path.join(HERE, "bondtun-agent.py"))
agent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agent)

httpd = ThreadingHTTPServer(("127.0.0.1", 0), agent.Handler)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{httpd.server_address[1]}"
failures = 0


def call(method, path, body=None, key="right-key"):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    req.add_header("Authorization", f"Bearer {key}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read())


def check(cond, what):
    global failures
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        failures += 1


S26 = {"id": "s26-0000-1111", "name": "S26", "platform": "android",
       "lan": [{"ip": "192.168.43.1", "prefix": 24, "if": "swlan0"},
               {"ip": "8.8.8.8", "prefix": 24},            # not a local address: dropped
               {"ip": "192.168.1.20", "prefix": 99}],      # no such prefix: dropped
       "lines": ["T-Mobile"], "sharing": True}
IPHONE = {"id": "iphone-2222-3333", "name": "iPhone", "platform": "ios",
          "lan": [{"ip": "192.168.43.7", "prefix": 24, "if": "en0"}], "lines": ["Cellular", "Wi-Fi"],
          "sharing": False}

code, body = call("GET", "/v1/network")
check(code == 200 and body == {"devices": []}, "an empty network to start")

code, body = call("POST", "/v1/network", S26)
check(code == 200 and body["you"] == "s26-0000-1111", "the S26 says hello")
s26 = body["devices"][0]
check(s26["name"] == "S26" and s26["online"] and s26["sharing"], "it is online and sharing")
check(s26["ip"] == "127.0.0.1", "its tunnel address is where the hello came from")
check(s26["lan"] == [{"ip": "192.168.43.1", "prefix": 24, "if": "swlan0"}], "only its real local network is kept")

code, body = call("POST", "/v1/network", IPHONE)
check(code == 200 and [d["name"] for d in body["devices"]] == ["iPhone", "S26"], "the iPhone sees both")

code, body = call("GET", "/v1/network")
check(code == 200 and len(body["devices"]) == 2, "the list holds both devices")

# offline after 45 s without a hello; forgotten after a month
agent.devices["s26-0000-1111"]["seen"] -= 60
code, body = call("GET", "/v1/network")
check([d["online"] for d in body["devices"]] == [True, False], "a quiet device shows offline, last")
agent.devices["s26-0000-1111"]["seen"] -= 31 * 86400
code, body = call("GET", "/v1/network")
check([d["name"] for d in body["devices"]] == ["iPhone"], "a device gone a month is forgotten")

code, body = call("POST", "/v1/network", dict(IPHONE, id="x"))
check(code == 400, "a hello without a proper id is refused")
code, body = call("POST", "/v1/network", dict(IPHONE, name=""))
check(code == 400, "a hello without a name is refused")
code, body = call("POST", "/v1/network", dict(IPHONE, lan="nope", lines={"a": 1}))
check(code == 200, "odd lan and lines are ignored, not fatal")
code, body = call("POST", "/v1/network", IPHONE, key="wrong-key")
check(code == 401, "the wrong server key is refused")

# the list survives the agent restarting
saved = json.load(open(os.environ["BONDTUN_NETWORK_FILE"]))
check([d["id"] for d in saved["devices"]] == ["iphone-2222-3333"], "the list is saved")


def saved_seen(dev_id):
    for d in json.load(open(os.environ["BONDTUN_NETWORK_FILE"]))["devices"]:
        if d["id"] == dev_id:
            return d["seen"]
    return None


# a hello that changes nothing still saves its time, every few minutes
call("POST", "/v1/network", IPHONE)
before = saved_seen("iphone-2222-3333")
agent.devices["iphone-2222-3333"]["seen"] -= 1
call("POST", "/v1/network", IPHONE)
check(saved_seen("iphone-2222-3333") == before, "an unchanged hello right after doesn't write the file")
agent.saved_at -= agent.CHECKPOINT_S + 1
call("POST", "/v1/network", IPHONE)
check(saved_seen("iphone-2222-3333") == agent.devices["iphone-2222-3333"]["seen"],
      "an unchanged hello a few minutes later saves its time")

# stopping the agent saves the latest time
agent.devices["iphone-2222-3333"]["seen"] += 7
agent.final_save()
check(saved_seen("iphone-2222-3333") == agent.devices["iphone-2222-3333"]["seen"],
      "stopping the agent saves the latest check-in time")

agent.devices.clear()
agent.load_network()
check(list(agent.devices) == ["iphone-2222-3333"], "and read back")
check(agent.devices["iphone-2222-3333"]["seen"] == saved_seen("iphone-2222-3333"),
      "with its last check-in time")

# one profile for everybody: any phone saves it, every phone follows it
code, body = call("GET", "/v1/profile")
check(code == 200 and body == {"profile": None, "version": ""}, "no shared profile to start")
code, body = call("POST", "/v1/network", IPHONE)
check(body.get("profile") == "", "the hello says there's no shared profile yet")
PROFILE = "[Engine]\nscheduler = wlb-udp-pin\ncongestion = bbr\n"
code, body = call("PUT", "/v1/profile", {"profile": PROFILE})
version = body.get("version", "")
check(code == 200 and body.get("ok") is True and len(version) == 16, "a phone saves the shared profile")
code, body = call("GET", "/v1/profile")
check(code == 200 and body == {"profile": PROFILE, "version": version}, "every phone reads it back")
code, body = call("POST", "/v1/network", S26)
check(body.get("profile") == version, "the hello tells each phone which profile is current")
code, body = call("PUT", "/v1/profile", {"profile": PROFILE})
check(body.get("version") == version, "the same text keeps its version")
check(os.stat(PROFILE_FILE).st_mode & 0o777 == 0o600, "the file is for root only")
code, body = call("PUT", "/v1/profile", {"profile": PROFILE.replace("bbr", "bbr2")})
check(code == 200 and body.get("version") not in ("", version), "a change gets a new version")
code, body = call("PUT", "/v1/profile", {"profile": 5})
check(code == 400, "a profile that isn't text is refused")
code, body = call("PUT", "/v1/profile", {"profile": "x" * (64 * 1024 + 1)})
check(code == 413, "a profile over 64 KB is refused")
code, body = call("PUT", "/v1/profile", {"profile": PROFILE}, key="wrong-key")
check(code == 401, "the wrong server key can't change it")
code, body = call("GET", "/v1/profile")
check("bbr2" in (body.get("profile") or ""), "refused changes leave it as it was")

# the real thing: the agent as systemd runs it, stopped with SIGTERM
import signal
import socket
import subprocess
import time

with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
proc = subprocess.Popen([sys.executable, os.path.join(HERE, "bondtun-agent.py")],
                        env=dict(os.environ, BONDTUN_AGENT_PORT=str(port)),
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
BASE = f"http://127.0.0.1:{port}"
for _ in range(50):
    try:
        socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
        break
    except OSError:
        time.sleep(0.1)
call("POST", "/v1/network", IPHONE)
first = saved_seen("iphone-2222-3333")
time.sleep(1.1)
call("POST", "/v1/network", IPHONE)
proc.send_signal(signal.SIGTERM)
check(proc.wait(timeout=10) == 0, "the agent stops cleanly on SIGTERM")
check(saved_seen("iphone-2222-3333") >= first + 1, "and its last check-in time is on disk")

httpd.shutdown()
print(f"{failures} failed" if failures else "all passed")
sys.exit(1 if failures else 0)
