#!/bin/bash
# An install is visible while it runs and is shared: two requests make one download, /oculus/v1/installs and the D-Bus
# signal show its progress, "not installed" is never the answer meanwhile, and a cancelled or failed install is told as such.
# The mirror is a local registry that serves a 6 MB layer at 1 MB/s (slow-registry.py); nothing leaves this computer.
# usage: progress-test.sh DAEMON TESTDIR   (run inside dbus-run-session)
set -u
daemon=$1; here=$2
for c in skopeo gdbus curl python3; do command -v $c >/dev/null || { echo "$c not installed"; exit 77; }; done

work=$(mktemp -d)
trap 'kill $pid $reg $mon 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
python3 -I "$here/slow-registry.py" "$work/port" 6000000 1000000 pic tiny &
reg=$!
for i in $(seq 50); do [ -s "$work/port" ] && break; sleep 0.1; done
port=$(cat "$work/port")
printf '[[registry]]\nlocation="127.0.0.1:%s"\ninsecure=true\n' "$port" > "$work/registries.conf"

CONTAINERS_REGISTRIES_CONF="$work/registries.conf" OCULUS_MODELS_SOURCE_PREFIX="docker://127.0.0.1:$port/" \
    "$daemon" --catalog "$here/test-catalog.json" --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
[ -S "$work/run/api.sock" ] || { cat "$work/log"; echo "daemon did not start"; exit 1; }
sleep 0.3

call() { gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --method com.oculusdesktop.Models1."$1" "${@:2}" 2>&1; }
api() { curl -s --unix-socket "$work/run/api.sock" "$@"; }
fail() { echo "FAIL: $1"; cat "$work/log"; exit 1; }
# How many processes have this text in their command line (pgrep is not in the build chroot)
count_procs() {
    local n=0 c
    for c in /proc/[0-9]*/cmdline; do
        [ "$c" = "/proc/$$/cmdline" ] && continue
        tr '\0' ' ' < "$c" 2>/dev/null | grep -qF -- "$1" && n=$((n + 1))
    done
    echo "$n"
}
field() { python3 -I -c 'import json,sys; d=[i for i in json.load(sys.stdin)["installs"] if i["id"]==sys.argv[1]]; print(d[0][sys.argv[2]] if d else "")' "$1" "$2"; }

gdbus monitor --session --dest com.oculusdesktop.Models1 > "$work/signals" 2>&1 &
mon=$!
sleep 0.3

[ "$(api http://localhost/oculus/v1/installs)" = '{"installs":[]}' ] || fail "installs should start empty: $(api http://localhost/oculus/v1/installs)"
before=$(api -o /dev/null -w '%{http_code}' -X POST -d '{"prompt":"x"}' http://localhost/oculus/v1/images/generate)
[ "$before" = 404 ] || fail "a picture request with no model should be 404, got $before"

call StartInstall pic | grep -qi "error" && fail "StartInstall refused: $(call StartInstall pic)"
# the first answer comes back at once, and the install is listed
state=$(api http://localhost/oculus/v1/installs | field pic state)
case "$state" in queued|downloading) ;; *) fail "pic should be queued or downloading, is '$state'";; esac

