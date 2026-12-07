"""Several named subscriptions: add, same link twice, delete one server, ping, remove one subscription."""
import base64, json, os, socket, sys, tempfile, threading, urllib.request
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "core"))
import kia_core as k
from http.server import ThreadingHTTPServer

tmp = tempfile.mkdtemp()
k.DATA = tmp
k.STATE = os.path.join(tmp, "state.json")

# a listening port so one server answers the ping, a closed one does not
live = socket.socket(); live.bind(("127.0.0.1", 0)); live.listen(128)
port = live.getsockname()[1]
cred = base64.urlsafe_b64encode(b"aes-128-gcm:pw").decode()
A = "ss://%s@127.0.0.1:%d#A" % (cred, port)
B = "ss://%s@127.0.0.1:1#B" % (cred,)
C = "ss://%s@127.0.0.1:%d#C" % (cred, port)

srv = ThreadingHTTPServer(("127.0.0.1", 0), k.H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
base = "http://127.0.0.1:%d" % srv.server_address[1]

def call(path, body=None):
    req = urllib.request.Request(base + path, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"X-Kia-Client": "1", "Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req))

r = call("/subscription", {"url": A + "\n" + B, "name": "Work"})
assert r["ok"] and [x["name"] for x in r["subs"]] == ["Work"] and len(r["servers"]) == 2, r
r = call("/subscription", {"url": C, "name": "Home"})   # adding another one keeps the first
assert [x["name"] for x in r["subs"]] == ["Work", "Home"] and len(r["servers"]) == 3, r
assert [(x["subName"], x["name"]) for x in r["servers"]] == [("Work", "A"), ("Work", "B"), ("Home", "C")]

p = call("/ping", {})["ping"]
assert p[0] is not None and p[1] is None and p[2] is not None, p

r = call("/server_remove", {"sub": r["subs"][0]["id"], "i": 1})   # delete server B
assert [x["name"] for x in r["servers"]] == ["A", "C"], r
r = call("/refresh", {"id": r["subs"][0]["id"]})   # a list made of pasted links has nothing to refresh
assert not r["ok"], r
r = call("/remove", {"id": r["subs"][0]["id"]})
assert [x["name"] for x in r["subs"]] == ["Home"], r

# the first version's single list is read as one subscription
json.dump({"sub_url": "https://x.example/s", "servers": [{"name": "Old", "outbound": {"type": "direct", "tag": "s1", "server": "1.1.1.1", "server_port": 1}}]}, open(k.STATE, "w"))
st = k.load_state()
assert st["subs"][0]["url"] == "https://x.example/s" and st["subs"][0]["servers"][0]["name"] == "Old", st
print("subs_test OK")
