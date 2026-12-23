namespace OculusModels {

// One model a provider offers, as its list-models route names it
public class CloudModel : Object {
    public string id { get; set; }
    public string name { get; set; }

    public CloudModel (string id, string name) {
        Object (id: id, name: name);
    }
}

// Turns a provider's stream into OpenAI "chat.completion.chunk" lines. `feed` takes one SSE data payload and returns the
// text to send on (each item already "data: ...\n\n"); `finished` is true after the last one.
public abstract class StreamTranslator : Object {
    public bool finished { get; protected set; default = false; }
    public abstract string[] feed (string data);
}

// A cloud provider the service can send a chat to. The service speaks OpenAI to apps; an adapter turns that into the
// provider's own API and the answer back. Models come only from the provider's list-models route.
public abstract class Provider : Object {
    public string id { get; construct; }
    public string name { get; construct; }
    // Two letters for the provider's mark in AI Settings (no logos)
    public string monogram { get; construct; }
    public string base_url { get; set; }

    // The request that lists models, with the key attached
    public abstract Soup.Message models_message (string key);
    public abstract CloudModel[] parse_models (Json.Node root);
    // The chat request for the named model (the provider's own id for it), already translated
    public abstract Soup.Message chat_message (Json.Object request, string model, string key);
    // Null: the provider streams OpenAI chunks already and they pass through as they arrive
    public virtual StreamTranslator? translator (string model, int64 created) {
        return null;
    }
    public virtual Json.Node translate_response (Json.Node body, int64 created) {
        return body;
    }

    protected Soup.Message post (string url, Json.Node body) {
        var gen = new Json.Generator ();
        gen.root = body;
        var m = new Soup.Message ("POST", url);
        m.set_request_body_from_bytes ("application/json", new Bytes (gen.to_data (null).data));
        return m;
    }

    public static string? text_of (Json.Node? content) {
        if (content == null || content.get_node_type () == Json.NodeType.NULL) return null;
        if (content.get_node_type () == Json.NodeType.VALUE) return content.get_string ();
        if (content.get_node_type () != Json.NodeType.ARRAY) return null;
        var sb = new StringBuilder ();
        content.get_array ().foreach_element ((a, i, part) => {
            if (part.get_node_type () != Json.NodeType.OBJECT) return;
            var o = part.get_object ();
            if (o.has_member ("text") && (!o.has_member ("type") || o.get_string_member ("type") == "text")) {
                sb.append (o.get_string_member ("text"));
            }
        });
        return sb.str;
    }
}

// OpenAI, xAI and Google Gemini all take OpenAI's chat completions as they are (Gemini through its official
// OpenAI-compatible route), so the body goes out nearly untouched and the stream comes back as it is.
public class CompatProvider : Provider {
    public CompatProvider (string id, string name, string monogram, string base_url) {
        Object (id: id, name: name, monogram: monogram, base_url: base_url);
    }

    public override Soup.Message models_message (string key) {
        var m = new Soup.Message ("GET", base_url + "/models");
        m.get_request_headers ().append ("Authorization", "Bearer " + key);
        return m;
    }

    public override CloudModel[] parse_models (Json.Node root) {
        CloudModel[] list = {};
        if (root.get_node_type () != Json.NodeType.OBJECT) return list;
        var o = root.get_object ();
        if (!o.has_member ("data")) return list;
        o.get_array_member ("data").foreach_element ((a, i, n) => {
            if (n.get_node_type () != Json.NodeType.OBJECT || !n.get_object ().has_member ("id")) return;
            var mid = n.get_object ().get_string_member ("id");
            if (mid.has_prefix ("models/")) mid = mid.substring (7);
            if (chat_model (mid)) list += new CloudModel (mid, mid);
        });
        return list;
    }

    // The providers list every kind of model in one route; keep the ones a chat can go to
    bool chat_model (string mid) {
        string[] never = { "embed", "tts", "whisper", "audio", "realtime", "transcribe", "image", "imagen", "moderation",
                           "dall-e", "instruct", "codex", "deep-research", "veo", "imagine", "video", "live", "aqa", "robotics" };
        foreach (var bad in never) {
            if (bad in mid) return false;
        }
        switch (id) {
            case "openai":
                return mid.has_prefix ("gpt-") || mid.has_prefix ("chatgpt-") || (mid.length > 1 && mid[0] == 'o' && mid[1].isdigit ());
            case "gemini":
                return mid.has_prefix ("gemini");
            default:
                return true;
        }
    }

    public override Soup.Message chat_message (Json.Object request, string model, string key) {
        var req = new Json.Object ();
        foreach (var name in request.get_members ()) {
            req.set_member (name, request.get_member (name).copy ());
        }
        req.set_string_member ("model", model);
        // OpenAI's current models take max_completion_tokens in place of max_tokens
        if (id == "openai" && req.has_member ("max_tokens")) {
            var n = req.get_member ("max_tokens");
            req.remove_member ("max_tokens");
            req.set_member ("max_completion_tokens", n);
        }
        var node = new Json.Node.alloc ();
        node.init_object (req);
        var m = post (base_url + "/chat/completions", node);
        m.get_request_headers ().append ("Authorization", "Bearer " + key);
        return m;
    }
}

}
