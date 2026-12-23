namespace OculusModels {

// HTTP over a Unix socket in $XDG_RUNTIME_DIR/oculus-models. Only the user can open it, and a Flatpak
// reaches it only with --filesystem=xdg-run/oculus-models.
public class Server : Object {
    public Api api { get; construct; }
    public string socket_path { get; construct; }
    public Proxy? proxy { get; set; default = null; }
    public Music? music { get; set; default = null; }
    public Image? images { get; set; default = null; }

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
        // With AI turned off the service answers only whether it is on, so apps can hide their AI features
        // (A parent may allow some features and not chat: then only the chat paths are refused)
        var chat = path.has_prefix ("/v1/chat") || path.has_prefix ("/v1/completions") || path.has_prefix ("/api/chat")
            || path.has_prefix ("/api/generate");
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
        string body;
        var status = api.handle (msg.get_method (), path, out body);
        msg.set_status (status, null);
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
            error_reply (msg, 404, e.message);
        } catch (MusicError.NOT_INSTALLED e) {
            error_reply (msg, 404, e.message);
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
            error_reply (msg, 404, e.message);
        } catch (ImageError.NOT_INSTALLED e) {
            error_reply (msg, 404, e.message);
        } catch (ImageError.BAD_REQUEST e) {
            error_reply (msg, 400, e.message);
        } catch (Json.ParserError e) {
            error_reply (msg, 400, "The request body is not valid JSON.");
        } catch (Error e) {
            error_reply (msg, 503, e.message);
        }
        msg.unpause ();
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
