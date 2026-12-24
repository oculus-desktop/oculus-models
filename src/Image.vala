namespace OculusModels {

errordomain ImageError {
    BAD_REQUEST,
    NO_MODEL,
    NOT_INSTALLED,
    START_FAILED,
    JOB_FAILED,
    BAD_RESPONSE
}

// Generates pictures with stable-diffusion.cpp's sd-server. Its model files are many (a diffusion model, a text encoder
// and a VAE), so the store keeps them as one OCI artifact whose layers carry the title (file name) and a slot (what the
// file is for). The server is started for the first request with those files linked under category folders, kept for a
// while, and stopped when idle. Each request names the recipe and the files, which the server loads on demand.
public class Image : Object {
    public Catalog catalog { get; construct; }
    public Hardware hardware { get; construct; }
    public Store store { get; construct; }
    public string run_dir { get; construct; }
    public uint idle_seconds { get; set; default = 60; }

    public signal void changed ();

    // base64 characters: 32 MiB of picture
    const int MAX_INIT_IMAGE = 44739243;
    const string SLOT_ANNOTATION = "org.oculusdesktop.model.slot";

    Subprocess? proc = null;
    string? loaded_id = null;
    string loaded_device = "gpu";
    Soup.Session? session = null;
    string base_url = "";
    uint idle_source = 0;
    bool busy = false;
    // slot id -> file id (category/name), for the model that is loaded
    Json.Object? selection = null;

    public Image (Catalog catalog, Hardware hardware, Store store, string run_dir) {
        Object (catalog: catalog, hardware: hardware, store: store, run_dir: run_dir);
        var idle = Environment.get_variable ("OCULUS_MODELS_IDLE_SECONDS");
        if (idle != null) idle_seconds = (uint) int.parse (idle);
    }

    public string? loaded () {
        return loaded_id;
    }

    public string device () {
        return loaded_device;
    }

    public string? resolve (string? requested, string kind = "image") {
        if (requested != null && requested != "") return requested;
        foreach (var id in store.installed ()) {
            var m = catalog.find (id);
            if (m != null && m.kind == kind) return id;
        }
        return null;
    }

    // request is the body of POST /oculus/v1/images/generate: prompt, optional width, height, seed, steps, model, and for a
    // picture that starts from another one: init_image (base64 or a data URI of the picture) with strength (0 to 1: how far
    // the result may move away from it).
    // The result is the picture (PNG) and its content type.
    // With video = true it is the body of POST /oculus/v1/videos/generate instead: the same, plus video_frames and fps, and the
    // result is a video file (WebM).
    public async Bytes generate (Json.Object request, bool video, out string content_type) throws Error {
        if (!request.has_member ("prompt")) throw new ImageError.BAD_REQUEST ("The request has no prompt.");
        if (request.has_member ("init_image")) {
            var init = request.get_member ("init_image");
            if (init.get_value_type () != typeof (string) || init.get_string ().length > MAX_INIT_IMAGE) {
                throw new ImageError.BAD_REQUEST ("init_image must be a picture, base64 encoded, of at most 32 MiB.");
            }
            if (request.has_member ("strength")) {
                var strength = request.get_double_member ("strength");
                if (strength < 0.0 || strength > 1.0) throw new ImageError.BAD_REQUEST ("strength must be between 0 and 1.");
            }
        }
        var id = resolve (request.has_member ("model") ? request.get_string_member ("model") : null, video ? "video" : "image");
        if (id == null) throw new ImageError.NO_MODEL (video ? "No video model is installed." : "No image model is installed.");
        if (video) {
            var frames = request.has_member ("video_frames") ? request.get_int_member ("video_frames") : 33;
            var fps = request.has_member ("fps") ? request.get_int_member ("fps") : 16;
            if (frames < 1 || frames > 241 || fps < 1 || fps > 60) {
                throw new ImageError.BAD_REQUEST ("video_frames must be 1 to 241 and fps 1 to 60.");
            }
        }
        if (!store.is_installed (id)) throw new ImageError.NOT_INSTALLED ("%s is not installed", id);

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
            var m = catalog.find (id);

            var job_request = new Json.Object ();
            foreach (var key in new string[] { "prompt", "negative_prompt", "width", "height", "seed", "video_frames", "fps" }) {
                if (request.has_member (key)) job_request.set_member (key, request.get_member (key).copy ());
            }
            if (request.has_member ("init_image")) {
                job_request.set_member ("init_image", request.get_member ("init_image").copy ());
                if (request.has_member ("strength")) job_request.set_double_member ("strength", request.get_double_member ("strength"));
            }
            if (request.has_member ("steps")) {
                var sample = new Json.Object ();
                sample.set_int_member ("sample_steps", request.get_int_member ("steps"));
                job_request.set_object_member ("sample_params", sample);
            }
            var model = new Json.Object ();
            model.set_string_member ("recipe", m.recipe ?? m.id);
            model.set_object_member ("models", selection.ref ());
            job_request.set_object_member ("model", model);
            job_request.set_string_member ("output_format", video ? "webm" : "png");

            var result = yield run_job (to_json (job_request), video ? "vid_gen" : "img_gen");
            if (video) {
                content_type = result.has_member ("mime_type") ? result.get_string_member ("mime_type") : "video/webm";
                if (!result.has_member ("b64_json")) throw new ImageError.BAD_RESPONSE ("The video server returned no video.");
                return new Bytes (Base64.decode (result.get_string_member ("b64_json")));
            }
            content_type = "image/png";
            return first_image (result);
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

    static Json.Object parse_object (Bytes bytes) throws Error {
        var parser = new Json.Parser ();
        parser.load_from_data ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
        return parser.get_root ().get_object ();
    }

    // Submits the job and polls it to the end. The result object is returned.
    async Json.Object run_job (string body, string endpoint) throws Error {
        var post = new Soup.Message ("POST", base_url + "/sdcpp/v1/" + endpoint);
        post.set_request_body_from_bytes ("application/json", new Bytes (body.data));
        var reply = yield session.send_and_read_async (post, Priority.DEFAULT, null);
        if (post.status_code != 202 && post.status_code != 200) {
            throw new ImageError.JOB_FAILED ("The image server refused the request: %s", (string) reply.get_data ());
        }
        var job = parse_object (reply).get_string_member ("id");

        // A picture takes from seconds to minutes; the model loads the first time
        for (int i = 0; i < 6000; i++) {
            var poll = new Soup.Message ("GET", "%s/sdcpp/v1/jobs/%s".printf (base_url, job));
            var status_bytes = yield session.send_and_read_async (poll, Priority.DEFAULT, null);
            var o = parse_object (status_bytes);
            var status = o.get_string_member ("status");
            if (status == "completed") {
                if (!o.has_member ("result") || o.get_null_member ("result")) {
                    throw new ImageError.BAD_RESPONSE ("The image server finished without a picture.");
                }
                return o.get_object_member ("result");
            }
            if (status == "failed" || status == "cancelled") {
                var why = "";
                if (o.has_member ("error") && !o.get_null_member ("error")) {
                    var e = o.get_object_member ("error");
                    why = e.has_member ("message") ? ": " + e.get_string_member ("message") : "";
                }
                throw new ImageError.JOB_FAILED ("The image job %s%s.", status, why);
            }
            Timeout.add (250, run_job.callback);
            yield;
        }
        throw new ImageError.JOB_FAILED ("The image job took too long.");
    }

    // The result lists the pictures; the first one is the answer
    static Bytes first_image (Json.Object result) throws Error {
        foreach (var key in new string[] { "images", "data" }) {
            if (!result.has_member (key)) continue;
            var list = result.get_array_member (key);
            if (list.get_length () == 0) continue;
            var item = list.get_object_element (0);
            if (item.has_member ("b64_json")) return new Bytes (Base64.decode (item.get_string_member ("b64_json")));
        }
        throw new ImageError.BAD_RESPONSE ("The image server returned no picture.");
    }

    static uint16 free_port () throws Error {
        var s = new Socket (SocketFamily.IPV4, SocketType.STREAM, SocketProtocol.DEFAULT);
        s.bind (new InetSocketAddress (new InetAddress.loopback (SocketFamily.IPV4), 0), false);
        uint16 port = (uint16) ((InetSocketAddress) s.get_local_address ()).port;
        s.close ();
        return port;
    }

    static string category_of (string slot) {
        switch (slot) {
            case "vae":
            case "tae":
                return "vae";
            case "diffusion_model":
            case "high_noise_diffusion_model":
                return "diffusion_models";
            case "tokenizer":
                return "tokenizers";
            default:
                return "text_encoders";
        }
    }

    // sd-server looks for files in category folders under its model directory, and refuses a link that leads outside that
    // directory. The store keeps the files under digest names in <model>/oci, so the model's own folder is the model
    // directory: each layer is linked under its category with a relative link into oci, and the slot remembers which file
    // fills which slot. Only the category folders are rebuilt each time; the stored files are never touched.
    string models_dir (string id) throws Error {
        var dir = store.path_of (id);
        foreach (var category in new string[] { "diffusion_models", "text_encoders", "vae", "tokenizers" }) {
            Store.remove_tree (Path.build_filename (dir, category));
        }
        selection = new Json.Object ();
        var oci = Path.build_filename (dir, "oci");
        var parser = new Json.Parser ();
        parser.load_from_file (Path.build_filename (oci, "manifest.json"));
        foreach (var node in parser.get_root ().get_object ().get_array_member ("layers").get_elements ()) {
            var layer = node.get_object ();
            if (!layer.has_member ("annotations")) continue;
            var annotations = layer.get_object_member ("annotations");
            if (!annotations.has_member ("org.opencontainers.image.title") || !annotations.has_member (SLOT_ANNOTATION)) continue;
            var title = Path.get_basename (annotations.get_string_member ("org.opencontainers.image.title"));
            var slot = annotations.get_string_member (SLOT_ANNOTATION);
            var category = category_of (slot);
            var digest = layer.get_string_member ("digest");
            var blob = Path.build_filename ("..", "oci", digest.substring (digest.index_of (":") + 1));
            DirUtils.create_with_parents (Path.build_filename (dir, category), 0700);
            if (FileUtils.symlink (blob, Path.build_filename (dir, category, title)) != 0) {
                throw new ImageError.START_FAILED ("Could not link %s", title);
            }
            selection.set_string_member (slot, "%s/%s".printf (category, title));
        }
        if (selection.get_size () == 0) throw new ImageError.START_FAILED ("%s has no model files", id);
        return dir;
    }

    async void start_server (string id) throws Error {
        var m = catalog.find (id);
        if (m == null) throw new ImageError.NO_MODEL ("%s is not in the catalog", id);
        var fit = Fit.check (m, hardware, catalog);
        if (fit.placement == Placement.NONE) throw new ImageError.START_FAILED ("%s: %s", m.name, fit.reason);

        var dir = models_dir (id);
        var port = free_port ();
        string binary;
        string[] extra = {};
        var cpu_binary = Environment.get_variable ("OCULUS_MODELS_SD_SERVER") ?? "sd-server";
        var cuda_binary = Environment.get_variable ("OCULUS_MODELS_SD_SERVER_CUDA") ?? "sd-server-cuda";
        if (fit.placement == Placement.CPU) {
            binary = cpu_binary;
            loaded_device = "cpu";
        } else if (Tools.locate (cuda_binary) != null) {
            // The CUDA build is a separate program: the project does not make CUDA a loadable module
            binary = cuda_binary;
            loaded_device = fit.placement == Placement.GPU_OFFLOAD ? "gpu-offload" : "gpu";
            if (fit.placement == Placement.GPU_OFFLOAD) extra += "--offload-to-cpu";
        } else {
            // Without the CUDA program the processor build still makes the picture, slowly
            binary = cpu_binary;
            loaded_device = "cpu";
            warning ("%s is not installed; %s runs on the processor", cuda_binary, m.name);
        }
        if (Tools.locate (binary) == null) {
            throw new ImageError.START_FAILED ("Picture and video generation is not installed on this PC (the program %s is missing; it comes with the stable-diffusion-cpp package)", binary);
        }
        string[] argv = { binary, "--model-dir", dir, "--listen-ip", "127.0.0.1", "--listen-port", port.to_string () };
        foreach (var e in extra) argv += e;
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
        s.timeout = 0;
        s.idle_timeout = 0;
        for (int i = 0; i < 600; i++) {
            if (exited) {
                proc = null;
                var why = tail.reason ();
                throw new ImageError.START_FAILED ("The image server for %s stopped while starting%s", m.name, why != "" ? ": " + why : "");
            }
            try {
                var msg = new Soup.Message ("GET", base_url + "/sdcpp/v1/capabilities");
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
        throw new ImageError.START_FAILED ("%s took too long to start", m.name);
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
