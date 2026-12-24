#!/bin/bash
# Installs a test picture model and generates through the daemon, with a stand-in for sd-server.
# usage: image-test.sh DAEMON TESTDIR   (run inside dbus-run-session)
set -u
daemon=$1; here=$2
for tool in skopeo gdbus curl python3 file; do command -v $tool >/dev/null || { echo "$tool not installed"; exit 77; }; done

work=$(mktemp -d); trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
python3 -I "$here/make-image-oci.py" "$work/src/pic" stable || exit 1
python3 -I "$here/make-image-oci.py" "$work/src/vid" stable || exit 1
export FAKE_LOG="$work/fake.log"

OCULUS_MODELS_SD_SERVER="$here/fake-sd-server.py" OCULUS_MODELS_SD_SERVER_CUDA="$here/fake-sd-server.py" OCULUS_MODELS_IDLE_SECONDS=2 \
OCULUS_MODELS_SOURCE_PREFIX="oci:$work/src/" "$daemon" --catalog "$here/test-catalog.json" \
    --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
sleep 0.3
fail() { echo "FAIL: $1"; echo "--- daemon"; cat "$work/log"; echo "--- fake"; cat "$FAKE_LOG" 2>/dev/null; exit 1; }
call() { gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --method com.oculusdesktop.Models1."$1" "${@:2}" 2>&1; }
gen() { curl -s --max-time 30 --unix-socket "$work/run/api.sock" -w ' [%{http_code}]' -o "$work/out.bin" \
    -H 'Content-Type: application/json' -d "$1" http://localhost/oculus/v1/images/generate; }

# No model installed: a clear refusal and no server started
out=$(gen '{"prompt":"a cat"}'); echo "$out" | grep -q '404' || fail "no model was not a 404: $out"
[ ! -e "$FAKE_LOG" ] || fail "a server started without a model"
out=$(gen '{"nonsense":1}'); echo "$out" | grep -q '400' || fail "no prompt not refused: $out"

call Install pic >/dev/null || fail "install pic"

out=$(gen '{"prompt":"a red barn","width":512,"height":256,"steps":4}')
echo "$out" | grep -q '\[200\]' || fail "generate status: $out"
file "$work/out.bin" | grep -q "PNG image data" || fail "not a PNG: $(file $work/out.bin)"
grep -q "img_gen prompt=a red barn recipe=pic-recipe" "$FAKE_LOG" || fail "request not as expected"
grep -q 'models={"diffusion_model": "diffusion_models/pic-diffusion.gguf", "llm": "text_encoders/pic-encoder.gguf", "vae": "vae/pic-vae.safetensors"} size=512x256 steps=4' "$FAKE_LOG" || fail "files or size wrong: $(cat $FAKE_LOG)"
grep -q "start bin=fake-sd-server.py files=.*diffusion_models/pic-diffusion.gguf,.*text_encoders/pic-encoder.gguf,.*vae/pic-vae.safetensors" "$FAKE_LOG" || fail "files not linked in category folders"

grep -q "^ESCAPE" "$FAKE_LOG" && fail "a model file is linked from outside the model directory: $(grep ESCAPE $FAKE_LOG)"

# The panel indicator sees it
out=$(call GetLoaded); echo "$out" | grep -q "'pic'" || fail "GetLoaded: $out"

# A second picture reuses the server
out=$(gen '{"prompt":"again"}'); echo "$out" | grep -q '\[200\]' || fail "second picture: $out"
[ "$(grep -c '^start' "$FAKE_LOG")" = 1 ] || fail "server restarted"

# A picture that starts from another one passes it on, with how far it may move away; bad values are refused before a server is needed
PNG1='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
out=$(gen "{\"prompt\":\"make it night\",\"init_image\":\"$PNG1\",\"strength\":0.5}"); echo "$out" | grep -q '\[200\]' || fail "image to image: $out"
grep -q "img_gen_init prompt=make it night init=yes strength=0.5" "$FAKE_LOG" || fail "init image not passed on: $(cat $FAKE_LOG)"
grep -q "img_gen_init prompt=again init=no strength=None" "$FAKE_LOG" || fail "a plain picture carried an init image"
out=$(gen "{\"prompt\":\"x\",\"init_image\":\"$PNG1\",\"strength\":1.5}"); echo "$out" | grep -q '\[400\]' || fail "strength out of range not refused: $out"
out=$(gen '{"prompt":"x","init_image":42}'); echo "$out" | grep -q '\[400\]' || fail "non-string init image not refused: $out"

# Video: its own model kind and route, the frame count and rate go on, and bad values are refused
vgen() { curl -s --max-time 30 --unix-socket "$work/run/api.sock" -w ' [%{http_code}]' -o "$work/vid.bin" \
    -H 'Content-Type: application/json' -d "$1" http://localhost/oculus/v1/videos/generate; }
out=$(vgen '{"prompt":"a boat"}'); echo "$out" | grep -q '404' || fail "no video model was not a 404: $out"
call Install vid >/dev/null || fail "install vid"
out=$(vgen '{"prompt":"a boat","video_frames":17,"fps":8}'); echo "$out" | grep -q '\[200\]' || fail "video status: $out"
[ "$(cat "$work/vid.bin")" = "FAKEWEBM" ] || fail "video bytes wrong: $(cat $work/vid.bin)"
grep -q "vid_gen prompt=a boat recipe=vid-recipe frames=17 fps=8 format=webm" "$FAKE_LOG" || fail "video request not as expected: $(cat $FAKE_LOG)"
out=$(vgen '{"prompt":"x","video_frames":9999}'); echo "$out" | grep -q '\[400\]' || fail "too many frames not refused: $out"
out=$(gen '{"prompt":"a cat"}'); echo "$out" | grep -q '\[200\]' || fail "a picture after a video: $out"

# A failed job is reported with its reason
out=$(gen '{"prompt":"explode"}'); echo "$out" | grep -q '\[503\]' || fail "failed job status: $out"
grep -q "out of memory" "$work/out.bin" || fail "no reason given: $(cat $work/out.bin)"

# Idle unload
sleep 4
grep -q '^stop' "$FAKE_LOG" || fail "idle server not stopped"
out=$(call GetLoaded); echo "$out" | grep -q "'pic'" && fail "still reported loaded after idle"
echo OK

# Neither picture program installed: the answer names what is missing instead of a raw exec error
kill $pid 2>/dev/null; wait $pid 2>/dev/null
OCULUS_MODELS_SD_SERVER="/nonexistent/sd-server" OCULUS_MODELS_SD_SERVER_CUDA="/nonexistent/sd-server-cuda" \
OCULUS_MODELS_SOURCE_PREFIX="oci:$work/src/" "$daemon" --catalog "$here/test-catalog.json" \
    --socket "$work/run2/api.sock" --store "$work/store" 2>"$work/log2" &
pid=$!
for i in $(seq 50); do [ -S "$work/run2/api.sock" ] && break; sleep 0.1; done
sleep 0.3
out=$(curl -s --max-time 30 --unix-socket "$work/run2/api.sock" -w ' [%{http_code}]' -H 'Content-Type: application/json' \
    -d '{"prompt":"a cat"}' http://localhost/oculus/v1/images/generate)
echo "$out" | grep -q '\[503\]' || fail "missing program was not a 503: $out"
echo "$out" | grep -q 'stable-diffusion-cpp' || fail "missing program not named: $out"
