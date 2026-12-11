#!/usr/bin/env python3
# Bondtun agent: lets the Bondtun app sign in to a VPN provider for country
# locations, see which ones exist, and sign out, without a terminal.
#
# Only reachable through the tunnel: it answers only addresses from the
# tunnel subnets (the server's own subnet and the location subnets), and
# every request must carry the server key the phone connects with
# (Authorization: Bearer <key>). Installed and started by tools/exit-server.sh.
#
#   GET    /v1/status    -> {"provider": {...} | null, "locations": [...]}
#   POST   /v1/provider  <- {"name", "username", "password", "files": [{"name", "data": base64}],
#                            "maxActive": 1}
#                        -> {"ok": true, "locations": [...]}  (runs exit-locations.sh)
#   DELETE /v1/provider  -> {"ok": true}  (stops and removes every country location)
#
# The super network (Ponte style): every device signed in to this server with
# its server link says hello every few seconds, and gets back the whole list:
# each device's name, its address in the tunnel (reachable from every other
# device, wherever each one is), its local networks and lines, and whether it
# shares them. A device borrowing lines finds the sharing ones by those local
# addresses, on any network the two have in common.
#   POST   /v1/network   <- {"id", "name", "platform", "lan": [{"ip", "prefix", "if"}],
#                            "lines": [...], "sharing": bool}
#                        -> {"devices": [...], "you": id}
#   GET    /v1/network   -> {"devices": [...]}
# The hello's answer also carries "profile": the shared profile's version.
#
# One profile for everybody: a phone saves its profile here, and every phone
# takes it (keeping its own name, lines, sharing and team key) when the hello
# says the version changed.
#   GET    /v1/profile   -> {"profile": text | null, "version": "" | 16 hex}
#   PUT    /v1/profile   <- {"profile": text}  -> {"ok": true, "version": ...}
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("BONDTUN_AGENT_PORT", "8765"))
CONF = os.environ.get("BONDTUN_SERVER_CONF", "/etc/mqvpn/server.conf")
SRC = os.environ.get("BONDTUN_EXITS_SRC", "/root/exits")
DIR = os.environ.get("BONDTUN_EXITS_DIR", "/etc/bondtun/exits")
SCRIPT = os.environ.get("BONDTUN_LOCATIONS_SCRIPT", "/usr/local/lib/bondtun/exit-locations.sh")
ALLOW_LOCAL = os.environ.get("BONDTUN_AGENT_ALLOW_LOCAL") == "1"   # tests only
MAX_BODY = 8 * 1024 * 1024
FILE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,120}\.(ovpn|zip|conf)$", re.I)

busy = threading.Lock()

NETWORK = os.environ.get("BONDTUN_NETWORK_FILE", "/etc/bondtun/network.json")
PROFILE = os.environ.get("BONDTUN_PROFILE_FILE", "/etc/bondtun/profile.conf")
PROFILE_MAX = 64 * 1024
profile_lock = threading.Lock()
ONLINE_S = 45            # a device that said hello this recently is online
FORGET_S = 30 * 86400    # one not heard from in a month leaves the list
CHECKPOINT_S = 300       # a hello that changes nothing still saves its time this often
DEVICE_ID = re.compile(r"^[A-Za-z0-9-]{8,64}$")
DEVICE_NAME = re.compile(r"^[^\x00-\x1f]{1,40}$")
PLATFORMS = ("ios", "ipados", "android", "other")
net_lock = threading.Lock()
devices = {}             # id -> the device's last hello
saved_at = 0.0           # when the list was last written


def load_network():
    try:
        for d in json.load(open(NETWORK)).get("devices", []):
            if not isinstance(d, dict):
                continue
            dev, problem = device_hello(d, str(d.get("ip", "")), now=float(d.get("seen", 0) or 0))
            if not problem:
                devices[dev["id"]] = dev
    except (OSError, ValueError, AttributeError):
        pass


def save_network():
    global saved_at
    tmp = NETWORK + ".new"
    try:
        os.makedirs(os.path.dirname(NETWORK), mode=0o700, exist_ok=True)
        with open(tmp, "w") as out:
            json.dump({"devices": list(devices.values())}, out)
        os.replace(tmp, NETWORK)
        saved_at = time.time()
    except OSError as e:
        sys.stderr.write(f"bondtun-agent: couldn't save the network list: {e}\n")


