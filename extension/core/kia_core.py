#!/usr/bin/env python3
"""Kia browser VPN - local helper (Python 3.8+, standard library only).

A browser extension cannot speak vless/vmess/trojan, it can only point the browser at an HTTP/SOCKS proxy. This helper:
  * takes a subscription link from the extension, downloads it and converts every server to a sing-box outbound
  * runs sing-box with ONE local SOCKS/HTTP port (127.0.0.1:10818) - nothing else on the computer is touched (no TUN, no system proxy)
  * is controlled by the extension through a tiny API on 127.0.0.1:17890 (only the extension may call it)

Run:  python kia_core.py            (start the helper; keep the window open)
      python kia_core.py --setup    (download sing-box next to this file, once)
"""
import base64, json, os, re, socket, subprocess, sys, threading, time, urllib.parse, urllib.request, zipfile, io
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API_PORT = 17890
PROXY_PORT = 10818
DIR = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(DIR, "data")
STATE = os.path.join(DATA, "state.json")
EXE = os.path.join(DIR, "sing-box.exe" if os.name == "nt" else "sing-box")
CREATE_NO_WINDOW = 0x08000000 if os.name == "nt" else 0

LOCK = threading.RLock()
PROC = {"p": None, "server": None, "log": []}


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


# ------------------------------------------------------------------ state
def load_state():
    """{"subs": [{"id", "name", "url", "servers": [{"name", "outbound"}]}]}. The first version kept one list: it becomes one subscription."""
    try:
        with open(STATE, encoding="utf-8") as f:
            s = json.load(f)
    except Exception:  # noqa: BLE001
        s = {}
    if "subs" not in s:
        old = s.get("servers") or []
        s = {"subs": [{"id": "s0", "name": "Kia", "url": s.get("sub_url", ""), "servers": old}] if old else []}
    return s


def flat(st):
    """Every server of every subscription, in list order: [(subscription, server)]."""
    return [(sub, sv) for sub in st["subs"] for sv in sub["servers"]]


def new_id(st):
    used = {x["id"] for x in st["subs"]}
    n = 1
    while "s%d" % n in used:
        n += 1
    return "s%d" % n


def sub_name(text, given, st):
    if given:
        return given[:60]
    first = text.strip().splitlines()[0] if text.strip() else ""
    if "#" in first and first.startswith("ssconf://"):
        return urllib.parse.unquote(first.split("#", 1)[1])[:60] or "Outline"
    m = re.match(r"https?://([^/:?#]+)", first)
    if m:
        return m.group(1)
    return "Subscription %d" % (len(st["subs"]) + 1)


def save_state(s):
    os.makedirs(DATA, exist_ok=True)
    with open(STATE, "w", encoding="utf-8") as f:
        json.dump(s, f, ensure_ascii=False)


# ------------------------------------------------------------------ subscription -> sing-box outbounds
def resolve(name, cache):
    if re.fullmatch(r"\d{1,3}(\.\d{1,3}){3}", name):
        return name
    try:
        cache[name] = socket.gethostbyname(name)
    except OSError:
        pass
    return cache.get(name, "")


