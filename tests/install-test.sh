#!/bin/bash
# Runs the daemon on a private session bus and installs a test model from a local OCI layout.
# usage: install-test.sh DAEMON TESTDIR   (run inside dbus-run-session)
set -u
daemon=$1; here=$2
command -v skopeo >/dev/null || { echo "skopeo not installed"; exit 77; }
command -v gdbus >/dev/null || { echo "gdbus not installed"; exit 77; }
command -v curl >/dev/null || { echo "curl not installed"; exit 77; }

work=$(mktemp -d); trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
python3 -I "$here/make-oci.py" "$work/src/tiny" stable || exit 1
mkdir -p "$work/src/locked" && python3 -I "$here/make-oci.py" "$work/src/locked" stable

OCULUS_MODELS_SOURCE_PREFIX="oci:$work/src/" "$daemon" --catalog "$here/test-catalog.json" \
    --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
[ -S "$work/run/api.sock" ] || { cat "$work/log"; echo "daemon did not start"; exit 1; }
sleep 0.3

call() { gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --method com.oculusdesktop.Models1."$1" "${@:2}" 2>&1; }
fail() { echo "FAIL: $1"; cat "$work/log"; exit 1; }

[ "$(call ListInstalled)" = "(@as [],)" ] || fail "store should start empty: $(call ListInstalled)"
out=$(call Install tiny) || fail "install of tiny failed: $out"
[ -f "$work/store/tiny/installed.json" ] || fail "installed.json missing"
[ -f "$work/store/tiny/oci/manifest.json" ] || fail "OCI copy missing"
call ListInstalled | grep -q "'tiny'" || fail "tiny not listed"
curl -s --unix-socket "$work/run/api.sock" http://localhost/v1/models | grep -q '"id":"tiny"' || fail "tiny not served at /v1/models"
[ ! -e "$work/store/.tmp-tiny" ] || fail "temporary folder left behind"

# Installing again does not replace it; an update is its own call
call Install tiny | grep -qi "already installed" || fail "second install not refused"
[ "$(call CheckUpdates)" = "('[]',)" ] || fail "no update expected yet: $(call CheckUpdates)"
old=$(grep -o '"manifest_sha256":"[0-9a-f]*"' "$work/store/tiny/installed.json")
rm -rf "$work/src/tiny/blobs/sha256/"*; python3 -I "$here/make-oci.py" "$work/src/tiny" stable v2
call CheckUpdates | grep -q '"id":"tiny"' || fail "newer mirror copy not reported: $(call CheckUpdates)"
call CheckUpdates | grep -q '"installed_sha256":"[0-9a-f]\{64\}".*"mirror_sha256":"[0-9a-f]\{64\}"' || fail "digests missing: $(call CheckUpdates)"
[ "$(grep -o '"manifest_sha256":"[0-9a-f]*"' "$work/store/tiny/installed.json")" = "$old" ] || fail "checking replaced the model"
call Update nope | grep -qi "not installed" || fail "update of a model that is not installed not refused"
call Update tiny >/dev/null || fail "update failed"
[ "$(grep -o '"manifest_sha256":"[0-9a-f]*"' "$work/store/tiny/installed.json")" != "$old" ] || fail "update kept the old copy"
[ "$(call CheckUpdates)" = "('[]',)" ] || fail "still reports an update after updating"

call Install nope | grep -qi "Unknown model" || fail "unknown model not refused"
call Install locked | grep -qi "not mirrored" || fail "unmirrored model not refused"
call Install huge | grep -qi "does not fit" || fail "oversized model not refused"
[ "$(ls "$work/store")" = "tiny" ] || fail "refused installs left files: $(ls -A "$work/store")"

call Remove tiny >/dev/null || fail "remove failed"
[ ! -e "$work/store/tiny" ] || fail "tiny still on disk"
call Remove tiny | grep -qi "not installed" || fail "removing twice not refused"
echo "install test passed"
