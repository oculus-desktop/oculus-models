#!/bin/bash
# Two small models stay in memory together (typing in Code does not unload the chat model), and the one used last is the
# one the panel shows. usage: resident-test.sh DAEMON TESTDIR   (run inside dbus-run-session)
set -u
daemon=$1; here=$2
for tool in skopeo gdbus curl python3; do command -v $tool >/dev/null || { echo "$tool not installed"; exit 77; }; done

work=$(mktemp -d); trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
for m in tiny tiny2; do python3 -I "$here/make-oci.py" "$work/src/$m" stable || exit 1; done
export FAKE_LOG="$work/fake.log"
chmod +x "$here/fake-llama-server.py"

OCULUS_MODELS_LLAMA_SERVER="$here/fake-llama-server.py" OCULUS_MODELS_IDLE_SECONDS=60 \
OCULUS_MODELS_SOURCE_PREFIX="oci:$work/src/" "$daemon" --catalog "$here/test-catalog.json" \
    --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
sleep 0.3
fail() { echo "FAIL: $1"; echo "--- daemon"; cat "$work/log"; echo "--- fake"; cat "$FAKE_LOG" 2>/dev/null; exit 1; }
call() { gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --method com.oculusdesktop.Models1."$1" "${@:2}" 2>&1; }
chat() { curl -s --max-time 20 --unix-socket "$work/run/api.sock" -H 'Content-Type: application/json' -d "$1" http://localhost/v1/chat/completions; }

call Install tiny >/dev/null || fail "install tiny"
call Install tiny2 >/dev/null || fail "install tiny2"
chat '{"model":"tiny","messages":[{"role":"user","content":"one"}]}' | grep -q echo:one || fail "first model"
chat '{"model":"tiny2","messages":[{"role":"user","content":"two"}]}' | grep -q echo:two || fail "second model"
[ "$(grep -c '^start' "$FAKE_LOG")" = 2 ] || fail "second model did not start beside the first: $(cat "$FAKE_LOG")"
[ "$(grep -c '^stop' "$FAKE_LOG")" = 0 ] || fail "first model was stopped: $(cat "$FAKE_LOG")"
call GetLoaded | grep -q "'tiny2'" || fail "GetLoaded does not name the model used last"
# The first one answers again without a restart, and then it is the one shown
chat '{"model":"tiny","messages":[{"role":"user","content":"again"}]}' | grep -q echo:again || fail "first model again"
[ "$(grep -c '^start' "$FAKE_LOG")" = 2 ] || fail "first model restarted: $(cat "$FAKE_LOG")"
call GetLoaded | grep -q "'tiny'" || fail "GetLoaded does not follow the model used last"
echo "resident test passed"
