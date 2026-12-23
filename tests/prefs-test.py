# Checks /oculus/v1/prefs against a running daemon. usage: prefs-test.py SOCKET PROC_ROOT PHASE   (PHASE: first, second)
# The caller counts as a Flatpak when PROC_ROOT/<its pid>/root/.flatpak-info exists, so the test makes that file itself.
import json, os, socket, sys

sock_path, proc, phase = sys.argv[1:4]
APP = "com.example.Sandboxed"

def call(method, path, body=None):
    s = socket.socket(socket.AF_UNIX)
    s.connect(sock_path)
    data = json.dumps(body).encode() if body is not None else b""
    s.sendall((f"{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {len(data)}\r\n"
               "Connection: close\r\n\r\n").encode() + data)
    raw = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        raw += chunk
    s.close()
    head, _, rest = raw.partition(b"\r\n\r\n")
    status = int(head.split()[1])
    if b"chunked" in head.lower():
        out, rest = b"", rest
        while rest:
            size, _, rest = rest.partition(b"\r\n")
            n = int(size, 16)
            if n == 0:
                break
            out += rest[:n]
            rest = rest[n + 2:]
        rest = out
    return status, (json.loads(rest) if rest.strip() else None)

def sandboxed(on):
    d = os.path.join(proc, str(os.getpid()), "root")
    os.makedirs(d, exist_ok=True)
    f = os.path.join(d, ".flatpak-info")
    if on:
        open(f, "w").write(f"[Application]\nname={APP}\n")
    elif os.path.exists(f):
        os.remove(f)

def check(cond, what):
    if not cond:
        print("FAIL:", what)
        sys.exit(1)

if phase == "first":
    # A native caller (AI Settings) sees and edits any app
    st, r = call("GET", "/oculus/v1/prefs?app=com.example.Native")
    check(st == 200 and r == {"model": "", "policy": "ask", "consent": []}, f"defaults: {st} {r}")
    st, r = call("POST", "/oculus/v1/prefs?app=com.example.Native", {"model": "mid", "policy": "never"})
    check(st == 200 and r["model"] == "mid" and r["policy"] == "never", f"native set: {st} {r}")
    st, r = call("GET", "/oculus/v1/prefs")
    check(st == 200 and "com.example.Native" in r["apps"], f"listing: {st} {r}")

    # A Flatpak sees and changes only itself, and cannot loosen the policy
    sandboxed(True)
    st, r = call("GET", f"/oculus/v1/prefs?app={APP}")
    check(st == 200 and r["policy"] == "ask", f"sandbox read own: {st} {r}")
    st, r = call("GET", "/oculus/v1/prefs?app=com.example.Native")
    check(st == 403, f"sandbox read other: {st}")
    st, r = call("GET", "/oculus/v1/prefs")
    check(st == 403, f"sandbox listing: {st}")
    st, r = call("POST", f"/oculus/v1/prefs?app={APP}", {"model": "tiny", "consent_add": "cloud:anthropic"})
    check(st == 200 and r["model"] == "tiny" and r["consent"] == ["cloud:anthropic"], f"sandbox set own: {st} {r}")
    st, r = call("POST", f"/oculus/v1/prefs?app={APP}", {"policy": "never"})
    check(st == 403, f"sandbox set policy: {st}")
    st, r = call("POST", f"/oculus/v1/prefs?app={APP}", {"consent_clear": True})
    check(st == 403, f"sandbox clear consent: {st}")
    st, r = call("POST", "/oculus/v1/prefs?app=com.example.Native", {"policy": "ask"})
    check(st == 403, f"sandbox set other: {st}")
    sandboxed(False)
    st, r = call("POST", "/oculus/v1/prefs?app=x", {"policy": "sometimes"})
    check(st == 400, f"bad policy: {st}")
else:
    # After a restart everything is still there
    st, r = call("GET", "/oculus/v1/prefs?app=com.example.Native")
    check(r == {"model": "mid", "policy": "never", "consent": []}, f"native kept: {r}")
    st, r = call("GET", f"/oculus/v1/prefs?app={APP}")
    check(r == {"model": "tiny", "policy": "ask", "consent": ["cloud:anthropic"]}, f"sandbox kept: {r}")
    st, r = call("POST", f"/oculus/v1/prefs?app={APP}", {"consent_clear": True})
    check(st == 200 and r["consent"] == [], f"native clears consent: {st} {r}")
print("prefs test passed")
