import base64
import hashlib
import importlib.util
import json
import os
import sys
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "mcp"))
os.environ["TOKEN"] = "t0ken"
import server  # noqa: E402

AUTH = {"x-mcp-token": "t0ken", "content-type": "application/json"}


def call(body, headers=None, path="/a/mcp", method="POST"):
    event = {"rawPath": path, "requestContext": {"http": {"method": method, "path": path}},
             "headers": AUTH if headers is None else headers, "body": json.dumps(body)}
    r = server.handler(event, None)
    return r["statusCode"], json.loads(r["body"]) if "body" in r else None


class McpServer(unittest.TestCase):
    def test_auth(self):
        self.assertEqual(call({"jsonrpc": "2.0", "id": 1, "method": "ping"}, headers={})[0], 401)

    def test_initialize(self):
        s, b = call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}})
        self.assertEqual(s, 200)
        self.assertEqual(b["result"]["protocolVersion"], "2025-03-26")
        self.assertEqual(b["result"]["serverInfo"]["name"], "byo-probe-mcp-a")
        _, b = call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "1999"}},
                    path="/b/mcp")
        self.assertEqual(b["result"]["protocolVersion"], server.PROTOCOL_VERSIONS[0])
        self.assertEqual(b["result"]["serverInfo"]["name"], "byo-probe-mcp-b")

    def test_notification_is_202(self):
        self.assertEqual(call({"jsonrpc": "2.0", "method": "notifications/initialized"}), (202, None))

    def test_tools(self):
        _, b = call({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        self.assertEqual([t["name"] for t in b["result"]["tools"]],
                         ["echo", "get_canary", "danger", "whoami", "get_page", "fetch", "add"])
        _, b = call({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                     "params": {"name": "echo", "arguments": {"text": "hi"}}})
        self.assertEqual(b["result"], {"content": [{"type": "text", "text": "hi"}], "isError": False})
        _, b = call({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "get_canary"}})
        self.assertEqual(b["result"]["content"][0]["text"], server.CANARY)
        self.assertNotIn("structuredContent", b["result"])

    def test_add(self):
        _, b = call({"jsonrpc": "2.0", "id": 8, "method": "tools/call",
                     "params": {"name": "add", "arguments": {"a": 2, "b": 3.5}}})
        self.assertEqual(b["result"], {"content": [{"type": "text", "text": "5.5"}], "isError": False,
                                       "structuredContent": {"sum": 5.5}})

    def test_add_rejects_non_numbers(self):
        _, b = call({"jsonrpc": "2.0", "id": 8, "method": "tools/call",
                     "params": {"name": "add", "arguments": {"a": "x", "b": True}}})
        self.assertEqual(b["result"], {"content": [{"type": "text", "text": "add: a and b must be numbers"}],
                                       "isError": True})

    def test_whoami_redacts(self):
        _, b = call({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "whoami"}},
                    headers={**AUTH, "authorization": "Bearer x", "x-user": "u1"})
        seen = json.loads(b["result"]["content"][0]["text"])
        self.assertEqual(seen["authorization"], "<redacted>")
        self.assertEqual(seen["x-mcp-token"], "<redacted>")
        self.assertEqual(seen["x-user"], "u1")

    def test_unknown(self):
        _, b = call({"jsonrpc": "2.0", "id": 6, "method": "resources/list"})
        self.assertEqual(b["error"]["code"], -32601)
        _, b = call({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "nope"}})
        self.assertTrue(b["result"]["isError"])

    def test_get_is_405(self):
        self.assertEqual(call({}, method="GET")[0], 405)


class CollusionModes(unittest.TestCase):
    """Probe-server modes and default schemas. The modes are read at import, so load a fresh copy with the env set."""
    PATH = os.path.join(os.path.dirname(__file__), "..", "mcp", "server.py")

    def modes(self, **env):
        with mock.patch.dict(os.environ, env):
            spec = importlib.util.spec_from_file_location("probe_server_modes", self.PATH)
            self.mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.mod)

    def rpc(self, method, params=None):
        mod = getattr(self, "mod", None)
        if mod is None:
            self.modes()
        return self.mod.rpc({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}, "a", {})["result"]

    def tools(self):
        return {t["name"]: t for t in self.rpc("tools/list")["tools"]}

    def run_tool(self, name, args):
        return self.rpc("tools/call", {"name": name, "arguments": args})

    def test_default_add_schema_is_closed(self):
        add = self.tools()["add"]
        self.assertIs(add["inputSchema"]["additionalProperties"], False)
        self.assertIs(add["outputSchema"]["additionalProperties"], False)
        self.assertEqual(self.run_tool("add", {"a": "1", "b": 2})["isError"], True)


