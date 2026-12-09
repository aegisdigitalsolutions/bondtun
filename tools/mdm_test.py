#!/usr/bin/env python3
"""Tests for tools/mdm.py, the mdm command, without a server: a stand-in
NanoMDM API, a stand-in journalctl reading a made-up log, and a stand-in
mdmutil. Run: python3 tools/mdm_test.py"""
import base64
import http.server
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
MDM = os.path.join(HERE, "mdm.py")
FAILS = []


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        FAILS.append(what)


# ------------------------------------------------------------------ the scene

T = tempfile.mkdtemp(prefix="mdm-test-")
ETC, VAR, OPT, CERTS = (os.path.join(T, d) for d in ("etc", "var", "opt", "certs"))
for d in (ETC, VAR, os.path.join(VAR, "www"), os.path.join(OPT, "bin")):
    os.makedirs(d)
for name, text in (("api.key", "k3y"), ("host", "mdm.example.test"),
                   ("scep.challenge", "ch4llenge"), ("enroll.token", "t0ken")):
    with open(os.path.join(ETC, name), "w") as f:
        f.write(text + "\n")

LOG = os.path.join(T, "journal.jsonl")
open(LOG, "w").close()
JOURNALCTL = os.path.join(T, "journalctl")
with open(JOURNALCTL, "w") as f:
    f.write("""#!/usr/bin/env python3
import sys
after = None
for a in sys.argv[1:]:
    if a.startswith("--after-cursor="):
        after = a.split("=", 1)[1]
if after == "BAD":
    sys.exit("Failed to seek to cursor: Invalid argument")
for line in open(%r):
    if not line.strip():
        continue
    cur = line.split('"__CURSOR": "', 1)[1].split('"', 1)[0]
    if after is None or cur > after:
        sys.stdout.write(line)
""" % LOG)
os.chmod(JOURNALCTL, 0o755)

MDMUTIL_ARGS = os.path.join(T, "mdmutil.args")
with open(os.path.join(OPT, "bin", "mdmutil"), "w") as f:
    f.write("""#!/bin/sh
printf '%%s\\n' "$@" > %s
while [ $# -gt 0 ]; do [ "$1" = -out ] && printf 'c2lnbmVk' > "$2"; shift; done
""" % MDMUTIL_ARGS)
os.chmod(os.path.join(OPT, "bin", "mdmutil"), 0o755)

SEQ = [0]
WHEN = [1_800_000_000]


def log_lines(lines, stream="out", as_bytes=False):
    with open(LOG, "a") as f:
        for line in lines:
            SEQ[0] += 1
            WHEN[0] += 1
            msg = list(line.encode()) if as_bytes else line
            f.write(json.dumps({"__CURSOR": "c%08d" % SEQ[0], "__REALTIME_TIMESTAMP":
                                str(WHEN[0] * 1_000_000), "_STREAM_ID": stream,
                                "MESSAGE": msg}) + "\n")


def dump(msg, stream="out", cut=None):
    """NanoMDM -dump writing one plist, as journald stores it: a line each."""
    text = plistlib.dumps(msg).decode()
    lines = text.rstrip("\n").split("\n")
    log_lines(lines[:cut] if cut else lines, stream)


def vacuum():
    open(LOG, "w").close()


# ------------------------------------------------------ a stand-in NanoMDM API

class API(http.server.BaseHTTPRequestHandler):
    calls = []
    push_fail = set()
    enqueue_fail = set()
    pushcert = {"topic": "com.apple.mgmt.External.test-1", "not_after": "2027-12-01T00:00:00Z"}

    def log_message(self, *a):
        pass

    def answer(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        ok = self.headers.get("Authorization") == "Basic " + base64.b64encode(b"nanomdm:k3y").decode()
        API.calls.append((self.command, self.path, body, ok))
        if not ok:
            return self.answer(401, {"error": "unauthorized"})
        if self.path.startswith("/v1/enqueue/") or self.path.startswith("/v1/push/"):
            ids = self.path.split("/", 3)[3].split(",")
            st, errs = {}, 0
            for i in ids:
                if i in API.enqueue_fail:
                    st[i] = {"command_error": "no such enrollment"}
                    errs += 1
                elif i in API.push_fail:
                    st[i] = {"push_error": "APNs said BadDeviceToken"}
                    errs += 1
                else:
                    st[i] = {"push_result": "apns-" + i}
            out = {"status": st}
            if self.path.startswith("/v1/enqueue/"):
                cmd = plistlib.loads(body)
                out.update(command_uuid=cmd["CommandUUID"], request_type=cmd["Command"]["RequestType"])
            return self.answer(500 if errs == len(ids) else 207 if errs else 200, out)
        if self.path == "/v1/pushcert":
            return self.answer(200, API.pushcert)
        self.answer(404, {"error": "not found"})

    do_GET = do_PUT = do_POST = handle_any


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), API)
threading.Thread(target=srv.serve_forever, daemon=True).start()

