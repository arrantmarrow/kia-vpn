"""A subscription made of Xray JSON configs (v2rayN style) is read: vless over httpupgrade/grpc+reality, junk entries skipped."""
import json, os, sys
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "core"))
import kia_core as k

def vless(addr, st, enc="none"):
    return {"remarks": "DE [x]", "outbounds": [{"tag": "proxy", "protocol": "vless", "settings": {"vnext": [{"address": addr, "port": 443, "users": [{"id": "22222222-2222-2222-2222-222222222222", "encryption": enc}]}]}, "streamSettings": st}, {"protocol": "freedom"}]}

info = {"remarks": "31 GB / 150 GB", "outbounds": [{"protocol": "shadowsocks", "settings": {"servers": [{"address": "127.0.0.1", "port": 80, "method": "aes-128-gcm", "password": "p"}]}, "streamSettings": {"network": "tcp"}}]}
cdn = vless("1.2.3.4", {"network": "httpupgrade", "security": "tls", "tlsSettings": {"fingerprint": "unsafe", "serverName": "a.example"}, "httpupgradeSettings": {"host": "h.example", "path": "/p?ed=2560", "headers": {"Cookie": "x"}}})
rea = vless("5.6.7.8", {"network": "grpc", "security": "reality", "realitySettings": {"serverName": "r.example", "publicKey": "PUB", "shortId": "ab", "fingerprint": "chrome"}, "grpcSettings": {"serviceName": "svc"}})
pq = vless("9.9.9.9", {"network": "tcp"}, enc="mlkem768x25519plus.native.0rtt.xyz")
ssws = {"remarks": "s", "outbounds": [{"protocol": "shadowsocks", "settings": {"servers": [{"address": "1.1.1.1", "port": 80, "method": "aes-128-gcm", "password": "p"}]}, "streamSettings": {"network": "httpupgrade"}}]}

links = k.xray_links([info, cdn, rea, pq, ssws])
assert len(links) == 2, links
servers = k.build_servers(links)
a, b = servers[0]["outbound"], servers[1]["outbound"]
assert servers[0]["name"] == "DE [x]"
assert a["type"] == "vless" and a["server"] == "1.2.3.4" and a["tls"]["server_name"] == "a.example" and "utls" not in a["tls"], a
assert a["transport"] == {"type": "httpupgrade", "path": "/p", "host": "h.example"}, a["transport"]
assert b["tls"]["reality"] == {"enabled": True, "public_key": "PUB", "short_id": "ab"} and b["transport"] == {"type": "grpc", "service_name": "svc"}, b
# xray treats ?ed=N as the early-data size: it must not reach the server inside the path
import kia_core as kc
assert kc.split_early_data("/p?ed=2560") == ("/p", 2560)
assert kc.split_early_data("/p?x=1&ed=2048") == ("/p?x=1", 2048)
assert kc.split_early_data("/p?ed=2048&x=1") == ("/p?x=1", 2048)
assert kc.split_early_data("/p") == ("/p", 0) and kc.split_early_data(None) == ("/", 0)
assert kc.transport("ws", "/w?ed=2048", "h.example") == {"type": "ws", "path": "/w", "headers": {"Host": "h.example"}, "max_early_data": 2048, "early_data_header_name": "Sec-WebSocket-Protocol"}
assert kc.transport("ws", "/w", "h.example") == {"type": "ws", "path": "/w", "headers": {"Host": "h.example"}}
print("xray_test OK")
