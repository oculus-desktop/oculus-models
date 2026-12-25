# oculus-models

The local model service for Oculus Desktop (see ADR 0041 in the docs). `oculus-modelsd` is a per-user daemon, written
in Vala, that listens on `$XDG_RUNTIME_DIR/oculus-models/api.sock` (mode 0600) and serves HTTP over that socket. A
Flatpak reaches it only with `--filesystem=xdg-run/oculus-models`.
Flatpak leaves out a folder that does not exist when the app starts, so a user tmpfiles.d entry makes it at login.

## What works now
- Hardware probe: RAM, NVIDIA and AMD GPU memory, Intel NPU (`/dev/accel`), and power source (sysfs; override with
  `OCULUS_MODELS_POWER=ac|battery`).
- Catalog (`data/catalog.json`) and the **fit check**: NPU, then GPU, then GPU with offload to system memory, then CPU,
  with the GPU skipped on battery, and a smaller suggestion when a model does not fit. The catalog numbers are
  placeholders marked `"verified": false` until each model card and licence is checked.
- Routes: `GET /v1/models` and `GET /api/tags` (installed models), `GET /oculus/v1/hardware`,
  `GET /oculus/v1/catalog` (with this PC's fit). Chat and generation routes answer 501.

- **Install and remove** from the mirror with `skopeo copy` into `~/.local/share/oculus-models/models/<id>/` (the OCI
  layout under `oci/`, plus `installed.json`). The reference is built from the catalog id as
  `docker://ghcr.io/oculus-desktop/models/<id>:stable`; callers cannot supply one. Only models marked
  `"redistributable": "yes"` install, and a model that does not fit this PC is refused. A failed download leaves nothing behind.
- **D-Bus** `com.oculusdesktop.Models1` on the session bus (`/com/oculusdesktop/Models1`): `GetHardware`, `GetCatalog`,
  `ListInstalled`, `Install(id)`, `Remove(id)` and the `InstallState(id, state, message)` signal.

- **Running models** with Fedora's `llama-cpp`: `POST /v1/chat/completions` and `/v1/completions` start `llama-server`
  on a private Unix socket (`<runtime>/oculus-models/run/llama.sock`) with the weights layer of the installed model,
  forward the request and pass streamed answers through. One model runs at a time: a request for another model waits
  for running requests and swaps it. The GPU layers follow the fit check (GPU: all, offload: `auto`, CPU: none). After
  30 idle seconds (`OCULUS_MODELS_IDLE_SECONDS`) the server is stopped, and it is stopped on exit. The request must
  name an installed model, or be the only one installed. `OCULUS_MODELS_LLAMA_SERVER` and `OCULUS_MODELS_CONTEXT`
  (default 8192) override the binary and context size.

- **What is loaded**: `GetLoaded` returns `[id, device]` (empty strings when nothing is), and `LoadedChanged` fires on load and
  unload. The panel indicator (`oculus-panel-models`) follows it.
- **Bus activation**: `com.oculusdesktop.Models1.service` starts the daemon on the first call, and
  `oculus-models.service` (a user unit, `Type=dbus`) is what systemd runs. It is not started at sign-in. Checked by
  installing to a prefix and calling `GetHardware` on a private session bus with no daemon running.

## Context, debugging rank and large models
- A catalog entry's `context` is the context size in tokens its server is started with (default 8192). Its `vram_gib` and
  `ram_gib` are what it needs **at that size**, so the fit check counts it. `OCULUS_MODELS_CONTEXT` still overrides all.
- `debug_rank` (a whole number, higher is better) marks a model as good enough to investigate a bug report; absent means
  it is not offered for that.
  `debug_min_vram_gib` withholds it on a PC with less graphics memory, so each model stays in its hardware tier. Both `context` and `debug_rank` are in `GET /oculus/v1/catalog` and `GET /oculus/v1/models`.
  The ranks and hardware tiers come from the evaluation recorded in ADR 0041.
- A split GGUF is one weights layer per part; the parts are linked under their names and llama.cpp gets the first. A file
  the mirror cut into several layers (`org.oculusdesktop.model.part`) is joined and checksummed after the download.

## Music

`POST /oculus/v1/music/generate` on the API socket makes a track with acestep.cpp's `ace-server` (`OCULUS_MODELS_ACE_SERVER`
overrides the binary). Body: `caption` (required), and optionally `lyrics` (`[Instrumental]` for none), `duration`
(seconds), `bpm`, `keyscale`, `vocal_language`, `seed`, `model` and `format` (`mp3`, `wav16`, `wav24`). The answer is the
audio (`audio/mpeg` or `audio/wav`). The service starts `ace-server` on a free loopback port for the first request,
runs the two jobs it needs (`/lm`, then `/synth`), keeps it for 60 s and stops it when idle or on exit. A music model is
an OCI artifact whose layers carry `org.opencontainers.image.title` names ending in `.gguf` (the language model, text
encoder, diffusion model and decoder); they are linked under those names into a folder the server scans.