def xray_links(items):
    """A subscription that is a JSON list of full Xray configs (v2rayN style) -> share links. One server per config: its first proxy
    outbound, named by the config's "remarks". Things sing-box cannot run (shadowsocks over a transport, post-quantum vless
    encryption, the usage-info entry that points at 127.0.0.1) are left out."""
    q = urllib.parse.quote
    out = []
    for cfg in items if isinstance(items, list) else [items]:
        try:
            ob = next((o for o in cfg.get("outbounds", []) if o.get("protocol") in ("vless", "trojan", "shadowsocks")), None)
            if not ob:
                continue
            st = ob.get("streamSettings") or {}
            net, sec = st.get("network") or "tcp", st.get("security") or "none"
            name = q(str(cfg.get("remarks") or ""))
            se = ob.get("settings") or {}
            if ob["protocol"] == "shadowsocks":
                sv = se["servers"][0]
                if net != "tcp" or sv["address"] in ("127.0.0.1", "localhost"):
                    continue
                cred = base64.urlsafe_b64encode(("%s:%s" % (sv["method"], sv["password"])).encode()).decode().rstrip("=")
                out.append("ss://%s@%s:%s#%s" % (cred, sv["address"], sv["port"], name))
                continue
            if ob["protocol"] == "vless":
                vn = se["vnext"][0]
                user = vn["users"][0]
                if user.get("encryption", "none") != "none":
                    continue
                addr, port, secret = vn["address"], vn["port"], user["id"]
            else:
                sv = se["servers"][0]
                addr, port, secret = sv["address"], sv["port"], q(sv["password"], safe="")
            if addr in ("127.0.0.1", "localhost"):
                continue
            par = {"type": net, "security": sec}
            if ob["protocol"] == "vless" and user.get("flow"):
                par["flow"] = user["flow"]
            tls = st.get("tlsSettings") or st.get("realitySettings") or {}
            if tls.get("serverName"):
                par["sni"] = tls["serverName"]
            if tls.get("fingerprint") and tls["fingerprint"] in ("chrome", "firefox", "safari", "ios", "android", "edge", "360", "qq", "random", "randomized"):
                par["fp"] = tls["fingerprint"]
            if sec == "reality":
                par["pbk"], par["sid"] = tls.get("publicKey", ""), tls.get("shortId", "")
            if net == "httpupgrade":
                h = st.get("httpupgradeSettings") or {}
                par["host"], par["path"] = h.get("host", ""), h.get("path", "/")
            elif net == "ws":
                h = st.get("wsSettings") or {}
                par["path"], par["host"] = h.get("path", "/"), (h.get("headers") or {}).get("Host", "")
            elif net == "grpc":
                par["serviceName"] = (st.get("grpcSettings") or {}).get("serviceName", "")
            elif net != "tcp":
                continue
            qs = "&".join("%s=%s" % (k, q(str(v), safe="")) for k, v in par.items() if v != "")
            out.append("%s://%s@%s:%s?%s#%s" % (ob["protocol"], secret, addr, port, qs, name))
        except (KeyError, IndexError, TypeError, AttributeError):
            continue
    return out


def fetch_links(url):
    req = urllib.request.Request(url, headers={"User-Agent": "sing-box"})
    with urllib.request.urlopen(req, timeout=25) as r:
        out = r.read().decode("utf-8", "replace").strip()
    if out[:1] in ("[", "{"):
        try:
            links = xray_links(json.loads(out))
        except ValueError:
            links = []
        if links:
            return links
    if "://" not in out:
        out = base64.b64decode(out + "=" * (-len(out) % 4)).decode("utf-8", "replace")
    return [l.strip() for l in out.splitlines() if "://" in l]


def ssconf_link(key):
    """Outline dynamic key (ssconf://host/path#name) -> an ss:// link. The key is a web address that returns the real access key."""
    name = key.split("#", 1)[1] if "#" in key else ""
    url = "https://" + key.split("://", 1)[1].split("#", 1)[0]
    req = urllib.request.Request(url, headers={"User-Agent": "sing-box"})
    with urllib.request.urlopen(req, timeout=25) as r:
        body = r.read().decode("utf-8", "replace").strip()
    if body.startswith("ss://"):
        return body.splitlines()[0].strip()
    j = json.loads(body)
    cred = base64.urlsafe_b64encode(("%s:%s" % (j["method"], j["password"])).encode()).decode().rstrip("=")
    return "ss://%s@%s:%s#%s" % (cred, j["server"], j["server_port"], name)


def links_from_input(text):
    """What the user pasted -> share links. Accepts a subscription address, ssconf:// keys and share links, one or several lines."""
    out = []
    for line in [l.strip() for l in text.splitlines() if "://" in l]:
        if line.startswith("ssconf://"):
            out.append(ssconf_link(line))
        elif re.match(r"https?://", line):
            out += fetch_links(line)
        else:
            out.append(line)
    return out


def split_early_data(path):
    """'/p?ed=2560' -> ('/p', 2560). Xray reads ed= as the early-data size and never sends it in the URL;
    sending it literally makes CDN-fronted servers answer 404 and the connection never carries data."""
    path = path or "/"
    m = re.search(r"[?&]ed=(\d+)", path)
    if not m:
        return path, 0
    clean = re.sub(r"[?&]ed=\d+", "", path, count=1)
    if "?" not in clean and "&" in clean:
        clean = clean.replace("&", "?", 1)
    return (clean or "/"), int(m.group(1))


def transport(net, path, host):
    if net == "ws":
        p, ed = split_early_data(path)
        t = {"type": "ws", "path": p, "headers": {"Host": host} if host else {}}
        if ed > 0:
            t["max_early_data"] = ed
            t["early_data_header_name"] = "Sec-WebSocket-Protocol"
        return t
    if net == "grpc":
        return {"type": "grpc", "service_name": path or ""}
    if net == "httpupgrade":
        return {"type": "httpupgrade", "path": split_early_data(path)[0], "host": host or ""}
    return None


