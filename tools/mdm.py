#!/usr/bin/env python3
"""mdm: run your iPhones and iPad from your own MDM server.

tools/mdm-server.sh installs this as /usr/local/bin/mdm. It talks to NanoMDM's
API on this server (127.0.0.1:9000). What the devices send back comes from
NanoMDM's log (it runs with -dump); mdm keeps what it needs from it in
/var/lib/bondtun-mdm/state.json, so your devices stay listed after the log
rotates. A timer (bondtun-mdm-refresh) reads the log every 5 minutes.
"""
import base64
import bisect
import datetime as dt
import json
import os
import plistlib
import re
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid

ETC = os.environ.get("MDM_ETC", "/etc/bondtun-mdm")
VAR = os.environ.get("MDM_VAR", "/var/lib/bondtun-mdm")
OPT = os.environ.get("MDM_OPT", "/opt/bondtun-mdm")
CERTS = os.environ.get("MDM_CERTS", "/root/mdm-certs")
API = os.environ.get("MDM_API", "http://127.0.0.1:9000")
JOURNALCTL = os.environ.get("MDM_JOURNALCTL", "journalctl")
UNIT = "bondtun-nanomdm"
STATE = os.path.join(VAR, "state.json")
KEEP_RESULTS = 100
PARTIAL_MAX = 4_000_000

USAGE = """\
mdm devices                      your enrolled devices
mdm info ID|all                  name, model, iOS, phone numbers, carriers, roaming, battery
mdm apps ID|all                  the apps installed
mdm profiles ID|all              the profiles installed
mdm install ID|all FILE          install a profile (a .mobileconfig file) on it
mdm remove ID|all IDENTIFIER     remove a profile this server installed
mdm lock ID                      lock the screen
mdm manage ID BUNDLE-ID          take management of an app you installed (the device asks first)
mdm send ID|all RequestType [Key=Value ...]
                                 any MDM command. Value: true, false, a number, a,b,c for a
                                 list, @FILE for a file's contents, anything else is text
mdm push ID|all                  wake it, so it picks up waiting commands now
mdm results [N]                  the last N answers from your devices (default 20)

Apple's push certificate, once a year:
mdm csr EMAIL                    make the requests to send Apple (in /root/mdm-certs)
mdm sign MDM.cer                 sign the push request with your MDM CSR certificate
mdm pushcert PUSH.pem [KEY]      put the push certificate in; makes the enrollment profile
mdm profile                      make the enrollment profile again (https://HOST/enroll)

ID is a device's ID from mdm devices; all means every enrolled device.
"""

DEVICE_KEYS = ("DeviceName", "ProductName", "Model", "ModelName", "OSVersion",
               "BuildVersion", "SerialNumber", "PhoneNumber")
INFO_QUERIES = ["DeviceName", "Model", "ModelName", "ProductName", "OSVersion", "BuildVersion",
                "SerialNumber", "PhoneNumber", "CurrentCarrierNetwork",
                "SubscriberCarrierNetwork", "IsRoaming", "ServiceSubscriptions", "BatteryLevel",
                "ICCID", "IMEI", "WiFiMAC", "BluetoothMAC", "IsSupervised",
                "DeviceCapacity", "AvailableDeviceCapacity"]
ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$")
EMAIL_RE = re.compile(r"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$")


class Usage(Exception):
    pass


def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def path(*parts):
    return os.path.join(*parts)


def read_text(p):
    with open(p) as f:
        return f.read().strip()


def write_private(p, data):
    """Write p (bytes or text) readable by root only."""
    mode = "wb" if isinstance(data, bytes) else "w"
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".tmp.")
    with os.fdopen(fd, mode) as f:
        f.write(data)
    os.chmod(tmp, 0o600)
    os.replace(tmp, p)


def host():
    return read_text(path(ETC, "host"))


# ---------------------------------------------------------------- NanoMDM API

