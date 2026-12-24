namespace OculusModels {

// Builds the JSON for each route. Kept apart from the HTTP server so tests can call it directly.
public class Api : Object {
    public Hardware hardware { get; construct; }
    public Catalog catalog { get; construct; }
    public Store store { get; construct; }
    public Installer? installer { get; set; default = null; }

    public Api (Hardware hardware, Catalog catalog, Store store) {
        Object (hardware: hardware, catalog: catalog, store: store);
    }

    // Returns the HTTP status and fills body. Unknown paths are 404.
    public uint handle (string method, string path, out string body) {
        if (method == "GET") {
            switch (path) {
                case "/v1/models":
                    body = generate (openai_models ());
                    return 200;
                case "/api/tags":
                    body = generate (ollama_tags ());
                    return 200;
                case "/oculus/v1/status":
                    body = "{\"enabled\":%s}".printf (Enabled.get () ? "true" : "false");
                    return 200;
                case "/oculus/v1/installs":
                    body = installer != null ? installer.installs_json () : "{\"installs\":[]}";
                    return 200;
                case "/oculus/v1/hardware":
                    body = generate (hardware.to_json ());
                    return 200;
                case "/oculus/v1/catalog":
                    body = generate (catalog_json ());
                    return 200;
                case "/oculus/v1/models":
                    body = generate (new ModelList (hardware, catalog, store).to_json ());
                    return 200;
            }
        } else if (method == "POST" && (path == "/v1/chat/completions" || path == "/v1/completions" || path == "/v1/embeddings" || path == "/api/chat" || path == "/api/generate")) {
            body = error_body ("Running models is not built yet.", "not_implemented");
            return 501;
        }
        body = error_body ("No such route: %s %s".printf (method, path), "not_found");
        return 404;
    }

    static string generate (Json.Node node) {
        var gen = new Json.Generator ();
        gen.root = node;
        return gen.to_data (null);
    }

    static string error_body (string message, string type) {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("error").begin_object ();
        b.set_member_name ("message").add_string_value (message);
        b.set_member_name ("type").add_string_value (type);
        b.end_object ().end_object ();
        return generate (b.get_root ());
    }

    Json.Node openai_models () {
        var b = new Json.Builder ();
        b.begin_object ();
        b.set_member_name ("object").add_string_value ("list");
        b.set_member_name ("data").begin_array ();
        foreach (var id in store.installed ()) {
            b.begin_object ();
            b.set_member_name ("id").add_string_value (id);
            b.set_member_name ("object").add_string_value ("model");
            b.set_member_name ("owned_by").add_string_value ("oculus");
            b.end_object ();
        }
        b.end_array ().end_object ();
        return b.get_root ();
    }

    Json.Node ollama_tags () {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("models").begin_array ();
        foreach (var id in store.installed ()) {
            b.begin_object ();
            b.set_member_name ("name").add_string_value (id);
            b.set_member_name ("model").add_string_value (id);
            b.end_object ();
        }
        b.end_array ().end_object ();
        return b.get_root ();
    }

    public Json.Node catalog_json () {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("models").begin_array ();
        foreach (var m in catalog.models) {
            var fit = Fit.check (m, hardware, catalog);
            b.begin_object ();
            b.set_member_name ("id").add_string_value (m.id);
            b.set_member_name ("name").add_string_value (m.name);
            b.set_member_name ("kind").add_string_value (m.kind);
            if (m.fim_prefix != "") {
                b.set_member_name ("fim").begin_object ();
                b.set_member_name ("prefix").add_string_value (m.fim_prefix);
                b.set_member_name ("suffix").add_string_value (m.fim_suffix);
                b.set_member_name ("middle").add_string_value (m.fim_middle);
                b.end_object ();
            }
            b.set_member_name ("download_bytes").add_int_value ((int64) m.download_bytes);
            b.set_member_name ("licence").add_string_value (m.licence);
            b.set_member_name ("redistributable").add_string_value (m.redistributable);
            b.set_member_name ("devices").begin_array ();
            foreach (var d in m.devices) b.add_string_value (d);
            b.end_array ();
            b.set_member_name ("verified").add_boolean_value (m.verified);
            b.set_member_name ("small").add_boolean_value (m.small);
            b.set_member_name ("tools").add_boolean_value (m.tools);
            b.set_member_name ("context").add_int_value (m.context);
            var rank = m.debug_rank_on (hardware);
            if (rank >= 0) b.set_member_name ("debug_rank").add_int_value (rank);
            b.set_member_name ("fit");
            b.add_value (Fit.result_json (m, fit));
            b.end_object ();
        }
        b.end_array ().end_object ();
        return b.get_root ();
    }
}

}
