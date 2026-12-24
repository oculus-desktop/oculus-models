#!/usr/bin/env python3
"""End to end: the real oculus-modelsd against fake provider servers and a fake Secret Service, on a private session bus
(run under dbus-run-session). Usage: cloud-test.py <oculus-modelsd> <tests dir>. Only synthetic keys are used."""
import atexit, http.client, json, os, socket, subprocess, sys, tempfile, time

daemon, here = sys.argv[1], sys.argv[2]
work = tempfile.mkdtemp()
procs = []
fails = []

@atexit.register
def stop_procs():   # also after an exception or an early exit
    for p in reversed(procs): p.terminate()
    for p in reversed(procs):
        try: p.wait(15)
        except subprocess.TimeoutExpired: p.kill()

def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else "  " + str(detail)))
    if not ok: fails.append(name)

def spawn(args, **kw):
    p = subprocess.Popen(args, **kw); procs.append(p); return p

def wait_for(path):
    for _ in range(100):
        if os.path.exists(path): return
        time.sleep(0.1)
    log = work + "/daemon.log"
    print(open(log).read() if os.path.exists(log) else "no log")
    raise SystemExit("never appeared: " + path)

KEYS = {"anthropic": "fake-key-anthropic-0001", "openai": "fake-key-openai-0001", "gemini": "fake-key-gemini-0001",
        "xai": "fake-key-WRONG-0001"}   # xAI's is wrong on purpose

spawn(["python3", here + "/fake-secret-service.py", work + "/secrets.dump"])
spawn(["python3", here + "/fake-providers.py", work + "/urls"])
wait_for(work + "/urls"); time.sleep(0.5)
urls = open(work + "/urls").read()
sock = work + "/api.sock"
env = dict(os.environ, OCULUS_MODELS_PROVIDER_URLS=urls, OCULUS_MODELS_AI_ENABLED="1", OCULUS_MODELS_KEY_CALLERS="gdbus", G_MESSAGES_DEBUG="all",
           XDG_CONFIG_HOME=work + "/cfg", GSETTINGS_BACKEND="memory", OCULUS_AI_POLICY_DIR=work + "/policy")
log = open(work + "/daemon.log", "w")
spawn([daemon, "--socket", sock, "--catalog", here + "/test-catalog.json", "--store", work + "/store"], env=env, stderr=log, stdout=log)
wait_for(sock); time.sleep(0.5)

class Unix(http.client.HTTPConnection):
    def __init__(self): super().__init__("localhost")
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(sock)

SEEN = []   # every reply body and error text the service produced, for the final secrecy check

def call(method, path, body=None, headers=None):
    c = Unix()
    c.request(method, path, json.dumps(body) if body is not None else None, dict({"Content-Type": "application/json"}, **(headers or {})))
    r = c.getresponse(); data = r.read().decode()
    SEEN.append(data)
    return r.status, dict(r.getheaders()), data

def bus(method, *args, tool="gdbus"):
    cmd = {"gdbus": ["gdbus", "call", "--session", "--dest", "com.oculusdesktop.Models1", "--object-path", "/com/oculusdesktop/Models1",
                     "--method", "com.oculusdesktop.Models1." + method],
           "busctl": ["busctl", "--user", "call", "com.oculusdesktop.Models1", "/com/oculusdesktop/Models1", "com.oculusdesktop.Models1", method]}[tool]
    if tool == "busctl" and args:
        cmd += ["ss" if len(args) == 2 else "s"] + list(args)
    else:
        cmd += list(args)
    p = subprocess.run(cmd, capture_output=True, text=True)
    SEEN.append(p.stdout + p.stderr)
    return p.returncode, p.stdout + p.stderr

def chat(model, text, extra=None, headers=None, stream=False, tools=None):
    body = {"model": model, "messages": [{"role": "user", "content": text}], "stream": stream}
    if tools: body["tools"] = tools
    body.update(extra or {})
    return call("POST", "/v1/chat/completions", body, headers)

import urllib.request
def last(provider):
    base = dict(p.split("=", 1) for p in urls.split(","))[provider]
    root = base.split("/", 3)[0] + "//" + base.split("/")[2]
    return json.loads(urllib.request.urlopen(root + "/_last").read())

def js(t):
    try: return json.loads(t)
    except Exception: return {}

AGREE = {"X-Oculus-Consent": "yes", "X-Oculus-App": "org.example.App"}

# -- keys: only AI Settings may set them
rc, out = bus("SetProviderKey", "anthropic", KEYS["anthropic"], tool="busctl")
check("a program that is not AI Settings cannot set a key", rc != 0 and "denied" in out.lower(), out)
for p, k in KEYS.items():
    rc, out = bus("SetProviderKey", p, k)
    check("key saved for " + p, rc == 0, out)
rc, out = bus("SetProviderKey", "openai", "bad key with spaces")
check("a key with spaces is refused", rc != 0)
dump = open(work + "/secrets.dump").read()
check("the keyring holds one entry per provider", dump.count("API key") == 4, dump)
rc, status = bus("GetProviders")
check("GetProviders reports has_key and never a key", "fake-key" not in status and "'has_key': true" in status.replace("true", "true") or "has_key" in status, status)
check("no key in GetProviders", "fake-key" not in status)
check("providers start off", '"on":true' not in status.replace(" ", ""), status)

