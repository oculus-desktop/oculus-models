#!/usr/bin/python3 -I
"""Writes an OCI image layout for a picture model: three files, each layer with a file name and a slot. usage: $1 dir, $2 tag"""
import hashlib, json, os, sys

root, tag = sys.argv[1], sys.argv[2]
blobs = os.path.join(root, "blobs", "sha256")
os.makedirs(blobs, exist_ok=True)

def blob(data, media, annotations=None):
    d = hashlib.sha256(data).hexdigest()
    with open(os.path.join(blobs, d), "wb") as f:
        f.write(data)
    r = {"mediaType": media, "digest": "sha256:" + d, "size": len(data)}
    if annotations:
        r["annotations"] = annotations
    return r

layers = []
for slot, name in (("diffusion_model", "pic-diffusion.gguf"), ("llm", "pic-encoder.gguf"), ("vae", "pic-vae.safetensors")):
    layers.append(blob(("fake " + slot + "\n").encode() * 50, "application/vnd.oculus.model.weights.v1",
                       {"org.opencontainers.image.title": name, "org.oculusdesktop.model.slot": slot}))
manifest = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": blob(b"{}", "application/vnd.oci.empty.v1+json"), "layers": layers}
m = blob(json.dumps(manifest).encode(), "application/vnd.oci.image.manifest.v1+json")
m["annotations"] = {"org.opencontainers.image.ref.name": tag}
with open(os.path.join(root, "oci-layout"), "w") as f:
    json.dump({"imageLayoutVersion": "1.0.0"}, f)
with open(os.path.join(root, "index.json"), "w") as f:
    json.dump({"schemaVersion": 2, "manifests": [m]}, f)
