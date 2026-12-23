namespace OculusModels {

// Why a provider could not help, in words that name the provider and never carry a key or what was sent
public class Failure : Object {
    public uint status { get; set; }
    public string kind { get; set; }
    public string message { get; set; }
    public string? retry_after { get; set; default = null; }

    public Failure (uint status, string kind, string message) {
        Object (status: status, kind: kind, message: message);
    }

    // `key` is scrubbed from the provider's own words before they are repeated
    public static Failure from_http (Provider p, uint http, string body, string? retry_after, string key) {
        string? theirs = null;
        try {
            var parser = new Json.Parser ();
            parser.load_from_data (body);
            var root = parser.get_root ();
            if (root.get_node_type () == Json.NodeType.ARRAY && root.get_array ().get_length () > 0) root = root.get_array ().get_element (0);
            if (root.get_node_type () == Json.NodeType.OBJECT && root.get_object ().has_member ("error")) {
                var e = root.get_object ().get_member ("error");
                if (e.get_node_type () == Json.NodeType.OBJECT && e.get_object ().has_member ("message")) {
                    theirs = e.get_object ().get_string_member ("message");
                }
            }
        } catch (Error e) {
            // Not JSON: say nothing of the body
        }
        if (theirs != null) {
            theirs = theirs.replace (key, "[key]");
            if (theirs.length > 300) theirs = theirs.substring (0, 300);
        }
        Failure f;
        if (http == 401 || http == 403) {
            f = new Failure (401, "provider_key_rejected", "%s did not accept the saved key. Check it in AI Settings.".printf (p.name));
        } else if (http == 429) {
            f = new Failure (429, "rate_limited", "%s is limiting requests right now. Try again in a moment.".printf (p.name));
            f.retry_after = retry_after;
        } else if (http == 404) {
            f = new Failure (404, "model_not_found", "%s does not know that model.".printf (p.name));
        } else if (http >= 500) {
            f = new Failure (503, "provider_unavailable", "%s is not answering right now.".printf (p.name));
            f.retry_after = retry_after;
        } else if (http >= 400) {
            f = new Failure (http == 422 ? 400 : http, "invalid_request_error",
                             theirs != null ? "%s: %s".printf (p.name, theirs) : "%s refused the request.".printf (p.name));
        } else {
            f = new Failure (502, "provider_error", "%s answered in a way the service does not understand.".printf (p.name));
        }
        return f;
    }
}

class ModelCache : Object {
    public CloudModel[] list = {};
    public int64 at = 0;
}

// The cloud side of the model service: the four providers, the person's keys, and every check that comes before a request
// leaves the computer. A request goes out only when AI is on, a parent has not held cloud back, the master and the
// provider's switch are on, the request is not marked private, the app's policy and consent allow it, the model is one the
// provider lists, and a key is saved. Nothing about a request (its text, tools or answer) is stored or logged.
public class Cloud : Object {
    public Prefs prefs { get; construct; }
    public Provider[] providers = {};

    Soup.Session session = new Soup.Session () { timeout = 90, user_agent = "oculus-models/27" };
    HashTable<string, ModelCache> caches = new HashTable<string, ModelCache> (str_hash, str_equal);
    const int64 FRESH = 600 * 1000000;

    // `urls` ("anthropic=http://127.0.0.1:1,openai=...") points providers at test servers; only tests set it
    public Cloud (Prefs prefs, string? urls = null) {
        Object (prefs: prefs);
        providers = {
            new AnthropicProvider (),
            new CompatProvider ("openai", "OpenAI", "Oa", "https://api.openai.com/v1"),
            new CompatProvider ("gemini", "Google Gemini", "Ge", "https://generativelanguage.googleapis.com/v1beta/openai"),
            new CompatProvider ("xai", "xAI", "xA", "https://api.x.ai/v1")
        };
        if (urls != null) {
            foreach (var pair in urls.split (",")) {
                var kv = pair.split ("=", 2);
                if (kv.length == 2) {
                    var p = find (kv[0]);
                    if (p != null) p.base_url = kv[1];
                }
            }
        }
    }

    public Provider? find (string id) {
        foreach (var p in providers) {
            if (p.id == id) return p;
        }
        return null;
    }

    // A model id for apps is "<provider>:<the provider's own id>"
    public Provider? owner (string requested, out string model) {
        model = requested;
        var colon = requested.index_of_char (':');
        if (colon <= 0) return null;
        var p = find (requested.substring (0, colon));
        if (p != null) model = requested.substring (colon + 1);
        return p;
    }

    // Family and the master switch
    public bool allowed () {
        return Enabled.permits ("cloud") && prefs.cloud_on ();
    }

    public bool usable (Provider p) {
        return allowed () && prefs.provider_on (p.id);
    }

    // ---- models ----

    async string? read_text (Soup.Message m, Cancellable? cancel, out uint status, out string? retry) {
        status = 0;
        retry = null;
        try {
            var input = yield session.send_async (m, Priority.DEFAULT, cancel);
            status = m.status_code;
            retry = m.get_response_headers ().get_one ("retry-after");
            var all = new ByteArray ();
            var buf = new uint8[8192];
            while (all.len < 8 * 1024 * 1024) {
                var n = yield input.read_async (buf, Priority.DEFAULT, cancel);
                if (n <= 0) break;
                all.append (buf[0:n]);
            }
            all.append ({ 0 });
            return (string) all.data;
        } catch (Error e) {
            return null;
        }
    }

    // Asks the provider for its models when the saved list is old or `force`; null on success
    public async Failure? fetch_models (Provider p, string key, bool force = false) {
        var c = caches[p.id];
        if (!force && c != null && GLib.get_monotonic_time () - c.at < FRESH) return null;
        uint status;
        string? retry;
        var text = yield read_text (p.models_message (key), null, out status, out retry);
        if (text == null) return new Failure (502, "provider_unreachable", "Could not reach %s.".printf (p.name));
        if (status >= 400) return Failure.from_http (p, status, text, retry, key);
        try {
            var parser = new Json.Parser ();
            parser.load_from_data (text);
            var fresh = new ModelCache ();
            fresh.list = p.parse_models (parser.get_root ());
            fresh.at = GLib.get_monotonic_time ();
            caches[p.id] = fresh;
        } catch (Error e) {
            return new Failure (502, "provider_error", "%s sent a model list the service does not understand.".printf (p.name));
        }
        return null;
    }

    // The cloud entries of /oculus/v1/models: providers that are on and have a key, with the models they list. An app whose
    // policy is "never" sees none.
    public async void add_models (Json.Builder b, string app) {
        if (!allowed () || prefs.policy_of (app) == "never") return;
        foreach (var p in providers) {
            if (!usable (p)) continue;
            var key = yield Secrets.lookup (p.id);
            if (key == null) continue;
            if ((yield fetch_models (p, key)) != null && caches[p.id] == null) continue;
            foreach (var m in caches[p.id].list) {
                b.begin_object ();
                b.set_member_name ("id").add_string_value ("%s:%s".printf (p.id, m.id));
                b.set_member_name ("name").add_string_value (m.name);
                b.set_member_name ("kind").add_string_value ("chat");
                b.set_member_name ("provider").add_string_value (p.id);
                b.set_member_name ("provider_name").add_string_value (p.name);
                b.set_member_name ("where").add_string_value ("cloud:" + p.id);
                b.set_member_name ("device").add_string_value ("");
                b.set_member_name ("small").add_boolean_value (false);
                b.set_member_name ("tools").add_boolean_value (true);
                b.end_object ();
            }
        }
    }

    // The state AI Settings shows for each provider. Never the key.
    public async string status_json () {
        var b = new Json.Builder ();
        b.begin_object ();
        b.set_member_name ("enabled").add_boolean_value (prefs.cloud_on ());
        b.set_member_name ("allowed").add_boolean_value (Enabled.permits ("cloud"));
        b.set_member_name ("providers").begin_array ();
        foreach (var p in providers) {
            b.begin_object ();
            b.set_member_name ("id").add_string_value (p.id);
            b.set_member_name ("name").add_string_value (p.name);
            b.set_member_name ("monogram").add_string_value (p.monogram);
            b.set_member_name ("has_key").add_boolean_value (yield Secrets.has (p.id));
            b.set_member_name ("on").add_boolean_value (prefs.provider_on (p.id));
            b.end_object ();
        }
        b.end_array ().end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        return gen.to_data (null);
    }

    // Test connection: lists the provider's models with the saved key. Returns {"ok":bool,"models":n,"message":"..."}
    public async string test (string id) {
        var p = find (id);
        string message = "";
        int count = 0;
        bool ok = false;
        if (p == null) {
            message = "No such provider.";
        } else {
            var key = yield Secrets.lookup (id);
            if (key == null) {
                message = "No key is saved for %s.".printf (p.name);
            } else {
                var f = yield fetch_models (p, key, true);
                if (f != null) {
                    message = f.message;
                } else {
                    ok = true;
                    count = caches[id].list.length;
                    message = "%s answered.".printf (p.name);
                }
            }
        }
        var b = new Json.Builder ();
        b.begin_object ();
        b.set_member_name ("ok").add_boolean_value (ok);
        b.set_member_name ("models").add_int_value (count);
        b.set_member_name ("message").add_string_value (message);
        b.end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        return gen.to_data (null);
    }

    public void forget_models (string id) {
        caches.remove (id);
    }

    // ---- chat ----

    static void reply (Soup.ServerMessage msg, Failure f) {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("error").begin_object ();
        b.set_member_name ("message").add_string_value (f.message);
        b.set_member_name ("type").add_string_value (f.kind);
        b.end_object ().end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        msg.set_status (f.status, null);
        if (f.retry_after != null) msg.get_response_headers ().append ("Retry-After", f.retry_after);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, gen.to_data (null).data);
        msg.unpause ();
    }

    // The checks before anything leaves, in order. null means the request may go.
    public Failure? gate (Provider p, string app, bool is_private, bool agreed_now) {
        if (!Enabled.permits ("cloud")) {
            return new Failure (403, "cloud_not_allowed", "A parent has not allowed cloud providers on this account, so %s was not used.".printf (p.name));
        }
        if (!prefs.cloud_on () || !prefs.provider_on (p.id)) {
            return new Failure (403, "provider_off", "%s is turned off in AI Settings.".printf (p.name));
        }
        if (is_private) {
            return new Failure (403, "private_content", "This is private, so it is not sent to %s.".printf (p.name));
        }
        if (prefs.policy_of (app) == "never") {
            return new Failure (403, "cloud_never", "This app is set to use only models on this computer, so %s was not used.".printf (p.name));
        }
        if (!agreed_now && !prefs.consented (app, "cloud:" + p.id)) {
            return new Failure (403, "consent_required", "The person has not agreed to send this to %s yet.".printf (p.name));
        }
        return null;
    }

    public async void chat (Soup.ServerMessage msg, Provider p, string model, Json.Object request, string app,
                            bool is_private, bool agreed_now) {
        var refused = gate (p, app, is_private, agreed_now);
        if (refused != null) {
            reply (msg, refused);
            return;
        }
        var key = yield Secrets.lookup (p.id);
        if (key == null) {
            reply (msg, new Failure (401, "no_key", "No key is saved for %s. Add one in AI Settings.".printf (p.name)));
            return;
        }
        // Only a model the provider lists: ask again once before saying it is unknown
        var c = caches[p.id];
        bool known = false;
        for (int pass = 0; pass < 2 && !known; pass++) {
            var f = yield fetch_models (p, key, pass == 1);
            if (f != null) {
                reply (msg, f);
                return;
            }
            foreach (var m in caches[p.id].list) {
                if (m.id == model) known = true;
            }
        }
        if (!known) {
            reply (msg, new Failure (404, "model_not_found", "%s does not list a model called that.".printf (p.name)));
            return;
        }

        bool stream = request.has_member ("stream") && request.get_boolean_member ("stream");
        var cancel = new Cancellable ();
        var gone = msg.disconnected.connect (() => cancel.cancel ());
        bool started = false;
        var created = (int64) (get_real_time () / 1000000);
        var out_msg = p.chat_message (request, model, key);
        try {
            var input = yield session.send_async (out_msg, Priority.DEFAULT, cancel);
            if (out_msg.status_code >= 400) {
                var all = new ByteArray ();
                var buf = new uint8[8192];
                while (all.len < 65536) {
                    var n = yield input.read_async (buf, Priority.DEFAULT, cancel);
                    if (n <= 0) break;
                    all.append (buf[0:n]);
                }
                all.append ({ 0 });
                reply (msg, Failure.from_http (p, out_msg.status_code, (string) all.data,
                                               out_msg.get_response_headers ().get_one ("retry-after"), key));
            } else if (!stream) {
                var all = new ByteArray ();
                var buf = new uint8[8192];
                while (all.len < 16 * 1024 * 1024) {
                    var n = yield input.read_async (buf, Priority.DEFAULT, cancel);
                    if (n <= 0) break;
                    all.append (buf[0:n]);
                }
                all.append ({ 0 });
                var parser = new Json.Parser ();
                parser.load_from_data ((string) all.data);
                var gen = new Json.Generator ();
                gen.root = p.translate_response (parser.get_root (), created);
                msg.set_status (200, null);
                msg.set_response ("application/json", Soup.MemoryUse.COPY, gen.to_data (null).data);
                msg.unpause ();
            } else {
                started = true;
                msg.set_status (200, null);
                msg.get_response_headers ().set_content_type ("text/event-stream", null);
                msg.get_response_headers ().set_encoding (Soup.Encoding.CHUNKED);
                var tr = p.translator (model, created);
                if (tr == null) {
                    var buf = new uint8[8192];
                    while (true) {
                        var n = yield input.read_async (buf, Priority.DEFAULT, cancel);
                        if (n <= 0) break;
                        msg.get_response_body ().append (Soup.MemoryUse.COPY, buf[0:n]);
                        msg.unpause ();
                    }
                } else {
                    var lines = new DataInputStream (input);
                    lines.newline_type = DataStreamNewlineType.ANY;
                    while (!tr.finished) {
                        var line = yield lines.read_line_utf8_async (Priority.DEFAULT, cancel);
                        if (line == null) break;
                        if (!line.has_prefix ("data:")) continue;
                        foreach (var piece in tr.feed (line.substring (5).strip ())) {
                            msg.get_response_body ().append (Soup.MemoryUse.COPY, piece.data);
                            msg.unpause ();
                        }
                    }
                }
                msg.get_response_body ().complete ();
                msg.unpause ();
            }
        } catch (Error e) {
            // Nothing of the request or the provider's words goes into the log
            warning ("The request to %s did not finish", p.id);
            if (!started) {
                reply (msg, new Failure (502, "provider_unreachable", "Could not reach %s.".printf (p.name)));
            } else {
                msg.get_response_body ().complete ();
                msg.unpause ();
            }
        }
        msg.disconnect (gone);
        c = null;
    }
}

}
