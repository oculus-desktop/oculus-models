namespace OculusModels {

errordomain RunError {
    NOT_INSTALLED,
    NOT_IN_CATALOG,
    NO_PLACEMENT,
    NO_WEIGHTS,
    START_FAILED
}

// Runs one model at a time in a llama-server child on a private Unix socket, and unloads it after it has been idle.
// The model is picked per request, so a change of model waits for running requests and then swaps.
public class Runner : Object {
    public Catalog catalog { get; construct; }
    public Hardware hardware { get; construct; }
    public Store store { get; construct; }
    public string run_dir { get; construct; }
    public uint idle_seconds { get; set; default = 30; }

    Subprocess? proc = null;
    string? loaded_id = null;
    string loaded_device = "";

    // The model loaded or unloaded (the panel indicator follows this)
    public signal void changed ();
    Soup.Session? session = null;
    uint idle_source = 0;
    uint active = 0;
    bool locked = false;

    public Runner (Catalog catalog, Hardware hardware, Store store, string run_dir) {
        Object (catalog: catalog, hardware: hardware, store: store, run_dir: run_dir);
        var idle = Environment.get_variable ("OCULUS_MODELS_IDLE_SECONDS");
        if (idle != null) idle_seconds = (uint) int.parse (idle);
    }

    public string? loaded () {
        return loaded_id;
    }

    // "gpu", "gpu-offload", "cpu" or "npu" for the loaded model; empty when none is loaded
    public string device () {
        return loaded_device;
    }

    // Picks the model for a request: the named one, or the only one installed.
    public string? resolve (string? requested) {
        if (requested != null && requested != "") return requested;
        var ids = store.installed ();
        return ids.length == 1 ? ids[0] : null;
    }

    // Returns the session to talk to the running server. Call release () when the request is done.
    public async Soup.Session acquire (string id) throws Error {
        yield take_lock ();
        try {
            if (!store.is_installed (id)) throw new RunError.NOT_INSTALLED ("%s is not installed", id);
            if (loaded_id != id) {
                while (active > 0) {
                    Timeout.add (100, acquire.callback);
                    yield;
                }
                yield stop_server ();
                yield start_server (id);
            }
            active++;
            if (idle_source != 0) {
                Source.remove (idle_source);
                idle_source = 0;
            }
            return session;
        } finally {
            give_lock ();
        }
    }

    public void release () {
        if (active > 0) active--;
        if (active == 0 && proc != null) {
            if (idle_source != 0) Source.remove (idle_source);
            idle_source = Timeout.add_seconds (idle_seconds, () => {
                idle_source = 0;
                if (active == 0) stop_server.begin ();
                return Source.REMOVE;
            });
        }
    }

    public async void shutdown () {
        if (idle_source != 0) {
            Source.remove (idle_source);
            idle_source = 0;
        }
        yield stop_server ();
    }

    async void take_lock () {
        while (locked) {
            Timeout.add (20, take_lock.callback);
            yield;
        }
        locked = true;
    }

    void give_lock () {
        locked = false;
    }

    string weights_path (string id) throws Error {
        var dir = Path.build_filename (store.path_of (id), "oci");
        var parser = new Json.Parser ();
        parser.load_from_file (Path.build_filename (dir, "manifest.json"));
        foreach (var node in parser.get_root ().get_object ().get_array_member ("layers").get_elements ()) {
            var layer = node.get_object ();
            if (layer.get_string_member ("mediaType").contains ("weights")) {
                var digest = layer.get_string_member ("digest");
                return Path.build_filename (dir, digest.substring (digest.index_of (":") + 1));
            }
        }
        throw new RunError.NO_WEIGHTS ("%s has no weights", id);
    }

    // An OpenVINO model is an artifact of files named as OpenVINO expects (openvino_model.xml, the tokenizer, and so on),
    // not one GGUF. Link them under their own names in a folder beside the store's blobs and return it; null for a GGUF model.
    string? openvino_dir (string id) throws Error {
        var oci = Path.build_filename (store.path_of (id), "oci");
        var parser = new Json.Parser ();
        parser.load_from_file (Path.build_filename (oci, "manifest.json"));
        var layers = parser.get_root ().get_object ().get_array_member ("layers");
        bool found = false;
        foreach (var node in layers.get_elements ()) {
            var layer = node.get_object ();
            if (layer.has_member ("annotations") &&
                layer.get_object_member ("annotations").get_string_member_with_default ("org.opencontainers.image.title", "") == "openvino_model.xml") {
                found = true;
            }
        }
        if (!found) return null;
        var dir = Path.build_filename (store.path_of (id), "openvino");
        Store.remove_tree (dir);
        DirUtils.create_with_parents (dir, 0700);
        foreach (var node in layers.get_elements ()) {
            var layer = node.get_object ();
            if (!layer.has_member ("annotations")) continue;
            var title = layer.get_object_member ("annotations").get_string_member_with_default ("org.opencontainers.image.title", "");
            if (title == "") continue;
            var digest = layer.get_string_member ("digest");
            if (FileUtils.symlink (Path.build_filename ("..", "oci", digest.substring (digest.index_of (":") + 1)),
                                   Path.build_filename (dir, Path.get_basename (title))) != 0) {
                throw new RunError.START_FAILED ("Could not link %s", title);
            }
        }
        return dir;
    }

    async void start_server (string id) throws Error {
        var m = catalog.find (id);
        if (m == null) throw new RunError.NOT_IN_CATALOG ("%s is not in the catalog", id);
        var fit = Fit.check (m, hardware, catalog);
        string gpu_layers;
        switch (fit.placement) {
            case Placement.GPU: gpu_layers = "999"; break;
            case Placement.GPU_OFFLOAD: gpu_layers = "auto"; break;
            case Placement.CPU: gpu_layers = "0"; break;
            // llama.cpp runs on the GPU or CPU; a model laid out for OpenVINO is the one that runs on the NPU (see openvino_dir)
            case Placement.NPU: gpu_layers = hardware.best_vram () >= m.vram_bytes ? "999" : "0"; break;
            default: throw new RunError.NO_PLACEMENT ("%s: %s", m.name, fit.reason);
        }

        var ov = openvino_dir (id);
        DirUtils.create_with_parents (run_dir, 0700);
        var sock = Path.build_filename (run_dir, "llama.sock");
        FileUtils.unlink (sock);

        var ctx = Environment.get_variable ("OCULUS_MODELS_CONTEXT") ?? "8192";
        var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_SILENCE);
        if (ov != null) {
            // OpenVINO runs the NPU, the GPU or the CPU; a model laid out for it goes to the NPU when there is one
            var device = hardware.npu ? "NPU" : (fit.placement == Placement.CPU ? "CPU" : "GPU");
            var helper = Environment.get_variable ("OCULUS_MODELS_OPENVINO") ?? "oculus-models-openvino";
            proc = launcher.spawnv ({ helper, "--model", ov, "--device", device, "--listen", sock, "--alias", id,
                                      "--context", Environment.get_variable ("OCULUS_MODELS_NPU_CONTEXT") ?? "4096" });
            if (device == "NPU") fit.placement = Placement.NPU;
        } else {
            var path = weights_path (id);
            var binary = Environment.get_variable ("OCULUS_MODELS_LLAMA_SERVER") ?? "llama-server";
            proc = launcher.spawnv ({ binary, "-m", path, "--alias", id, "--host", sock, "--no-webui", "--jinja",
                                      "-c", ctx, "-ngl", gpu_layers });
        }

        // get_if_exited () may only be asked once the child has exited, so watch for the exit instead
        var child = proc;
        bool exited = false;
        child.wait_async.begin (null, (obj, res) => {
            try { child.wait_async.end (res); } catch (Error e) {}
            exited = true;
        });

        var s = (Soup.Session) Object.new (typeof (Soup.Session), "remote-connectable", new UnixSocketAddress (sock), null);
        for (int i = 0; i < 1200; i++) {
            if (exited) {
                proc = null;
                throw new RunError.START_FAILED ("The model server for %s stopped while loading", m.name);
            }
            if (FileUtils.test (sock, FileTest.EXISTS)) {
                try {
                    var msg = new Soup.Message ("GET", "http://localhost/health");
                    yield s.send_and_read_async (msg, Priority.DEFAULT, null);
                    if (msg.status_code == 200) {
                        session = s;
                        loaded_id = id;
                        loaded_device = fit.placement.to_string ();
                        changed ();
                        return;
                    }
                } catch (Error e) {
                    // Not accepting yet.
                }
            }
            Timeout.add (100, start_server.callback);
            yield;
        }
        proc.force_exit ();
        proc = null;
        throw new RunError.START_FAILED ("%s took too long to load", m.name);
    }

    async void stop_server () {
        if (proc == null) return;
        var p = proc;
        proc = null;
        loaded_id = null;
        loaded_device = "";
        changed ();
        session = null;
        p.send_signal (Posix.Signal.TERM);
        var timeout = Timeout.add_seconds (10, () => {
            p.force_exit ();
            return Source.REMOVE;
        });
        try {
            yield p.wait_async ();
        } catch (Error e) {}
        Source.remove (timeout);
        FileUtils.unlink (Path.build_filename (run_dir, "llama.sock"));
    }
}

}
