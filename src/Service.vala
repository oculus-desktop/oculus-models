namespace OculusModels {

// The control interface on the session bus. Apps and Settings use it to read the catalog and manage models.
[DBus (name = "com.oculusdesktop.Models1")]
public class Service : Object {
    Api api;
    Installer installer;
    Store store;

    public signal void install_state (string id, string state, string message);

    public Service (Api api, Installer installer, Store store) {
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

    public string[] list_installed () throws DBusError, IOError {
        return store.installed ();
    }

    public async void install (string id) throws DBusError, IOError {
        try {
            yield installer.install (id);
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