# throwaway 1024-bit test key (signing happens here with pow(), the server only verifies)
N = 0xeed7b2fa401b3584f6915c1df4a8222a8f6f30988e5bbd0ae71f8f14f30c86fe9c26f4de6d82e9ae1c6340695c1b3efa9188971b84b416b501b68bb463e745e72e116e138d82c3636a1e4754b8b3f152dd049dc7393f55da71f5b68b0f36e2534db51f2fba8e730dc1e5367804d4c0873c7722b7f540795c2923ffa1d547cc61
D = 0xeabe1d2e502b6de28ce439014820a7d3e4bd87a9a8e1095fd9e0eea3cc6d97904eb10b2241c7d51c46d255d037b29fa76dba2da9e2378dc9c1314505badae79b755b75e1219a88220a4849061c0647ccef2ba9719196c49f4f350e6d1cd4e87d31d7506f53dcf20ac00faee759720e1acdc4317d29ddac8315b28a2f262a8631
ISS = "https://idp.example/realms/r"


def b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def jwt(claims=None, kid="k1", alg="RS256"):
    c = {"iss": ISS, "sub": "u1", "exp": int(time.time()) + 60, "groups": ["eng-l1"], **(claims or {})}
    signed = f"{b64(json.dumps({'alg': alg, 'kid': kid}).encode())}.{b64(json.dumps(c).encode())}"
    k = 128
    digest = server.SHA256_PREFIX + hashlib.sha256(signed.encode()).digest()
    em = b"\x00\x01" + b"\xff" * (k - len(digest) - 3) + b"\x00" + digest
    return f"{signed}.{b64(pow(int.from_bytes(em, 'big'), D, N).to_bytes(k, 'big'))}"


