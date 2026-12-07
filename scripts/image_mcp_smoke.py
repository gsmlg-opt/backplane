#!/usr/bin/env python3
"""Opt-in Backplane Image MCP live-account check. See docs/image-mcp.md."""
import argparse
import base64
import hashlib
import io
import ipaddress
import itertools
import json
import os
import re
import sys
import time
import uuid
from datetime import datetime, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

PROTOCOL = "2026-07-28"
CODEX_REFERENCE = "0c28cdec2bf05c19938a6fe58a251d1cfc1b4eb2"
MAX_BYTES = 48 * 1024 * 1024
ACTIVE = {"queued", "submitting", "running", "cancel_requested"}
ENV = "BACKPLANE_IMAGE_SMOKE_"


class SmokeError(Exception):
    """Contains a safe diagnostic suitable for the test report."""


def require(condition, message):
    if not condition:
        raise SmokeError(message)


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def configuration(env):
    keys = ["URL", "TOKEN", "MODEL", "BACKEND", "MAX_OPERATIONS", "RUN_ID", "SHA"]
    missing = [ENV + key for key in keys if not env.get(ENV + key)]
    require(not missing, "Missing " + ", ".join(missing))
    cfg = {key.lower(): env[ENV + key] for key in keys}
    require(cfg["max_operations"] == "2", "MAX_OPERATIONS must explicitly authorize two operations")
    require(cfg["backend"] in ("platform", "codex"), "BACKEND must be platform or codex")
    require(re.fullmatch(r"[^/\s]{1,128}/[^\s]{1,256}", cfg["model"]),
            "MODEL must be a qualified provider/model")
    require(re.fullmatch(r"[0-9a-f]{40}", cfg["sha"]), "SHA must be the deployed Backplane commit")
    require(re.fullmatch(r"[A-Za-z0-9_-]{1,64}", cfg["run_id"]),
            "RUN_ID must be a stable identifier of up to 64 letters, digits, underscores or hyphens")
    url = urlsplit(cfg["url"])
    local = url.hostname == "localhost"
    try:
        local |= ipaddress.ip_address(url.hostname).is_loopback
    except ValueError:
        pass
    require(url.scheme == "https" or (url.scheme == "http" and local),
            "URL requires HTTPS or HTTP on loopback")
    require(url.hostname and not url.username and not url.password and not url.query and not url.fragment
            and re.fullmatch(r"(/endpoints/[A-Za-z0-9_-]+)?/mcp", url.path),
            "URL must name the root or named MCP endpoint")
    return cfg


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Mcp:
    def __init__(self, cfg):
        self.url = cfg["url"]
        self.token = cfg["token"]
        self.opener = build_opener(NoRedirect())
        self.ids = itertools.count(1)

    def http(self, url, body=None, headers=None):
        req = Request(url, data=body, headers={
            "Authorization": "Bearer " + self.token, **(headers or {})})
        try:
            with self.opener.open(req, timeout=30) as response:
                data = response.read(MAX_BYTES + 1)
                require(len(data) <= MAX_BYTES, "Response exceeds the smoke client's limit")
                return data, response.headers.get_content_type()
        except HTTPError as exc:
            exc.close()
            raise SmokeError(f"Gateway returned HTTP {exc.code}") from None
        except (TimeoutError, OSError, URLError):
            raise SmokeError("Transport interrupted. Resume using the same RUN_ID.") from None

    def rpc(self, method, params):
        params = dict(params, _meta={
            "io.modelcontextprotocol/protocolVersion": PROTOCOL,
            "io.modelcontextprotocol/clientCapabilities": {},
            "io.modelcontextprotocol/clientInfo": {"name": "backplane-image-smoke", "version": "1"}})
        call_id = next(self.ids)
        payload = {"jsonrpc": "2.0", "id": call_id, "method": method, "params": params}
        headers = {"Content-Type": "application/json", "Accept": "application/json",
                   "Mcp-Protocol-Version": PROTOCOL, "Mcp-Method": method}
        name = params.get("name") or params.get("uri")
        if name:
            headers["Mcp-Name"] = name
        raw, _ = self.http(self.url, json.dumps(payload).encode(), headers)
        response = json.loads(raw)
        require(response.get("jsonrpc") == "2.0" and response.get("id") == call_id,
                "Invalid JSON-RPC response")
        return response

    def tool(self, action, args):
        reply = self.rpc("tools/call", {"name": "image::" + action, "arguments": args})
        require("result" in reply and "structuredContent" in reply["result"],
                f"MCP did not return a receipt for image::{action}")
        return reply["result"]


