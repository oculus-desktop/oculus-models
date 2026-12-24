#!/bin/bash
# Installs test models and chats with them through the daemon, with a stand-in for llama-server.
# usage: run-test.sh DAEMON TESTDIR   (run inside dbus-run-session)
set -u
daemon=$1; here=$2
for tool in skopeo gdbus curl python3; do command -v $tool >/dev/null || { echo "$tool not installed"; exit 77; }; done

work=$(mktemp -d); trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
for m in tiny tiny2; do python3 -I "$here/make-oci.py" "$work/src/$m" stable || exit 1; done
python3 -I "$here/make-oci.py" "$work/src/npu-tiny" stable openvino || exit 1
export FAKE_LOG="$work/fake.log"
chmod +x "$here/fake-llama-server.py"

OCULUS_MODELS_LLAMA_SERVER="$here/fake-llama-server.py" OCULUS_MODELS_OPENVINO="$here/fake-llama-server.py" OCULUS_MODELS_IDLE_SECONDS=2 OCULUS_MODELS_MAX_RESIDENT=1 \
OCULUS_MODELS_SOURCE_PREFIX="oci:$work/src/" "$daemon" --catalog "$here/test-catalog.json" \
    --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
sleep 0.3
fail() { echo "FAIL: $1"; echo "--- daemon"; cat "$work/log"; echo "--- fake"; cat "$FAKE_LOG" 2>/dev/null; exit 1; }
call() { gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --method com.oculusdesktop.Models1."$1" "${@:2}" 2>&1; }
chat() { curl -s --max-time 20 --unix-socket "$work/run/api.sock" -w ' [%{http_code}]' \
    -H 'Content-Type: application/json' -d "$1" http://localhost/v1/chat/completions; }

# Nothing installed: a clear refusal and no model server started
out=$(chat '{"model":"tiny","messages":[{"role":"user","content":"hi"}]}')
echo "$out" | grep -q '\[404\]' || fail "uninstalled model not a 404: $out"
[ ! -e "$FAKE_LOG" ] || fail "a model server started for an uninstalled model"

call Install tiny >/dev/null || fail "install tiny"
call Install tiny2 >/dev/null || fail "install tiny2"

# No model named: two are installed, so the request is refused
out=$(chat '{"messages":[{"role":"user","content":"hi"}]}')
echo "$out" | grep -q '\[404\]' || fail "request without a model not refused: $out"

out=$(chat '{"model":"tiny","messages":[{"role":"user","content":"hello"}]}')
echo "$out" | grep -q 'echo:hello' || fail "chat failed: $out"
echo "$out" | grep -q '\[200\]' || fail "chat status: $out"
grep -q "start model=" "$FAKE_LOG" || fail "no model server started"

# The service says which model is in memory and where it runs (the panel indicator follows this)
out=$(call GetLoaded)
echo "$out" | grep -q "'tiny'" || fail "GetLoaded does not name the loaded model: $out"
echo "$out" | grep -Eq "'(gpu|gpu-offload|cpu|npu)'" || fail "GetLoaded has no device: $out"

# Streaming comes through with all its chunks
out=$(chat '{"model":"tiny","stream":true,"messages":[{"role":"user","content":"streamed"}]}')
for w in echo streamed '\[DONE\]'; do echo "$out" | grep -q "$w" || fail "stream missing $w: $out"; done

# A second request reuses the server; a different model swaps it
[ "$(grep -c '^start' "$FAKE_LOG")" = 1 ] || fail "server restarted for the same model: $(cat "$FAKE_LOG")"
out=$(chat '{"model":"tiny2","messages":[{"role":"user","content":"two"}]}')
echo "$out" | grep -q 'echo:two' || fail "second model failed: $out"
[ "$(grep -c '^start' "$FAKE_LOG")" = 2 ] || fail "model did not swap: $(cat "$FAKE_LOG")"
[ "$(grep -c '^stop' "$FAKE_LOG")" = 1 ] || fail "first model server not stopped: $(cat "$FAKE_LOG")"

# Idle unload
sleep 4
[ "$(grep -c '^stop' "$FAKE_LOG")" = 2 ] || fail "idle model not unloaded: $(cat "$FAKE_LOG")"
out=$(call GetLoaded)
echo "$out" | grep -q "'', ''" || fail "GetLoaded still names a model after the unload: $out"
out=$(chat '{"model":"tiny","messages":[{"role":"user","content":"again"}]}')
echo "$out" | grep -q 'echo:again' || fail "reload after unload failed: $out"

# A model laid out for OpenVINO goes to the OpenVINO helper (on the NPU when this computer has one), with its files
# linked under their own names
call Install npu-tiny >/dev/null || fail "install npu-tiny"
# Tools (ADR 0041): a model the catalog says can call tools gets the request as it is; one that answers in words only is refused
tools='"tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}]'
out=$(chat '{"model":"tiny",'"$tools"',"messages":[{"role":"user","content":"with tools"}]}')
echo "$out" | grep -q '\[200\]' || fail "a tool request to a tool model was not passed on: $out"
out=$(chat '{"model":"npu-tiny",'"$tools"',"messages":[{"role":"user","content":"with tools"}]}')
echo "$out" | grep -q 'tools_unsupported' && echo "$out" | grep -q '\[400\]' || fail "a tool request to a text-only model was not refused: $out"
out=$(chat '{"model":"npu-tiny","tools":[],"messages":[{"role":"user","content":"no tools"}]}')
echo "$out" | grep -q '\[200\]' || fail "an empty tools list was refused: $out"
# The formats coding agents speak reach llama-server as they are (Claude Code: Messages, Codex: Responses)
post() { curl -s --max-time 20 --unix-socket "$work/run/api.sock" -w ' [%{http_code}]' -H 'Content-Type: application/json' -d "$2" "http://localhost$1"; }
out=$(post /v1/messages '{"model":"tiny","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}')
echo "$out" | grep -q 'messages:/v1/messages' || fail "Messages request not passed on: $out"
out=$(post /v1/messages/count_tokens '{"model":"tiny","messages":[{"role":"user","content":"hi"}]}')
echo "$out" | grep -q 'messages:/v1/messages/count_tokens' || fail "count_tokens not passed on: $out"
out=$(post /v1/responses '{"model":"tiny","input":"hi"}')
echo "$out" | grep -q 'responses:/v1/responses' || fail "Responses request not passed on: $out"
out=$(post /v1/messages '{"model":"tiny","max_tokens":8,"tools":[{"name":"f","input_schema":{"type":"object"}}],"messages":[{"role":"user","content":"hi"}]}')
echo "$out" | grep -q '\[200\]' || fail "a tool request in Messages form to a tool model failed: $out"
out=$(post /v1/messages '{"model":"npu-tiny","max_tokens":8,"tools":[{"name":"f","input_schema":{"type":"object"}}],"messages":[{"role":"user","content":"hi"}]}')
echo "$out" | grep -q 'tools_unsupported' || fail "Messages tools to a text-only model not refused: $out"
out=$(chat '{"model":"npu-tiny","messages":[{"role":"user","content":"ov"}]}')
echo "$out" | grep -q 'echo:ov' || fail "openvino model failed: $out"
grep -Eq "^start openvino=npu-tiny device=(NPU|CPU|GPU) files=3" "$FAKE_LOG" || fail "openvino helper not started: $(cat "$FAKE_LOG")"
if [ -e /dev/accel ] && [ -n "$(ls -A /dev/accel 2>/dev/null)" ]; then
    grep -q "device=NPU" "$FAKE_LOG" || fail "NPU not used though this computer has one"
    out=$(call GetLoaded); echo "$out" | grep -q "'npu'" || fail "GetLoaded does not say npu: $out"
fi
sleep 4

# A split GGUF with a file the mirror cut into pieces: joined at install, linked under the part names, with the model's context
python3 -I "$here/make-oci.py" "$work/src/split" stable split || exit 1
call Install split >/dev/null || fail "install split"
blobs="$work/store/split/oci"
[ "$(ls "$blobs" | grep -c '^[0-9a-f]\{64\}$')" -le 3 ] || fail "pieces left behind: $(ls "$blobs")"
out=$(chat '{"model":"split","messages":[{"role":"user","content":"parts"}]}')
echo "$out" | grep -q 'echo:parts' || fail "split model failed: $out"
grep -q "^split m-00001-of-00002.gguf first=2600 second=1200" "$FAKE_LOG" || fail "split parts not linked: $(cat "$FAKE_LOG")"
grep -q "^context=32768" "$FAKE_LOG" || fail "the model's context was not used: $(cat "$FAKE_LOG")"
grep -q "^context=8192" "$FAKE_LOG" || fail "the default context changed: $(cat "$FAKE_LOG")"
out=$(curl -s --max-time 5 --unix-socket "$work/run/api.sock" http://localhost/oculus/v1/models)
echo "$out" | grep -q '"debug_rank":20' || fail "debug_rank missing from the model list: $out"
[ "$(echo "$out" | grep -o '"debug_rank"' | wc -l)" = 1 ] || fail "debug_rank on a model without one: $out"
out=$(curl -s --max-time 5 --unix-socket "$work/run/api.sock" http://localhost/oculus/v1/catalog)
echo "$out" | grep -q '"context":32768,"debug_rank":20' || fail "catalog lacks context and debug_rank: $out"
sleep 4

# Quitting stops the model server too
kill $pid; wait $pid 2>/dev/null
[ "$(grep -c '^stop' "$FAKE_LOG")" = "$(grep -c '^start' "$FAKE_LOG")" ] || fail "model server left running at exit: $(cat "$FAKE_LOG")"
echo "run test passed"