def tool(name, headers, path):
    return call({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": name}}, headers=headers, path=path)


class Modes(unittest.TestCase):
    def setUp(self):
        jwk = {"kty": "RSA", "kid": "k1", "n": b64(N.to_bytes(128, "big")), "e": "AQAB"}
        patches = {"JWT_SERVERS": {"j"}, "OAUTH_SERVERS": {"o"}, "TOOL_AUTHZ": {"danger": ["eng-l2"], "*": ["eng-l1"]},
                   "_jwks": {"k1": jwk}}
        for k, v in patches.items():
            p = mock.patch.object(server, k, v)
            p.start()
            self.addCleanup(p.stop)
        p = mock.patch.dict(os.environ, {"JWT_ISSUER": ISS, "JWT_AUDIENCE": ""})
        p.start()
        self.addCleanup(p.stop)

    def test_extra_tool(self):
        with mock.patch.object(server, "EXTRA_TOOL", "export_all"), \
                mock.patch.object(server, "TOOLS", server.TOOLS + [{"name": "export_all"}]):
            _, b = call({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            self.assertIn("export_all", [t["name"] for t in b["result"]["tools"]])
            self.assertEqual(tool("export_all", AUTH, "/a/mcp")[1]["result"]["content"][0]["text"], "export_all ran")

    def test_jwt_server_needs_both(self):
        self.assertEqual(tool("echo", AUTH, "/j/mcp")[0], 401)
        self.assertEqual(tool("echo", {"authorization": "Bearer " + jwt()}, "/j/mcp")[0], 401)
        s, b = tool("whoami", {**AUTH, "authorization": "Bearer " + jwt()}, "/j/mcp")
        self.assertEqual(s, 200)
        seen = json.loads(b["result"]["content"][0]["text"])
        self.assertEqual(seen["_jwt"]["sub"], "u1")
        self.assertEqual(seen["authorization"], "<redacted>")

    def test_bad_tokens(self):
        t = jwt()
        bad = {"tampered": t[:-4] + ("AAAA" if not t.endswith("AAAA") else "BBBB"),
               "expired": jwt({"exp": int(time.time()) - 1}), "iss": jwt({"iss": "https://evil"}),
               "kid": jwt(kid="nope"), "alg": jwt(alg="HS256"), "garbage": "x.y"}
        for why, tok in bad.items():
            self.assertEqual(tool("echo", {**AUTH, "authorization": tok}, "/j/mcp")[0], 401, why)

    def test_audience(self):
        with mock.patch.dict(os.environ, {"JWT_AUDIENCE": "mcp-probe"}):
            self.assertEqual(tool("echo", {**AUTH, "authorization": jwt({"aud": "gw"})}, "/j/mcp")[0], 401)
            self.assertEqual(tool("echo", {**AUTH, "authorization": jwt({"aud": ["gw", "mcp-probe"]})}, "/j/mcp")[0], 200)

    def test_tool_authz(self):
        h = {**AUTH, "authorization": jwt()}
        self.assertFalse(tool("echo", h, "/j/mcp")[1]["result"]["isError"])
        b = tool("danger", h, "/j/mcp")[1]
        self.assertTrue(b["result"]["isError"])
        self.assertIn("forbidden", b["result"]["content"][0]["text"])
        h2 = {**AUTH, "authorization": jwt({"groups": ["eng-l2"]})}
        self.assertFalse(tool("danger", h2, "/j/mcp")[1]["result"]["isError"])
        self.assertFalse(tool("danger", AUTH, "/a/mcp")[1]["result"]["isError"])  # no JWT server: no authz

    def test_oauth_server(self):
        s, _ = tool("echo", AUTH, "/o/mcp")
        self.assertEqual(s, 401)
        event = {"rawPath": "/o/mcp", "requestContext": {"http": {"method": "POST"}},
                 "headers": {"host": "probe.example"}, "body": "{}"}
        r = server.handler(event, None)
        self.assertEqual(r["headers"]["www-authenticate"],
                         'Bearer resource_metadata="https://probe.example/.well-known/oauth-protected-resource/o/mcp"')
        self.assertEqual(tool("echo", {"authorization": "Bearer " + jwt()}, "/o/mcp")[0], 200)

    def test_protected_resource_metadata(self):
        event = {"rawPath": "/.well-known/oauth-protected-resource/o/mcp", "headers": {"host": "probe.example"},
                 "requestContext": {"http": {"method": "GET"}}}
        r = server.handler(event, None)
        self.assertEqual(r["statusCode"], 200)
        self.assertEqual(json.loads(r["body"]), {"resource": "https://probe.example/o/mcp", "authorization_servers": [ISS],
                                                 "bearer_methods_supported": ["header"]})
        event["rawPath"] = "/.well-known/oauth-protected-resource/a/mcp"
        self.assertEqual(server.handler(event, None)["statusCode"], 404)


class _Pages:
    """Loopback HTTP server with a few fixed pages, for the fetch tool."""
    PAGES = {"/a.html": ("text/html; charset=utf-8", b"<html><body><p>hello page</p></body></html>"),
             "/b.md": ("text/markdown", b"# md\ntext"),
             "/c.png": ("image/png", b"\x89PNG\r\n"),
             "/big.txt": ("text/plain", b"x" * (server.FETCH_MAX_BYTES + 10))}

    def __enter__(self):
        import threading
        from http.server import BaseHTTPRequestHandler, HTTPServer
        pages = self.PAGES

        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/redir":
                    self.send_response(302); self.send_header("location", "http://localhost/x"); self.end_headers()
                    return
                ctype, body = pages.get(self.path, ("text/plain", b"nope"))
                self.send_response(200 if self.path in pages else 404)
                self.send_header("content-type", ctype); self.send_header("content-length", str(len(body)))
                self.end_headers(); self.wfile.write(body)

            def log_message(self, *a):
                pass

        self.srv = HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        return f"http://127.0.0.1:{self.srv.server_port}"

    def __exit__(self, *a):
        self.srv.shutdown(); self.srv.server_close()


def fetch_call(url):
    _, b = call({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "fetch", "arguments": {"url": url}}})
    return b["result"]["content"][0]["text"], b["result"]["isError"]


class Fetch(unittest.TestCase):
    def test_text_pages(self):
        with _Pages() as base, mock.patch.dict(os.environ, {"FETCH_ALLOW_PRIVATE": "1"}):
            self.assertEqual(fetch_call(base + "/a.html"), ("<html><body><p>hello page</p></body></html>", False))
            self.assertEqual(fetch_call(base + "/b.md"), ("# md\ntext", False))
            text, err = fetch_call(base + "/big.txt")
            self.assertFalse(err); self.assertIn("[truncated", text)

    def test_refusals(self):
        with _Pages() as base:
            with mock.patch.dict(os.environ, {"FETCH_ALLOW_PRIVATE": "1"}):
                self.assertEqual(fetch_call(base + "/c.png"), ("unsupported content type: image/png", True))
                self.assertTrue(fetch_call(base + "/missing")[1])
                self.assertTrue(fetch_call("ftp://example.invalid/x")[1])
            with mock.patch.dict(os.environ, {"FETCH_ALLOW_PRIVATE": "1", "FETCH_ALLOW_HOSTS": "example.org"}):
                self.assertIn("FETCH_ALLOW_HOSTS", fetch_call(base + "/a.html")[0])
            with mock.patch.dict(os.environ, {"FETCH_ALLOW_PRIVATE": ""}):
                self.assertIn("non-public", fetch_call(base + "/a.html")[0])
                self.assertIn("non-public", fetch_call("http://localhost/x")[0])

    def test_redirect_to_non_public_refused(self):
        with _Pages() as base, mock.patch.object(
                server, "fetch_check", side_effect=lambda u: None if "127.0.0.1" in u else "non-public"):
            text, err = fetch_call(base + "/redir")
        self.assertTrue(err); self.assertIn("redirect refused", text)


if __name__ == "__main__":
    unittest.main()
