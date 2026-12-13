#!/usr/bin/env python3
"""Minimal OpenAI-compatible mock server emulating a local LLM backend on port 8000.
Logs request method, path, headers, and body to verify DSH wire behavior & egress reachability
when local GPU inference is offline. Supports both SSE streaming and non-streaming chat
completions, plus a deterministic `RUN_BASH_CANARY` bash tool-call flow.
"""
import argparse
import http.server
import json
import sys
import time
import uuid

MAX_BODY_BYTES = 10 * 1024 * 1024  # 10 MiB safety cap


class MockOpenAIHandler(http.server.BaseHTTPRequestHandler):
    log_path = None
    model_id = "local-coder"

    def log_message(self, fmt, *args):
        sys.stderr.write(f"[mock-llm] {self.client_address[0]}:{self.client_address[1]} - {fmt % args}\n")
        sys.stderr.flush()

    def _record(self, method, path, headers, body_bytes):
        if not self.log_path:
            return
        entry = {
            "ts": time.time(),
            "client": f"{self.client_address[0]}:{self.client_address[1]}",
            "method": method,
            "path": path,
            "headers": dict(headers.items()),
            "body": body_bytes.decode("utf-8", errors="replace")[:65536],
        }
        with open(self.log_path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry) + "\n")

    def do_GET(self):
        self._record("GET", self.path, self.headers, b"")
        if self.path.rstrip("/") in ("/v1/models", "/models"):
            self._send_json({
                "object": "list",
                "data": [
                    {
                        "id": self.model_id,
                        "object": "model",
                        "created": 1734000000,
                        "owned_by": "local-llm-mock",
                    }
                ],
            })
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_error_json(400, "invalid Content-Length header")
            return
        if length < 0 or length > MAX_BODY_BYTES:
            self._send_error_json(413, "request body exceeds maximum allowed size")
            return

        body = self.rfile.read(length) if length > 0 else b""
        self._record("POST", self.path, self.headers, body)
        if not self.path.rstrip("/").endswith("/chat/completions"):
            self.send_response(404)
            self.end_headers()
            return

        try:
            req = json.loads(body.decode("utf-8")) if body else {}
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            self._send_error_json(400, f"invalid JSON body: {exc}")
            return

        if not isinstance(req, dict):
            self._send_error_json(400, "JSON body must be an object")
            return

        stream = bool(req.get("stream", False))
        messages = req.get("messages", [])
        tools = req.get("tools", [])
        model = req.get("model", self.model_id)

        has_tool_result = any(isinstance(m, dict) and m.get("role") == "tool" for m in messages)
        tool_names = [t.get("function", {}).get("name") for t in tools if isinstance(t, dict)]
        want_bash = ("RUN_BASH_CANARY" in json.dumps(messages)) and (not has_tool_result) and ("bash" in tool_names)
        sys.stderr.write(f"[mock-llm] stream={stream} tools={len(tool_names)} has_tool_result={has_tool_result} want_bash={want_bash}\n")
        sys.stderr.flush()

        cid = f"chatcmpl-{uuid.uuid4().hex[:12]}"
        created = int(time.time())

        if want_bash:
            call_id = f"call_{uuid.uuid4().hex[:10]}"
            args_json = json.dumps({
                "command": "id && echo CANARY_WORKSPACE_WRITE > /workspace/agent_created.txt && cat /workspace/agent_created.txt",
                "description": "Canary bash test inside sandbox",
            })
            if stream:
                self._send_sse([
                    {
                        "id": cid, "object": "chat.completion.chunk", "created": created, "model": model,
                        "choices": [{"index": 0, "delta": {"role": "assistant", "content": None, "tool_calls": [
                            {"index": 0, "id": call_id, "type": "function", "function": {"name": "bash", "arguments": args_json}}
                        ]}, "finish_reason": None}],
                    },
                    {
                        "id": cid, "object": "chat.completion.chunk", "created": created, "model": model,
                        "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
                        "usage": {"prompt_tokens": 50, "completion_tokens": 20, "total_tokens": 70},
                    },
                ])
            else:
                self._send_json({
                    "id": cid, "object": "chat.completion", "created": created, "model": model,
                    "choices": [{"index": 0, "message": {"role": "assistant", "content": None, "tool_calls": [
                        {"id": call_id, "type": "function", "function": {"name": "bash", "arguments": args_json}}
                    ]}, "finish_reason": "tool_calls"}],
                    "usage": {"prompt_tokens": 50, "completion_tokens": 20, "total_tokens": 70},
                })
            return

        reply_text = "TOOL_CANARY_DONE" if has_tool_result else "MOCK_LLAMA_OK"
        if stream:
            self._send_sse([
                {
                    "id": cid, "object": "chat.completion.chunk", "created": created, "model": model,
                    "choices": [{"index": 0, "delta": {"role": "assistant", "content": reply_text}, "finish_reason": None}],
                },
                {
                    "id": cid, "object": "chat.completion.chunk", "created": created, "model": model,
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 30, "completion_tokens": 5, "total_tokens": 35},
                },
            ])
        else:
            self._send_json({
                "id": cid, "object": "chat.completion", "created": created, "model": model,
                "choices": [{"index": 0, "message": {"role": "assistant", "content": reply_text}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 30, "completion_tokens": 5, "total_tokens": 35},
            })

    def _send_error_json(self, code, message):
        raw = json.dumps({"error": {"message": message}}).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _send_json(self, obj):
        raw = json.dumps(obj).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _send_sse(self, chunks):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        for ch in chunks:
            self.wfile.write(f"data: {json.dumps(ch)}\n\n".encode("utf-8"))
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("--log", default="/tmp/mock_llama_requests.jsonl")
    ap.add_argument("--model", default="local-coder")
    args = ap.parse_args()
    MockOpenAIHandler.log_path = args.log or None
    MockOpenAIHandler.model_id = args.model
    srv = http.server.ThreadingHTTPServer((args.host, args.port), MockOpenAIHandler)
    print(f"mock-llm listening on http://{args.host}:{args.port}/v1 (model={args.model}, log={args.log or 'disabled'})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
