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

    public signal void install_state (string id, string state, string message);
    // The model loaded in memory changed: its id and the device it runs on, both empty when nothing is loaded
    public signal void loaded_changed (string id, string device);

    public Service (Api api, Installer installer, Store store, Runner runner, Music music, Image images) {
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

    public async void install (string id) throws DBusError, IOError {
        if (!Enabled.get ()) {
            throw new DBusError.ACCESS_DENIED ("AI is turned off. Turn it on in AI Settings.");
        }
        try {
            yield installer.install (id);
        } catch (Error e) {
            throw new DBusError.FAILED ("%s", e.message);
        }
    }

    // The installed models the mirror has a newer copy of, as a JSON array (see Installer.updates_available).
    // Only reports; nothing is downloaded or replaced. Empty when AI is off.
    public async string check_updates () throws DBusError, IOError {
        if (!Enabled.get ()) return "[]";
        return yield installer.updates_available ();
    }

    // Replaces an installed model with the mirror's newer copy; called only when a person chose to update.
    public async void update (string id) throws DBusError, IOError {
        if (!Enabled.get ()) {
            throw new DBusError.ACCESS_DENIED ("AI is turned off. Turn it on in AI Settings.");
        }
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
}

}
