namespace OculusModels {

// Whether AI features are turned on (Settings > AI; Family turns it off for a child account). Read each time, so a change
// takes effect at once. OCULUS_MODELS_AI_ENABLED=0 or 1 overrides it for tests. Without the schema (a build run from
// the source tree) it is on.
public class Enabled : Object {
    static GLib.Settings? settings = null;
    static bool looked = false;

    public static bool get () {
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
        return "{\"error\":{\"message\":\"AI is turned off. Turn it on in Settings, AI.\",\"type\":\"ai_disabled\"}}";
    }
}

}
