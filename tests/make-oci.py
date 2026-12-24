#!/usr/bin/python3 -I
"""Writes a tiny OCI image layout (one model "layer") to $1, tagged $2, for the install test."""
import hashlib, json, os, sys

root, tag = sys.argv[1], sys.argv[2]
blobs = os.path.join(root, "blobs", "sha256")
os.makedirs(blobs, exist_ok=True)

def blob(data, media):
    d = hashlib.sha256(data).hexdigest()
    with open(os.path.join(blobs, d), "wb") as f:
        f.write(data)
    return {"mediaType": media, "digest": "sha256:" + d, "size": len(data)}

config = blob(b"{}", "application/vnd.oci.empty.v1+json")
if len(sys.argv) > 3 and sys.argv[3] == "openvino":
    # an OpenVINO model is several named files, not one GGUF
    layers = []
    for name in ("openvino_model.xml", "openvino_model.bin", "openvino_tokenizer.xml"):
        layer = blob(("not really " + name + "\n").encode() * 10, "application/vnd.oculus.model.weights.v1")
        layer["annotations"] = {"org.opencontainers.image.title": name}
        layers.append(layer)
elif len(sys.argv) > 3 and sys.argv[3] == "split":
    # a split GGUF of two files, the first of them cut into three pieces by the mirror
    parts = [b"first part of the weights\n" * 100, b"second part\n" * 100]
    layers = []
    whole = hashlib.sha256(parts[0]).hexdigest()
    step = len(parts[0]) // 3 + 1
    for i in range(3):
        layer = blob(parts[0][i * step:(i + 1) * step], "application/vnd.oculus.model.weights.v1")
        layer["annotations"] = {"org.opencontainers.image.title": "m-00001-of-00002.gguf",
                                "org.oculusdesktop.model.part": "%d/3" % (i + 1),
                                "org.oculusdesktop.model.file.sha256": whole}
        layers.append(layer)
    layer = blob(parts[1], "application/vnd.oculus.model.weights.v1")
    layer["annotations"] = {"org.opencontainers.image.title": "m-00002-of-00002.gguf"}
    layers.append(layer)
else:
    body = b"newer weights\n" if len(sys.argv) > 3 and sys.argv[3] == "v2" else b"not really weights\n"
    layers = [blob(body * 100, "application/vnd.oculus.model.weights.v1")]
manifest = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": config, "layers": layers}
m = blob(json.dumps(manifest).encode(), "application/vnd.oci.image.manifest.v1+json")
m["annotations"] = {"org.opencontainers.image.ref.name": tag}
with open(os.path.join(root, "oci-layout"), "w") as f:
    json.dump({"imageLayoutVersion": "1.0.0"}, f)
with open(os.path.join(root, "index.json"), "w") as f:
    json.dump({"schemaVersion": 2, "manifests": [m]}, f)