def conv(link):
    """One share link -> (sing-box outbound without tag, display name) or None when the type is not supported."""
    scheme, rest = link.split("://", 1)
    name = urllib.parse.unquote(rest.split("#", 1)[1]) if "#" in rest else ""
    if scheme == "vmess":
        b = rest.split("#")[0]
        j = json.loads(base64.b64decode(b + "=" * (-len(b) % 4)))
        o = {"type": "vmess", "server": j["add"], "server_port": int(j["port"]), "uuid": j["id"], "security": j.get("scy") or "auto",
             "alter_id": int(j.get("aid") or 0)}
        if j.get("tls") in ("tls", "1", True):
            o["tls"] = {"enabled": True, "server_name": j.get("sni") or j.get("host") or j["add"], "insecure": True}
        t = transport(j.get("net"), j.get("path"), j.get("host"))
        if t:
            o["transport"] = t
        return o, j.get("ps") or name
    u = urllib.parse.urlsplit(link)
    q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
    server = u.netloc.split("@")[-1].rsplit(":", 1)[0]
    if scheme == "ss":
        # ss://base64(method:password)@host:port  or  ss://base64(method:password@host:port)
        body = rest.split("#")[0].split("?")[0]
        if "@" not in body:
            body = base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)).decode()
            cred, hostport = body.rsplit("@", 1)
        else:
            cred_b, hostport = body.rsplit("@", 1)
            try:
                cred = base64.urlsafe_b64decode(cred_b + "=" * (-len(cred_b) % 4)).decode()
            except Exception:  # noqa: BLE001
                cred = urllib.parse.unquote(cred_b)
        method, password = cred.split(":", 1)
        host, port = hostport.rsplit(":", 1)
        return {"type": "shadowsocks", "server": host, "server_port": int(port), "method": method, "password": password}, name
    if scheme == "vless":
        o = {"type": "vless", "server": server, "server_port": u.port, "uuid": u.username}
        if q.get("flow"):
            o["flow"] = q["flow"]
    elif scheme == "trojan":
        o = {"type": "trojan", "server": server, "server_port": u.port, "password": urllib.parse.unquote(u.username)}
    else:
        return None
    if q.get("security") in ("tls", "reality") or scheme == "trojan":
        o["tls"] = {"enabled": True, "server_name": q.get("sni") or q.get("host") or server, "insecure": True}
        if q.get("security") == "reality":
            o["tls"]["reality"] = {"enabled": True, "public_key": q.get("pbk", ""), "short_id": q.get("sid", "")}
            o["tls"]["utls"] = {"enabled": True, "fingerprint": q.get("fp") or "chrome"}
        elif q.get("fp"):  # a CDN in front of the server often only accepts a browser-like TLS hello
            o["tls"]["utls"] = {"enabled": True, "fingerprint": q["fp"]}
    t = transport(q.get("type"), urllib.parse.unquote(q.get("serviceName") or q.get("path", "")), q.get("host"))
    if t:
        o["transport"] = t
    return o, name


def build_servers(src):
    """Share links (or a subscription address to download) -> [{name, outbound}] with servers already resolved to IPs."""
    cache, servers = {}, []
    for link in (fetch_links(src) if isinstance(src, str) else src):
        try:
            r = conv(link)
        except Exception:  # noqa: BLE001
            continue
        if not r:
            continue
        o, name = r
        if o["type"] == "vless" and o.get("flow") and not o.get("tls"):
            continue  # xtls-vision without TLS can never handshake
        dom = o["server"]
        ip = resolve(dom, cache)
        if not ip:
            continue
        o["server"] = ip
        if o.get("tls") and not o["tls"].get("server_name"):
            o["tls"]["server_name"] = dom
        tr = o.get("transport") or {}
        if tr.get("type") == "ws" and not tr.get("headers"):
            tr["headers"] = {"Host": dom}
        servers.append({"name": name or dom, "outbound": o})
    if not servers:
        raise RuntimeError("no usable server was found in what you pasted")
    for i, s in enumerate(servers, 1):
        s["outbound"]["tag"] = "s%d" % i
    return servers