Checked with the real server on the RTX 5060 Ti and a 0.6B language model, turbo Q8 diffusion model: a 20 second track in
about 5 s from cold, 4 s with the server running; about 1.7 GB of GPU memory. Not checked: CPU placement, other GPUs, the
larger models, running music and a chat model at the same time (the two are not coordinated yet).

## Images

`POST /oculus/v1/images/generate` makes a picture with stable-diffusion.cpp's `sd-server` (`sd-server-cuda` when the
model fits the GPU, with `--offload-to-cpu` when it only fits with offloading; `OCULUS_MODELS_SD_SERVER` and
`OCULUS_MODELS_SD_SERVER_CUDA` override the programs). Body: `prompt` (required), and optionally `negative_prompt`, `width`,
`height`, `seed`, `steps` and `model`. The answer is a PNG. A picture model is an OCI artifact whose layers carry a file
name (`org.opencontainers.image.title`) and a slot (`org.oculusdesktop.model.slot`: `diffusion_model`, `llm` for the text
encoder, `vae`, `t5xxl`, ...); the files are linked under the category folders the server expects and each request names
the catalog entry's `recipe` and those files. The job is submitted to `/sdcpp/v1/img_gen` and polled.

Tested with a stand-in `sd-server` (`tests/image-test.sh`): linking, the request, polling, a failed job's reason, reuse, idle
unload and `GetLoaded`. **Not checked against the real server with a real model**: the answer's exact shape (`result.images[]`
or `result.data[]` with `b64_json` is accepted), the recipe slot names for each model, and offloading. Video goes through `POST /oculus/v1/videos/generate` (`vid_gen`, WebM out), tested only against the stand-in.

## Two models in memory
Up to two models stay loaded together (`OCULUS_MODELS_MAX_RESIDENT`, default 2) when the second still runs in the same place
as it would alone, given what the first leaves free (RAM, and VRAM for GPU placements). A chat model and the small completion
model therefore no longer unload each other. Otherwise the old behaviour applies: wait for running requests, then swap. Each
model has its own socket (`llama-<id>.sock`) and idle timer; `GetLoaded` names the one used last.

## The NPU (OpenVINO)
A model whose artifact holds `openvino_model.xml` and its tokenizer files is run by `oculus-models-openvino` (a small Vala
server over OpenVINO GenAI's C interface, answering `/health` and chat completions like llama-server on the same socket; plain
`/v1/completions` are not served, a completion model runs on llama.cpp), on the
NPU when there is one, else the GPU or CPU. Checked with the real NPU (Intel AI Boost) and `OpenVINO/Qwen3-8B-int4-cw-ov`, through the daemon:
chat and streaming work; about 10 s to the first token whatever the prompt length up to 1024 tokens (the NPU prefills in fixed 1024-token
chunks), then about 6 tokens a second. That suits short background jobs, not conversation. It runs on the host only: the toolbox's NPU driver
cannot compile the model. A model that is not an OpenVINO layout still goes to llama.cpp, whatever the placement.

## Not built yet
The mirror itself (nothing is published to ghcr yet, and no catalog entry is marked redistributable), signature
checks on pulled artifacts, download progress, embeddings, Ollama-style chat routes, AI Settings and the panel
indicator. Runs are tested with a stand-in `llama-server`; the real one has only been checked to start with these
flags and to fail cleanly on bad weights, not to answer with a real model.

## GPU (NVIDIA) findings
Fedora's `llama-cpp` is built without dynamic backends (CPU and ROCm only), so its `llama-server` never loads a CUDA
module, and a separately built `libggml-cuda.so` also clashes with the ROCm backend's symbols. A full build of the same
release (b9840) with `-DGGML_BACKEND_DL=ON -DGGML_CUDA=ON -DGGML_CPU_ALL_VARIANTS=ON` and `-Wl,-Bsymbolic` works:
`llama-server --list-devices` shows the RTX 5060 Ti, and with `oculus-modelsd` the server held 658 MiB of GPU memory
while answering a real Qwen2.5 0.5B request. It was built in the `oculus-dev` toolbox with our own CUDA 13.5 RPMs
(`.build/pk-cuda-out`), for sm_120 only. The image needs this as our own `llama-cpp` rebuild (a REBUILD of Fedora's spec,
all CUDA archs, with a CUDA subpackage); that spec is not written yet.

## Image note
Fedora's `llama-cpp` and `whisper-cpp` both ship `libggml*.so`, so they cannot be installed together (found in the
`oculus-dev` toolbox). The image uses whisper.cpp only if something still needs it; Marquee no longer does (ADR 0037).

## Build and test
```sh
meson setup build && ninja -C build && meson test -C build
build/src/oculus-modelsd --catalog data/catalog.json --print-catalog
```
Needs `libsoup-3.0` and `json-glib-1.0` (the `oculus-dev` toolbox has them). The install and run tests also need `skopeo`, `gdbus`,
`curl` and `dbus-run-session`, and is skipped without them.
