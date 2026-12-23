#!/usr/bin/env python3
"""Fake cloud provider servers for tests: Anthropic Messages and the OpenAI chat completions shape (OpenAI, xAI, Gemini's
compatible route). Usage: fake-providers.py <ready-file>; each provider gets a port, written to the ready file as
"anthropic=http://127.0.0.1:PORT/v1,...". The key each one accepts is the synthetic "fake-key-<provider>-0001".
GET /_last on any port shows the last chat body it received (tests only); the prompt "limit me" answers 429, "break me"
answers 529/500, "tool please" answers with a tool call, and a request with "stream": true streams."""
import json, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LAST = {}

def sse(handler, lines):
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.end_headers()
    for l in lines:
        handler.wfile.write(l.encode())
        handler.wfile.flush()

def make(provider):
    expected = "fake-key-%s-0001" % provider

    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"
        def log_message(self, *a): pass
        def reply(self, status, obj, extra=None):
            data = json.dumps(obj).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            for k, v in (extra or {}).items(): self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)
        def authed(self):
            got = self.headers.get("x-api-key") or (self.headers.get("Authorization") or "")[7:]
            if got != expected:
                if provider == "anthropic":
                    self.reply(401, {"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}})
                else:
                    self.reply(401, {"error": {"message": "Incorrect API key provided: %s" % got, "type": "invalid_request_error"}})
                return False
            return True
        def do_GET(self):
            if self.path == "/_last":
                return self.reply(200, LAST.get(provider, {}))
            if not self.authed(): return
            if provider == "anthropic":
                return self.reply(200, {"data": [{"id": "claude-fake-1", "display_name": "Claude Fake One", "type": "model"}], "has_more": False})
            ids = {"openai": ["gpt-fake-1", "text-embedding-fake", "whisper-fake", "o9-fake"],
                   "xai": ["grok-fake-1", "grok-fake-image"],
                   "gemini": ["models/gemini-fake-1", "models/embedding-fake"]}[provider]
            self.reply(200, {"object": "list", "data": [{"id": i, "object": "model"} for i in ids]})
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
            LAST[provider] = body
            if not self.authed(): return
            text = json.dumps(body.get("messages", []))
            if "limit me" in text:
                return self.reply(429, {"error": {"message": "slow down", "type": "rate_limit_error"}} if provider != "anthropic"
                                  else {"type": "error", "error": {"type": "rate_limit_error", "message": "slow down"}}, {"retry-after": "7"})
            if "break me" in text:
                return self.reply(529 if provider == "anthropic" else 500, {"error": {"message": "overloaded", "type": "overloaded_error"}})
            if "echo key" in text:  # a provider that repeats the key it was given inside a 400
                got = self.headers.get("x-api-key") or (self.headers.get("Authorization") or "")[7:]
                return self.reply(400, {"error": {"message": "bad request for key %s and prompt %s" % (got, text[:40]), "type": "invalid_request_error"}} if provider != "anthropic"
                                  else {"type": "error", "error": {"type": "invalid_request_error", "message": "bad request for key %s" % got}})
            tool = "tool please" in text and body.get("tools")
            stream = body.get("stream")
            if provider == "anthropic":
                return self.anthropic(body, tool, stream)
            self.compat(body, tool, stream)
        def anthropic(self, body, tool, stream):
            if not stream:
                content = [{"type": "tool_use", "id": "toolu_1", "name": body["tools"][0]["name"], "input": {"city": "Oslo"}}] if tool else [{"type": "text", "text": "Hello from Claude Fake"}]
                return self.reply(200, {"id": "msg_1", "type": "message", "role": "assistant", "model": body["model"], "content": content,
                                        "stop_reason": "tool_use" if tool else "end_turn", "usage": {"input_tokens": 11, "output_tokens": 5}})
            def ev(name, obj): return "event: %s\ndata: %s\n\n" % (name, json.dumps(obj))
            lines = [ev("message_start", {"type": "message_start", "message": {"id": "msg_1", "role": "assistant", "model": body["model"], "usage": {"input_tokens": 11, "output_tokens": 1}}}), ev("ping", {"type": "ping"})]
            if tool:
                lines += [ev("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
                          ev("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Checking."}}),
                          ev("content_block_stop", {"type": "content_block_stop", "index": 0}),
                          ev("content_block_start", {"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_1", "name": body["tools"][0]["name"], "input": {}}}),
                          ev("content_block_delta", {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": "{\"city\":"}}),
                          ev("content_block_delta", {"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": " \"Oslo\"}"}}),
                          ev("content_block_stop", {"type": "content_block_stop", "index": 1})]
                stop = "tool_use"
            else:
                lines += [ev("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
                          ev("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Hello "}}),
                          ev("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "from Claude Fake"}}),
                          ev("content_block_stop", {"type": "content_block_stop", "index": 0})]
                stop = "end_turn"
            lines += [ev("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop}, "usage": {"output_tokens": 7}}), ev("message_stop", {"type": "message_stop"})]
            sse(self, lines)
        def compat(self, body, tool, stream):
            msg = {"role": "assistant", "content": "Hello from %s fake" % provider}
            fin = "stop"
            if tool:
                msg = {"role": "assistant", "content": None, "tool_calls": [{"id": "call_1", "type": "function", "function": {"name": body["tools"][0]["function"]["name"], "arguments": "{\"city\":\"Oslo\"}"}}]}
                fin = "tool_calls"
            if not stream:
                return self.reply(200, {"id": "c1", "object": "chat.completion", "model": body["model"], "choices": [{"index": 0, "message": msg, "finish_reason": fin}]})
            ch = lambda d, f=None: "data: %s\n\n" % json.dumps({"id": "c1", "object": "chat.completion.chunk", "model": body["model"], "choices": [{"index": 0, "delta": d, "finish_reason": f}]})
            sse(self, [ch({"role": "assistant", "content": "Hello "}), ch({"content": "from %s fake" % provider}), ch({}, "stop"), "data: [DONE]\n\n"])
    return H

servers = {}
for p, prefix in (("anthropic", "/v1"), ("openai", "/v1"), ("xai", "/v1"), ("gemini", "/v1beta/openai")):
    s = ThreadingHTTPServer(("127.0.0.1", 0), make(p))
    servers[p] = (s, prefix)
    threading.Thread(target=s.serve_forever, daemon=True).start()
with open(sys.argv[1], "w") as f:
    f.write(",".join("%s=http://127.0.0.1:%d%s" % (p, s.server_address[1], pre) for p, (s, pre) in servers.items()))
threading.Event().wait()