def uuid_string(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value
    except ValueError:
        return False


def media(bytes_, descriptor, mime):
    from PIL import Image

    require(mime == descriptor["mime_type"], "Media MIME does not match receipt")
    require(len(bytes_) == descriptor["byte_size"], "Media byte count does not match receipt")
    require(hashlib.sha256(bytes_).hexdigest() == descriptor["sha256"], "Media digest mismatch")
    with Image.open(io.BytesIO(bytes_), formats=("PNG", "JPEG", "WEBP")) as image:
        require(image.width * image.height <= 32_000_000, "Smoke pixel budget exceeded")
        require(getattr(image, "n_frames", 1) == 1 and Image.MIME[image.format] == mime,
                "Expected one static image of the advertised type")
        require(image.size == (descriptor["width"], descriptor["height"]), "Media dimensions mismatch")
        image.load()


def verify_asset(client, result):
    receipt = result["structuredContent"]
    require(len(receipt["assets"]) == 1, "Expected one completed asset")
    asset = receipt["assets"][0]
    asset_id = asset["asset_id"]
    require(uuid_string(asset_id), "Invalid asset ID")
    require(asset["uri"] == f"backplane-image://assets/{asset_id}/original", "Unexpected asset URI")
    blocks = result["content"]
    require(any(b["type"] == "resource_link" and b.get("uri") == asset["uri"] for b in blocks),
            "Missing original resource link")
    require(any(b["type"] == "text" and asset_id in b.get("text", "") for b in blocks),
            "Missing text asset receipt")
    previews = [b for b in blocks if b["type"] == "image"]
    require(len(previews) == 1, "Missing inline preview")
    preview = asset["preview"]
    media(base64.b64decode(previews[0]["data"], validate=True), preview, previews[0]["mimeType"])
    original, mime = client.http(client.url + "/images/assets/" + asset_id)
    media(original, asset, mime)

    resource = client.rpc("resources/read", {"uri": asset["uri"]})
    checked = "original"
    descriptor = asset
    if "error" in resource:
        require("payload_too_large" in resource["error"].get("message", ""),
                "Original MCP resource read failed")
        descriptor = preview
        checked = "preview (original exceeds MCP budget)"
        resource = client.rpc("resources/read", {"uri": preview["uri"]})
    blocks = resource.get("result", {}).get("contents", [])
    require(len(blocks) == 1 and blocks[0]["uri"] == descriptor["uri"], "Missing MCP resource")
    media(base64.b64decode(blocks[0]["blob"], validate=True), descriptor, blocks[0]["mimeType"])
    return {k: asset[k] for k in ("asset_id", "mime_type", "width", "height", "byte_size", "sha256")} | {
        "mcp_resource_verified": checked}


def run(cfg, client, report):
    # Check local decoder installation before making any potentially paid request.
    from PIL import features
    require(all(features.check(key) for key in ("jpg", "zlib", "webp")), "Install Pillow with PNG/JPEG/WebP")
    provider, model = cfg["model"].split("/", 1)
    previous_asset = None
    for action, prompt in (
        ("generate", "Draw one small red circle centered on a white square."),
        ("edit", "Change the red circle to blue. Keep the background white.")):
        key = f"image-smoke-{cfg['backend']}-{cfg['run_id']}-{action}"
        args = {"model": cfg["model"], "prompt": prompt, "idempotency_key": key,
                "size": "1024x1024", "quality": "low"}
        if previous_asset:
            args["target_asset_id"] = previous_asset["asset_id"]
        item = {"action": action, "started_at": utc_now(), "idempotency_key": key}
        report["operations"].append(item)
        result = client.tool(action, args)
        deadline = time.monotonic() + 600
        operation_id = None
        while True:
            receipt = result["structuredContent"]
            for field in ("operation_id", "status", "provider", "model", "backend", "request_id",
                          "usage_source", "usage", "submission_state", "created_at", "updated_at"):
                item[field] = receipt.get(field)
            if receipt.get("error"):
                code = str(receipt["error"].get("code", ""))
                item["error_code"] = code if re.fullmatch(r"[a-z_]{1,64}", code) else "unknown"
            require(not result.get("isError"), f"{action} failed; inspect operation status and error_code")
            require((receipt["provider"], receipt["model"], receipt["backend"]) ==
                    (provider, model, cfg["backend"]), "Unexpected actual backend, provider or model")
            require(uuid_string(receipt["operation_id"]), "Invalid operation ID")
            require(operation_id in (None, receipt["operation_id"]), "Polling returned another operation")
            operation_id = receipt["operation_id"]
            if receipt["status"] not in ACTIVE:
                break
            require(time.monotonic() < deadline, "Polling timed out. Resume using the same RUN_ID.")
            time.sleep(min(5.0, max(2.0, receipt.get("retry_after_ms", 3000) / 1000)))
            result = client.tool("get_result", {"operation_id": operation_id})

        require(receipt["status"] == "succeeded", f"{action} did not succeed")
        require(receipt.get("schema_version") == 1 and receipt.get("operation") == action,
                "Unexpected receipt version or operation")
        require((receipt.get("usage") is None and receipt.get("usage_source") == "unavailable")
                or (isinstance(receipt.get("usage"), dict) and receipt.get("usage_source") == "upstream"),
                "Usage and its stated source disagree")
        item["asset"] = verify_asset(client, result)
        asset_id = item["asset"]["asset_id"]
        if previous_asset:
            require(asset_id != previous_asset["asset_id"], "Edit returned the target asset")
            require(item["asset"]["sha256"] != previous_asset["sha256"], "Edit returned identical bytes")
            require(receipt["assets"][0].get("inputs", {}).get("target_asset_id") == previous_asset["asset_id"],
                    "Edit output did not reference its target")
            original, mime = client.http(client.url + "/images/assets/" + previous_asset["asset_id"])
            media(original, previous_asset, mime)
        for selector in ({"operation_id": operation_id}, {"idempotency_key": key}):
            repeated = client.tool("get_result", {**selector, "include_preview": False})
            other = repeated["structuredContent"]
            require(not repeated.get("isError") and other["status"] == "succeeded"
                    and other["operation_id"] == operation_id and other["assets"] == receipt["assets"]
                    and other["usage"] == receipt["usage"], "Repeated query changed the result")
        previous_asset = item["asset"]
        item["finished_at"] = utc_now()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--execute", action="store_true", help="authorize one generation and one edit")
    args = parser.parse_args(argv)
    if not args.execute:
        parser.error("--execute is required for a live run")
    report = {"started_at": utc_now(), "codex_source_reference": CODEX_REFERENCE, "operations": []}
    try:
        cfg = configuration(os.environ)
        report.update({"reported_deployment_sha": cfg["sha"], "expected_backend": cfg["backend"],
                       "requested_model": cfg["model"], "run_id": cfg["run_id"]})
        run(cfg, Mcp(cfg), report)
        report["verified"] = True
    except SmokeError as exc:
        report.update({"verified": False, "failure": str(exc)})
    except (ImportError, ValueError, KeyError, TypeError, OSError, IndexError):
        report.update({"verified": False, "failure": "Invalid response, image, or missing Pillow codec"})
    report["finished_at"] = utc_now()
    print(json.dumps(report, indent=2))
    return 0 if report["verified"] else 1


if __name__ == "__main__":
    sys.exit(main())