# wait for bytes to arrive
ok=0
for i in $(seq 40); do
    json=$(api http://localhost/oculus/v1/installs)
    done_=$(echo "$json" | field pic done); total=$(echo "$json" | field pic total)
    if [ "${done_:-0}" -gt 0 ] && [ "$(echo "$json" | field pic state)" = downloading ]; then ok=1; break; fi
    sleep 0.2
done
[ $ok = 1 ] || fail "no progress seen: $json"
[ "$total" -ge 6000000 ] || fail "total should be the mirror's size, is $total"
[ "$done_" -lt "$total" ] || fail "done $done_ should be below total $total mid-install"
sleep 1.2
speed=$(api http://localhost/oculus/v1/installs | field pic speed)
[ "${speed:-0}" -gt 100000 ] || fail "speed should be about 1 MB/s, is '$speed'"

# a second request joins: one download, no error, and the blocking call returns when it is done
( call Install pic > "$work/join1" ) &
j1=$!
out=$(call StartInstall pic) || fail "second StartInstall failed: $out"
echo "$out" | grep -qi "busy\|already being" && fail "a second request must join, not fail: $out"
[ "$(count_procs "skopeo copy docker://127.0.0.1:$port/pic")" = 1 ] || fail "expected one download of pic, found $(count_procs "skopeo copy docker://127.0.0.1:$port/pic")"
[ "$(ls -d "$work/store"/.tmp-* | wc -l)" = 1 ] || fail "expected one temporary folder"

# "not installed" is not the answer while it installs
code=$(api -o "$work/409" -w '%{http_code}' -X POST -d '{"prompt":"x"}' http://localhost/oculus/v1/images/generate)
[ "$code" = 409 ] || fail "a picture request mid-install should be 409, got $code"
grep -q '"installing":"pic"' "$work/409" || fail "the 409 should name the install: $(cat "$work/409")"
# other kinds are unaffected
code=$(api -o /dev/null -w '%{http_code}' -X POST -d '{"prompt":"x"}' http://localhost/oculus/v1/music/generate)
[ "$code" = 404 ] || fail "a music request should still be 404, got $code"

wait $j1
grep -qi "error" "$work/join1" && fail "the joined Install should succeed: $(cat "$work/join1")"
[ "$(api http://localhost/oculus/v1/installs | field pic state)" = done ] || fail "pic should be done: $(api http://localhost/oculus/v1/installs)"
[ -f "$work/store/pic/installed.json" ] || fail "pic not installed"
[ "$(wc -c < "$work/store/pic/oci/$(ls -S "$work/store/pic/oci" | head -1)")" = 6000000 ] || fail "the layer is not whole"
n=$(grep -c "InstallProgress" "$work/signals")
[ "$n" -ge 4 ] || fail "expected several InstallProgress signals, saw $n"
grep -q '"state":"downloading"' "$work/signals" || fail "no downloading signal"
grep -q '"state":"verifying"' "$work/signals" || fail "no verifying signal"
grep -q '"state":"done"' "$work/signals" || fail "no done signal"
call StartInstall pic | grep -qi "already installed" || fail "an installed model should still be refused"

# an update starts and returns at once too, and only for an installed model
call StartUpdate tiny | grep -qi "not installed" || fail "an update of a model that is not installed should be refused"
call StartUpdate pic | grep -qi "error" && fail "StartUpdate of an installed model failed"
for i in $(seq 40); do [ "$(api http://localhost/oculus/v1/installs | field pic state)" = downloading ] && break; sleep 0.2; done
[ "$(api http://localhost/oculus/v1/installs | field pic state)" = downloading ] || fail "the update should be downloading"
[ -f "$work/store/pic/installed.json" ] || fail "the old copy must stay while the update downloads"
call CancelInstall pic >/dev/null
sleep 0.5
[ -f "$work/store/pic/installed.json" ] || fail "cancelling an update must leave the old copy"

# cancel
call StartInstall tiny >/dev/null || fail "StartInstall tiny failed"
sleep 1.5
call CancelInstall tiny | grep -qi "error" && fail "cancel failed"
sleep 0.5
[ "$(api http://localhost/oculus/v1/installs | field tiny state)" = "" ] || fail "a cancelled install should not stay listed"
[ ! -e "$work/store/.tmp-tiny" ] || fail "cancelled install left files"
[ "$(count_procs "skopeo copy docker://127.0.0.1:$port/tiny")" = 0 ] || fail "the download kept running"
grep -q '"state":"cancelled"' "$work/signals" || fail "no cancelled signal"
call CancelInstall tiny | grep -qi "not being installed" || fail "cancelling nothing should say so"

# a failure stays visible, with a reason, and installing again starts afresh
call StartInstall tiny2 >/dev/null
for i in $(seq 40); do [ "$(api http://localhost/oculus/v1/installs | field tiny2 state)" = failed ] && break; sleep 0.2; done
[ "$(api http://localhost/oculus/v1/installs | field tiny2 state)" = failed ] || fail "tiny2 should have failed: $(api http://localhost/oculus/v1/installs)"
[ -n "$(api http://localhost/oculus/v1/installs | field tiny2 message)" ] || fail "a failure needs a message"
call Install tiny2 | grep -qi "Could not download" || fail "a blocking Install should report the failure"
echo "progress test passed"