def final_save():
    """On the way out (systemd stopping or restarting the agent): the latest
    check-in times, so devices come back online at once."""
    with net_lock:
        save_network()


def network_view(now=None):
    now = time.time() if now is None else now
    with net_lock:
        for gone in [i for i, d in devices.items() if now - d.get("seen", 0) > FORGET_S]:
            del devices[gone]
        out = [{"id": d["id"], "name": d["name"], "platform": d["platform"], "ip": d["ip"],
                "online": now - d["seen"] <= ONLINE_S, "seen": max(0, int(now - d["seen"])),
                "lan": d["lan"], "lines": d["lines"], "sharing": d["sharing"]}
               for d in devices.values()]
    out.sort(key=lambda d: (not d["online"], d["name"].lower(), d["id"]))
    return out


def device_hello(req, tunnel_ip, now=None):
    """Checks a hello; returns (device, None) or (None, what is wrong)."""
    if not isinstance(req, dict):
        return None, "That request didn't make sense."
    dev_id = str(req.get("id") or "")
    name = str(req.get("name") or "").strip()
    if not DEVICE_ID.match(dev_id):
        return None, "The device has no id."
    if not DEVICE_NAME.match(name):
        return None, "Give the device a name (up to 40 characters)."
    platform = str(req.get("platform") or "other").lower()
    if platform not in PLATFORMS:
        platform = "other"
    raw_lan = req.get("lan") if isinstance(req.get("lan"), list) else []
    raw_lines = req.get("lines") if isinstance(req.get("lines"), list) else []
    lan = []
    for entry in raw_lan[:8]:
        try:
            ip = ipaddress.ip_address(str(entry.get("ip")))
            prefix = int(entry.get("prefix"))
        except (ValueError, TypeError, AttributeError):
            continue
        if ip.version != 4 or not (ip.is_private or ip.is_link_local) or not 8 <= prefix <= 32:
            continue
        lan.append({"ip": str(ip), "prefix": prefix, "if": str(entry.get("if") or "")[:16]})
    lines = [l.strip()[:24] for l in raw_lines[:8] if isinstance(l, str) and l.strip()]
    return {"id": dev_id, "name": name, "platform": platform, "ip": tunnel_ip, "lan": lan,
            "lines": lines, "sharing": bool(req.get("sharing")),
            "seen": time.time() if now is None else now}, None


def profile_version(text):
    return hashlib.sha256(text.encode()).hexdigest()[:16] if text is not None else ""


def read_profile():
    """The shared profile and its version; (None, "") when there is none."""
    try:
        with open(PROFILE, encoding="utf-8") as f:
            text = f.read()
    except (OSError, ValueError):
        return None, ""
    return text, profile_version(text)


def save_profile(text):
    tmp = PROFILE + ".new"
    os.makedirs(os.path.dirname(PROFILE), mode=0o700, exist_ok=True)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        out.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, PROFILE)
    return profile_version(text)


def server_conf():
    """[Auth] keys and the [Interface] subnet of this server."""
    keys, subnet, section = [], "10.8.0.0/24", ""
    try:
        for line in open(CONF):
            t = line.strip()
            m = re.match(r"\[(\w+)\]", t)
            if m:
                section = m.group(1).lower()
                continue
            kv = re.match(r"([A-Za-z0-9_]+)\s*=\s*(.*)$", t)
            if not kv or t.startswith("#"):
                continue
            k, v = kv.group(1).lower(), kv.group(2).strip()
            if section == "auth" and k == "key" and v:
                keys.append(v)
            elif section == "auth" and k == "user" and ":" in v:
                keys.append(v.split(":")[1])
            elif section == "interface" and k == "subnet":
                subnet = v
    except OSError:
        pass
    return keys, subnet


def allowed_networks():
    _, subnet = server_conf()
    nets = [ipaddress.ip_network("10.9.0.0/16")]
    try:
        nets.append(ipaddress.ip_network(subnet, strict=False))
    except ValueError:
        nets.append(ipaddress.ip_network("10.8.0.0/24"))
    if ALLOW_LOCAL:
        nets.append(ipaddress.ip_network("127.0.0.0/8"))
    return nets


