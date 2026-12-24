#!/bin/bash
# Installs a model from the real mirror (ghcr.io/oculus-desktop/models) through the daemon, anonymously, and checks what
# came down. Downloads gigabytes, so it only runs when asked: OCULUS_TEST_MIRROR=<model id> (and OCULUS_TEST_MIRROR_KEY=<public
# key> to also check the signature the way an installed system does). usage: mirror-test.sh DAEMON TESTDIR (in dbus-run-session)
set -u
daemon=$1; here=$2
id=${OCULUS_TEST_MIRROR:-}
[ -n "$id" ] || { echo "set OCULUS_TEST_MIRROR=<model id> to run (downloads the model)"; exit 77; }
for c in skopeo gdbus python3 jq; do command -v $c >/dev/null || { echo "$c not installed"; exit 77; }; done
catalog="$here/../data/catalog.json"

work=$(mktemp -d); trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null; rm -rf "$work"' EXIT
fail() { echo "FAIL: $1"; exit 1; }
ref=docker://ghcr.io/oculus-desktop/models/$id:stable

# 1. Anyone can read it: no login
skopeo inspect --raw --no-creds "$ref" >/dev/null 2>&1 || fail "$ref cannot be read anonymously (is the package public?)"

# 2. Signed by the models key (what /etc/containers/policy.json makes of it)
if [ -n "${OCULUS_TEST_MIRROR_KEY:-}" ]; then
    mkdir "$work/reg"; printf 'docker:\n  ghcr.io/oculus-desktop/models:\n    use-sigstore-attachments: true\n' > "$work/reg/m.yaml"
    jq -n --arg key "$OCULUS_TEST_MIRROR_KEY" '{default:[{type:"reject"}],transports:{docker:{"":[{type:"insecureAcceptAnything"}],
        "ghcr.io/oculus-desktop/models":[{type:"sigstoreSigned",keyPath:$key,signedIdentity:{type:"matchRepository"}}]}}}' > "$work/policy.json"
    skopeo --policy "$work/policy.json" --registries.d "$work/reg" copy "$ref" "dir:$work/signed" >/dev/null 2>"$work/err" \
        || fail "the signature policy refused $id: $(cat "$work/err")"
    rm -rf "$work/signed"
fi

# 3. Install it through the daemon with the real catalog
"$daemon" --catalog "$catalog" --socket "$work/run/api.sock" --store "$work/store" 2>"$work/log" &
pid=$!
for i in $(seq 50); do [ -S "$work/run/api.sock" ] && break; sleep 0.1; done
[ -S "$work/run/api.sock" ] || { cat "$work/log"; fail "daemon did not start"; }
sleep 0.3
out=$(gdbus call --session --dest com.oculusdesktop.Models1 --object-path /com/oculusdesktop/Models1 \
    --timeout 3000 --method com.oculusdesktop.Models1.Install "$id" 2>&1) || fail "install failed: $out"
oci="$work/store/$id/oci"
[ -f "$oci/manifest.json" ] || fail "no manifest after install: $out"

# 4. What came down: weights that are a GGUF file, the licence, and where it came from
python3 -I - "$oci" <<'PY' || exit 1
import json, os, sys
oci = sys.argv[1]
m = json.load(open(os.path.join(oci, "manifest.json")))
def blob(layer): return os.path.join(oci, layer["digest"].split(":")[1])
kinds = {l["mediaType"]: l for l in m["layers"]}
w = next((l for t, l in kinds.items() if "weights" in t), None)
if not w: sys.exit("FAIL: no weights layer")
if open(blob(w), "rb").read(4) != b"GGUF": sys.exit("FAIL: the weights are not a GGUF file")
if os.path.getsize(blob(w)) != w["size"]: sys.exit("FAIL: weights size differs from the manifest")
lic = next((l for t, l in kinds.items() if "licence" in t), None)
if not lic: sys.exit("FAIL: the licence is not shipped with the model")
if b"Apache License" not in open(blob(lic), "rb").read() and b"MIT License" not in open(blob(lic), "rb").read():
    sys.exit("FAIL: the licence layer is not a known licence text")
src = next((l for l in m["layers"] if l.get("annotations", {}).get("org.opencontainers.image.title") == "SOURCES.json"), None)
if not src: sys.exit("FAIL: no SOURCES.json")
print("weights %d bytes, licence ok, source:" % w["size"], json.load(open(blob(src))).get("source", "?"))
PY
curl -s --unix-socket "$work/run/api.sock" http://localhost/v1/models | grep -q "\"id\":\"$id\"" || fail "$id not served after install"
echo "mirror test passed for $id"