def build_config(servers, pick=None):
    outs = [dict(s["outbound"]) for s in servers]
    tags = [o["tag"] for o in outs]
    final = "auto"
    group = {"type": "urltest", "tag": "auto", "outbounds": tags, "url": "https://www.gstatic.com/generate_204", "interval": "1m", "tolerance": 30}
    if pick is not None and 0 <= pick < len(tags):
        final = tags[pick]
    return {
        "log": {"level": "warn"},
        "inbounds": [{"type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": PROXY_PORT}],
        "outbounds": outs + [group, {"type": "direct", "tag": "direct"}],
        "route": {"final": final},
    }


# ------------------------------------------------------------------ sing-box process
def stop_core():
    with LOCK:
        p = PROC["p"]
        PROC["p"], PROC["server"] = None, None
    if p and p.poll() is None:
        p.terminate()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()


def _free_port(timeout=8.0):
    """Kill a sing-box left over from an earlier helper run (it would still own the port) and wait until the port is really free."""
    if os.name == "nt":
        subprocess.run(["taskkill", "/F", "/T", "/IM", os.path.basename(EXE)], capture_output=True, creationflags=CREATE_NO_WINDOW)
    end = time.time() + timeout
    while time.time() < end:
        with socket.socket() as s:
            s.settimeout(0.3)
            if s.connect_ex(("127.0.0.1", PROXY_PORT)) != 0:
                return
        time.sleep(0.3)


def start_core(pick=None):
    if not os.path.isfile(EXE):
        raise RuntimeError("sing-box is not installed next to the helper - run:  python kia_core.py --setup")
    st = load_state()
    items = flat(st)
    if not items:
        raise RuntimeError("add a subscription first")
    servers = []
    for i, (_, sv) in enumerate(items, 1):
        o = dict(sv["outbound"])
        o["tag"] = "s%d" % i
        servers.append({"name": sv["name"], "outbound": o})
    stop_core()
    _free_port()
    os.makedirs(DATA, exist_ok=True)
    cfg = os.path.join(DATA, "config.json")
    with open(cfg, "w", encoding="utf-8") as f:
        json.dump(build_config(servers, pick), f)
    chk = subprocess.run([EXE, "check", "-c", cfg], capture_output=True, text=True, creationflags=CREATE_NO_WINDOW)
    if chk.returncode != 0:
        raise RuntimeError("config rejected by sing-box: " + (chk.stderr or chk.stdout).strip()[-300:])
    p = subprocess.Popen([EXE, "run", "-c", cfg], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, creationflags=CREATE_NO_WINDOW)
    PROC["log"] = []

    def pump():
        for line in iter(p.stdout.readline, b""):
            PROC["log"] = (PROC["log"] + [line.decode("utf-8", "replace").rstrip()])[-30:]

    threading.Thread(target=pump, daemon=True).start()
    for _ in range(20):  # wait until the local port answers (or sing-box dies)
        time.sleep(0.3)
        if p.poll() is not None:
            raise RuntimeError("sing-box stopped: " + " | ".join(PROC["log"][-3:]))
        with socket.socket() as s:
            s.settimeout(0.3)
            if s.connect_ex(("127.0.0.1", PROXY_PORT)) == 0:
                break
    else:
        stop_core()
        raise RuntimeError("sing-box did not open the local port")
    with LOCK:
        PROC["p"], PROC["server"] = p, pick
    log("connected", "auto" if pick is None else "server %d" % (pick + 1))


def tcp_ms(o, timeout=3.0):
    """Time (ms) to open a TCP connection to one outbound; None when it does not answer."""
    t0 = time.time()
    try:
        with socket.create_connection((o["server"], int(o["server_port"])), timeout=timeout):
            return int((time.time() - t0) * 1000)
    except (OSError, KeyError, ValueError):
        return None


def ping_servers(servers, timeout=3.0):
    """TCP ping of every server at the same time, in the given order."""
    out = [None] * len(servers)

    def one(i, o):
        out[i] = tcp_ms(o, timeout)

    ts = [threading.Thread(target=one, args=(i, sv["outbound"]), daemon=True) for i, sv in enumerate(servers)]
    for t in ts:
        t.start()
    for t in ts:
        t.join(timeout + 1)
    return out


def ping_all(timeout=3.0):
    """Ping of every saved server, in list order."""
    return ping_servers([sv for _, sv in flat(load_state())], timeout)


def rank_servers(servers, timeout=3.0):
    """Fastest first, servers that do not answer last (their order is kept). Returns (new list, their pings)."""
    pings = ping_servers(servers, timeout)
    order = sorted(range(len(servers)), key=lambda i: (pings[i] is None, pings[i] if pings[i] is not None else 0, i))
    return [servers[i] for i in order], [pings[i] for i in order]


