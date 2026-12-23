#!/bin/bash
# With AI turned off the service refuses everything except saying that it is off. usage: disabled-test.sh DAEMON TESTDIR
set -u
daemon=$1; here=$2
for tool in gdbus curl; do command -v $tool >/dev/null || { echo "$tool not installed"; exit 77; }; done
work=$(mktemp -d); trap 'kill $pid 2>/dev/null; rm -rf "$work"' EXIT
OCULUS_MODELS_AI_ENABLED=0 "$daemon" --catalog "$here/test-catalog.json" --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
sleep 0.3
fail() { echo "FAIL: $1"; cat "$work/log"; exit 1; }
get() { curl -s --max-time 10 --unix-socket "$work/run/api.sock" -w ' [%{http_code}]' "http://localhost$1"; }

out=$(get /oculus/v1/status)
echo "$out" | grep -q '"enabled":false' || fail "status does not say it is off: $out"
for path in /v1/models /oculus/v1/catalog /oculus/v1/hardware /api/tags; do
    out=$(get $path)
    echo "$out" | grep -q '\[403\]' || fail "$path answered while AI is off: $out"
    echo "$out" | grep -q 'ai_disabled' || fail "$path gave no reason: $out"
done
out=$(curl -s --unix-socket "$work/run/api.sock" -w ' [%{http_code}]' -H 'Content-Type: application/json' \
    -d '{"model":"tiny","messages":[{"role":"user","content":"hi"}]}' http://localhost/v1/chat/completions)
echo "$out" | grep -q '\[403\]' || fail "chat answered while AI is off: $out"
out=$(gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --method com.oculusdesktop.Models1.Install tiny 2>&1)
echo "$out" | grep -qi "turned off" || fail "install was not refused: $out"
[ ! -e "$work/store/tiny" ] || fail "a model was installed while AI is off"
echo "disabled test passed"