def api(method, url_path, body=None):
    try:
        key = read_text(path(ETC, "api.key"))
    except PermissionError:
        die("Run it as root.")
    except FileNotFoundError:
        die("This server has no MDM yet: run tools/mdm-server.sh first.")
    req = urllib.request.Request(API + url_path, data=body, method=method)
    token = base64.b64encode(("nanomdm:" + key).encode()).decode()
    req.add_header("Authorization", "Basic " + token)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except urllib.error.URLError as e:
        die("Couldn't reach NanoMDM on this server (%s). systemctl status %s" % (e.reason, UNIT))


def api_json(status, out):
    try:
        return json.loads(out or b"{}")
    except ValueError:
        die("NanoMDM answered %d: %s" % (status, out[:300].decode("utf-8", "replace")))


def report(ids, status, out, queued):
    """Say, per device, what NanoMDM did. Exit 1 if anything wasn't done."""
    r = api_json(status, out)
    if r.get("command_error"):
        die("Not queued: %s" % r["command_error"])
    names = device_names()
    per = r.get("status") or {}
    bad = 0
    for i in ids:
        s = per.get(i) or {}
        who = names.get(i, i)
        if s.get("command_error"):
            print("%s: not queued: %s" % (who, s["command_error"]))
            bad += 1
        elif s.get("push_error"):
            if queued:
                print("%s: queued; it runs when the device next checks in (the wake-up "
                      "push failed: %s)" % (who, s["push_error"]))
            else:
                print("%s: the wake-up push failed: %s" % (who, s["push_error"]))
                bad += 1
        elif s.get("push_result"):
            print("%s: %s" % (who, "queued, and woken up to get it" if queued else "woken up"))
        elif queued:
            print("%s: queued" % who)
        else:
            print("%s: not woken up" % who)
            bad += 1
    if r.get("push_error"):
        print("The wake-up push failed: %s%s" % (
            r["push_error"], " (the command is queued: it runs when the device next checks in)"
            if queued else ""))
        bad += 0 if queued else 1
    if queued and r.get("command_uuid"):
        print("Command %s. Answers: mdm results" % r["command_uuid"])
    if bad:
        sys.exit(1)


def enqueue(ids, command):
    body = plistlib.dumps({"Command": command, "CommandUUID": str(uuid.uuid4()).upper()})
    status, out = api("PUT", "/v1/enqueue/" + ",".join(ids), body)
    report(ids, status, out, queued=True)


def push(ids):
    status, out = api("GET", "/v1/push/" + ",".join(ids))
    report(ids, status, out, queued=False)


# ------------------------------------------------- what the devices said, kept

def load_state():
    try:
        with open(STATE) as f:
            st = json.load(f)
    except FileNotFoundError:
        st = {}
    st.setdefault("devices", {})
    st.setdefault("results", [])
    st.setdefault("partial", {})
    st.setdefault("cursor", None)
    return st


def save_state(st):
    write_private(STATE, json.dumps(st, separators=(",", ":")))


