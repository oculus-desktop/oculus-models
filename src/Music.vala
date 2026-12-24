namespace OculusModels {

errordomain MusicError {
    NO_MODEL,
    NOT_INSTALLED,
    START_FAILED,
    JOB_FAILED,
    BAD_RESPONSE
}

// Generates music with acestep.cpp's ace-server. The server holds its own model files, so it is started for the
// first request, kept for a while, and stopped when idle. A track takes two jobs: the language model turns the
// description into lyrics and audio codes, then the diffusion model renders them to audio.
public class Music : Object {
    public Catalog catalog { get; construct; }
    public Hardware hardware { get; construct; }
    public Store store { get; construct; }
    public string run_dir { get; construct; }
    public uint idle_seconds { get; set; default = 60; }

    // A model was loaded or unloaded (the panel indicator follows this, with the language models)
    public signal void changed ();

    Subprocess? proc = null;
    string? loaded_id = null;
    Soup.Session? session = null;
    string base_url = "";
    uint idle_source = 0;
    bool busy = false;

    public Music (Catalog catalog, Hardware hardware, Store store, string run_dir) {
        Object (catalog: catalog, hardware: hardware, store: store, run_dir: run_dir);
        var idle = Environment.get_variable ("OCULUS_MODELS_IDLE_SECONDS");
        if (idle != null) idle_seconds = (uint) int.parse (idle);
    }

    public string? loaded () {
        return loaded_id;
    }

    // The music model to use: the one asked for, or the first installed one of that kind
    public string? resolve (string? requested) {
        if (requested != null && requested != "") return requested;
        foreach (var id in store.installed ()) {
            var m = catalog.find (id);
            if (m != null && m.kind == "music") return id;
        }
        return null;
    }

    // request is the body of POST /oculus/v1/music/generate; the result is the audio and its content type
    public async Bytes generate (Json.Object request, out string content_type) throws Error {
        var id = resolve (request.has_member ("model") ? request.get_string_member ("model") : null);
        if (id == null) throw new MusicError.NO_MODEL ("No music model is installed.");
        if (!store.is_installed (id)) throw new MusicError.NOT_INSTALLED ("%s is not installed", id);

        while (busy) {
            Timeout.add (50, generate.callback);
            yield;
        }
        busy = true;
        if (idle_source != 0) {
            Source.remove (idle_source);
            idle_source = 0;
        }
        try {
            if (loaded_id != id) {
                yield stop_server ();
                yield start_server (id);
            }

            var lm_request = new Json.Object ();
            foreach (var key in new string[] { "caption", "lyrics", "duration", "bpm", "keyscale", "vocal_language", "seed" }) {
                if (request.has_member (key)) lm_request.set_member (key, request.get_member (key).copy ());
            }
            var format = request.has_member ("format") ? request.get_string_member ("format") : "mp3";
            if (format != "mp3" && format != "wav16" && format != "wav24") format = "mp3";

            var lm_result = yield run_job ("lm", to_json (lm_request));
            var parser = new Json.Parser ();
            parser.load_from_data ((string) lm_result.get_data (), (ssize_t) lm_result.get_size ());
            var root = parser.get_root ();
            var enriched = root.get_node_type () == Json.NodeType.ARRAY ? root.get_array ().get_object_element (0) : root.get_object ();
            enriched.set_string_member ("output_format", format);

            var synth_result = yield run_job ("synth", to_json (enriched));
            return first_audio_part (synth_result, out content_type);
        } finally {
            busy = false;
            arm_idle ();
        }
    }

    void arm_idle () {
        idle_source = Timeout.add_seconds (idle_seconds, () => {
            idle_source = 0;
            if (!busy) stop_server.begin ();
            return Source.REMOVE;
        });
    }

    public async void shutdown () {
        if (idle_source != 0) {
            Source.remove (idle_source);
            idle_source = 0;
        }
        yield stop_server ();
    }

    static string to_json (Json.Object o) {
        var node = new Json.Node (Json.NodeType.OBJECT);
        node.set_object (o);
        var gen = new Json.Generator ();
        gen.root = node;
        return gen.to_data (null);
    }

    // POSTs a job, polls it to the end and returns its result
    async Bytes run_job (string endpoint, string body) throws Error {
        var post = new Soup.Message ("POST", "%s/%s".printf (base_url, endpoint));
        post.set_request_body_from_bytes ("application/json", new Bytes (body.data));
        var reply = yield session.send_and_read_async (post, Priority.DEFAULT, null);
        if (post.status_code != 200) {
            throw new MusicError.JOB_FAILED ("%s was refused: %s", endpoint, (string) reply.get_data ());
        }
        var parser = new Json.Parser ();
        parser.load_from_data ((string) reply.get_data (), (ssize_t) reply.get_size ());
        var job = parser.get_root ().get_object ().get_string_member ("id");

        for (int i = 0; i < 6000; i++) {
            var poll = new Soup.Message ("GET", "%s/job?id=%s".printf (base_url, job));
            var status_bytes = yield session.send_and_read_async (poll, Priority.DEFAULT, null);
            var p = new Json.Parser ();
            p.load_from_data ((string) status_bytes.get_data (), (ssize_t) status_bytes.get_size ());
            var status = p.get_root ().get_object ().get_string_member ("status");
            if (status == "done") {
                var res = new Soup.Message ("GET", "%s/job?id=%s&result=1".printf (base_url, job));
                var result = yield session.send_and_read_async (res, Priority.DEFAULT, null);
                if (res.status_code != 200) throw new MusicError.JOB_FAILED ("%s: no result", endpoint);
                last_content_type = res.get_response_headers ().get_content_type (null);
                last_boundary = null;
                HashTable<string, string>? params;
                res.get_response_headers ().get_content_type (out params);
                if (params != null) last_boundary = params.lookup ("boundary");
                return result;
            }
            if (status == "failed" || status == "cancelled") {
                throw new MusicError.JOB_FAILED ("The music %s job %s.", endpoint, status);
            }
            Timeout.add (200, run_job.callback);
            yield;
        }
        throw new MusicError.JOB_FAILED ("The music %s job took too long.", endpoint);
    }

    string? last_content_type = null;
    string? last_boundary = null;

    // The synth result is multipart/mixed: an audio part, then a latent part for each track
    Bytes first_audio_part (Bytes data, out string content_type) throws Error {
        if (last_boundary == null) throw new MusicError.BAD_RESPONSE ("The music server answered without parts.");
        var delimiter = ("--" + last_boundary).data;
        var bytes = data.get_data ();
        int start = find (bytes, delimiter, 0);
        while (start >= 0) {
            var header_start = start + delimiter.length;
            // Skip the line break after the boundary
            while (header_start < bytes.length && (bytes[header_start] == '\r' || bytes[header_start] == '\n')) header_start++;
            var separator = "\r\n\r\n".data;
            var header_end = find (bytes, separator, header_start);
            if (header_end < 0) break;
            var headers = ((string) bytes[header_start:header_end].copy ()).down ();
            var body_start = header_end + separator.length;
            var next = find (bytes, delimiter, body_start);
            if (next < 0) break;
            var body_end = next;
            // The line break before the next boundary belongs to the boundary
            if (body_end >= 2 && bytes[body_end - 2] == '\r' && bytes[body_end - 1] == '\n') body_end -= 2;
            if (headers.contains ("content-type: audio/")) {
                content_type = headers.contains ("audio/wav") || headers.contains ("audio/x-wav") ? "audio/wav" : "audio/mpeg";
                return new Bytes (bytes[body_start:body_end]);
            }
            start = next;
        }
        throw new MusicError.BAD_RESPONSE ("The music server returned no audio.");
    }

    static int find (uint8[] haystack, uint8[] needle, int from) {
        for (int i = from; i + needle.length <= haystack.length; i++) {
            if (Memory.cmp ((uint8*) haystack + i, needle, needle.length) == 0) return i;
        }
        return -1;
    }

    // A free loopback port: ace-server listens on TCP only
    static uint16 free_port () throws Error {
        var s = new Socket (SocketFamily.IPV4, SocketType.STREAM, SocketProtocol.DEFAULT);
        s.bind (new InetSocketAddress (new InetAddress.loopback (SocketFamily.IPV4), 0), false);
        uint16 port = (uint16) ((InetSocketAddress) s.get_local_address ()).port;
        s.close ();
        return port;
    }

    // ace-server scans a directory for GGUF files; the store keeps them under digest names, so link them by title
    string models_dir (string id) throws Error {
        var dir = Path.build_filename (run_dir, "music-" + id);
        Store.remove_tree (dir);
        DirUtils.create_with_parents (dir, 0700);
        var oci = Path.build_filename (store.path_of (id), "oci");
        var parser = new Json.Parser ();
        parser.load_from_file (Path.build_filename (oci, "manifest.json"));
        foreach (var node in parser.get_root ().get_object ().get_array_member ("layers").get_elements ()) {
            var layer = node.get_object ();
            if (!layer.has_member ("annotations")) continue;
            var annotations = layer.get_object_member ("annotations");
            if (!annotations.has_member ("org.opencontainers.image.title")) continue;
            var title = Path.get_basename (annotations.get_string_member ("org.opencontainers.image.title"));
            if (!title.has_suffix (".gguf")) continue;
            var digest = layer.get_string_member ("digest");
            var blob = Path.build_filename (oci, digest.substring (digest.index_of (":") + 1));
            if (FileUtils.symlink (blob, Path.build_filename (dir, title)) != 0) {
                throw new MusicError.START_FAILED ("Could not link %s", title);
            }
        }
        return dir;
    }

    async void start_server (string id) throws Error {
        var m = catalog.find (id);
        if (m == null) throw new MusicError.NO_MODEL ("%s is not in the catalog", id);
        var fit = Fit.check (m, hardware, catalog);
        if (fit.placement == Placement.NONE) throw new MusicError.START_FAILED ("%s: %s", m.name, fit.reason);

        var dir = models_dir (id);
        var port = free_port ();
        var binary = Environment.get_variable ("OCULUS_MODELS_ACE_SERVER") ?? "ace-server";
        if (Tools.locate (binary) == null) {
            throw new MusicError.START_FAILED ("Music generation is not installed on this PC (the program %s is missing; it comes with the acestep-cpp package)", binary);
        }
        string[] argv = { binary, "--models", dir, "--host", "127.0.0.1", "--port", port.to_string () };
        if (fit.placement == Placement.CPU) {
            argv += "--device";
            argv += "CPU";
        }
        proc = new SubprocessLauncher (SubprocessFlags.STDOUT_SILENCE | SubprocessFlags.STDERR_PIPE).spawnv (argv);
        var tail = new Tail ();
        tail.follow (proc);

        var child = proc;
        bool exited = false;
        child.wait_async.begin (null, (obj, res) => {
            try { child.wait_async.end (res); } catch (Error e) {}
            exited = true;
        });

        base_url = "http://127.0.0.1:%u".printf (port);
        var s = new Soup.Session ();
        for (int i = 0; i < 600; i++) {
            if (exited) {
                proc = null;
                var why = tail.reason ();
                throw new MusicError.START_FAILED ("The music server for %s stopped while starting%s", m.name, why != "" ? ": " + why : "");
            }
            try {
                var msg = new Soup.Message ("GET", base_url + "/health");
                yield s.send_and_read_async (msg, Priority.DEFAULT, null);
                if (msg.status_code == 200) {
                    session = s;
                    loaded_id = id;
                    changed ();
                    return;
                }
            } catch (Error e) {
                // Not accepting yet.
            }
            Timeout.add (100, start_server.callback);
            yield;
        }
        proc.force_exit ();
        proc = null;
        throw new MusicError.START_FAILED ("%s took too long to start", m.name);
    }

    async void stop_server () {
        if (proc == null) return;
        var p = proc;
        proc = null;
        loaded_id = null;
        session = null;
        changed ();
        p.send_signal (Posix.Signal.TERM);
        var timeout = Timeout.add_seconds (10, () => {
            p.force_exit ();
            return Source.REMOVE;
        });
        try {
            yield p.wait_async ();
        } catch (Error e) {}
        Source.remove (timeout);
    }
}

}