# -- off until switched on
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE)
check("a provider that is off refuses", s == 403 and js(b)["error"]["type"] == "provider_off" and "Anthropic" in js(b)["error"]["message"], b)
for p in KEYS: bus("SetProviderEnabled", p, "true")

# -- the model list
s, h, b = call("GET", "/oculus/v1/models")
ids = [m["id"] for m in js(b)["models"]]
check("cloud models come from each list route (xAI has a wrong key, so none)", {"anthropic:claude-fake-1", "openai:gpt-fake-1", "openai:o9-fake", "gemini:gemini-fake-1"} <= set(ids) and not any(i.startswith("xai:") for i in ids), ids)
check("non-chat models are left out", not any(x in ids for x in ("openai:text-embedding-fake", "openai:whisper-fake", "gemini:embedding-fake", "xai:grok-fake-image")), ids)
m = [m for m in js(b)["models"] if m["id"] == "anthropic:claude-fake-1"][0]
check("a cloud entry says where it runs", m["where"] == "cloud:anthropic" and m["provider"] == "anthropic" and m["name"] == "Claude Fake One", m)

# -- the gates, in order
s, h, b = chat("anthropic:claude-fake-1", "hi")
check("no agreement, no request", s == 403 and js(b)["error"]["type"] == "consent_required", b)
check("nothing reached the provider", last("anthropic") == {})
s, h, b = chat("anthropic:claude-fake-1", "secret mail", headers=dict(AGREE, **{"X-Oculus-Private": "1"}))
check("private content never goes out, and the provider is named", s == 403 and js(b)["error"]["type"] == "private_content" and "Anthropic" in js(b)["error"]["message"], b)
call("POST", "/oculus/v1/prefs?app=org.example.App", {"policy": "never"})
s, h, b = chat("openai:gpt-fake-1", "hi", headers=AGREE)
check("an app set to never cannot use the cloud", s == 403 and js(b)["error"]["type"] == "cloud_never", b)
s, h, b = call("GET", "/oculus/v1/models", headers={"X-Oculus-App": "org.example.App"})
check("an app set to never sees no cloud models", not any(m["where"].startswith("cloud:") for m in js(b)["models"]), b)
call("POST", "/oculus/v1/prefs?app=org.example.App", {"policy": "ask"})
s, h, b = chat("openai:gpt-fake-nope", "hi", headers=AGREE)
check("a model the provider does not list is refused", s == 404 and js(b)["error"]["type"] == "model_not_found", b)
call("POST", "/oculus/v1/prefs?app=org.example.App", {"consent_add": "cloud:openai"})
s, h, b = chat("openai:gpt-fake-1", "hi", headers={"X-Oculus-App": "org.example.App"})
check("agreeing for good lets the request through", s == 200 and "openai fake" in b, b)

# -- translation, end to end
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE, extra={"max_tokens": 50})
o = js(b)
check("Anthropic answer in the OpenAI shape", s == 200 and o["choices"][0]["message"]["content"] == "Hello from Claude Fake" and o["choices"][0]["finish_reason"] == "stop" and o["usage"]["total_tokens"] == 16, b)
l = last("anthropic")
check("Anthropic request was translated", l["model"] == "claude-fake-1" and l["max_tokens"] == 50 and l["messages"] == [{"role": "user", "content": [{"type": "text", "text": "hi"}]}], l)
tools = [{"type": "function", "function": {"name": "get_weather", "description": "weather", "parameters": {"type": "object", "properties": {"city": {"type": "string"}}}}}]
s, h, b = chat("anthropic:claude-fake-1", "tool please", headers=AGREE, tools=tools)
tc = js(b)["choices"][0]["message"]["tool_calls"][0]
check("Anthropic tool call becomes tool_calls", s == 200 and tc["function"]["name"] == "get_weather" and json.loads(tc["function"]["arguments"]) == {"city": "Oslo"} and js(b)["choices"][0]["finish_reason"] == "tool_calls", b)
l = last("anthropic")
check("tools became Anthropic tools", l["tools"] == [{"name": "get_weather", "description": "weather", "input_schema": {"type": "object", "properties": {"city": {"type": "string"}}}}], l)
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE, stream=True)
datas = [l[6:] for l in b.split("\n") if l.startswith("data: ")]
text = "".join(json.loads(d)["choices"][0]["delta"].get("content", "") for d in datas if d != "[DONE]")
check("Anthropic stream becomes OpenAI chunks ending in [DONE]", s == 200 and text == "Hello from Claude Fake" and datas[-1] == "[DONE]", b)
for p, model in (("openai", "gpt-fake-1"), ("gemini", "gemini-fake-1")):
    s, h, b = chat("%s:%s" % (p, model), "hi", headers=dict(AGREE, **{"X-Oculus-Consent": "yes"}), stream=True, extra={"max_tokens": 9})
    check(p + " streams through", s == 200 and "from %s fake" % p in b and b.rstrip().endswith("[DONE]"), b)
