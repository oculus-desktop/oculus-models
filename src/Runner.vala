namespace OculusModels {

errordomain RunError {
    NOT_INSTALLED,
    NOT_IN_CATALOG,
    NO_PLACEMENT,
    NO_WEIGHTS,
    START_FAILED
}

// One model server that is running: its process, the socket it listens on, and how many requests are using it
class Resident : Object {
    public string id;
    public string device = "";
    public Subprocess proc;
    public Soup.Session session;
    public string sock;
    public uint active = 0;
    public uint idle_source = 0;
    public int64 used = 0;
    public uint64 ram = 0;
    public uint64 vram = 0;
}

// Runs models in llama-server (or OpenVINO) children on private Unix sockets, and unloads each after it has been idle.
// The model is picked per request. Two models stay in memory together when they are small enough to fit beside each other
// (a chat model and a completion model, so typing in Code does not unload the chat); otherwise a change of model waits
// for running requests and then swaps.
public class Runner : Object {
    public Catalog catalog { get; construct; }
    public Hardware hardware { get; construct; }
    public Store store { get; construct; }
    public string run_dir { get; construct; }
    public uint idle_seconds { get; set; default = 30; }
    // How many models may be in memory together
    public uint max_resident { get; set; default = 2; }

    GenericArray<Resident> residents = new GenericArray<Resident> ();

    // The model loaded or unloaded (the panel indicator follows this)
    public signal void changed ();
    bool locked = false;

    public Runner (Catalog catalog, Hardware hardware, Store store, string run_dir) {
        Object (catalog: catalog, hardware: hardware, store: store, run_dir: run_dir);
        var idle = Environment.get_variable ("OCULUS_MODELS_IDLE_SECONDS");
        if (idle != null) idle_seconds = (uint) int.parse (idle);
        var many = Environment.get_variable ("OCULUS_MODELS_MAX_RESIDENT");
        if (many != null) max_resident = (uint) int.max (1, int.parse (many));
    }

    // The model used last (the panel indicator shows one)
    Resident? newest () {
        Resident? best = null;
        foreach (var r in residents) {
            if (best == null || r.used > best.used) best = r;
        }
        return best;
    }

    public string? loaded () {
        var r = newest ();
        return r != null ? r.id : null;
    }

    // "gpu", "gpu-offload", "cpu" or "npu" for the model used last; empty when none is loaded
    public string device () {
        var r = newest ();
        return r != null ? r.device : "";
    }

    // Every model in memory
    public string[] loaded_all () {
        string[] ids = {};
        foreach (var r in residents) ids += r.id;
        return ids;
    }

    Resident? find (string id) {
        foreach (var r in residents) {
            if (r.id == id) return r;
        }
        return null;
    }

    // Picks the model for a request: the named one, or the only one installed.
    public string? resolve (string? requested) {
        if (requested != null && requested != "") return requested;
        var ids = store.installed ();
        return ids.length == 1 ? ids[0] : null;
    }

    // What is left of this computer once the models in memory (except the ones named in skip) have their share
    Hardware left_over (GenericArray<Resident> keep) {
        var hw = new Hardware ();
        hw.npu = hardware.npu;
        hw.power = hardware.power;
        uint64 ram = 0, vram = 0;
        foreach (var r in keep) {
            ram += r.ram;
            vram += r.vram;
        }
        hw.ram_bytes = hardware.ram_bytes > ram ? hardware.ram_bytes - ram : 0;
        foreach (var g in hardware.gpus) {
            var gpu = new Gpu ();
            gpu.name = g.name;
            gpu.vendor = g.vendor;
            gpu.vram_bytes = g.vram_bytes > vram ? g.vram_bytes - vram : 0;
            hw.gpus.add (gpu);
        }
        return hw;
    }

    // Returns the session to talk to the running server. Call release (id) when the request is done.
    public async Soup.Session acquire (string id) throws Error {
        yield take_lock ();
        try {
            if (!store.is_installed (id)) throw new RunError.NOT_INSTALLED ("%s is not installed", id);
            var r = find (id);
            if (r == null) {
                var m = catalog.find (id);
                if (m == null) throw new RunError.NOT_IN_CATALOG ("%s is not in the catalog", id);
                // Which of the models in memory can stay: all of them when this one still fits beside them
                var keep = new GenericArray<Resident> ();
                foreach (var other in residents) keep.add (other);
                if (keep.length >= max_resident ||
                    Fit.check (m, left_over (keep), catalog).placement != m_best_placement (m)) {
                    keep = new GenericArray<Resident> ();
                }
                // The rest are stopped once nobody is using them
                var stop = new GenericArray<Resident> ();
                foreach (var other in residents) {
                    bool kept = false;
                    foreach (var k in keep) if (k == other) kept = true;
                    if (!kept) stop.add (other);
                }
                foreach (var other in stop) {
                    while (other.active > 0) {
                        Timeout.add (100, acquire.callback);
                        yield;
                    }
                    yield stop_server (other);
                }
                r = yield start_server (id);
            }
            r.active++;
            r.used = GLib.get_monotonic_time ();
            if (r.idle_source != 0) {
                Source.remove (r.idle_source);
                r.idle_source = 0;
            }
            return r.session;
        } finally {
            give_lock ();
        }
    }

    // Where this model would run with the whole computer to itself
    Placement m_best_placement (ModelInfo m) {
        return Fit.check (m, hardware, catalog).placement;
    }

    public void release (string id) {
        var r = find (id);
        if (r == null) return;
        if (r.active > 0) r.active--;
        if (r.active == 0) {
            if (r.idle_source != 0) Source.remove (r.idle_source);
            r.idle_source = Timeout.add_seconds (idle_seconds, () => {
                r.idle_source = 0;
                if (r.active == 0) stop_server.begin (r);
                return Source.REMOVE;
            });
        }
    }

    public async void shutdown () {
        var all = new GenericArray<Resident> ();
        foreach (var r in residents) all.add (r);
        foreach (var r in all) yield stop_server (r);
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

    // The GGUF file llama-server is given. Most models are one weights layer. A model published as a split GGUF has one layer
    // per part (named *-00001-of-00003.gguf and so on), which llama.cpp finds by their names, so they are linked under them.
    // A file the mirror cut into pieces was joined by the installer into a blob named by the whole file's checksum.
    string weights_path (string id) throws Error {
        var oci = Path.build_filename (store.path_of (id), "oci");
        var files = Weights.of (oci);
        if (files.length == 0) throw new RunError.NO_WEIGHTS ("%s has no weights", id);
        if (files.length == 1) return Path.build_filename (oci, files[0].blob);
        var dir = Path.build_filename (store.path_of (id), "gguf");
        Store.remove_tree (dir);
        DirUtils.create_with_parents (dir, 0700);
        string? first = null;
        foreach (var f in files) {
            var link = Path.build_filename (dir, Path.get_basename (f.name));
            if (FileUtils.symlink (Path.build_filename ("..", "oci", f.blob), link) != 0) {
                throw new RunError.START_FAILED ("Could not link %s", f.name);
            }
            if (first == null || link.contains ("-00001-of-")) first = link;
        }
        return first;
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

    async Resident start_server (string id) throws Error {
        var m = catalog.find (id);
        if (m == null) throw new RunError.NOT_IN_CATALOG ("%s is not in the catalog", id);
        var beside = new GenericArray<Resident> ();
        foreach (var other in residents) beside.add (other);
        var free = left_over (beside);
        var fit = Fit.check (m, free, catalog);
        if (fit.placement == Placement.NONE) throw new RunError.NO_PLACEMENT ("%s: %s", m.name, fit.reason);
        // llama.cpp runs on the GPU or CPU; a model laid out for OpenVINO is the one that runs on the NPU (see openvino_dir)
        var gpu_layers = Fit.gpu_layers (fit.placement, free.best_vram () >= m.vram_bytes);

        var ov = openvino_dir (id);
        DirUtils.create_with_parents (run_dir, 0700);
        var sock = Path.build_filename (run_dir, "llama-%s.sock".printf (id));
        FileUtils.unlink (sock);

        var ctx = Environment.get_variable ("OCULUS_MODELS_CONTEXT") ?? m.context.to_string ();
        var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_SILENCE);
        Subprocess proc_new;
        if (ov != null) {
            // OpenVINO runs the NPU, the GPU or the CPU; a model laid out for it goes to the NPU when there is one
            var device = hardware.npu ? "NPU" : (fit.placement == Placement.CPU ? "CPU" : "GPU");
            var helper = Environment.get_variable ("OCULUS_MODELS_OPENVINO") ?? "oculus-models-openvino";
            proc_new = launcher.spawnv ({ helper, "--model", ov, "--device", device, "--listen", sock, "--alias", id,
                                      "--context", Environment.get_variable ("OCULUS_MODELS_NPU_CONTEXT") ?? "4096" });
            if (device == "NPU") fit.placement = Placement.NPU;
        } else {
            var path = weights_path (id);
            var binary = Environment.get_variable ("OCULUS_MODELS_LLAMA_SERVER") ?? "llama-server";
            string[] argv = { binary, "-m", path, "--alias", id, "--host", sock, "--no-webui", "--jinja",
                             "-c", ctx, "-ngl", gpu_layers };
            proc_new = launcher.spawnv (argv);
        }

        // get_if_exited () may only be asked once the child has exited, so watch for the exit instead
        var child = proc_new;
        bool exited = false;
        child.wait_async.begin (null, (obj, res) => {
            try { child.wait_async.end (res); } catch (Error e) {}
            exited = true;
        });

        var s = (Soup.Session) Object.new (typeof (Soup.Session), "remote-connectable", new UnixSocketAddress (sock), null);
        // Two minutes, and more for a large model: tens of gigabytes take a while to read from a slow drive
        var tries = 1200 + (int) (m.download_bytes / GIB) * 100;
        for (int i = 0; i < tries; i++) {
            if (exited) {
                throw new RunError.START_FAILED ("The model server for %s stopped while loading", m.name);
            }
            if (FileUtils.test (sock, FileTest.EXISTS)) {
                try {
                    var msg = new Soup.Message ("GET", "http://localhost/health");
                    yield s.send_and_read_async (msg, Priority.DEFAULT, null);
                    if (msg.status_code == 200) {
                        var r = new Resident ();
                        r.id = id;
                        r.proc = proc_new;
                        r.session = s;
                        r.sock = sock;
                        r.device = fit.placement.to_string ();
                        r.ram = m.ram_bytes;
                        r.vram = (fit.placement == Placement.GPU || fit.placement == Placement.GPU_OFFLOAD) ? m.vram_bytes : 0;
                        r.used = GLib.get_monotonic_time ();
                        residents.add (r);
                        changed ();
                        return r;
                    }
                } catch (Error e) {
                    // Not accepting yet.
                }
            }
            Timeout.add (100, start_server.callback);
            yield;
        }
        proc_new.force_exit ();
        throw new RunError.START_FAILED ("%s took too long to load", m.name);
    }

    async void stop_server (Resident r) {
        if (r.idle_source != 0) {
            Source.remove (r.idle_source);
            r.idle_source = 0;
        }
        residents.remove (r);
        changed ();
        var p = r.proc;
        p.send_signal (Posix.Signal.TERM);
        var timeout = Timeout.add_seconds (10, () => {
            p.force_exit ();
            return Source.REMOVE;
        });
        try {
            yield p.wait_async ();
        } catch (Error e) {}
        Source.remove (timeout);
        FileUtils.unlink (r.sock);
    }
}

}
