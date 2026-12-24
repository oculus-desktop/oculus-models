namespace OculusModels {

static string? opt_socket = null;
static string? opt_catalog = null;
static string? opt_store = null;
static bool opt_print_hardware = false;
static bool opt_print_catalog = false;

const OptionEntry[] OPTIONS = {
    { "socket", 0, 0, OptionArg.FILENAME, ref opt_socket, "Socket path", "PATH" },
    { "store", 0, 0, OptionArg.FILENAME, ref opt_store, "Directory for installed models", "DIR" },
    { "catalog", 0, 0, OptionArg.FILENAME, ref opt_catalog, "Catalog file", "FILE" },
    { "print-hardware", 0, 0, OptionArg.NONE, ref opt_print_hardware, "Print the detected hardware and exit", null },
    { "print-catalog", 0, 0, OptionArg.NONE, ref opt_print_catalog, "Print the catalog with this PC's fit and exit", null },
    { null }
};

int main (string[] args) {
    try {
        var ctx = new OptionContext ("- local AI models");
        ctx.add_main_entries (OPTIONS, null);
        ctx.parse (ref args);
    } catch (Error e) {
        stderr.printf ("%s\n", e.message);
        return 2;
    }

    var catalog_path = opt_catalog ?? Path.build_filename (Config.DATADIR, "oculus-models", "catalog.json");
    Catalog catalog;
    try {
        catalog = Catalog.load (catalog_path);
    } catch (Error e) {
        stderr.printf ("Could not read the catalog %s: %s\n", catalog_path, e.message);
        return 1;
    }

    var hardware = Hardware.probe ();
    var store = new Store (opt_store ?? Store.default_root ());
    DirUtils.create_with_parents (store.root, 0700);
    var api = new Api (hardware, catalog, store);

    if (opt_print_hardware || opt_print_catalog) {
        string body;
        api.handle ("GET", opt_print_hardware ? "/oculus/v1/hardware" : "/oculus/v1/catalog", out body);
        print ("%s\n", body);
        return 0;
    }

    var server = new Server (api, opt_socket ?? Server.default_socket_path ());
    var run_dir = Path.build_filename (Path.get_dirname (server.socket_path), "run");
    var runner = new Runner (catalog, hardware, store, run_dir);
    var cloud = new Cloud (server.prefs, Environment.get_variable ("OCULUS_MODELS_PROVIDER_URLS"));
    server.cloud = cloud;
    server.proxy = new Proxy (runner);
    server.proxy.cloud = cloud;
    var music = new Music (catalog, hardware, store, run_dir);
    server.music = music;
    var images = new Image (catalog, hardware, store, run_dir);
    server.images = images;
    try {
        server.start ();
    } catch (Error e) {
        stderr.printf ("Could not listen on %s: %s\n", server.socket_path, e.message);
        return 1;
    }
    message ("Listening on %s", server.socket_path);

    var installer = new Installer (catalog, hardware, store);
    api.installer = installer;
    server.installer = installer;
    server.proxy.installer = installer;
    var service = new Service (api, installer, store, runner, music, images, cloud);
    uint bus_id = 0;
    try {
        var bus = Bus.get_sync (BusType.SESSION);
        bus.register_object ("/com/oculusdesktop/Models1", service);
        bus_id = Bus.own_name_on_connection (bus, "com.oculusdesktop.Models1", BusNameOwnerFlags.NONE, null, () => {
            warning ("Another oculus-modelsd owns com.oculusdesktop.Models1");
        });
    } catch (Error e) {
        warning ("No session bus; only the socket is served: %s", e.message);
    }

    var loop = new MainLoop ();
    Unix.signal_add (Posix.Signal.TERM, () => { loop.quit (); return Source.REMOVE; });
    Unix.signal_add (Posix.Signal.INT, () => { loop.quit (); return Source.REMOVE; });
    loop.run ();
    server.stop ();
    var down = new MainLoop ();
    runner.shutdown.begin (() => music.shutdown.begin (() => images.shutdown.begin (() => down.quit ())));
    down.run ();
    if (bus_id != 0) Bus.unown_name (bus_id);
    return 0;
}

}
