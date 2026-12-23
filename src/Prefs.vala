namespace OculusModels {

// The person's choices about models, kept per app and shared by everything that asks: the model each app uses, whether it may
// use models that leave the computer ("ask" or "never"), and the origins the person agreed to for good. They live in
// com.oculusdesktop.ai (`app-models`, `cloud-policy`, `cloud-consent`) when that schema is installed, and in a file under
// the user's config folder otherwise (a build run from the source tree).
//
// Apps reach them through /oculus/v1/prefs so a sandboxed app sees what AI Settings shows. Who is asking decides what is
// allowed: a Flatpak (the service reads its app ID from /proc/<pid>/root/.flatpak-info for the socket's peer) can read and
// change only its own model and add to its own agreed origins; it cannot change the policy or look at other apps. Anything
// that is not a Flatpak (AI Settings, native apps) acts for any app, as it could through GSettings itself.
public class Prefs : Object {
    GLib.Settings? settings = null;
    KeyFile file = new KeyFile ();
    string path;

    public Prefs (string? path = null) {
        this.path = path ?? Path.build_filename (Environment.get_user_config_dir (), "oculus-models", "prefs.ini");
        var source = SettingsSchemaSource.get_default ();
        if (path == null && source != null && source.lookup ("com.oculusdesktop.ai", true) != null) {
            settings = new GLib.Settings ("com.oculusdesktop.ai");
        } else {
            try {
                file.load_from_file (this.path, KeyFileFlags.NONE);
            } catch (Error e) {
                // Nothing saved yet
            }
        }
    }

    // The app ID of a sandboxed caller, or null when it is not in a Flatpak. OCULUS_MODELS_PROC_ROOT moves /proc (tests).
    public static string? flatpak_app (int pid) {
        var proc = Environment.get_variable ("OCULUS_MODELS_PROC_ROOT") ?? "/proc";
        var info = new KeyFile ();
        try {
            info.load_from_file (Path.build_filename (proc, pid.to_string (), "root", ".flatpak-info"), KeyFileFlags.NONE);
            return info.get_string ("Application", "name");
        } catch (Error e) {
            return null;
        }
    }

    string? read (string group, string app) {
        if (settings != null) {
            string? value;
            return settings.get_value (group).lookup (app, "s", out value) ? value : null;
        }
        try {
            return file.get_string (group, app);
        } catch (Error e) {
            return null;
        }
    }

    void write (string group, string app, string value) {
        if (settings != null) {
            var builder = new VariantBuilder (new VariantType ("a{ss}"));
            var iter = settings.get_value (group).iterator ();
            string k, v;
            while (iter.next ("{ss}", out k, out v)) {
                if (k != app) builder.add ("{ss}", k, v);
            }
            if (value != "") builder.add ("{ss}", app, value);
            settings.set_value (group, builder.end ());
            return;
        }
        if (value == "") {
            try {
                file.remove_key (group, app);
            } catch (Error e) {
                // Not there
            }
        } else {
            file.set_string (group, app, value);
        }
        try {
            DirUtils.create_with_parents (Path.get_dirname (path), 0700);
            file.save_to_file (path);
        } catch (Error e) {
            warning ("Could not save %s: %s", path, e.message);
        }
    }

    // What an app may do with models that leave the computer: "ask" unless the person said "never"
    public string policy_of (string app) {
        return read ("cloud-policy", app) == "never" ? "never" : "ask";
    }

    // Whether the person agreed for good ("Don't ask again for this app") to an origin such as "cloud:anthropic"
    public bool consented (string app, string origin) {
        return origin in (read ("cloud-consent", app) ?? "").split (",");
    }

    // The master switch for every cloud provider (AI Settings, Providers)
    public bool cloud_on () {
        if (settings != null) return settings.get_boolean ("cloud-enabled");
        try {
            return file.get_boolean ("cloud", "enabled");
        } catch (Error e) {
            return true;
        }
    }

    public string[] providers_on () {
        if (settings != null) return settings.get_strv ("cloud-providers");
        try {
            return file.get_string_list ("cloud", "providers");
        } catch (Error e) {
            return new string[0];
        }
    }

    public bool provider_on (string id) {
        return id in providers_on ();
    }

    public void set_cloud_on (bool on) {
        if (settings != null) {
            settings.set_boolean ("cloud-enabled", on);
        } else {
            file.set_boolean ("cloud", "enabled", on);
            save ();
        }
    }

    public void set_provider_on (string id, bool on) {
        string[] list = {};
        foreach (var p in providers_on ()) {
            if (p != id) list += p;
        }
        if (on) list += id;
        if (settings != null) {
            settings.set_strv ("cloud-providers", list);
        } else {
            file.set_string_list ("cloud", "providers", list);
            save ();
        }
    }

    void save () {
        try {
            DirUtils.create_with_parents (Path.get_dirname (path), 0700);
            file.save_to_file (path);
        } catch (Error e) {
            warning ("Could not save %s: %s", path, e.message);
        }
    }

    string[] apps () {
        string[] ids = {};
        foreach (var group in new string[] { "app-models", "cloud-policy", "cloud-consent" }) {
            if (settings != null) {
                var iter = settings.get_value (group).iterator ();
                string k, v;
                while (iter.next ("{ss}", out k, out v)) {
                    if (!(k in ids)) ids += k;
                }
            } else if (file.has_group (group)) {
                try {
                    foreach (var k in file.get_keys (group)) {
                        if (!(k in ids)) ids += k;
                    }
                } catch (Error e) {
                    // Gone
                }
            }
        }
        return ids;
    }

    void app_object (Json.Builder b, string app) {
        b.begin_object ();
        b.set_member_name ("model").add_string_value (read ("app-models", app) ?? "");
        b.set_member_name ("policy").add_string_value (read ("cloud-policy", app) == "never" ? "never" : "ask");
        b.set_member_name ("consent").begin_array ();
        foreach (var o in (read ("cloud-consent", app) ?? "").split (",")) {
            if (o != "") b.add_string_value (o);
        }
        b.end_array ().end_object ();
    }

    // One app's choices; an app that is seen for the first time is written down as "ask" so AI Settings can list it
    public string get_app (string app) {
        if (read ("cloud-policy", app) == null) write ("cloud-policy", app, "ask");
        var b = new Json.Builder ();
        app_object (b, app);
        return to_text (b);
    }

    // Every app, for AI Settings
    public string get_all () {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("apps").begin_object ();
        foreach (var app in apps ()) {
            b.set_member_name (app);
            app_object (b, app);
        }
        b.end_object ().end_object ();
        return to_text (b);
    }

    static string to_text (Json.Builder b) {
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        return gen.to_data (null);
    }

    // Applies {"model": id, "policy": "ask|never", "consent_add": origin, "consent_clear": true}. A sandboxed caller
    // (`sandbox` is its app ID) may only touch its own model and agreed origins. Returns an HTTP status.
    public uint set_app (string app, Json.Object req, string? sandbox, out string message) {
        message = "";
        if (sandbox != null && sandbox != app) {
            message = "An app can only change its own choices.";
            return 403;
        }
        if (sandbox != null && (req.has_member ("policy") || req.has_member ("consent_clear"))) {
            message = "Only AI Settings changes what an app may send away.";
            return 403;
        }
        if (req.has_member ("policy")) {
            var p = req.get_string_member ("policy");
            if (p != "ask" && p != "never") {
                message = "The policy is ask or never.";
                return 400;
            }
            write ("cloud-policy", app, p);
        }
        if (req.has_member ("model")) {
            write ("app-models", app, req.get_string_member ("model"));
        }
        if (req.has_member ("consent_add")) {
            var origin = req.get_string_member ("consent_add");
            var have = read ("cloud-consent", app) ?? "";
            if (!(origin in have.split (","))) {
                write ("cloud-consent", app, have == "" ? origin : have + "," + origin);
            }
        }
        if (req.has_member ("consent_clear") && req.get_boolean_member ("consent_clear")) {
            write ("cloud-consent", app, "");
        }
        return 200;
    }
}

}
