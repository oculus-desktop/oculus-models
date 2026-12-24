namespace OculusModels {

errordomain InstallError {
    UNKNOWN_MODEL,
    DOES_NOT_FIT,
    NO_MIRROR,
    BUSY,
    ALREADY_INSTALLED,
    NOT_INSTALLED,
    COPY_FAILED,
    CANCELLED,
    NOT_INSTALLING
}

// One install as the service knows it, for the route, the D-Bus method and the signal
public class InstallInfo : Object {
    public string id;
    public string name;
    // queued, downloading, verifying, done or failed
    public string state = "queued";
    public int64 done = 0;
    public int64 total;
    // bytes a second, smoothed
    public double speed = 0;
    public string message = "";
    public bool cancelled = false;
    public Subprocess? proc = null;

    public InstallInfo (string id, string name, int64 total) {
        this.id = id;
        this.name = name;
        this.total = total;
    }

    public bool active () {
        return state == "queued" || state == "downloading" || state == "verifying";
    }

    public Json.Node to_json (string? as_state = null) {
        var b = new Json.Builder ();
        b.begin_object ();
        b.set_member_name ("id").add_string_value (id);
        b.set_member_name ("name").add_string_value (name);
        b.set_member_name ("state").add_string_value (as_state ?? state);
        b.set_member_name ("done").add_int_value (done);
        b.set_member_name ("total").add_int_value (total);
        b.set_member_name ("speed").add_int_value ((int64) speed);
        b.set_member_name ("message").add_string_value (message);
        b.end_object ();
        return b.get_root ();
    }

    public string to_text () {
        return to_text_as (null);
    }

    public string to_text_as (string? as_state) {
        var gen = new Json.Generator ();
        gen.root = to_json (as_state);
        return gen.to_data (null);
    }
}

// Pulls a model from the mirror (an OCI artifact on ghcr) with skopeo into the store.
// The reference is built here from the catalog id, never taken from a caller.
public class Installer : Object {
    public Catalog catalog { get; construct; }
    public Hardware hardware { get; construct; }
    public Store store { get; construct; }
    public string source_prefix { get; construct; }

    public signal void state_changed (string id, string state, string message);
    // Progress of one install as JSON (see installs_json), about twice a second while it downloads
    public signal void progress (string id, string json);
    // An install is over: its id, and why it failed (null when it worked)
    public signal void finished (string id, string? error);

    HashTable<string, InstallInfo> installs = new HashTable<string, InstallInfo> (str_hash, str_equal);

    public Installer (Catalog catalog, Hardware hardware, Store store) {
        Object (catalog: catalog, hardware: hardware, store: store,
                source_prefix: Environment.get_variable ("OCULUS_MODELS_SOURCE_PREFIX") ?? "docker://ghcr.io/oculus-desktop/models/");
    }

    public string reference (ModelInfo m) {
        var tag = Environment.get_variable ("OCULUS_MODELS_TAG") ?? "stable";
        return "%s%s:%s".printf (source_prefix, m.id, tag);
    }

    // The manifest digest the mirror serves now for a model, without downloading any weights
    public async string? mirror_digest (ModelInfo m) {
        try {
            var proc = new Subprocess (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE,
                                       "skopeo", "inspect", "--raw", reference (m));
            string? raw;
            yield proc.communicate_utf8_async (null, null, out raw, null);
            if (!proc.get_successful () || raw == null || raw == "") return null;
            return Checksum.compute_for_data (ChecksumType.SHA256, raw.data);
        } catch (Error e) {
            return null;
        }
    }

    // The bytes a download of this model is: its layers and config, from the mirror's manifest; 0 when it cannot be read
    async int64 mirror_size (ModelInfo m) {
        try {
            var proc = new Subprocess (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE,
                                       "skopeo", "inspect", "--raw", reference (m));
            string? raw;
            yield proc.communicate_utf8_async (null, null, out raw, null);
            if (!proc.get_successful () || raw == null || raw == "") return 0;
            var o = Json.from_string (raw).get_object ();
            int64 total = 0;
            if (o.has_member ("config")) total += o.get_object_member ("config").get_int_member ("size");
            if (o.has_member ("layers")) {
                foreach (var l in o.get_array_member ("layers").get_elements ()) total += l.get_object ().get_int_member ("size");
            }
            return total;
        } catch (Error e) {
            return 0;
        }
    }

    // The installed models whose mirror copy has changed since they were installed, as JSON:
    // [{"id", "installed_sha256", "installed_at", "mirror_sha256"}]. A model is never replaced by this: an update only
    // happens when a person asks for it (update ()). Models whose mirror cannot be reached (offline) are left out.
    public async string updates_available () {
        var b = new Json.Builder ();
        b.begin_array ();
        foreach (var id in store.installed ()) {
            var m = catalog.find (id);
            var have = store.installed_digest (id);
            if (m == null || have == null || m.redistributable != "yes") continue;
            var now = yield mirror_digest (m);
            if (now == null || now == have) continue;
            b.begin_object ();
            b.set_member_name ("id").add_string_value (id);
            b.set_member_name ("installed_sha256").add_string_value (have);
            b.set_member_name ("installed_at").add_int_value (store.installed_at (id));
            b.set_member_name ("mirror_sha256").add_string_value (now);
            b.end_object ();
        }
        b.end_array ();
        return Json.to_string (b.get_root (), false);
    }

    // Replaces an installed model with the mirror's newer copy. The new copy is downloaded beside the old one first,
    // so a failed download leaves the old model as it was.
    public async void update (string id) throws Error {
        if (!store.is_installed (id)) throw new InstallError.NOT_INSTALLED ("%s is not installed", id);
        yield install (id, true);
    }

    // Starts an install and returns at once; the download goes on in the service. A request for a model that is already
    // installing joins that install, so a second app (or a second click) never starts a second download or fails.
    public void start (string id, bool replace = false) throws Error {
        var existing = installs.get (id);
        if (existing != null && existing.active ()) return;
        var m = catalog.find (id);
        if (m == null) throw new InstallError.UNKNOWN_MODEL ("Unknown model: %s", id);
        if (!replace && store.is_installed (id)) {
            throw new InstallError.ALREADY_INSTALLED ("%s is already installed; use Update to get a newer copy", m.name);
        }
        if (Fit.check (m, hardware, catalog).placement == Placement.NONE) {
            throw new InstallError.DOES_NOT_FIT ("%s does not fit this PC", m.name);
        }
        // Only models whose licence allows it are mirrored; others come from their own source, which is not built yet.
        if (m.redistributable != "yes") {
            throw new InstallError.NO_MIRROR ("%s is not mirrored yet", m.name);
        }
        var info = new InstallInfo (m.id, m.name, (int64) m.download_bytes);
        installs.set (id, info);
        announce (info);
        state_changed (id, "started", "");
        run.begin (info, m);
    }

    // Starts the install (or joins the running one) and returns when it has finished
    public async void install (string id, bool replace = false) throws Error {
        start (id, replace);
        yield wait (id);
    }

    // Returns when the install of a model is over; throws why when it failed or was cancelled. Returns at once when none runs.
    public async void wait (string id) throws Error {
        var info = installs.get (id);
        if (info != null && info.active ()) {
            string? why = null;
            ulong handler = 0;
            handler = finished.connect ((done_id, error) => {
                if (done_id != id) return;
                why = error;
                wait.callback ();
            });
            yield;
            disconnect (handler);
            if (why != null) throw new InstallError.COPY_FAILED ("%s", why);
        }
    }

    public void cancel (string id) throws Error {
        var info = installs.get (id);
        if (info == null || !info.active ()) throw new InstallError.NOT_INSTALLING ("%s is not being installed", id);
        info.cancelled = true;
        if (info.proc != null) info.proc.force_exit ();
    }

    // The installs as JSON: {"installs":[{id, name, state, done, total, speed, message}]}. state is queued, downloading,
    // verifying, done or failed. A finished or failed install stays listed until that model is installed again, so an app
    // that was not watching still learns how it ended.
    public string installs_json () {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("installs").begin_array ();
        foreach (var info in installs.get_values ()) b.add_value (info.to_json ());
        b.end_array ().end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        return gen.to_data (null);
    }

    public string[] active_ids () {
        string[] ids = {};
        foreach (var info in installs.get_values ()) {
            if (info.active ()) ids += info.id;
        }
        return ids;
    }

    public bool installing (string id) {
        var info = installs.get (id);
        return info != null && info.active ();
    }

    // The model of one of these kinds that is being installed, if any: why "no such model" must not be answered yet
    public string? installing_of_kind (string[] kinds) {
        foreach (var info in installs.get_values ()) {
            if (!info.active ()) continue;
            var m = catalog.find (info.id);
            if (m != null && m.kind in kinds) return info.id;
        }
        return null;
    }

    void announce (InstallInfo info) {
        progress (info.id, info.to_text ());
    }

    async void run (InstallInfo info, ModelInfo m) {
        var id = info.id;
        var tmp = Path.build_filename (store.root, ".tmp-" + id);
        uint tick = 0;
        try {
            Store.remove_tree (tmp);
            DirUtils.create_with_parents (tmp, 0700);
            var ref_ = reference (m);
            var dest_dir = Path.build_filename (tmp, "oci");
            // The mirror knows the real size; the catalog's is a rounded one
            var real = yield mirror_size (m);
            if (real > 0) info.total = real;
            if (info.cancelled) throw new InstallError.CANCELLED ("Cancelled.");
            var proc = new Subprocess (SubprocessFlags.STDERR_PIPE | SubprocessFlags.STDOUT_SILENCE,
                                       "skopeo", "copy", ref_, "dir:" + dest_dir);
            info.proc = proc;
            info.state = "downloading";
            var last_at = get_monotonic_time ();
            int64 last_done = 0;
            tick = Timeout.add (500, () => {
                var now = get_monotonic_time ();
                info.done = int64.min (dir_size (dest_dir), info.total > 0 ? info.total : int64.MAX);
                var seconds = (now - last_at) / 1000000.0;
                if (seconds > 0) {
                    var instant = (info.done - last_done) / seconds;
                    info.speed = info.speed > 0 ? 0.6 * info.speed + 0.4 * instant : instant;
                }
                last_at = now;
                last_done = info.done;
                announce (info);
                return Source.CONTINUE;
            });
            announce (info);
            string? err = null;
            yield proc.communicate_utf8_async (null, null, null, out err);
            Source.remove (tick);
            tick = 0;
            info.proc = null;
            if (info.cancelled) throw new InstallError.CANCELLED ("Cancelled.");
            if (!proc.get_successful ()) {
                throw new InstallError.COPY_FAILED ("Could not download %s: %s", m.name, (err ?? "").strip ());
            }
            info.state = "verifying";
            info.done = info.total;
            info.speed = 0;
            announce (info);
            yield Weights.join (dest_dir);
            if (info.cancelled) throw new InstallError.CANCELLED ("Cancelled.");
            uint8[] manifest;
            FileUtils.get_data (Path.build_filename (tmp, "oci", "manifest.json"), out manifest);
            var digest = Checksum.compute_for_data (ChecksumType.SHA256, manifest);
            var b = new Json.Builder ();
            b.begin_object ();
            b.set_member_name ("id").add_string_value (id);
            b.set_member_name ("source").add_string_value (ref_);
            b.set_member_name ("manifest_sha256").add_string_value (digest);
            b.set_member_name ("installed_at").add_int_value (new DateTime.now_utc ().to_unix ());
            b.end_object ();
            var gen = new Json.Generator ();
            gen.root = b.get_root ();
            gen.to_file (Path.build_filename (tmp, "installed.json"));

            var dest = store.path_of (id);
            Store.remove_tree (dest);
            if (FileUtils.rename (tmp, dest) != 0) {
                throw new InstallError.COPY_FAILED ("Could not move %s into place", m.name);
            }
            info.state = "done";
            announce (info);
            state_changed (id, "finished", "");
            finished (id, null);
        } catch (Error e) {
            if (tick != 0) Source.remove (tick);
            Store.remove_tree (tmp);
            info.proc = null;
            if (info.cancelled) {
                installs.remove (id);
                progress (id, info.to_text_as ("cancelled"));
                state_changed (id, "cancelled", "");
            } else {
                info.state = "failed";
                info.message = e.message;
                announce (info);
                state_changed (id, "failed", e.message);
            }
            finished (id, e.message);
        }
    }

    // The bytes under a directory, which is how far a download has got: skopeo writes the layers there as they arrive
    static int64 dir_size (string path) {
        int64 total = 0;
        try {
            var dir = File.new_for_path (path);
            var en = dir.enumerate_children ("standard::name,standard::size,standard::type", FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            FileInfo? fi;
            while ((fi = en.next_file ()) != null) {
                if (fi.get_file_type () == FileType.DIRECTORY) {
                    total += dir_size (Path.build_filename (path, fi.get_name ()));
                } else {
                    total += fi.get_size ();
                }
            }
        } catch (Error e) {
            // not there yet
        }
        return total;
    }

    public void remove (string id) throws Error {
        if (!store.is_installed (id)) throw new InstallError.UNKNOWN_MODEL ("%s is not installed", id);
        Store.remove_tree (store.path_of (id));
    }
}

}