def locations():
    try:
        locs = json.load(open(os.path.join(DIR, "locations.json")))
    except (OSError, ValueError):
        return []
    return [{"name": l["name"], "flag": l["flag"], "port": l["port"],
             "running": subprocess.run(["systemctl", "is-active", "--quiet", f"bondtun-exit@{l['index']}"],
                                       capture_output=True).returncode == 0}
            for l in locs]


def provider():
    try:
        info = json.load(open(os.path.join(DIR, "provider.json")))
        return {"name": info.get("name", "VPN provider"), "maxActive": info.get("maxActive", 1)}
    except (OSError, ValueError):
        return None


class Handler(BaseHTTPRequestHandler):
    server_version = "bondtun-agent/1"

    def log_message(self, fmt, *args):
        sys.stderr.write("bondtun-agent: " + (fmt % args) + "\n")

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        try:
            ip = ipaddress.ip_address(self.client_address[0])
        except ValueError:
            ip = None
        if ip is None or not any(ip in n for n in allowed_networks()):
            self.reply(403, {"error": "Only reachable through the Bondtun tunnel."})
            return False
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.lower().startswith("bearer ") else ""
        keys, _ = server_conf()
        if not token or not any(hmac.compare_digest(token.encode(), k.encode()) for k in keys):
            self.reply(401, {"error": "The server key doesn't match this server."})
            return False
        return True

    def do_GET(self):
        if not self.authorized():
            return
        if self.path.rstrip("/") == "/v1/status":
            self.reply(200, {"provider": provider(), "locations": locations()})
        elif self.path.rstrip("/") == "/v1/network":
            self.reply(200, {"devices": network_view()})
        elif self.path.rstrip("/") == "/v1/profile":
            text, version = read_profile()
            self.reply(200, {"profile": text, "version": version})
        else:
            self.reply(404, {"error": "Unknown request."})

    def do_PUT(self):
        if not self.authorized():
            return
        if self.path.rstrip("/") != "/v1/profile":
            self.reply(404, {"error": "Unknown request."})
            return
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > 2 * PROFILE_MAX + 1024:
            self.reply(413, {"error": "Send the profile (up to 64 KB)."})
            return
        try:
            req = json.loads(self.rfile.read(length))
        except ValueError:
            self.reply(400, {"error": "That request didn't make sense."})
            return
        text = req.get("profile") if isinstance(req, dict) else None
        if not isinstance(text, str):
            self.reply(400, {"error": "Send the profile as text."})
            return
        if len(text.encode()) > PROFILE_MAX:
            self.reply(413, {"error": "The profile is over 64 KB."})
            return
        try:
            with profile_lock:
                version = save_profile(text)
        except OSError as e:
            self.reply(500, {"error": f"Couldn't save the profile: {e}"})
            return
        self.reply(200, {"ok": True, "version": version})

    def network_hello(self):
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > 16384:
            self.reply(413, {"error": "Say hello with the device's name and networks."})
            return
        try:
            req = json.loads(self.rfile.read(length))
        except ValueError:
            self.reply(400, {"error": "That request didn't make sense."})
            return
        dev, problem = device_hello(req, self.client_address[0])
        if problem:
            self.reply(400, {"error": problem})
            return
        with net_lock:
            known = dev["id"] in devices
            old = devices.get(dev["id"], {})
            devices[dev["id"]] = dev
            changed = not known or any(old.get(k) != dev[k] for k in ("name", "platform", "ip", "lan", "lines", "sharing"))
            # a changed device is saved now; the check-in time alone every few minutes
            if changed or dev["seen"] - saved_at >= CHECKPOINT_S:
                save_network()
        self.reply(200, {"devices": network_view(), "you": dev["id"], "profile": read_profile()[1]})

    def do_DELETE(self):
        if not self.authorized():
            return
        if self.path.rstrip("/") != "/v1/provider":
            self.reply(404, {"error": "Unknown request."})
            return
        with busy:
            indexes = [n for n in (os.listdir(DIR) if os.path.isdir(DIR) else []) if n.isdigit()]
            subprocess.run(["systemctl", "disable", "--now", "bondtun-exits"], capture_output=True, timeout=60)
            subprocess.run(["systemctl", "stop", "bondtun-exit@*"], capture_output=True, timeout=60)
            for n in indexes:
                # stopping an entry also removes its routing (exit-net teardown)
                subprocess.run(["systemctl", "disable", "--now", f"bondtun-entry@{n}"],
                               capture_output=True, timeout=60)
                shutil.rmtree(os.path.join(DIR, n), ignore_errors=True)
            for f in ("locations.json", "provider.json", "login", "always-on"):
                try:
                    os.remove(os.path.join(DIR, f))
                except OSError:
                    pass
            shutil.rmtree(SRC, ignore_errors=True)
        self.reply(200, {"ok": True})

    def do_POST(self):
        if not self.authorized():
            return
        if self.path.rstrip("/") == "/v1/network":
            self.network_hello()
            return
        if self.path.rstrip("/") != "/v1/provider":
            self.reply(404, {"error": "Unknown request."})
            return
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > MAX_BODY:
            self.reply(413, {"error": "Send the provider's files (up to 8 MB in all)."})
            return
        try:
            req = json.loads(self.rfile.read(length))
            name = str(req.get("name") or "VPN provider").strip()[:40]
            user = str(req.get("username") or "")
            password = str(req.get("password") or "")
            files = req.get("files") or []
            max_active = max(1, min(int(req.get("maxActive") or 1), 30))
        except (ValueError, TypeError, AttributeError):
            self.reply(400, {"error": "That request didn't make sense."})
            return
        if not user or not password or "\n" in user or "\n" in password:
            self.reply(400, {"error": "Enter the provider's OpenVPN username and password."})
            return
        decoded = []
        for f in files:
            fname = os.path.basename(str(f.get("name", "")))
            if not FILE_NAME.match(fname):
                self.reply(400, {"error": f"{fname or 'A file'} isn't an .ovpn or .zip file."})
                return
            try:
                decoded.append((fname, base64.b64decode(f.get("data", ""), validate=True)))
            except (ValueError, TypeError):
                self.reply(400, {"error": f"{fname} didn't arrive whole."})
                return
        if not decoded:
            self.reply(400, {"error": "Choose the provider's .ovpn files (or the .zip they came in)."})
            return
        if not busy.acquire(blocking=False):
            self.reply(409, {"error": "Already setting up locations; try again in a minute."})
            return
        try:
            shutil.rmtree(SRC, ignore_errors=True)
            os.makedirs(SRC, mode=0o700, exist_ok=True)
            for fname, data in decoded:
                with open(os.path.join(SRC, fname.replace(".conf", ".ovpn")), "wb") as out:
                    out.write(data)
            os.makedirs(DIR, mode=0o700, exist_ok=True)
            fd = os.open(os.path.join(DIR, "login"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as out:
                out.write(f"{user}\n{password}\n")
            with open(os.path.join(DIR, "provider.json"), "w") as out:
                json.dump({"name": name, "maxActive": max_active}, out)
            env = dict(os.environ, BONDTUN_NONINTERACTIVE="1", MAX_ACTIVE=str(max_active), SRC=SRC)
            run = subprocess.run(["bash", SCRIPT], env=env, capture_output=True, text=True, timeout=600)
            if run.returncode != 0:
                tail = (run.stdout + run.stderr).strip().splitlines()[-6:]
                self.reply(500, {"error": "Setting up the locations failed: " + " / ".join(tail)})
                return
            self.reply(200, {"ok": True, "provider": provider(), "locations": locations()})
        except subprocess.TimeoutExpired:
            self.reply(504, {"error": "Setting up the locations took too long."})
        finally:
            busy.release()


def main():
    load_network()

    def stop(_signum, _frame):
        final_save()
        sys.exit(0)

    signal.signal(signal.SIGTERM, stop)
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    httpd.daemon_threads = True
    sys.stderr.write(f"bondtun-agent: listening on {PORT}\n")
    httpd.serve_forever()


if __name__ == "__main__":
    main()
