// Serves one OpenVINO model (NPU, GPU or CPU) the way llama-server does, for the Oculus model service:
//
//   oculus-models-openvino --model DIR --device NPU --listen /run/user/1000/oculus-models/llama-ID.sock --alias ID
//
// Answers GET /health, GET /v1/models and POST /v1/chat/completions (streamed or not) on a Unix socket, and never touches
// the network. One request runs at a time. Plain completions are not served: OpenVINO's C interface only takes a chat
// history, and a completion model runs on llama.cpp anyway.

class Request : Object {
    public Soup.ServerMessage msg;
    public OvGenai.ChatHistory history;
    public OvGenai.GenerationConfig config;
    public bool stream;
    public string id;
    public size_t max_new_tokens;
    public bool gone = false;
    public uint chunks = 0;
}

class Globals {
    public static OvGenai.LlmPipeline pipeline;
    public static string alias_name = "";
    public static Mutex run_lock;
}

string new_id () {
    return "chatcmpl-" + Uuid.string_random ().replace ("-", "").substring (0, 24);
}

string json_of (Json.Builder b) {
    var gen = new Json.Generator ();
    gen.root = b.get_root ();
    return gen.to_data (null);
}

string chunk_json (string id, string? text, string? role, string? finish) {
    var b = new Json.Builder ();
    b.begin_object ();
    b.set_member_name ("id").add_string_value (id);
    b.set_member_name ("object").add_string_value ("chat.completion.chunk");
    b.set_member_name ("created").add_int_value (new DateTime.now_utc ().to_unix ());
    b.set_member_name ("model").add_string_value (Globals.alias_name);
    b.set_member_name ("choices").begin_array ().begin_object ();
    b.set_member_name ("index").add_int_value (0);
    b.set_member_name ("delta").begin_object ();
    if (role != null) b.set_member_name ("role").add_string_value (role);
    if (text != null) b.set_member_name ("content").add_string_value (text);
    b.end_object ();
    if (finish != null) b.set_member_name ("finish_reason").add_string_value (finish);
    else b.set_member_name ("finish_reason").add_null_value ();
    b.end_object ().end_array ().end_object ();
    return json_of (b);
}

void fail (Soup.ServerMessage msg, uint status, string message, string type) {
    var b = new Json.Builder ();
    b.begin_object ().set_member_name ("error").begin_object ();
    b.set_member_name ("message").add_string_value (message);
    b.set_member_name ("type").add_string_value (type);
    b.end_object ().end_object ();
    msg.set_status (status, null);
    msg.set_response ("application/json", Soup.MemoryUse.COPY, json_of (b).data);
}

// Called by OpenVINO on the generating thread for each piece of text; the piece goes to the main thread to be sent.
OvGenai.StreamingStatus on_text (string text, void* args) {
    var req = (Request) args;
    if (req.gone) return OvGenai.StreamingStatus.CANCEL;
    var piece = text;
    req.chunks++;
    if (req.stream) {
        Idle.add (() => {
            if (req.gone) return Source.REMOVE;
            var data = "data: " + chunk_json (req.id, piece, null, null) + "\n\n";
            req.msg.get_response_body ().append (Soup.MemoryUse.COPY, data.data);
            req.msg.unpause ();
            return Source.REMOVE;
        });
    }
    return OvGenai.StreamingStatus.RUNNING;
}

void generate (Request req) {
    Globals.run_lock.lock ();
    OvGenai.DecodedResults? results = null;
    var streamer = OvGenai.Streamer () { callback_func = on_text, args = req };
    int status = Globals.pipeline.generate_with_history (req.history, req.config, streamer, out results);
    string text = "";
    size_t input_tokens = 0, output_tokens = 0;
    if (status == 0 && results != null) {
        size_t size = 0;
        results.get_string (null, ref size);
        var buf = new uint8[size + 1];
        size_t cap = size + 1;
        results.get_string (buf, ref cap);
        text = (string) buf;
        OvGenai.PerfMetrics? m = null;
        if (results.get_perf_metrics (out m) == 0 && m != null) {
            m.get_num_input_tokens (out input_tokens);
            m.get_num_generation_tokens (out output_tokens);
            m = null;
        }
    }
    results = null;
    Globals.run_lock.unlock ();

    var final_text = text;
    var ok = status == 0;
    var in_t = input_tokens;
    var out_t = output_tokens;
    Idle.add (() => {
        if (req.gone) return Source.REMOVE;
        var msg = req.msg;
        if (req.stream) {
            if (ok) {
                var finish = (out_t >= req.max_new_tokens) ? "length" : "stop";
                var data = "data: " + chunk_json (req.id, null, null, finish) + "\n\ndata: [DONE]\n\n";
                msg.get_response_body ().append (Soup.MemoryUse.COPY, data.data);
            }
            msg.get_response_body ().complete ();
            msg.unpause ();
            return Source.REMOVE;
        }
        if (!ok) {
            fail (msg, 500, "The model could not answer.", "server_error");
        } else {
            var b = new Json.Builder ();
            b.begin_object ();
            b.set_member_name ("id").add_string_value (req.id);
            b.set_member_name ("object").add_string_value ("chat.completion");
            b.set_member_name ("created").add_int_value (new DateTime.now_utc ().to_unix ());
            b.set_member_name ("model").add_string_value (Globals.alias_name);
            b.set_member_name ("choices").begin_array ().begin_object ();
            b.set_member_name ("index").add_int_value (0);
            b.set_member_name ("message").begin_object ();
            b.set_member_name ("role").add_string_value ("assistant");
            b.set_member_name ("content").add_string_value (final_text);
            b.end_object ();
            b.set_member_name ("finish_reason").add_string_value ((out_t >= req.max_new_tokens) ? "length" : "stop");
            b.end_object ().end_array ();
            b.set_member_name ("usage").begin_object ();
            b.set_member_name ("prompt_tokens").add_int_value ((int64) in_t);
            b.set_member_name ("completion_tokens").add_int_value ((int64) out_t);
            b.set_member_name ("total_tokens").add_int_value ((int64) (in_t + out_t));
            b.end_object ().end_object ();
            msg.set_status (200, null);
            msg.set_response ("application/json", Soup.MemoryUse.COPY, json_of (b).data);
        }
        msg.unpause ();
        return Source.REMOVE;
    });
}

