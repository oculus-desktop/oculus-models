#!/usr/bin/python3 -I
"""Stands in for sd-server in the image test: capabilities, an async img_gen job and its polling."""
import base64, ctypes, http.server, json, os, signal, sys

# Never outlive the daemon that started it, even one that crashed or was killed. SIGKILL, so no "stop" is noted and the
# tests that count clean stops still fail when the daemon leaves a server running. (1 is PR_SET_PDEATHSIG.)
ctypes.CDLL(None).prctl(1, signal.SIGKILL)

args = sys.argv[1:]
model_dir = args[args.index("--model-dir") + 1]
port = int(args[args.index("--listen-port") + 1])
log = os.environ["FAKE_LOG"]

def note(text):
    with open(log, "a") as f:
        f.write(text + "\n")

CATEGORIES = ("diffusion_models", "text_encoders", "vae", "tokenizers")
files = sorted(os.path.join(c, f) for c in os.listdir(model_dir) if c in CATEGORIES for f in os.listdir(os.path.join(model_dir, c)))
# the real sd-server refuses a link that leads outside its model directory
root = os.path.realpath(model_dir)
for f in files:
    if not os.path.realpath(os.path.join(model_dir, f)).startswith(root + os.sep):
        note("ESCAPE " + f)
note("start bin=%s files=%s offload=%s" % (os.path.basename(sys.argv[0]), ",".join(files), "--offload-to-cpu" in args))
# A 1x1 PNG
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
polls = {}

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        if self.path == "/sdcpp/v1/capabilities":
            self.send_json(200, {"supported_modes": ["img_gen"]})
        elif self.path.startswith("/sdcpp/v1/jobs/"):
            job = self.path.rsplit("/", 1)[1]
            polls[job] = polls.get(job, 0) + 1
            if polls[job] < 2:
                self.send_json(200, {"id": job, "status": "generating", "result": None, "error": None})
            elif job.startswith("job_vid"):
                self.send_json(200, {"id": job, "status": "completed", "error": None,
                                     "result": {"mime_type": "video/webm", "b64_json": base64.b64encode(b"FAKEWEBM").decode()}})
            elif job == "job_bad":
                self.send_json(200, {"id": job, "status": "failed", "result": None, "error": {"message": "out of memory"}})
            else:
                self.send_json(200, {"id": job, "status": "completed", "error": None,
                                     "result": {"images": [{"b64_json": base64.b64encode(PNG).decode()}]}})
        else:
            self.send_json(404, {})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/sdcpp/v1/img_gen":
            note("img_gen prompt=%s recipe=%s models=%s size=%sx%s steps=%s" % (
                body.get("prompt"), body["model"]["recipe"], json.dumps(body["model"]["models"], sort_keys=True),
                body.get("width"), body.get("height"), body.get("sample_params", {}).get("sample_steps")))
            note("img_gen_init prompt=%s init=%s strength=%s" % (body.get("prompt"), "yes" if body.get("init_image") else "no", body.get("strength")))
            job = "job_bad" if "explode" in body.get("prompt", "") else "job_%d" % len(polls)
            self.send_json(202, {"id": job, "kind": "img_gen", "status": "queued", "poll_url": "/sdcpp/v1/jobs/" + job})
        elif self.path == "/sdcpp/v1/vid_gen":
            note("vid_gen prompt=%s recipe=%s frames=%s fps=%s format=%s" % (
                body.get("prompt"), body["model"]["recipe"], body.get("video_frames"), body.get("fps"), body.get("output_format")))
            job = "job_vid%d" % len(polls)
            polls[job] = 1
            self.send_json(202, {"id": job, "kind": "vid_gen", "status": "queued", "poll_url": "/sdcpp/v1/jobs/" + job})
        else:
            self.send_json(404, {})

signal.signal(signal.SIGTERM, lambda *a: (note("stop"), os._exit(0)))
http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
