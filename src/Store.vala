namespace OculusModels {

// Installed models live in ~/.local/share/oculus-models/models/<id>/ with an installed.json next to the OCI layout
public class Store : Object {
    public string root { get; construct; }

    public Store (string root) {
        Object (root: root);
    }

    public static string default_root () {
        return Path.build_filename (Environment.get_user_data_dir (), "oculus-models", "models");
    }

    public string path_of (string id) {
        return Path.build_filename (root, id);
    }

    public bool is_installed (string id) {
        return FileUtils.test (Path.build_filename (root, id, "installed.json"), FileTest.EXISTS);
    }

    public static void remove_tree (string path) {
        if (!FileUtils.test (path, FileTest.EXISTS)) return;
        if (FileUtils.test (path, FileTest.IS_DIR) && !FileUtils.test (path, FileTest.IS_SYMLINK)) {
            try {
                var dir = Dir.open (path);
                string? name;
                while ((name = dir.read_name ()) != null) {
                    remove_tree (Path.build_filename (path, name));
                }
            } catch (Error e) {}
        }
        FileUtils.remove (path);
    }

    // The manifest digest recorded when the model was installed
    public string? installed_digest (string id) {
        try {
            var parser = new Json.Parser ();
            parser.load_from_file (Path.build_filename (root, id, "installed.json"));
            var o = parser.get_root ().get_object ();
            return o.has_member ("manifest_sha256") ? o.get_string_member ("manifest_sha256") : null;
        } catch (Error e) {
            return null;
        }
    }

    public int64 installed_at (string id) {
        try {
            var parser = new Json.Parser ();
            parser.load_from_file (Path.build_filename (root, id, "installed.json"));
            var o = parser.get_root ().get_object ();
            return o.has_member ("installed_at") ? o.get_int_member ("installed_at") : 0;
        } catch (Error e) {
            return 0;
        }
    }

    public string[] installed () {
        string[] ids = {};
        try {
            var dir = Dir.open (root);
            string? name;
            while ((name = dir.read_name ()) != null) {
                if (!name.has_prefix (".") && is_installed (name)) {
                    ids += name;
                }
            }
        } catch (Error e) {
            // No models yet.
        }
        return ids;
    }
}

}