string content_text (Json.Node? node) {
    if (node == null) return "";
    if (node.get_node_type () == Json.NodeType.VALUE) return node.get_string ();
    if (node.get_node_type () == Json.NodeType.ARRAY) {
        var sb = new StringBuilder ();
        node.get_array ().foreach_element ((a, i, part) => {
            if (part.get_node_type () == Json.NodeType.OBJECT && part.get_object ().has_member ("text")) {
                sb.append (part.get_object ().get_string_member ("text"));
            }
        });
        return sb.str;
    }
    return "";
}

void on_chat (Soup.ServerMessage msg) {
    var body = msg.get_request_body ().flatten ();
    Json.Object o;
    try {
        var parser = new Json.Parser ();
        parser.load_from_data ((string) body.get_data (), (ssize_t) body.get_size ());
        o = parser.get_root ().get_object ();
    } catch (Error e) {
        fail (msg, 400, "The request body is not valid JSON.", "invalid_request_error");
        return;
    }
    if (!o.has_member ("messages")) {
        fail (msg, 400, "\"messages\" is missing.", "invalid_request_error");
        return;
    }

    // Plain {role, content} messages: a list of text parts becomes one string
    var mb = new Json.Builder ();
    mb.begin_array ();
    o.get_array_member ("messages").foreach_element ((a, i, n) => {
        var m = n.get_object ();
        mb.begin_object ();
        mb.set_member_name ("role").add_string_value (m.get_string_member_with_default ("role", "user"));
        mb.set_member_name ("content").add_string_value (content_text (m.get_member ("content")));
        mb.end_object ();
    });
    mb.end_array ();

    var req = new Request ();
    req.msg = msg;
    OvGenai.JsonContainer? messages = null;
    if (OvGenai.JsonContainer.create_from_json_string (out messages, json_of (mb)) != 0 ||
        OvGenai.ChatHistory.create_from_json_container (out req.history, messages) != 0) {
        fail (msg, 400, "The messages could not be read.", "invalid_request_error");
        return;
    }
    // The model's own template runs on the history. chat_template_kwargs reaches it (enable_thinking, for Qwen3).
    if (o.has_member ("chat_template_kwargs") && o.get_member ("chat_template_kwargs").get_node_type () == Json.NodeType.OBJECT) {
        var eb = new Json.Builder ();
        eb.begin_object ();
        o.get_object_member ("chat_template_kwargs").foreach_member ((obj, name, node) => {
            eb.set_member_name (name).add_value (node.copy ());
        });
        eb.end_object ();
        OvGenai.JsonContainer? extra = null;
        if (OvGenai.JsonContainer.create_from_json_string (out extra, json_of (eb)) == 0) {
            req.history.set_extra_context (extra);
        }
    }

    OvGenai.GenerationConfig.create (out req.config);
    int64 limit = 1024;
    if (o.has_member ("max_tokens") && !o.get_null_member ("max_tokens")) limit = o.get_int_member ("max_tokens");
    else if (o.has_member ("max_completion_tokens") && !o.get_null_member ("max_completion_tokens")) limit = o.get_int_member ("max_completion_tokens");
    req.max_new_tokens = (size_t) limit.clamp (1, 32768);
    req.config.set_max_new_tokens (req.max_new_tokens);
    if (o.has_member ("temperature") && !o.get_null_member ("temperature") && o.get_double_member ("temperature") > 0) {
        req.config.set_do_sample (true);
        req.config.set_temperature ((float) o.get_double_member ("temperature"));
        if (o.has_member ("top_p") && !o.get_null_member ("top_p")) req.config.set_top_p ((float) o.get_double_member ("top_p"));
    }
    if (o.has_member ("stop") && !o.get_null_member ("stop")) {
        string[] stops = {};
        var node = o.get_member ("stop");
        if (node.get_node_type () == Json.NodeType.VALUE) stops += node.get_string ();
        else node.get_array ().foreach_element ((a, i, s) => { stops += s.get_string (); });
        if (stops.length > 0) {
            req.config.set_stop_strings (stops);
            req.config.set_include_stop_str_in_output (false);
        }
    }
    req.stream = o.has_member ("stream") && o.get_boolean_member ("stream");
    req.id = new_id ();

    msg.pause ();
    msg.disconnected.connect (() => { req.gone = true; });
    if (req.stream) {
        msg.set_status (200, null);
        msg.get_response_headers ().set_content_type ("text/event-stream", null);
        msg.get_response_headers ().append ("Cache-Control", "no-cache");
        msg.get_response_headers ().set_encoding (Soup.Encoding.CHUNKED);
        var first = "data: " + chunk_json (req.id, "", "assistant", null) + "\n\n";
        msg.get_response_body ().append (Soup.MemoryUse.COPY, first.data);
    }
    new Thread<void> ("generate", () => { generate (req); });
}