def running():
    p = PROC["p"]
    return bool(p and p.poll() is None)


def status():
    st = load_state()
    items = flat(st)
    subs = [{"id": x["id"], "name": x["name"], "count": len(x["servers"]), "refreshable": bool(x.get("url"))} for x in st["subs"]]
    servers = [{"name": sv["name"], "sub": sub["id"], "subName": sub["name"], "i": sub["servers"].index(sv)} for sub, sv in items]
    return {"ok": True, "core_installed": os.path.isfile(EXE), "exe_path": EXE, "version": 5, "running": running(), "server": PROC["server"] if running() else None,
            "has_subscription": bool(items), "refreshable": any(x["refreshable"] for x in subs), "subs": subs, "servers": servers,
            "proxy": {"host": "127.0.0.1", "port": PROXY_PORT}, "log": PROC["log"][-3:]}


# ------------------------------------------------------------------ API (only the extension may call it)
def origin_ok(h, preflight=False):
    """Who may call the API. A web page cannot send the custom header X-Kia-Client cross-origin (that needs a preflight, which is only
    approved for extension origins), so the header is the proof that the caller is our extension. A browser may omit Origin on
    extension requests, so a missing Origin is accepted - a present Origin must be an extension."""
    host = (h.headers.get("Host") or "").split(":")[0]
    if host not in ("127.0.0.1", "localhost"):  # DNS-rebinding guard
        return False
    o = h.headers.get("Origin") or ""
    if o and not (o.startswith("chrome-extension://") or o.startswith("moz-extension://")):
        return False
    if preflight:
        return bool(o)
    return h.headers.get("X-Kia-Client") == "1"


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        o = self.headers.get("Origin") or ""
        if o and origin_ok(self, preflight=True):
            self.send_header("Access-Control-Allow-Origin", o)
            self.send_header("Access-Control-Allow-Headers", "content-type, x-kia-client")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Vary", "Origin")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_OPTIONS(self):
        ok = origin_ok(self, preflight=True)
        self._send(200 if ok else 403, {"ok": ok})

    def do_GET(self):
        if not origin_ok(self):
            return self._send(403, {"ok": False, "error": "forbidden"})
        if self.path == "/status":
            return self._send(200, status())
        self._send(404, {"ok": False})

    def do_POST(self):
        if not origin_ok(self):
            return self._send(403, {"ok": False, "error": "forbidden"})
        try:
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n) or b"{}")
            if self.path == "/subscription":
                text = str(body.get("url") or "").strip()
                if "://" not in text:
                    raise ValueError("paste a subscription link, an ssconf:// key or share links (ss://, vless://, vmess://, trojan://)")
                lines = [l for l in text.splitlines() if l.strip()]
                keep_url = len(lines) == 1 and bool(re.match(r"(https?|ssconf)://", lines[0].strip()))
                servers, _ = rank_servers(build_servers(links_from_input(text)))
                st = load_state()
                name = sub_name(text, str(body.get("name") or "").strip(), st)
                same = [x for x in st["subs"] if keep_url and x.get("url") == lines[0].strip()]
                if same:  # the same link again: update that list instead of adding a second copy
                    same[0]["servers"], same[0]["name"] = servers, name
                else:
                    st["subs"].append({"id": new_id(st), "name": name, "url": lines[0].strip() if keep_url else "", "servers": servers})
                save_state(st)
                log("saved:", name, len(servers), "servers")
            elif self.path == "/refresh":
                st = load_state()
                todo = [x for x in st["subs"] if x.get("url") and (not body.get("id") or x["id"] == body["id"])]
                if not todo:
                    raise ValueError("this list was added from links, not a subscription, so there is nothing to refresh")
                errors = []
                for x in todo:
                    try:
                        x["servers"], _ = rank_servers(build_servers(links_from_input(x["url"])))
                    except Exception as e:  # noqa: BLE001
                        errors.append("%s: %s" % (x["name"], str(e)[:120]))
                save_state(st)
                if errors:
                    raise RuntimeError(" | ".join(errors))
            elif self.path == "/remove":
                st = load_state()
                st["subs"] = [x for x in st["subs"] if body.get("id") and x["id"] != body["id"]]
                save_state(st)
                if not st["subs"] or running():
                    stop_core()
            elif self.path == "/server_remove":
                st = load_state()
                for x in st["subs"]:
                    if x["id"] == body.get("sub") and 0 <= int(body.get("i", -1)) < len(x["servers"]):
                        del x["servers"][int(body["i"])]
                st["subs"] = [x for x in st["subs"] if x["servers"]]
                save_state(st)
                if running():  # server numbers changed
                    stop_core()
            elif self.path == "/ping":
                if not running():  # server numbers must not change under a running connection
                    st = load_state()
                    for x in st["subs"]:
                        x["servers"], _ = rank_servers(x["servers"])
                    save_state(st)
                return self._send(200, dict(status(), ping=ping_all()))
            elif self.path == "/connect":
                pick = body.get("server")
                if pick is not None:
                    items = flat(load_state())
                    if 0 <= int(pick) < len(items) and tcp_ms(items[int(pick)][1]["outbound"]) is None:
                        raise RuntimeError("this server does not answer - pick another one or use Auto")
                start_core(int(pick) if pick is not None else None)
            elif self.path == "/disconnect":
                stop_core()
            else:
                return self._send(404, {"ok": False})
            self._send(200, status())
        except Exception as e:  # noqa: BLE001
            self._send(200, dict(status(), ok=False, error=str(e)[:300]))