ENV = dict(os.environ, MDM_ETC=ETC, MDM_VAR=VAR, MDM_OPT=OPT, MDM_CERTS=CERTS,
           MDM_API="http://127.0.0.1:%d" % srv.server_address[1], MDM_JOURNALCTL=JOURNALCTL)


def mdm(*args):
    p = subprocess.run([sys.executable, MDM] + list(args), env=ENV, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT)
    return p.returncode, p.stdout.decode()


def state():
    with open(os.path.join(VAR, "state.json")) as f:
        return json.load(f)


def last_command():
    for method, p, body, ok in reversed(API.calls):
        if p.startswith("/v1/enqueue/"):
            return p.split("/", 3)[3], plistlib.loads(body)["Command"]
    return None, None


A, B = "00008110-000A1B2C3D4E5F01", "00008120-000B1B2C3D4E5F02"


def authenticate(udid, name, stream="out"):
    dump({"MessageType": "Authenticate", "UDID": udid, "DeviceName": name,
          "ProductName": "iPhone17,1", "OSVersion": "27.1", "SerialNumber": "SN" + udid[-4:],
          "Topic": "com.apple.mgmt.External.test-1"}, stream)
    dump({"MessageType": "TokenUpdate", "UDID": udid, "Token": b"\x01\x02\x03",
          "PushMagic": "MAGIC-" + udid, "UnlockToken": b"secret-unlock",
          "Topic": "com.apple.mgmt.External.test-1"}, stream)


# ---------------------------------------------------------------------- tests

code, out = mdm()
check(code == 0 and "mdm devices" in out and "mdm csr EMAIL" in out, "mdm alone prints how to use it")
code, out = mdm("frobnicate")
check(code == 2, "an unknown command is refused")

code, out = mdm("devices")
check(code == 0 and "No devices enrolled yet" in out and "https://mdm.example.test/enroll/t0ken" in out,
      "no devices yet: it gives the enrollment link")

authenticate(A, "Jeff's iPhone")
log_lines(['ts=1 level=info msg="check-in" id=x'], stream="err")
authenticate(B, "Jeff's iPad")
code, out = mdm("devices")
check(code == 0 and A in out and "Jeff's iPhone" in out and B in out and "Jeff's iPad" in out,
      "two enrolled devices are listed with their names")
check("iOS 27.1" in out, "with their iOS version")
raw = open(os.path.join(VAR, "state.json")).read()
check("MAGIC-" not in raw and "secret-unlock" not in raw and "c2VjcmV0" not in raw,
      "push tokens and unlock tokens are not kept")
check(oct(os.stat(os.path.join(VAR, "state.json")).st_mode & 0o777) == "0o600",
      "what devices said is readable by root only")

# NanoMDM's own log lines land in the middle of a dump: another stream
dev_c = "00008130-000C1B2C3D4E5F03"
text = plistlib.dumps({"MessageType": "Authenticate", "UDID": dev_c, "DeviceName": "S Pad"}).decode()
lines = text.rstrip("\n").split("\n")
log_lines(lines[:3])
log_lines(['ts=2 level=info msg="interleaved"'], stream="err")
log_lines(lines[3:])
code, out = mdm("devices")
check("S Pad" in out, "log lines from the other stream don't break a message")

# a message the log hasn't finished yet is read once it has
dev_d = "00008140-000D1B2C3D4E5F04"
text = plistlib.dumps({"MessageType": "Authenticate", "UDID": dev_d, "DeviceName": "Half"}).decode()
lines = text.rstrip("\n").split("\n")
log_lines(lines[:4])
code, out = mdm("devices")
check("Half" not in out, "half a message isn't read yet")
log_lines(lines[4:])
code, out = mdm("devices")
check("Half" in out, "and is read once the rest arrives")

