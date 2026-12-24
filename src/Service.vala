namespace OculusModels {

// The control interface on the session bus. Apps and Settings use it to read the catalog and manage models.
[DBus (name = "com.oculusdesktop.Models1")]
public class Service : Object {
    Api api;
    Installer installer;
    Store store;
    Runner runner;
    Music music;
    Image images;
    Cloud cloud;

    public signal void install_state (string id, string state, string message);
    // How far an install has got: the model's id and the install as JSON (the same object /oculus/v1/installs lists)
    public signal void install_progress (string id, string json);
    // The model loaded in memory changed: its id and the device it runs on, both empty when nothing is loaded
    public signal void loaded_changed (string id, string device);

    public Service (Api api, Installer installer, Store store, Runner runner, Music music, Image images, Cloud cloud) {
        this.cloud = cloud;
        this.runner = runner;
        this.music = music;
        runner.changed.connect (announce_loaded);
        music.changed.connect (announce_loaded);
        this.images = images;
        images.changed.connect (announce_loaded);
        this.api = api;
        this.installer = installer;
        this.store = store;
        installer.state_changed.connect ((id, state, message) => install_state (id, state, message));
        installer.progress.connect ((id, json) => install_progress (id, json));
    }

    public string get_hardware () throws DBusError, IOError {
        string body;
        api.handle ("GET", "/oculus/v1/hardware", out body);
        return body;
    }

    public string get_catalog () throws DBusError, IOError {
        string body;
        api.handle ("GET", "/oculus/v1/catalog", out body);
        return body;
    }

    // The model in memory now: [id, device], empty strings when none
    public string[] get_loaded () throws DBusError, IOError {
        return loaded_now ();
    }

    string[] loaded_now () {
        if (runner.loaded () != null) return { runner.loaded (), runner.device () };
        if (music.loaded () != null) return { music.loaded (), "gpu" };
        if (images.loaded () != null) return { images.loaded (), images.device () };
        return { "", "" };
    }

    void announce_loaded () {
        var now = loaded_now ();
        loaded_changed (now[0], now[1]);
    }

    public string[] list_installed () throws DBusError, IOError {
        return store.installed ();
    }

    // Downloads need AI on, and on a supervised account a parent's yes: asking for it is Family's job
    void check_download () throws DBusError {
        if (!Enabled.service ()) {
            throw new DBusError.ACCESS_DENIED ("AI is turned off. Turn it on in AI Settings.");
        }
        if (!Enabled.permits ("downloads")) {
            ask_parent.begin ();
            throw new DBusError.ACCESS_DENIED ("A parent has to allow downloading models. A request has been sent.");
        }
    }

    // Best effort: the account may have no parent, or Family may not be running
    async void ask_parent () {
        try {
            var bus = yield Bus.get (BusType.SYSTEM);
            yield bus.call ("com.oculusdesktop.Family1", "/com/oculusdesktop/Family1", "com.oculusdesktop.Family1",
                            "AskAi", new Variant ("(s)", "downloads"), null, DBusCallFlags.NONE, 5000);
        } catch (GLib.Error e) {
            debug ("No request sent: %s", e.message);
        }
    }

    public async void install (string id) throws DBusError, IOError {
        check_download ();
        try {
            yield installer.install (id);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    // Starts an install and returns at once, so a caller never waits (and never times out) on a download. Asking again
    // while the model is installing joins that install. Follow it with GetInstalls, the InstallProgress signal or the
    // /oculus/v1/installs route.
    public void start_install (string id) throws DBusError, IOError {
        check_download ();
        try {
            installer.start (id);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    // Starts replacing an installed model with the mirror's newer copy and returns at once, like StartInstall
    public void start_update (string id) throws DBusError, IOError {
        check_download ();
        try {
            if (!store.is_installed (id)) throw new InstallError.NOT_INSTALLED ("%s is not installed", id);
            installer.start (id, true);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    public void cancel_install (string id) throws DBusError, IOError {
        try {
            installer.cancel (id);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    // Every install the service knows of, as JSON: {"installs":[{id, name, state, done, total, speed, message}]}
    public string get_installs () throws DBusError, IOError {
        return installer.installs_json ();
    }

    // The installed models the mirror has a newer copy of, as a JSON array (see Installer.updates_available).
    // Only reports; nothing is downloaded or replaced. Empty when AI is off or a parent has not allowed downloads.
    public async string check_updates () throws DBusError, IOError {
        if (!Enabled.service () || !Enabled.permits ("downloads")) return "[]";
        return yield installer.updates_available ();
    }

    // Replaces an installed model with the mirror's newer copy; called only when a person chose to update.
    public async void update (string id) throws DBusError, IOError {
        check_download ();
        try {
            yield installer.update (id);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    public void remove (string id) throws DBusError, IOError {
        try {
            installer.remove (id);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    // ---- cloud providers (AI Settings only) ----

    // Programs that may save or clear a key: the settings app that hosts AI Settings. A Flatpak reaches the bus through
    // xdg-dbus-proxy, which is not in the list, so a sandboxed app is refused. OCULUS_MODELS_KEY_CALLERS (comma separated
    // program names) replaces the list in tests.
    async void require_settings (BusName sender) throws DBusError {
        if (!Enabled.service ()) {
            throw new DBusError.ACCESS_DENIED ("AI is turned off. Turn it on in AI Settings.");
        }
        string exe = "";
        try {
            var bus = yield Bus.get (BusType.SESSION);
            var r = yield bus.call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                    "GetConnectionUnixProcessID", new Variant ("(s)", (string) sender), new VariantType ("(u)"),
                                    DBusCallFlags.NONE, 5000);
            uint pid;
            r.get ("(u)", out pid);
            exe = Path.get_basename (FileUtils.read_link ("/proc/%u/exe".printf (pid)));
        } catch (GLib.Error e) {
            throw new DBusError.ACCESS_DENIED ("Could not tell who is asking.");
        }
        var listed = Environment.get_variable ("OCULUS_MODELS_KEY_CALLERS") ?? "io.elementary.settings,switchboard,oculus-settings-ai";
        if (!(exe in listed.split (","))) {
            throw new DBusError.ACCESS_DENIED ("Only AI Settings can change provider keys.");
        }
    }

    // {"enabled", "allowed", "providers": [{id, name, monogram, has_key, on}]}: never a key. Empty when AI is off.
    public async string get_providers () throws DBusError, IOError {
        if (!Enabled.service ()) return "{}";
        return yield cloud.status_json ();
    }

    public async void set_provider_key (string provider, string key, BusName sender) throws DBusError, IOError {
        yield require_settings (sender);
        var p = cloud.find (provider);
        if (p == null) throw new DBusError.INVALID_ARGS ("No such provider.");
        if (!Secrets.plausible (key)) throw new DBusError.INVALID_ARGS ("That does not look like an API key.");
        try {
            yield Secrets.save (provider, key, p.name);
        } catch (GLib.Error e) {
            throw new DBusError.FAILED ("The keyring could not save the key.");
        }
        cloud.forget_models (provider);
    }

    public async void clear_provider_key (string provider, BusName sender) throws DBusError, IOError {
        yield require_settings (sender);
        if (cloud.find (provider) == null) throw new DBusError.INVALID_ARGS ("No such provider.");
        try {
            yield Secrets.remove (provider);
        } catch (GLib.Error e) {
            throw new DBusError.FAILED ("The keyring could not remove the key.");
        }
        cloud.forget_models (provider);
    }

    public async void set_provider_enabled (string provider, bool on, BusName sender) throws DBusError, IOError {
        yield require_settings (sender);
        if (cloud.find (provider) == null) throw new DBusError.INVALID_ARGS ("No such provider.");
        if (on && !Enabled.permits ("cloud")) {
            ask_parent_cloud.begin ();
            throw new DBusError.ACCESS_DENIED ("A parent has to allow cloud providers. A request has been sent.");
        }
        cloud.prefs.set_provider_on (provider, on);
    }

    public async void set_cloud_enabled (bool on, BusName sender) throws DBusError, IOError {
        yield require_settings (sender);
        cloud.prefs.set_cloud_on (on);
    }

    // Lists the provider's models with the saved key: {"ok", "models", "message"}
    public async string test_provider (string provider, BusName sender) throws DBusError, IOError {
        yield require_settings (sender);
        if (!Enabled.permits ("cloud")) throw new DBusError.ACCESS_DENIED ("A parent has not allowed cloud providers.");
        return yield cloud.test (provider);
    }

    async void ask_parent_cloud () {
        try {
            var bus = yield Bus.get (BusType.SYSTEM);
            yield bus.call ("com.oculusdesktop.Family1", "/com/oculusdesktop/Family1", "com.oculusdesktop.Family1",
                            "AskAi", new Variant ("(s)", "cloud"), null, DBusCallFlags.NONE, 5000);
        } catch (GLib.Error e) {
            debug ("No request sent: %s", e.message);
        }
    }
}

}