void on_request (Soup.Server server, Soup.ServerMessage msg, string path, HashTable<string, string>? query) {
    var method = msg.get_method ();
    if (method == "GET" && path == "/health") {
        msg.set_status (200, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, "{\"status\": \"ok\"}".data);
    } else if (method == "GET" && path == "/v1/models") {
        msg.set_status (200, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY,
                          "{\"object\": \"list\", \"data\": [{\"id\": \"%s\", \"object\": \"model\"}]}".printf (Globals.alias_name).data);
    } else if (method == "POST" && path == "/v1/chat/completions") {
        on_chat (msg);
    } else {
        fail (msg, 404, "Not found", "invalid_request_error");
    }
}

int main (string[] args) {
    string? model = null, device = "NPU", listen = null;
    Globals.run_lock = Mutex ();
    int context = int.parse (Environment.get_variable ("OCULUS_MODELS_CONTEXT") ?? "4096");
    Globals.alias_name = "model";
    for (int i = 1; i + 1 < args.length; i += 2) {
        switch (args[i]) {
            case "--model": model = args[i + 1]; break;
            case "--device": device = args[i + 1].up (); break;
            case "--listen": listen = args[i + 1]; break;
            case "--alias": Globals.alias_name = args[i + 1]; break;
            case "--context": context = int.parse (args[i + 1]); break;
            default: stderr.printf ("Unknown option %s\n", args[i]); return 2;
        }
    }
    if (model == null || listen == null) {
        stderr.printf ("Usage: oculus-models-openvino --model DIR --device NPU|GPU|CPU --listen SOCKET [--alias ID] [--context N]\n");
        return 2;
    }

    int status;
    if (device == "NPU") {
        // The NPU compiles a fixed shape: the longest prompt it accepts, and room for the answer after it
        var prompt_len = int.max (1024, context - 1024).to_string ();
        status = OvGenai.LlmPipeline.create (model, device, 4, out Globals.pipeline, "MAX_PROMPT_LEN", prompt_len, "MIN_RESPONSE_LEN", "1024");
    } else {
        status = OvGenai.LlmPipeline.create (model, device, 0, out Globals.pipeline);
    }
    if (status != 0) {
        stderr.printf ("OpenVINO could not load %s on %s (status %d)\n", model, device, status);
        return 1;
    }

    var soup = (Soup.Server) Object.new (typeof (Soup.Server));
    soup.add_handler (null, on_request);
    var service = new SocketService ();
    try {
        FileUtils.unlink (listen);
        service.add_address (new UnixSocketAddress (listen), SocketType.STREAM, SocketProtocol.DEFAULT, null, null);
    } catch (Error e) {
        stderr.printf ("Could not listen on %s: %s\n", listen, e.message);
        return 1;
    }
    service.incoming.connect ((conn, src) => {
        try {
            soup.accept_iostream (conn, conn.get_local_address (), conn.get_remote_address ());
        } catch (Error e) {
            warning ("Could not serve a connection: %s", e.message);
        }
        return true;
    });
    service.start ();
    FileUtils.chmod (listen, 0600);

    var loop = new MainLoop ();
    Unix.signal_add (Posix.Signal.TERM, () => { loop.quit (); return Source.REMOVE; });
    Unix.signal_add (Posix.Signal.INT, () => { loop.quit (); return Source.REMOVE; });
    loop.run ();
    FileUtils.unlink (listen);
    return 0;
}
