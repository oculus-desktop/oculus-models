namespace OculusModels {

// Whether AI features are turned on (AI Settings; Family turns it off for a child account). Read each time, so a change
// takes effect at once. OCULUS_MODELS_AI_ENABLED=0 or 1 overrides it for tests. Without the schema (a build run from
// the source tree) it is on.
//
// A supervised account has a second, system-level lock the account cannot change: Family writes the features a parent
// allows to a root-owned file, /var/lib/oculus-family-ai/<uid> (one feature per line: ask, creative, agents,
// downloads). A file that exists means "only these"; no file means no restriction. OCULUS_AI_POLICY_DIR moves the
// directory (tests).
public class Enabled : Object {
    public const string POLICY_DIR = "/var/lib/oculus-family-ai";

    static GLib.Settings? settings = null;
    static bool looked = false;

    // The features a parent allows this account, or null when no parent restricts it
    public static string[]? allowed (uint uid = (uint) Posix.getuid ()) {
        var dir = Environment.get_variable ("OCULUS_AI_POLICY_DIR") ?? POLICY_DIR;
        string text;
        try {
            if (!FileUtils.get_contents (Path.build_filename (dir, uid.to_string ()), out text)) {
                return null;
            }
        } catch (FileError e) {
            // Missing means no restriction. Anything else (unreadable) must not open the door.
            return e.code == FileError.NOENT ? null : new string[0];
        }
        string[] features = {};
        foreach (var line in text.split ("\n")) {
            var name = line.strip ();
            if (name != "" && !name.has_prefix ("#")) {
                features += name;
            }
        }
        return features;
    }

    // Whether a parent has not held back `feature` (ask, creative, agents, downloads)
    public static bool permits (string feature, uint uid = (uint) Posix.getuid ()) {
        var list = allowed (uid);
        return list == null || feature in list;
    }

    // Whether the model service answers at all: the account switch is on and some feature is allowed
    public static bool service () {
        var override = Environment.get_variable ("OCULUS_MODELS_AI_ENABLED");
        if (override != null && override == "0") {
            return false;
        }
        var list = allowed ();
        return (list == null || list.length > 0) && switch_on ();
    }

    // Chat, Ask and every app's AI panel
    public static bool get () {
        return permits ("ask") && switch_on ();
    }

    static bool switch_on () {
        var override = Environment.get_variable ("OCULUS_MODELS_AI_ENABLED");
        if (override != null) {
            return override != "0";
        }
        if (!looked) {
            looked = true;
            var source = SettingsSchemaSource.get_default ();
            if (source != null && source.lookup ("com.oculusdesktop.ai", true) != null) {
                settings = new GLib.Settings ("com.oculusdesktop.ai");
            }
        }
        return settings == null || settings.get_boolean ("enabled");
    }

    public static string refusal () {
        return "{\"error\":{\"message\":\"AI is turned off. Turn it on in AI Settings.\",\"type\":\"ai_disabled\"}}";
    }
}

}
