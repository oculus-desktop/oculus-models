namespace OculusModels {

errordomain InstallError {
    UNKNOWN_MODEL,
    DOES_NOT_FIT,
    NO_MIRROR,
    BUSY,
    COPY_FAILED
}

// Pulls a model from the mirror (an OCI artifact on ghcr) with skopeo into the store.
// The reference is built here from the catalog id, never taken from a caller.
public class Installer : Object {
    public Catalog catalog { get; construct; }
    public Hardware hardware { get; construct; }
    public Store store { get; construct; }
    public string source_prefix { get; construct; }

    public signal void state_changed (string id, string state, string message);

    GenericSet<string> busy = new GenericSet<string> (str_hash, str_equal);

    public Installer (Catalog catalog, Hardware hardware, Store store) {
        Object (catalog: catalog, hardware: hardware, store: store,
                source_prefix: Environment.get_variable ("OCULUS_MODELS_SOURCE_PREFIX") ?? "docker://ghcr.io/oculus-desktop/models/");
    }

    public string reference (ModelInfo m) {
        var tag = Environment.get_variable ("OCULUS_MODELS_TAG") ?? "stable";
        return "%s%s:%s".printf (source_prefix, m.id, tag);
    }

    public async void install (string id) throws Error {
        var m = catalog.find (id);
        if (m == null) throw new InstallError.UNKNOWN_MODEL ("Unknown model: %s", id);
        if (Fit.check (m, hardware, catalog).placement == Placement.NONE) {
            throw new InstallError.DOES_NOT_FIT ("%s does not fit this PC", m.name);
        }
        // Only models whose licence allows it are mirrored; others come from their own source, which is not built yet.
        if (m.redistributable != "yes") {
            throw new InstallError.NO_MIRROR ("%s is not mirrored yet", m.name);
        }
        if (busy.contains (id)) throw new InstallError.BUSY ("%s is already being installed", m.name);
        busy.add (id);
        state_changed (id, "started", "");

        var tmp = Path.build_filename (store.root, ".tmp-" + id);
        try {
            Store.remove_tree (tmp);
            DirUtils.create_with_parents (tmp, 0700);
            var ref_ = reference (m);
            var proc = new Subprocess (SubprocessFlags.STDERR_PIPE | SubprocessFlags.STDOUT_SILENCE,
                                       "skopeo", "copy", ref_, "dir:" + Path.build_filename (tmp, "oci"));
            string? err = null;
            yield proc.communicate_utf8_async (null, null, null, out err);
            if (!proc.get_successful ()) {
                throw new InstallError.COPY_FAILED ("Could not download %s: %s", m.name, (err ?? "").strip ());
            }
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
            busy.remove (id);
            state_changed (id, "finished", "");
        } catch (Error e) {
            Store.remove_tree (tmp);
            busy.remove (id);
            state_changed (id, "failed", e.message);
            throw e;
        }
    }

    public void remove (string id) throws Error {
        if (!store.is_installed (id)) throw new InstallError.UNKNOWN_MODEL ("%s is not installed", id);
        Store.remove_tree (store.path_of (id));
    }
}

}
