#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Generic local-only HTTP edit/save server (binds strictly to 127.0.0.1).

Allows editing interactive HTML reports in the browser and saving them back to
disk while keeping timestamped backups inside <root>/<write-subdir>/versions/.

Usage:
  python edit_server.py --root . --port 8790 --write-subdir report --default-path report/index.html
"""
from __future__ import annotations

import argparse
import datetime as _dt
import http.server
import json
import pathlib
import shutil
import socketserver
import sys
import urllib.parse

MAX_BYTES = 20 * 1024 * 1024


def make_handler(root: pathlib.Path, write_dir: pathlib.Path, versions_dir: pathlib.Path):
    root_resolved = root.resolve()
    write_resolved = write_dir.resolve()

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=str(root_resolved), **kwargs)

        def log_message(self, fmt, *args):
            sys.stderr.write("[edit-server] " + (fmt % args) + "\n")

        def _json(self, code: int, payload: dict) -> None:
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):  # noqa: N802
            if self.path.startswith("/__ping"):
                return self._json(200, {"ok": True, "service": "tech-design-edit-server"})
            return super().do_GET()

        def do_PUT(self):  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != "/__save":
                return self._json(404, {"ok": False, "error": "unknown endpoint"})
            qs = urllib.parse.parse_qs(parsed.query)
            rel = (qs.get("path") or [""])[0].lstrip("/")
            if not rel:
                return self._json(400, {"ok": False, "error": "missing path parameter"})
            target = (root_resolved / rel).resolve()
            # Guardrail: restrict writes strictly to .html files under write_dir.
            if write_resolved not in target.parents or target.suffix.lower() != ".html":
                return self._json(
                    403,
                    {"ok": False, "error": f"only {write_dir.name}/*.html can be saved"},
                )
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > MAX_BYTES:
                return self._json(400, {"ok": False, "error": "empty or too large"})
            data = self.rfile.read(length)
            versions_dir.mkdir(parents=True, exist_ok=True)
            stamp = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
            if target.exists():
                backup = versions_dir / f"{target.stem}.{stamp}{target.suffix}"
                shutil.copy2(target, backup)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            return self._json(
                200,
                {
                    "ok": True,
                    "saved": str(target.relative_to(root_resolved)),
                    "bytes": len(data),
                    "version": stamp,
                },
            )

    return Handler


class ThreadingServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description="Local-only HTML edit/save server")
    ap.add_argument("--root", default=".", help="Workspace root directory to serve")
    ap.add_argument("--port", type=int, default=8790, help="Port on 127.0.0.1 (default: 8790)")
    ap.add_argument(
        "--write-subdir",
        default="report",
        help="Subdirectory under --root allowed for PUT /__save (default: report)",
    )
    ap.add_argument(
        "--default-path",
        default="",
        help="Optional relative HTML path printed in the startup banner",
    )
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    root = pathlib.Path(args.root).resolve()
    write_dir = (root / args.write_subdir).resolve()
    if root not in write_dir.parents and write_dir != root:
        print(f"ERROR: --write-subdir must reside within --root ({root})", file=sys.stderr)
        return 1
    versions_dir = write_dir / "versions"
    handler = make_handler(root, write_dir, versions_dir)
    banner_path = args.default_path.lstrip("/") if args.default_path else f"{args.write_subdir}/"
    with ThreadingServer(("127.0.0.1", args.port), handler) as httpd:
        print(f"edit server ready: http://127.0.0.1:{args.port}/{banner_path}")
        print(f"save scope: {write_dir}/*.html (backups -> {versions_dir})")
        httpd.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
