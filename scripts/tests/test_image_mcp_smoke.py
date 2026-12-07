"""Image smoke-client contract against a controlled, loopback MCP peer."""
import base64
import hashlib
import importlib.util
import io
import json
import threading
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from PIL import Image

SCRIPT = Path(__file__).resolve().parents[1] / "image_mcp_smoke.py"
SPEC = importlib.util.spec_from_file_location("image_mcp_smoke", SCRIPT)
smoke = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(smoke)


class Gateway(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, data, content_type):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        assert self.headers["Authorization"] == "Bearer test-client"
        identifier = self.path.rsplit("/", 1)[1]
        data = self.server.binaries[identifier]
        self.reply(data[:-1] if self.server.corrupt else data, "image/png")

    def do_POST(self):
        assert self.path == "/endpoints/studio/mcp"
        assert self.headers["Mcp-Protocol-Version"] == smoke.PROTOCOL
        assert self.headers["Authorization"] == "Bearer test-client"
        rpc = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        method, params = rpc["method"], rpc["params"]
        assert params["_meta"]["io.modelcontextprotocol/protocolVersion"] == smoke.PROTOCOL
        assert self.headers["Mcp-Method"] == method
        assert self.headers["Mcp-Name"] == (params.get("uri") or params.get("name"))
        reply = {"jsonrpc": "2.0", "id": rpc["id"]}
        if method == "tools/call":
            args = params["arguments"]
            action = params["name"].split("::")[1]
            self.server.actions.append((action, args))
            if action in ("generate", "edit"):
                result = self.operation(action, args)
                reply["result"] = {"content": [], "isError": False, "structuredContent":
                                   {**result["structuredContent"], "status": "queued", "assets": []}}
            else:
                selector = args.get("idempotency_key") or args["operation_id"]
                reply["result"] = self.server.results[selector]
        else:
            assert method == "resources/read"
            uri = params["uri"]
            asset_id, variant = uri.split("/")[-2:]
            if self.server.large and variant == "original":
                reply["error"] = {"code": -32000, "message": "payload_too_large: use authenticated GET"}
            else:
                reply["result"] = {"contents": [{"uri": uri, "mimeType": "image/png",
                                                 "blob": base64.b64encode(self.server.binaries[asset_id]).decode()}]}
        self.reply(json.dumps(reply).encode(), "application/json")

    def operation(self, action, args):
        receipt = self.server.results.get(args["idempotency_key"])
        if receipt:
            return receipt
        self.server.submissions += 1
        operation, asset_id = str(uuid.uuid4()), str(uuid.uuid4())
        buffer = io.BytesIO()
        Image.new("RGB", (3, 2), "red" if action == "generate" else "blue").save(buffer, format="PNG")
        data = buffer.getvalue()
        self.server.binaries[asset_id] = data
        asset = {"asset_id": asset_id, "width": 3, "height": 2, "mime_type": "image/png",
                 "sha256": hashlib.sha256(data).hexdigest(), "byte_size": len(data),
                 "uri": f"backplane-image://assets/{asset_id}/original"}
        asset["preview"] = {**asset, "uri": f"backplane-image://assets/{asset_id}/preview"}
        asset["inputs"] = {"target_asset_id": args.get("target_asset_id")}
        result = {"isError": False, "structuredContent": {
            "schema_version": 1, "operation": action, "operation_id": operation,
            "provider": "fixture", "model": "gpt-image-1",
            "backend": self.server.backend, "status": "succeeded", "usage_source": "unavailable",
            "usage": None, "request_id": "req-test", "assets": [asset]},
            "content": [{"type": "text", "text": asset_id},
                        {"type": "resource_link", "uri": asset["uri"]},
                        {"type": "image", "mimeType": "image/png", "data": base64.b64encode(data).decode()}]}
        self.server.results[operation] = self.server.results[args["idempotency_key"]] = result
        return result


class SmokeTest(unittest.TestCase):
    def setUp(self):
        self.peer = ThreadingHTTPServer(("127.0.0.1", 0), Gateway)
        self.peer.results, self.peer.binaries, self.peer.actions = {}, {}, []
        self.peer.submissions = 0
        self.peer.backend = "platform"
        self.peer.large = self.peer.corrupt = False
        thread = threading.Thread(target=self.peer.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(self.peer.server_close)
        self.addCleanup(self.peer.shutdown)
        self.env = {smoke.ENV + k: v for k, v in {
            "URL": "http://127.0.0.1:%d/endpoints/studio/mcp" % self.peer.server_port,
            "TOKEN": "test-client", "MODEL": "fixture/gpt-image-1", "MAX_OPERATIONS": "2",
            "BACKEND": "platform", "RUN_ID": "fixture-abc", "SHA": "f" * 40}.items()}

    def perform(self):
        cfg = smoke.configuration(self.env)
        report = {"operations": []}
        with patch.object(smoke.time, "sleep"):
            smoke.run(cfg, smoke.Mcp(cfg), report)
        return report

    def test_configuration_requires_a_bounded_explicit_run(self):
        for key, value in (("MODEL", "gpt-image-1"), ("RUN_ID", ""), ("MAX_OPERATIONS", "3"),
                           ("SHA", "latest"), ("URL", "http://example.com/mcp")):
            with self.subTest(key=key), self.assertRaises(smoke.SmokeError):
                smoke.configuration({**self.env, smoke.ENV + key: value})
        self.assertEqual(self.peer.submissions, 0)

    def test_generate_edit_verify_resources_and_resume_by_original_key(self):
        first = self.perform()
        self.assertEqual(self.peer.submissions, 2)
        self.assertEqual([a for a, _ in self.peer.actions],
                         (["generate"] + ["get_result"] * 3) + (["edit"] + ["get_result"] * 3))
        original, edited = (i["asset"] for i in first["operations"])
        self.assertNotEqual(original["sha256"], edited["sha256"])
        self.assertEqual(self.peer.actions[4][1]["target_asset_id"], original["asset_id"])
        self.peer.large = True
        other = self.perform()
        self.assertEqual(self.peer.submissions, 2)
        self.assertEqual(other["operations"][0]["asset"]["asset_id"], original["asset_id"])
        self.assertIn("preview", other["operations"][0]["asset"]["mcp_resource_verified"])

    def test_wrong_backend_stops_before_edit(self):
        self.peer.backend = "codex"
        with self.assertRaisesRegex(smoke.SmokeError, "Unexpected actual backend"):
            self.perform()
        self.assertEqual(self.peer.submissions, 1)

    def test_corrupt_download_stops_before_edit(self):
        self.peer.corrupt = True
        with self.assertRaisesRegex(smoke.SmokeError, "Media byte count"):
            self.perform()
        self.assertEqual(self.peer.submissions, 1)


if __name__ == "__main__":
    unittest.main()
