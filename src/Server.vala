namespace OculusModels {

// HTTP over a Unix socket in $XDG_RUNTIME_DIR/oculus-models. Only the user can open it, and a Flatpak
// reaches it only with --filesystem=xdg-run/oculus-models.
public class Server : Object {
    public Api api { get; construct; }
    public string socket_path { get; construct; }
    public Proxy? proxy { get; set; default = null; }
    public Music? music { get; set; default = null; }
    public Image? images { get; set; default = null; }
    public Installer? installer { get; set; default = null; }
    public Prefs prefs { get; set; default = new Prefs (); }
    public Cloud? cloud { get; set; default = null; }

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
                soup.accept_iostream (conn, conn.get_local_address (), peer_address (conn));
            } catch (Error e) {
                warning ("Could not serve a connection: %s", e.message);
            }
            return true;
        });
        service.start ();
        FileUtils.chmod (socket_path, 0600);
    }

    // The peer's process ID rides along as the connection's remote address (an abstract Unix name), since a request has no
    // other way back to its socket
    static SocketAddress peer_address (SocketConnection conn) {
        int pid = 0;
        try {
            var creds = conn.get_socket ().get_credentials ();
            pid = (int) creds.get_unix_pid ();
        } catch (Error e) {
            // No credentials: the caller counts as unknown
        }
        return new UnixSocketAddress.with_type ("oculus-peer:%d".printf (pid), -1, UnixSocketAddressType.ABSTRACT);
    }

    static int peer_pid (Soup.ServerMessage msg) {
        var addr = msg.get_remote_address () as UnixSocketAddress;
        if (addr == null) return 0;
        var name = addr.path;
        return name.has_prefix ("oculus-peer:") ? int.parse (name.substring (12)) : 0;
    }

    // Who is asking: a Flatpak's own app ID (the service reads it from the socket's peer, so it cannot be claimed), else the
    // app ID a native app names in X-Oculus-App, else "" (unknown, which gets the default policy)
    public static string caller_app (Soup.ServerMessage msg) {
        var pid = peer_pid (msg);
        var sandbox = pid > 0 ? Prefs.flatpak_app (pid) : "";
        if (sandbox != null) return sandbox;
        var named = msg.get_request_headers ().get_one ("X-Oculus-App") ?? "";
        if (named.length == 0 || named.length > 128) return "";
        for (int i = 0; i < named.length; i++) {
            var c = named[i];
            if (!(c.isalnum () || c == '.' || c == '-' || c == '_')) return "";
        }
        return named;
    }

    public void stop () {
        service.stop ();
        FileUtils.unlink (socket_path);
    }

    void on_request (Soup.Server server, Soup.ServerMessage msg, string path, HashTable<string, string>? query) {
        // The person's choices about models are settings, not AI: AI Settings reads and edits them whatever the switch says
        if (path == "/oculus/v1/prefs") {
            handle_prefs (msg, query);
            return;
        }
        // With AI turned off the service answers only whether it is on, so apps can hide their AI features
        // (A parent may allow some features and not chat: then only the chat paths are refused)
        var chat = path.has_prefix ("/v1/chat") || path.has_prefix ("/v1/completions") || path.has_prefix ("/api/chat")
            || path.has_prefix ("/api/generate") || Proxy.is_agent_protocol (path);
        if (path != "/oculus/v1/status" && (chat ? !Enabled.get () : !Enabled.service ())) {
            msg.set_status (403, null);
            msg.set_response ("application/json", Soup.MemoryUse.COPY, Enabled.refusal ().data);
            return;
        }
        if (proxy != null && Proxy.handles (msg.get_method (), path)) {
            msg.pause ();
            proxy.forward.begin (msg, path);
            return;
        }
        if (music != null && msg.get_method () == "POST" && path == "/oculus/v1/music/generate") {
            msg.pause ();
            generate_music.begin (msg);
            return;
        }
        if (images != null && msg.get_method () == "POST" && path == "/oculus/v1/images/generate") {
            msg.pause ();
            generate_image.begin (msg, false);
            return;
        }
        if (images != null && msg.get_method () == "POST" && path == "/oculus/v1/videos/generate") {
            msg.pause ();
            generate_image.begin (msg, true);
            return;
        }
        if (cloud != null && msg.get_method () == "GET" && path == "/oculus/v1/models") {
            msg.pause ();
            list_models.begin (msg);
            return;
        }
        string body;
        var status = api.handle (msg.get_method (), path, out body);
        msg.set_status (status, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, body.data);
    }

    // The local models, then the cloud ones from providers that are on and have a key
    async void list_models (Soup.ServerMessage msg) {
        string body;
        api.handle ("GET", "/oculus/v1/models", out body);
        try {
            var parser = new Json.Parser ();
            parser.load_from_data (body);
            var b = new Json.Builder ();
            b.begin_object ().set_member_name ("models").begin_array ();
            parser.get_root ().get_object ().get_array_member ("models").foreach_element ((a, i, n) => { b.add_value (n.copy ()); });
            yield cloud.add_models (b, caller_app (msg));
            b.end_array ().end_object ();
            var gen = new Json.Generator ();
            gen.root = b.get_root ();
            body = gen.to_data (null);
        } catch (Error e) {
            // Keep the local list
        }
        msg.set_status (200, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, body.data);
        msg.unpause ();
    }

    void handle_prefs (Soup.ServerMessage msg, HashTable<string, string>? query) {
        var pid = peer_pid (msg);
        // A caller whose process is unknown is treated as sandboxed with no identity, so it can do nothing
        var sandbox = pid > 0 ? Prefs.flatpak_app (pid) : "";
        var app = query != null ? query["app"] : null;
        var method = msg.get_method ();
        if (method == "GET") {
            if (app == null) {
                if (sandbox != null) {
                    error_reply (msg, 403, "An app can only read its own choices.");
                    return;
                }
                reply_json (msg, prefs.get_all ());
            } else if (sandbox != null && sandbox != app) {
                error_reply (msg, 403, "An app can only read its own choices.");
            } else {
                reply_json (msg, prefs.get_app (app));
            }
            return;
        }
        if (method == "POST" && app != null) {
            try {
                var bytes = msg.get_request_body ().flatten ();
                var parser = new Json.Parser ();
                parser.load_from_data ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
                string message;
                var status = prefs.set_app (app, parser.get_root ().get_object (), sandbox, out message);
                if (status == 200) {
                    reply_json (msg, prefs.get_app (app));
                } else {
                    error_reply (msg, status, message);
                }
            } catch (Error e) {
                error_reply (msg, 400, "The request body is not valid JSON.");
            }
            return;
        }
        error_reply (msg, 404, "No such route.");
    }

    void reply_json (Soup.ServerMessage msg, string body) {
        msg.set_status (200, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, body.data);
    }

    async void generate_music (Soup.ServerMessage msg) {
        var bytes = msg.get_request_body ().flatten ();
        try {
            var parser = new Json.Parser ();
            parser.load_from_data ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
            string content_type;
            var audio = yield music.generate (parser.get_root ().get_object (), out content_type);
            msg.set_status (200, null);
            msg.set_response (content_type, Soup.MemoryUse.COPY, audio.get_data ());
        } catch (MusicError.NO_MODEL e) {
            not_found_or_installing (msg, e.message, { "music" });
        } catch (MusicError.NOT_INSTALLED e) {
            not_found_or_installing (msg, e.message, { "music" });
        } catch (Json.ParserError e) {
            error_reply (msg, 400, "The request body is not valid JSON.");
        } catch (Error e) {
            error_reply (msg, 503, e.message);
        }
        msg.unpause ();
    }

    async void generate_image (Soup.ServerMessage msg, bool video) {
        var bytes = msg.get_request_body ().flatten ();
        try {
            var parser = new Json.Parser ();
            parser.load_from_data ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
            string content_type;
            var picture = yield images.generate (parser.get_root ().get_object (), video, out content_type);
            msg.set_status (200, null);
            msg.set_response (content_type, Soup.MemoryUse.COPY, picture.get_data ());
        } catch (ImageError.NO_MODEL e) {
            not_found_or_installing (msg, e.message, { video ? "video" : "image" });
        } catch (ImageError.NOT_INSTALLED e) {
            not_found_or_installing (msg, e.message, { video ? "video" : "image" });
        } catch (ImageError.BAD_REQUEST e) {
            error_reply (msg, 400, e.message);
        } catch (Json.ParserError e) {
            error_reply (msg, 400, "The request body is not valid JSON.");
        } catch (Error e) {
            error_reply (msg, 503, e.message);
        }
        msg.unpause ();
    }

    // "Not installed" is never the answer while the model is being installed: that is a 409 saying so, and the client
    // follows the install at /oculus/v1/installs
    void not_found_or_installing (Soup.ServerMessage msg, string message, string[] kinds) {
        var installing = installer != null ? installer.installing_of_kind (kinds) : null;
        if (installing == null) {
            error_reply (msg, 404, message);
            return;
        }
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("error").begin_object ();
        b.set_member_name ("message").add_string_value ("The model is still being installed.");
        b.set_member_name ("type").add_string_value ("model_installing");
        b.set_member_name ("installing").add_string_value (installing);
        b.end_object ().end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        msg.set_status (409, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, gen.to_data (null).data);
    }

    void error_reply (Soup.ServerMessage msg, uint status, string message) {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("error").begin_object ();
        b.set_member_name ("message").add_string_value (message);
        b.end_object ().end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        msg.set_status (status, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, gen.to_data (null).data);
    }

}

}
