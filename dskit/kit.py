#!/usr/bin/env python3
"""Shared-key kit for a Splunk receiver that is also a deployment server.

Secrets come in on standard input only and are never printed. Nothing here restarts Splunk.
  status                     read only: what is set, who sends, who checks in
  deploy-password  < value   set [deployment] pass4SymmKey (nothing else changes)
  key-app          < value   put the sender key in its own app and give it to the class
  key-app-undo               take that app out of the class (clients then remove it)
  key-on           < value   require the key on splunktcp, but only once every sender has the key app; watch; undo if one drops
  key-off                    stop requiring it
Sign-in: SPLUNK_URL, SPLUNK_USERNAME, SPLUNK_PASSWORD from the environment.
Settings: KIT_CLASS, KIT_APP, KIT_GROUP, KIT_INDEX, KIT_MIN_HOSTS, KIT_DEPLOY_DIR, KIT_WRITE (prefix for file writes),
KIT_KEY_ELSEWHERE (senders that hold the key without the app, comma separated).
"""
import base64
import json
import re
import shlex
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from os import getenv as E

URL = E("SPLUNK_URL", "https://localhost:8089")
CLASS, APP = E("KIT_CLASS", "technistore"), E("KIT_APP", "technistore_9997_key")
GROUP, INDEX = E("KIT_GROUP", "homeWWW"), E("KIT_INDEX", "technistore")
MIN = int(E("KIT_MIN_HOSTS", "2"))
DIR = E("KIT_DEPLOY_DIR", "/opt/splunk/etc/deployment-apps")
WRITE = shlex.split(E("KIT_WRITE", "sudo -n -u splunk"))
TOK = "/servicesNS/nobody/search/data/inputs/tcp/splunktcptoken"
CTX = ssl._create_unverified_context()


def call(path, data=None, method=None):
    auth = base64.b64encode(f"{E('SPLUNK_USERNAME', 'admin')}:{E('SPLUNK_PASSWORD', '')}".encode()).decode()
    body = urllib.parse.urlencode(data).encode() if data is not None else None
    sep = "&" if "?" in path else "?"
    r = urllib.request.Request(URL + path + sep + "output_mode=json", data=body, method=method,
                               headers={"Authorization": "Basic " + auth})
    try:
        with urllib.request.urlopen(r, context=CTX, timeout=120) as f:
            return f.status, f.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, ""   # the body can echo what was sent


def need(code, what, ok=(200, 201)):
    print(f"{what}: HTTP {code}", flush=True)
    if code not in ok:
        sys.exit(f"stopped: {what} failed")


def secret(minimum=16):
    v = sys.stdin.readline().strip()
    if len(v) < minimum or not re.fullmatch(r"[\x21-\x7e]+", v):
        sys.exit(f"no usable value on standard input (needs {minimum}+ printable characters, no spaces)")
    return v


def hosts(seconds):
    _, t = call("/services/search/v2/jobs/export", {
        "search": f"search index={INDEX} _index_earliest=-{seconds}s | stats count by host", "earliest_time": "-1d"})
    out = {}
    for line in t.splitlines():
        r = json.loads(line).get("result") if line.startswith("{") else None
        if r:
            out[r["host"]] = int(r["count"])
    return out


def tokens():
    c, t = call(TOK)
    if c != 200:
        sys.exit(f"stopped: could not read the sender keys (HTTP {c})")
    return [e["name"] for e in json.loads(t)["entry"]]


def status():
    c, t = call("/services/configs/conf-server/deployment")
    print("[deployment] password set:", c == 200 and bool(json.loads(t)["entry"][0]["content"].get("pass4SymmKey")))
    print("sender keys required:", tokens() or "none")
    print("sent in the last 10 min:", hosts(600))
    c, t = call("/services/deployment/server/clients?count=0")
    for e in json.loads(t)["entry"] if c == 200 else []:
        k = e["content"]
        print("client:", k.get("clientName"), k.get("hostname"), "key app:", clients().get(k.get("hostname")), "last check-in",
              int(time.time() - float(k.get("lastPhoneHomeTime", 0))), "s ago")