def plain(v):
    """A plist value as something JSON can hold (data becomes its size)."""
    if isinstance(v, dict):
        return {str(k): plain(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [plain(x) for x in v]
    if isinstance(v, bytes):
        return "<%d bytes>" % len(v)
    if isinstance(v, dt.datetime):
        return v.isoformat()
    return v


def take(st, block, when):
    """Fold one message a device sent into the state."""
    try:
        p = plistlib.loads(block.encode("utf-8", "replace"))
    except Exception:
        return
    if not isinstance(p, dict) or "UserID" in p:
        return
    dev = p.get("UDID") or p.get("EnrollmentID")
    if not isinstance(dev, str) or not dev:
        return  # a command going to a device, not a device talking
    d = st["devices"].setdefault(dev, {})
    d["seen"] = max(d.get("seen", 0), when)
    kind = p.get("MessageType")
    if kind == "Authenticate":
        d.pop("removed", None)
        d["enrolled"] = when
        d.update({k: p[k] for k in DEVICE_KEYS if isinstance(p.get(k), str)})
    elif kind == "TokenUpdate":
        d.pop("removed", None)
    elif kind == "CheckOut":
        d["removed"] = when
    if isinstance(p.get("Status"), str) and isinstance(p.get("CommandUUID"), str):
        q = p.get("QueryResponses")
        if isinstance(q, dict):
            d.update({k: q[k] for k in DEVICE_KEYS if isinstance(q.get(k), str)})
        body = {k: v for k, v in p.items()
                if k not in ("UDID", "EnrollmentID", "CommandUUID", "Status")}
        res = {"id": dev, "when": when, "status": p["Status"],
               "command": p["CommandUUID"], "body": plain(body)}
        key = (dev, res["command"], res["status"])
        if not any((x["id"], x["command"], x["status"]) == key for x in st["results"]):
            st["results"].append(res)
            del st["results"][:-KEEP_RESULTS]


def fold(st, sid, lines):
    """Read the plists out of one output stream's new lines (and what was left over)."""
    text, starts, stamps = "", [], []
    prev = st["partial"].pop(sid, None)
    if prev:
        text, starts, stamps = prev[0], [0], [prev[1]]
    for when, line in lines:
        starts.append(len(text))
        stamps.append(when)
        text += line + "\n"
    if not text:
        return

    def stamp(pos):
        return stamps[max(bisect.bisect_right(starts, pos) - 1, 0)]

    heads = [m.start() for m in re.finditer(r"<\?xml", text)]
    for n, s in enumerate(heads):
        e = text.find("</plist>", s)
        nxt = heads[n + 1] if n + 1 < len(heads) else None
        if e < 0:
            if nxt is None and len(text) - s < PARTIAL_MAX:
                st["partial"][sid] = [text[s:], stamp(s)]  # finished on the next read
            continue
        if nxt is not None and nxt < e:
            continue  # cut off: a new message began before this one ended
        take(st, text[s:e + len("</plist>")], stamp(s))
    while len(st["partial"]) > 4:
        st["partial"].pop(next(iter(st["partial"])))


def refresh():
    """Read NanoMDM's log since last time into the state; return the state."""
    st = load_state()
    base = [JOURNALCTL, "-u", UNIT, "-o", "json", "--no-pager",
            "--output-fields=MESSAGE,_STREAM_ID"]
    cmd = base + (["--after-cursor=" + st["cursor"]] if st["cursor"] else [])
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0 and st["cursor"]:
        p = subprocess.run(base, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    streams = {}
    cursor = st["cursor"]
    for raw in p.stdout.splitlines():
        try:
            e = json.loads(raw)
        except ValueError:
            continue
        cursor = e.get("__CURSOR", cursor)
        msg = e.get("MESSAGE")
        if isinstance(msg, list):
            msg = bytes(msg).decode("utf-8", "replace")
        if not isinstance(msg, str):
            continue
        when = int(e.get("__REALTIME_TIMESTAMP", "0")) / 1e6
        streams.setdefault(e.get("_STREAM_ID", ""), []).append((when, msg))
    for sid, lines in streams.items():
        fold(st, sid, lines)
    st["cursor"] = cursor
    if os.access(VAR, os.W_OK):
        save_state(st)
    return st


def enrolled(st):
    return {i: d for i, d in st["devices"].items() if not d.get("removed")}


def device_names():
    try:
        st = load_state()
    except (OSError, ValueError):
        return {}
    return {i: "%s (%s)" % (d["DeviceName"], i) for i, d in st["devices"].items()
            if d.get("DeviceName")}


def ago(when):
    s = max(0, int(time.time() - when))
    for unit, n in (("day", 86400), ("hour", 3600), ("min", 60)):
        if s >= n:
            k = s // n
            return "%d %s%s ago" % (k, unit, "s" if k > 1 and unit != "min" else "")
    return "just now"


def targets(arg):
    known = enrolled(refresh())
    if arg == "all":
        if not known:
            die("No devices enrolled yet. Open %s in Safari on a device." % enroll_link())
        return sorted(known)
    ids = [x for x in arg.split(",") if x]
    for i in ids:
        if not ID_RE.match(i) or i not in known:
            die("No enrolled device has the ID %r: mdm devices lists them." % i)
    return ids


def enroll_link():
    try:
        token = read_text(path(ETC, "enroll.token"))
    except OSError:
        return "the enrollment link"
    return "https://%s/enroll/%s" % (host(), token)


# ------------------------------------------------------------------- commands

def cmd_devices():
    st = refresh()
    exp = expiry_note()
    if exp:
        print(exp)
    ds = enrolled(st)
    if not ds:
        print("No devices enrolled yet. Open %s in Safari on a device." % enroll_link())
        return
    for i, d in sorted(ds.items(), key=lambda x: -x[1].get("seen", 0)):
        what = "  ".join(x for x in (
            d.get("DeviceName"), d.get("ProductName"),
            "iOS " + d["OSVersion"] if d.get("OSVersion") else None,
            d.get("PhoneNumber")) if x)
        print("%s  %s  (heard from %s)" % (i, what, ago(d.get("seen", 0))))


def show_body(body):
    q = body.get("QueryResponses")
    if isinstance(q, dict):
        for k in sorted(q):
            v = q[k]
            if isinstance(v, (list, dict)):
                v = json.dumps(v, ensure_ascii=False)
            print("  %s: %s" % (k, v))
    for a in body.get("InstalledApplicationList") or []:
        if isinstance(a, dict):
            print("  %s %s (%s)%s" % (a.get("Name", "?"), a.get("ShortVersion", ""),
                                     a.get("Identifier", "?"),
                                     "" if a.get("IsValidated", True) else " [not validated]"))
    for p in body.get("ProfileList") or []:
        if isinstance(p, dict):
            print("  %s (%s)%s" % (p.get("PayloadDisplayName", "?"), p.get("PayloadIdentifier", "?"),
                                   "" if p.get("IsManaged", True) else " [yours, not from this server]"))
    for e in body.get("ErrorChain") or []:
        if isinstance(e, dict):
            print("  error %s %s: %s" % (e.get("ErrorDomain", ""), e.get("ErrorCode", ""),
                                         e.get("USEnglishDescription") or e.get("LocalizedDescription", "")))
    for k, v in body.items():
        if k in ("QueryResponses", "InstalledApplicationList", "ProfileList", "ErrorChain"):
            continue
        s = json.dumps(v, ensure_ascii=False)
        print("  %s: %s" % (k, s if len(s) <= 400 else s[:400] + "…"))


def cmd_results(n):
    st = refresh()
    rs = st["results"][-n:]
    if not rs:
        print("Nothing yet.")
        return
    names = {i: d.get("DeviceName") for i, d in st["devices"].items()}
    for r in rs:
        when = dt.datetime.fromtimestamp(r["when"]).strftime("%Y-%m-%d %H:%M:%S")
        who = "%s (%s)" % (names[r["id"]], r["id"]) if names.get(r["id"]) else r["id"]
        print("%s  %s  %s  %s" % (when, who, r["status"], r["command"]))
        show_body(r.get("body") or {})


def value(v):
    if v in ("true", "false"):
        return v == "true"
    if re.fullmatch(r"-?\d+", v):
        return int(v)
    if v.startswith("@"):
        with open(v[1:], "rb") as f:
            return f.read()
    if "," in v:
        return [x for x in v.split(",") if x]
    return v


def command_from(args):
    if not args or not re.fullmatch(r"[A-Za-z][A-Za-z0-9]*", args[0]):
        raise Usage()
    cmd = {"RequestType": args[0]}
    for kv in args[1:]:
        k, eq, v = kv.partition("=")
        if not eq or not k:
            die("%r: give it as Key=Value" % kv)
        cmd[k] = value(v)
    return cmd


def profile_identifier(data):
    """The profile's PayloadIdentifier, or None for a signed profile."""
    try:
        p = plistlib.loads(data)
    except Exception:
        return None
    if not isinstance(p, dict) or p.get("PayloadType") != "Configuration":
        die("That isn't a configuration profile (its PayloadType must be Configuration).")
    return p.get("PayloadIdentifier")


def cmd_install(arg, fname):
    try:
        with open(fname, "rb") as f:
            data = f.read()
    except OSError as e:
        die("Can't read %s: %s" % (fname, e.strerror))
    if not data:
        die("%s is empty." % fname)
    ident = profile_identifier(data)
    enqueue(targets(arg), {"RequestType": "InstallProfile", "Payload": data})
    if ident:
        print("Its identifier: %s (to take it off: mdm remove ID %s)" % (ident, ident))


# ------------------------------------------------------ Apple's push certificate

def openssl(args, data=None):
    p = subprocess.run(["openssl"] + args, input=data, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise ValueError(p.stderr.decode("utf-8", "replace").strip())
    return p.stdout


def cert_pem(data):
    if b"-----BEGIN CERTIFICATE-----" in data:
        return data
    return ssl.DER_cert_to_PEM_cert(data).encode()


def same_key(cert, key):
    try:
        a = openssl(["x509", "-noout", "-pubkey"], cert_pem(cert))
        b = openssl(["pkey", "-pubout"], key)
    except ValueError:
        return False
    return a.strip() == b.strip()


def cmd_csr(email):
    if not EMAIL_RE.match(email):
        die("%r doesn't look like an email address." % email)
    os.makedirs(CERTS, mode=0o700, exist_ok=True)
    made = []
    for name, cn, out in (("mdmcsr", "MDM CSR", "vendor.csr"), ("push", "MDM APNs Push", "push.csr")):
        key, csr = path(ETC, name + ".key"), path(ETC, name + ".csr")
        if not (os.path.exists(key) and os.path.exists(csr)):
            fd, tmpkey = tempfile.mkstemp(dir=ETC, prefix=".tmp.")
            os.close(fd)
            try:
                openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", tmpkey,
                         "-out", csr, "-subj", "/C=US/CN=%s/emailAddress=%s" % (cn, email)])
            except ValueError as e:
                os.unlink(tmpkey)
                die("openssl: %s" % e)
            os.chmod(tmpkey, 0o600)
            os.replace(tmpkey, key)
            made.append(name)
        with open(csr, "rb") as f:
            write_private(path(CERTS, out), f.read())
    print("In %s (keys stay in %s%s):" % (CERTS, ETC, ", made now" if made else ""))
    print("  vendor.csr  for developer.apple.com: Certificates, + , MDM CSR")
    print("  push.csr    for mdmcert.download, if you get your push certificate there")
    print("Then: mdm sign MDM.cer (the certificate Apple gives you for vendor.csr)")


APPLE_CA = "https://www.apple.com/certificateauthority/"
APPLE_ROOTS = {"Apple Root CA": "https://www.apple.com/appleca/AppleIncRootCertificate.cer",
               "Apple Root CA - G2": APPLE_CA + "AppleRootCA-G2.cer",
               "Apple Root CA - G3": APPLE_CA + "AppleRootCA-G3.cer"}


def name_field(cert, which, field):
    """One field (CN, OU) of a certificate's issuer or subject."""
    try:
        out = openssl(["x509", "-noout", "-" + which, "-nameopt", "RFC2253"], cert).decode()
    except ValueError:
        return None
    m = re.search(r"(?:^|,)%s=((?:[^,\\]|\\.)*)" % field, out.split("=", 1)[1].strip())
    return m.group(1).replace("\\", "") if m else None


def fetch_apple(url):
    """An Apple CA certificate (DER), kept in VAR after the first download."""
    dest = path(VAR, url.rsplit("/", 1)[1])
    if not os.path.exists(dest):
        try:
            with urllib.request.urlopen(url, timeout=30) as r:
                data = r.read()
        except (urllib.error.URLError, OSError) as e:
            die("Couldn't download %s: %s" % (url, e))
        with open(dest, "wb") as f:
            f.write(data)
    return dest


def apple_chain(vendor_pem):
    """The WWDR intermediate that issued the MDM CSR certificate, and its root."""
    gen = name_field(vendor_pem, "issuer", "OU")
    if not gen or not re.fullmatch(r"G\d+", gen):
        gen = "G3"
    inter = fetch_apple(APPLE_CA + "AppleWWDRCA%s.cer" % gen)
    with open(inter, "rb") as f:
        root_name = name_field(cert_pem(f.read()), "issuer", "CN")
    return inter, fetch_apple(APPLE_ROOTS.get(root_name, APPLE_ROOTS["Apple Root CA"]))


def cmd_sign(cer):
    for need in ("mdmcsr.key", "push.csr"):
        if not os.path.exists(path(ETC, need)):
            die("Make the requests first: mdm csr YOUR-EMAIL")
    try:
        with open(cer, "rb") as f:
            data = f.read()
    except OSError as e:
        die("Can't read %s: %s" % (cer, e.strerror))
    with open(path(ETC, "mdmcsr.key"), "rb") as f:
        if not same_key(data, f.read()):
            die("%s wasn't made from vendor.csr (or isn't a certificate). Upload vendor.csr "
                "under Certificates (MDM CSR) and use the certificate you get back." % cer)
    inter, root = apple_chain(cert_pem(data))
    os.makedirs(CERTS, mode=0o700, exist_ok=True)
    out = path(CERTS, "push.req")
    p = subprocess.run([path(OPT, "bin", "mdmutil"), "mdmcsr-sign",
                        "-apns-csr", path(ETC, "push.csr"),
                        "-mdmcsr-private-key", path(ETC, "mdmcsr.key"),
                        "-mdmcsr-certificate", cer,
                        "-intermediate", inter, "-root-ca", root,
                        "-out", out], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if p.returncode != 0:
        die("mdmutil couldn't sign it:\n" + p.stdout.decode("utf-8", "replace"))
    os.chmod(out, 0o600)
    print("Signed: %s" % out)
    print("Upload push.req at identity.apple.com (Create a Certificate the first time,")
    print("Renew after that), download the .pem, then: mdm pushcert THAT.pem")


def expiry_note():
    try:
        when = dt.datetime.fromisoformat(read_text(path(ETC, "push.not_after"))[:19])
    except (OSError, ValueError):
        return None
    left = (when - dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)).days
    if left < 0:
        return "Apple's push certificate ran out on %s: renew it (identity.apple.com, Renew)." % when.date()
    if left < 30:
        return ("Apple's push certificate runs out on %s (%d days): renew it at identity.apple.com "
                "with Renew, then mdm pushcert." % (when.date(), left))
    return None


def cmd_pushcert(cert_file, key_file):
    key_file = key_file or path(ETC, "push.key")
    try:
        with open(cert_file, "rb") as f:
            cert = f.read()
        with open(key_file, "rb") as f:
            key = f.read()
    except OSError as e:
        die("Can't read %s: %s" % (e.filename, e.strerror))
    try:
        cert = cert_pem(cert)
    except ValueError:
        die("%s isn't a certificate." % cert_file)
    if not same_key(cert, key):
        die("%s wasn't made from %s. Use the key of the request you sent Apple "
            "(mdm csr keeps it in %s/push.key)." % (cert_file, key_file, ETC))
    status, out = api("PUT", "/v1/pushcert", cert.rstrip(b"\n") + b"\n" + key)
    r = api_json(status, out)
    if status != 200 or "topic" not in r:
        die("NanoMDM refused it: %s" % r.get("error", status))
    topic = r["topic"]
    old = None
    if os.path.exists(path(ETC, "topic")):
        old = read_text(path(ETC, "topic"))
    write_private(path(ETC, "topic"), topic + "\n")
    write_private(path(ETC, "push.pem"), cert)
    if r.get("not_after"):
        write_private(path(ETC, "push.not_after"), r["not_after"] + "\n")
    print("Push certificate in. Topic: %s" % topic)
    if r.get("not_after"):
        print("It runs out %s: renew it at identity.apple.com with Renew (not Create), "
              "or every device has to enroll again." % r["not_after"][:10])
    if old and old != topic:
        print("This is a new topic (was %s): devices enrolled before must enroll again." % old)
    cmd_profile()


def cmd_profile():
    if not os.path.exists(path(ETC, "topic")):
        die("Put the push certificate in first: mdm pushcert PUSH.pem")
    h, topic = host(), read_text(path(ETC, "topic"))
    challenge = read_text(path(ETC, "scep.challenge"))
    scep_uuid = str(uuid.uuid5(uuid.NAMESPACE_DNS, h + "/scep")).upper()
    profile = {
        "PayloadContent": [
            {
                "PayloadContent": {"Key Type": "RSA", "Challenge": challenge, "Key Usage": 5,
                                   "Keysize": 2048, "URL": "https://%s/scep" % h,
                                   "Subject": [[["CN", "Bondtun MDM device"]]]},
                "PayloadDisplayName": "Device identity",
                "PayloadIdentifier": "com.faxe.bondtun.mdm.scep",
                "PayloadType": "com.apple.security.scep",
                "PayloadUUID": scep_uuid,
                "PayloadVersion": 1,
            },
            {
                "AccessRights": 8191,
                "CheckOutWhenRemoved": True,
                "IdentityCertificateUUID": scep_uuid,
                "PayloadDisplayName": "Bondtun MDM",
                "PayloadIdentifier": "com.faxe.bondtun.mdm.mdm",
                "PayloadType": "com.apple.mdm",
                "PayloadUUID": str(uuid.uuid5(uuid.NAMESPACE_DNS, h + "/mdm")).upper(),
                "PayloadVersion": 1,
                "ServerCapabilities": ["com.apple.mdm.per-user-connections",
                                       "com.apple.mdm.bootstraptoken", "com.apple.mdm.token"],
                "ServerURL": "https://%s/mdm" % h,
                "SignMessage": True,
                "Topic": topic,
            },
        ],
        "PayloadDisplayName": "Bondtun MDM",
        "PayloadDescription": "Lets your own server manage this device.",
        "PayloadIdentifier": "com.faxe.bondtun.mdm",
        "PayloadType": "Configuration",
        "PayloadUUID": str(uuid.uuid5(uuid.NAMESPACE_DNS, h)).upper(),
        "PayloadVersion": 1,
    }
    out = path(VAR, "www", "enroll.mobileconfig")
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(out), prefix=".tmp.")
    with os.fdopen(fd, "wb") as f:
        plistlib.dump(profile, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, out)
    print("Enrollment profile ready. On each device, open this in Safari:")
    print("  " + enroll_link())


def main(argv):
    if not argv or argv[0] in ("help", "-h", "--help"):
        print(USAGE, end="")
        return
    c, a = argv[0], argv[1:]
    n = len(a)
    if c == "devices" and n == 0:
        cmd_devices()
    elif c == "refresh" and n == 0:
        refresh()
    elif c == "results" and n <= 1 and (n == 0 or a[0].isdigit()):
        cmd_results(int(a[0]) if n else 20)
    elif c == "info" and n == 1:
        enqueue(targets(a[0]), {"RequestType": "DeviceInformation", "Queries": INFO_QUERIES})
    elif c == "apps" and n == 1:
        enqueue(targets(a[0]), {"RequestType": "InstalledApplicationList"})
    elif c == "profiles" and n == 1:
        enqueue(targets(a[0]), {"RequestType": "ProfileList"})
    elif c == "install" and n == 2:
        cmd_install(a[0], a[1])
    elif c == "remove" and n == 2:
        enqueue(targets(a[0]), {"RequestType": "RemoveProfile", "Identifier": a[1]})
    elif c == "lock" and n == 1 and a[0] != "all":
        enqueue(targets(a[0]), {"RequestType": "DeviceLock"})
    elif c == "manage" and n == 2 and a[0] != "all":
        enqueue(targets(a[0]), {"RequestType": "InstallApplication", "Identifier": a[1],
                                "ChangeManagementState": "Managed", "InstallAsManaged": True,
                                "ManagementFlags": 0})
    elif c == "send" and n >= 2:
        cmd = command_from(a[1:])
        if a[0] == "all" and cmd["RequestType"] in ("EraseDevice", "DeviceLock"):
            die("%s goes to one device at a time: mdm send ID %s" % (cmd["RequestType"], cmd["RequestType"]))
        enqueue(targets(a[0]), cmd)
    elif c == "push" and n == 1:
        push(targets(a[0]))
    elif c == "csr" and n == 1:
        cmd_csr(a[0])
    elif c == "sign" and n == 1:
        cmd_sign(a[0])
    elif c == "pushcert" and n in (1, 2):
        cmd_pushcert(a[0], a[1] if n == 2 else None)
    elif c == "profile" and n == 0:
        cmd_profile()
    else:
        raise Usage()


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Usage:
        print(USAGE, end="", file=sys.stderr)
        sys.exit(2)
    except KeyboardInterrupt:
        sys.exit(130)
