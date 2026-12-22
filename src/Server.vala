namespace OculusModels {

// HTTP over a Unix socket in $XDG_RUNTIME_DIR/oculus-models. Only the user can open it, and a Flatpak
// reaches it only with --filesystem=xdg-run/oculus-models.
public class Server : Object {
    public Api api { get; construct; }
    public string socket_path { get; construct; }
    public Proxy? proxy { get; set; default = null; }

    Soup.Server soup = (Soup.Server) Object.new (typeof (Soup.Server));
    SocketService service = new SocketService ();

    public Server (Api api, string socket_path) {
        Object (api: api, socket_path: socket_path);
    }

    public static string default_socket_path () {
        return Path.build_filename (Environment.get_user_runtime_dir (), "oculus-models", "api.sock");
    }

    public void start () throws Error {
        var dir = Path.get_dirname (socket_path);
        DirUtils.create_with_parents (dir, 0700);
        FileUtils.chmod (dir, 0700);
        FileUtils.unlink (socket_path);

        soup.add_handler (null, on_request);
        service.add_address (new UnixSocketAddress (socket_path), SocketType.STREAM, SocketProtocol.DEFAULT, null, null);
        service.incoming.connect ((conn, src) => {
            try {
                soup.accept_iostream (conn, conn.get_local_address (), conn.get_remote_address ());
            } catch (Error e) {
                warning ("Could not serve a connection: %s", e.message);
            }
            return true;
        });
        service.start ();
        FileUtils.chmod (socket_path, 0600);
    }

    public void stop () {
        service.stop ();
        FileUtils.unlink (socket_path);
    }

    void on_request (Soup.Server server, Soup.ServerMessage msg, string path, HashTable<string, string>? query) {
        if (proxy != null && Proxy.handles (msg.get_method (), path)) {
            msg.pause ();
            proxy.forward.begin (msg, path);
            return;
        }
        string body;
        var status = api.handle (msg.get_method (), path, out body);
        msg.set_status (status, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, body.data);
    }
}

}