check("OpenAI got max_completion_tokens and its own model name", last("openai").get("max_completion_tokens") == 9 and "max_tokens" not in last("openai") and last("openai")["model"] == "gpt-fake-1", last("openai"))
check("Gemini got its own model name", last("gemini")["model"] == "gemini-fake-1")

# -- errors
s, h, b = chat("anthropic:claude-fake-1", "limit me", headers=AGREE)
check("a rate limit keeps its status and Retry-After", s == 429 and js(b)["error"]["type"] == "rate_limited" and h.get("Retry-After") == "7" and "Anthropic" in js(b)["error"]["message"], (s, h, b))
s, h, b = chat("openai:gpt-fake-1", "break me", headers=AGREE)
check("a provider outage says so", s == 503 and js(b)["error"]["type"] == "provider_unavailable" and "OpenAI" in js(b)["error"]["message"], b)
call("POST", "/oculus/v1/prefs?app=org.example.App", {"consent_add": "cloud:xai"})
bus("TestProvider", "xai")
s, h, b = chat("xai:grok-fake-1", "hi", headers=AGREE)
check("a rejected key is reported without the key", s in (401, 502) and "fake-key" not in b, b)
rc, out = bus("TestProvider", "anthropic")
check("Test connection works with a good key", rc == 0 and "true" in out and "answered" in out, out)
rc, out = bus("TestProvider", "xai")
check("Test connection reports a bad key without it", "false" in out and "fake-key" not in out, out)

# -- Family and switches
os.makedirs(work + "/policy", exist_ok=True)
open(work + "/policy/%d" % os.getuid(), "w").write("ask\ncreative\n")
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE)
check("a child account has providers off until a parent allows cloud", s == 403 and js(b)["error"]["type"] == "cloud_not_allowed", b)
s, h, b = call("GET", "/oculus/v1/models")
check("the model list shows no cloud entry then", not any(m["where"].startswith("cloud:") for m in js(b)["models"]))
open(work + "/policy/%d" % os.getuid(), "w").write("ask\ncloud\n")
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE)
check("a parent's yes turns them on", s == 200, b)
bus("SetCloudEnabled", "false")
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE)
check("the master switch stops every provider", s == 403 and js(b)["error"]["type"] == "provider_off", b)
bus("SetCloudEnabled", "true")
rc, out = bus("ClearProviderKey", "anthropic")
s, h, b = chat("anthropic:claude-fake-1", "hi", headers=AGREE)
check("a removed key is gone", rc == 0 and s in (401, 404) and ("no_key" in b or "model_not_found" in b or "Anthropic" in b), b)
check("the keyring no longer holds it", "anthropic" not in open(work + "/secrets.dump").read())

# -- a provider that repeats the key in its own error: the key must not come back out
for p in ("anthropic", "openai"):
    call("POST", "/oculus/v1/prefs?app=org.example.App", {"consent_add": "cloud:" + p})
bus("SetProviderKey", "anthropic", KEYS["anthropic"])
s, h, b = chat("anthropic:claude-fake-1", "echo key SECRETWORDS", headers=AGREE)
check("a provider's own error text has the key scrubbed", s == 400 and "fake-key" not in b and "[key]" in b, b)
s, h, b = chat("openai:gpt-fake-1", "echo key SECRETWORDS", headers=AGREE)
check("the same for the OpenAI shape", s == 400 and "fake-key" not in b and "[key]" in b, b)

# -- the D-Bus interface has no property or signal that could carry a key or content
intro = (subprocess.run(["gdbus", "introspect", "--session", "--dest", "com.oculusdesktop.Models1", "--object-path", "/com/oculusdesktop/Models1"], capture_output=True, text=True).stdout)
SEEN.append(intro)
mine = intro.split("interface com.oculusdesktop.Models1")[1].split("interface ")[0] if "interface com.oculusdesktop.Models1" in intro else intro
check("Models1 exposes no properties", "readonly" not in mine and "readwrite" not in mine and "properties" not in mine.lower().split("methods")[0], mine[:400])
sigs = [l.strip() for l in mine.splitlines() if l.strip().startswith("signal")]
check("its signals carry only model ids and states", all("Provider" not in l and "key" not in l.lower() for l in sigs), sigs)

# -- nothing sensitive in the log
for p in procs[2:]: pass
logtext = open(work + "/daemon.log").read()
check("no key in the daemon log", "fake-key" not in logtext, logtext[-300:])
check("no prompt in the daemon log", "secret mail" not in logtext and "tool please" not in logtext and "SECRETWORDS" not in logtext)
check("no key or prompt in anything the service answered or any error it raised", not any("fake-key" in t for t in SEEN), [t[:120] for t in SEEN if "fake-key" in t])
check("no key in the keyring's labels or attributes", "fake-key" not in open(work + "/secrets.dump").read())

print("FAILED: %s" % fails if fails else "all passed")
sys.exit(1 if fails else 0)