# ------------------------------------------------------------------ one-time setup: fetch sing-box from the official release
def setup():
    api = "https://api.github.com/repos/SagerNet/sing-box/releases/latest"
    with urllib.request.urlopen(urllib.request.Request(api, headers={"User-Agent": "kia-core"}), timeout=30) as r:
        rel = json.load(r)
    arch = "amd64"
    want = ("windows-%s.zip" % arch) if os.name == "nt" else ("linux-%s.tar.gz" % arch)
    asset = next((a for a in rel["assets"] if a["name"].endswith(want) and "legacy" not in a["name"]), None)
    if not asset:
        raise SystemExit("no matching sing-box build in release " + rel.get("tag_name", "?"))
    print("downloading", asset["name"], "(%.1f MB)" % (asset["size"] / 1e6))
    with urllib.request.urlopen(asset["browser_download_url"], timeout=300) as r:
        data = r.read()
    if os.name == "nt":
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            member = next(n for n in z.namelist() if n.endswith("sing-box.exe"))
            with open(EXE, "wb") as f:
                f.write(z.read(member))
    else:
        import tarfile
        with tarfile.open(fileobj=io.BytesIO(data)) as t:
            m = next(x for x in t.getmembers() if x.name.endswith("/sing-box"))
            with open(EXE, "wb") as f:
                f.write(t.extractfile(m).read())
        os.chmod(EXE, 0o755)
    print("done:", EXE)


STARTUP_NAME = "kia-vpn-helper.vbs"


def startup_dir():
    return os.path.join(os.environ.get("APPDATA", ""), "Microsoft", "Windows", "Start Menu", "Programs", "Startup")


def install(dest=None):
    """One step: get sing-box if missing, start the helper with Windows (hidden window), start it now."""
    if not os.path.isfile(EXE):
        setup()
    dest = dest or startup_dir()
    pyw = os.path.join(os.path.dirname(sys.executable), "pythonw.exe")
    if not os.path.isfile(pyw):
        pyw = sys.executable
    os.makedirs(dest, exist_ok=True)
    vbs = os.path.join(dest, STARTUP_NAME)
    with open(vbs, "w", encoding="utf-8", newline="") as f:
        f.write('CreateObject("WScript.Shell").Run """%s"" ""%s""", 0, False' % (pyw, os.path.join(DIR, 'kia_core.py')) + chr(13) + chr(10))
    return vbs


def uninstall(dest=None):
    vbs = os.path.join(dest or startup_dir(), STARTUP_NAME)
    if os.path.isfile(vbs):
        os.remove(vbs)
    return vbs


def main():
    if "--setup" in sys.argv:
        return setup()
    if "--install" in sys.argv:
        print("startup entry:", install())
        if os.name == "nt":
            subprocess.Popen(["wscript", os.path.join(startup_dir(), STARTUP_NAME)])
        print("helper installed and running (hidden). It starts by itself with Windows.")
        return
    if "--uninstall" in sys.argv:
        print("removed:", uninstall())
        return
    try:
        srv = ThreadingHTTPServer(("127.0.0.1", API_PORT), H)
    except OSError:
        raise SystemExit("port %d is busy - is the helper already running?" % API_PORT)
    log("Kia helper ready on 127.0.0.1:%d - keep this window open" % API_PORT)
    if not os.path.isfile(EXE):
        log("sing-box is missing: stop and run  python kia_core.py --setup")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop_core()


if __name__ == "__main__":
    main()