# a message cut off for good doesn't take the next one with it
dev_e = "00008150-000E1B2C3D4E5F05"
dump({"MessageType": "Authenticate", "UDID": "LOST", "DeviceName": "Lost"}, cut=4)
dump({"MessageType": "Authenticate", "UDID": dev_e, "DeviceName": "After the cut"})
code, out = mdm("devices")
check("After the cut" in out and "Lost" not in out, "a cut-off message doesn't swallow the next")

# a line journald kept as bytes
dev_f = "00008160-000F1B2C3D4E5F06"
text = plistlib.dumps({"MessageType": "Authenticate", "UDID": dev_f, "DeviceName": "Café"}).decode()
log_lines(text.rstrip("\n").split("\n"), as_bytes=True)
code, out = mdm("devices")
check("Café" in out, "a log line stored as bytes is read")

# the log rotates away: the devices stay
vacuum()
code, out = mdm("devices")
check(A in out and B in out and "S Pad" in out, "devices stay listed after the log is gone")

# a removed device goes; enrolling again brings it back
dump({"MessageType": "CheckOut", "UDID": dev_e})
code, out = mdm("devices")
check("After the cut" not in out, "a device that left is no longer listed")
authenticate(dev_e, "After the cut")
code, out = mdm("devices")
check("After the cut" in out, "and is listed again when it enrolls again")
for d in (dev_c, dev_d, dev_e, dev_f):
    dump({"MessageType": "CheckOut", "UDID": d})

# commands
API.push_fail = {B}
code, out = mdm("info", "all")
ids, cmd = last_command()
check(code == 0 and set(ids.split(",")) == {A, B}, "info all goes to both devices")
check(cmd["RequestType"] == "DeviceInformation" and "ServiceSubscriptions" in cmd["Queries"]
      and "PhoneNumber" in cmd["Queries"], "and asks for phone numbers, carriers and lines")
check("Jeff's iPhone" in out and "woken up" in out, "a device woken up is reported")
check("queued; it runs when the device next checks in" in out and "BadDeviceToken" in out,
      "a failed wake-up says the command is still queued")
check(all(ok for _, _, _, ok in API.calls), "it signs in to the API with the key")

API.push_fail = set()
API.enqueue_fail = {A}
code, out = mdm("apps", A)
check(code == 1 and "not queued" in out, "a command NanoMDM refused fails")
API.enqueue_fail = set()

code, out = mdm("lock", "all")
check(code == 2, "lock all is refused (one device at a time)")
n_calls = len(API.calls)
code, out = mdm("send", "all", "EraseDevice")
check(code == 1 and "one device at a time" in out and len(API.calls) == n_calls,
      "erasing every device at once is refused, and nothing is sent")
code, out = mdm("lock", "NOT-A-DEVICE")
check(code == 1 and "No enrolled device" in out, "a device ID that isn't enrolled is refused")
code, out = mdm("lock", "../v1/pushcert")
check(code == 1 and "No enrolled device" in out, "and so is anything that isn't an ID")

blob = os.path.join(T, "blob.bin")
with open(blob, "wb") as f:
    f.write(b"\x00\x01binary\xff")
code, out = mdm("send", A, "Settings", "Flag=true", "Count=5", "Neg=-2", "List=a,b,c",
                "Data=@" + blob, "Text=hello world")
ids, cmd = last_command()
check(code == 0 and ids == A and cmd["RequestType"] == "Settings", "send builds any command")
check(cmd["Flag"] is True and cmd["Count"] == 5 and cmd["Neg"] == -2 and cmd["List"] == ["a", "b", "c"]
      and cmd["Data"] == b"\x00\x01binary\xff" and cmd["Text"] == "hello world",
      "with true/false, numbers, lists, a file's bytes and text")
code, out = mdm("send", A, "Settings", "NoEquals")
check(code == 1, "a value without Key= is refused")

prof = os.path.join(T, "wifi.mobileconfig")
with open(prof, "wb") as f:
    plistlib.dump({"PayloadType": "Configuration", "PayloadIdentifier": "com.faxe.test.wifi",
                   "PayloadUUID": "X", "PayloadVersion": 1, "PayloadContent": []}, f)
code, out = mdm("install", A, prof)
ids, cmd = last_command()
check(code == 0 and cmd["RequestType"] == "InstallProfile" and cmd["Payload"] == open(prof, "rb").read(),
      "install sends the profile's bytes")
