#!/bin/bash
# The per-app model choices through /oculus/v1/prefs, kept in a file and in GSettings, across a restart.
# usage: prefs-test.sh DAEMON TESTDIR
set -u
daemon=$1; here=$2
command -v python3 >/dev/null || exit 77
pid=""; work=$(mktemp -d); trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
start() {
    [ -n "$pid" ] && { kill $pid 2>/dev/null; wait $pid 2>/dev/null; }
    rm -f "$work/run/api.sock"
    OCULUS_MODELS_PROC_ROOT="$work/proc" XDG_CONFIG_HOME="$work/cfg" "$@" \
        "$daemon" --catalog "$here/test-catalog.json" --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
    pid=$!
    for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
    sleep 0.3
}
fail() { echo "FAIL: $1"; cat "$work/log"; exit 1; }

# Without the schema: a file under the config folder
start env GSETTINGS_BACKEND=memory
python3 -I "$here/prefs-test.py" "$work/run/api.sock" "$work/proc" first || fail "file store, first run"
start env GSETTINGS_BACKEND=memory
python3 -I "$here/prefs-test.py" "$work/run/api.sock" "$work/proc" second || fail "file store, after restart"

# With the schema: GSettings (a keyfile backend in the private config folder keeps it across the restart)
if command -v glib-compile-schemas >/dev/null; then
    mkdir -p "$work/schemas"; cp "$here/../data/com.oculusdesktop.ai.gschema.xml" "$work/schemas/"
    glib-compile-schemas "$work/schemas"
    rm -rf "$work/cfg" "$work/proc"
    start env GSETTINGS_SCHEMA_DIR="$work/schemas" GSETTINGS_BACKEND=keyfile
    python3 -I "$here/prefs-test.py" "$work/run/api.sock" "$work/proc" first || fail "gsettings, first run"
    start env GSETTINGS_SCHEMA_DIR="$work/schemas" GSETTINGS_BACKEND=keyfile
    python3 -I "$here/prefs-test.py" "$work/run/api.sock" "$work/proc" second || fail "gsettings, after restart"
fi
echo "prefs test passed"