def clients():
    """host -> does the deployment server say this client installed the key app"""
    c, t = call("/services/deployment/server/clients?count=0")
    if c != 200:
        sys.exit(f"stopped: could not read the deployment clients (HTTP {c})")
    out = {}
    for e in json.loads(t)["entry"]:
        k = e["content"]
        a = (k.get("applications") or {}).get(APP) or {}
        fresh = time.time() - float(k.get("lastPhoneHomeTime", 0)) < 900
        out[k.get("hostname")] = fresh and a.get("action") == "Install" and a.get("result") == "Ok"
    return out


def reload_ds():
    need(call("/services/deployment/server/config/_reload", {})[0], "deployment server reload")


def deploy_password():
    v = secret()
    c, _ = call("/servicesNS/nobody/system/configs/conf-server/deployment", {"pass4SymmKey": v})
    if c == 404:   # a server that never had the section
        c, _ = call("/servicesNS/nobody/system/configs/conf-server", {"name": "deployment", "pass4SymmKey": v})
    need(c, "set [deployment] password")
    reload_ds()


def key_app():
    v = secret()
    files = {
        "default/app.conf": f"[install]\nstate = enabled\n\n[ui]\nis_visible = false\n\n[launcher]\nversion = 1.0.0\n"
                            f"description = Sender key for {GROUP}\n\n[package]\nid = {APP}\n",
        "default/outputs.conf": f"[tcpout:{GROUP}]\ntoken = {v}\n",
    }
    for f, body in files.items():
        script = 'umask 077; mkdir -p "$(dirname "$1")" && cat > "$1"'
        p = subprocess.run(WRITE + ["sh", "-c", script, "_", f"{DIR}/{APP}/{f}"], input=body, text=True)
        if p.returncode:
            sys.exit("stopped: could not write " + f)
    print("app written:", f"{DIR}/{APP}", flush=True)
    st = f"serverClass:{CLASS}:app:{APP}"
    c, _ = call("/servicesNS/nobody/system/configs/conf-serverclass/" + urllib.parse.quote(st, safe=""))
    if c == 404:
        need(call("/servicesNS/nobody/system/configs/conf-serverclass",
                  {"name": st, "restartSplunkd": "true", "stateOnClient": "enabled"})[0], "add app to class " + CLASS)
    reload_ds()


def key_app_undo():
    st = urllib.parse.quote(f"serverClass:{CLASS}:app:{APP}", safe="")
    need(call("/servicesNS/nobody/system/configs/conf-serverclass/" + st, method="DELETE")[0], "take app out of class " + CLASS)
    reload_ds()


def key_off():
    need(call(f"{TOK}/{APP}", method="DELETE")[0], "key no longer required")


def key_on():
    v = secret()
    if tokens():
        sys.exit("stopped: a sender key is already required")
    before = hosts(600)
    print("sending before:", before, flush=True)
    if len(before) < MIN:
        sys.exit(f"stopped: fewer than {MIN} hosts are sending, so a drop could not be seen")
    have = clients()
    without = sorted(h for h in before if not have.get(h))
    print("senders with the key app:", sorted(h for h in before if have.get(h)), "without:", without or "none", flush=True)
    if without and E("KIT_KEY_ELSEWHERE", "") != ",".join(without):
        sys.exit("stopped: these senders would be refused and lose events. If they hold the key another way, set "
                 f"KIT_KEY_ELSEWHERE={','.join(without)}")
    need(call(TOK, {"name": APP, "token": v})[0], "key required")
    time.sleep(30)
    for n in range(3):
        time.sleep(100)
        now = hosts(90)
        missing = sorted(set(before) - set(now))
        print(f"check {n + 1}: {now}" + (f" MISSING {missing}" if missing else ""), flush=True)
        if missing:
            key_off()
            sys.exit("undone: a sender stopped, so the key is not required any more")
    print("kept: every sender still arrives")


CMDS = {"status": status, "deploy-password": deploy_password, "key-app": key_app,
        "key-app-undo": key_app_undo, "key-on": key_on, "key-off": key_off}
if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in CMDS:
        sys.exit(__doc__)
    CMDS[sys.argv[1]]()