check("com.faxe.test.wifi" in out, "and says how to take it off again")
notprof = os.path.join(T, "notprof.plist")
with open(notprof, "wb") as f:
    plistlib.dump({"PayloadType": "com.apple.wifi.managed"}, f)
code, out = mdm("install", A, notprof)
check(code == 1 and "isn't a configuration profile" in out, "a plist that isn't a profile is refused")
signed = os.path.join(T, "signed.mobileconfig")
with open(signed, "wb") as f:
    f.write(b"\x30\x82\x01\x00signed-profile")
code, out = mdm("install", A, signed)
ids, cmd = last_command()
check(code == 0 and cmd["Payload"].startswith(b"\x30\x82"), "a signed profile goes as it is")
code, out = mdm("remove", A, "com.faxe.test.wifi")
ids, cmd = last_command()
check(cmd == {"RequestType": "RemoveProfile", "Identifier": "com.faxe.test.wifi"}, "remove takes a profile off")
code, out = mdm("manage", A, "com.faxe.bonding")
ids, cmd = last_command()
check(cmd["RequestType"] == "InstallApplication" and cmd["ChangeManagementState"] == "Managed"
      and cmd["ManagementFlags"] == 0, "manage takes over an app and leaves it if you unenroll")

API.push_fail = {A}
code, out = mdm("push", A)
check(code == 1 and "wake-up push failed" in out, "push says when the wake-up failed")
API.push_fail = set()
code, out = mdm("push", "all")
check(code == 0 and out.count("woken up") == 2, "push all wakes every device")

# what the devices answered
dump({"UDID": A, "Status": "Acknowledged", "CommandUUID": "CMD-1",
      "QueryResponses": {"DeviceName": "Jeff's iPhone 17", "PhoneNumber": "+1 305 555 0100",
                         "IsRoaming": False, "ServiceSubscriptions": [{"Label": "Primary"}]}})
dump({"UDID": A, "Status": "Acknowledged", "CommandUUID": "CMD-2",
      "InstalledApplicationList": [{"Name": "Bondtun", "Identifier": "com.faxe.bonding",
                                    "ShortVersion": "1.0"}]})
dump({"UDID": B, "Status": "Error", "CommandUUID": "CMD-3",
      "ErrorChain": [{"ErrorDomain": "MCProfileErrorDomain", "ErrorCode": 1009,
                      "USEnglishDescription": "The profile is invalid."}]})
dump({"UDID": B, "Status": "Idle"})
code, out = mdm("results")
check("CMD-1" in out and "+1 305 555 0100" in out and "Primary" in out, "results show the device's answers")
check("Bondtun 1.0 (com.faxe.bonding)" in out, "and the apps installed")
check("Error" in out and "The profile is invalid." in out, "and errors")
code, out = mdm("devices")
check("Jeff's iPhone 17" in out and "+1 305 555 0100" in out, "devices pick up a new name and number")
st = state()
st["cursor"] = "BAD"
with open(os.path.join(VAR, "state.json"), "w") as f:
    json.dump(st, f)
dump({"UDID": A, "Status": "Acknowledged", "CommandUUID": "CMD-4"})
code, out = mdm("results", "50")
check(out.count("CMD-1") == 1 and out.count("CMD-4") == 1,
      "reading the log again from the start lists each answer once")
code, out = mdm("devices")
check(out.count(A) == 1, "and each device once")
code, out = mdm("results", "x")
check(code == 2, "results N wants a number")

# Apple's push certificate
def sh(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


code, out = mdm("csr", "not-an-email")
check(code == 1, "csr wants an email address")
code, out = mdm("csr", "jeff@example.com")
vendor_csr = os.path.join(CERTS, "vendor.csr")
check(code == 0 and os.path.exists(vendor_csr) and os.path.exists(os.path.join(CERTS, "push.csr")),
      "csr makes vendor.csr and push.csr")
check(oct(os.stat(os.path.join(ETC, "push.key")).st_mode & 0o777) == "0o600"
      and not os.path.exists(os.path.join(CERTS, "push.key")), "the keys stay on the server, root only")
key1 = open(os.path.join(ETC, "push.key")).read()
code, out = mdm("csr", "jeff@example.com")
check(open(os.path.join(ETC, "push.key")).read() == key1, "running csr again keeps the same keys")

# Apple's CA, made up (no download in the test)
sh("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3", "-subj", "/CN=Apple Root CA",
   "-keyout", os.path.join(T, "root.key"), "-out", os.path.join(T, "root.pem"))
sh("openssl", "x509", "-in", os.path.join(T, "root.pem"), "-outform", "DER",
   "-out", os.path.join(VAR, "AppleIncRootCertificate.cer"))
sh("openssl", "x509", "-in", os.path.join(T, "root.pem"), "-outform", "DER",
   "-out", os.path.join(VAR, "AppleWWDRCAG3.cer"))

wrong = os.path.join(T, "wrong.cer")
sh("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3", "-subj", "/CN=other",
   "-keyout", os.path.join(T, "other.key"), "-out", wrong)
code, out = mdm("sign", wrong)
check(code == 1 and "wasn't made from vendor.csr" in out, "sign refuses a certificate for another key")
mdm_cer = os.path.join(T, "mdm.cer")
sh("openssl", "x509", "-req", "-in", vendor_csr, "-signkey", os.path.join(ETC, "mdmcsr.key"),
   "-days", "3", "-outform", "DER", "-out", mdm_cer)
code, out = mdm("sign", mdm_cer)
args = open(MDMUTIL_ARGS).read().split("\n") if os.path.exists(MDMUTIL_ARGS) else []
check(code == 0 and open(os.path.join(CERTS, "push.req")).read() == "c2lnbmVk",
      "sign makes push.req with mdmutil")
check("-apns-csr" in args and os.path.join(ETC, "push.csr") in args
      and os.path.join(ETC, "mdmcsr.key") in args and os.path.join(VAR, "AppleWWDRCAG3.cer") in args
      and os.path.join(VAR, "AppleIncRootCertificate.cer") in args,
      "with the push request, the vendor key and Apple's chain")

push_pem = os.path.join(T, "MDM_Certificate.pem")
sh("openssl", "req", "-x509", "-new", "-key", os.path.join(ETC, "push.key"), "-days", "3",
   "-subj", "/UID=com.apple.mgmt.External.test-1/CN=APSP:test-1", "-out", push_pem)
code, out = mdm("pushcert", wrong)
check(code == 1 and "wasn't made from" in out, "pushcert refuses a certificate for another key")
n = len(API.calls)
code, out = mdm("pushcert", push_pem)
sent = [c for c in API.calls[n:] if c[1] == "/v1/pushcert"]
check(code == 0 and "Topic: com.apple.mgmt.External.test-1" in out, "pushcert puts it in (key from csr)")
check(bool(sent) and b"BEGIN CERTIFICATE" in sent[0][2] and b"PRIVATE KEY" in sent[0][2],
      "and sends NanoMDM the certificate and its key")
check("2027-12-01" in out and "Renew" in out, "and says when to renew it")
prof = plistlib.load(open(os.path.join(VAR, "www", "enroll.mobileconfig"), "rb"))
scep, mdmp = prof["PayloadContent"]
check(scep["PayloadContent"]["URL"] == "https://mdm.example.test/scep"
      and scep["PayloadContent"]["Challenge"] == "ch4llenge", "the enrollment profile gets SCEP right")
check(mdmp["ServerURL"] == "https://mdm.example.test/mdm" and mdmp["Topic"] == "com.apple.mgmt.External.test-1"
      and mdmp["IdentityCertificateUUID"] == scep["PayloadUUID"] and mdmp["SignMessage"] is True,
      "and MDM right")
check("https://mdm.example.test/enroll/t0ken" in out, "and gives the enrollment link")
API.pushcert = {"topic": "com.apple.mgmt.External.test-2", "not_after": "2027-12-01T00:00:00Z"}
sh("openssl", "req", "-x509", "-new", "-key", os.path.join(ETC, "push.key"), "-days", "3",
   "-subj", "/UID=com.apple.mgmt.External.test-2/CN=APSP:test-2", "-out", push_pem)
code, out = mdm("pushcert", push_pem)
check("new topic" in out and "enroll again" in out, "a new topic says devices must enroll again")

with open(os.path.join(ETC, "push.not_after"), "w") as f:
    f.write("2000-01-01T00:00:00Z\n")
code, out = mdm("devices")
check("ran out" in out, "devices warns when the push certificate has run out")

srv.shutdown()
shutil.rmtree(T)
print("\n%s" % ("all passed" if not FAILS else "%d FAILED" % len(FAILS)))
sys.exit(1 if FAILS else 0)
