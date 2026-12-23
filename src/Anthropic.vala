namespace OculusModels {

// Anthropic's Messages API behind the OpenAI shape: messages, tools and tool calls go in, chat completions and their chunks
// come res.
public class AnthropicProvider : Provider {
    public const string VERSION = "2023-06-01";

    public AnthropicProvider (string base_url = "https://api.anthropic.com/v1") {
        Object (id: "anthropic", name: "Anthropic", monogram: "An", base_url: base_url);
    }

    public override Soup.Message models_message (string key) {
        var m = new Soup.Message ("GET", base_url + "/models?limit=1000");
        headers (m, key);
        return m;
    }

    void headers (Soup.Message m, string key) {
        m.get_request_headers ().append ("x-api-key", key);
        m.get_request_headers ().append ("anthropic-version", VERSION);
    }

    public override CloudModel[] parse_models (Json.Node root) {
        CloudModel[] list = {};
        if (root.get_node_type () != Json.NodeType.OBJECT || !root.get_object ().has_member ("data")) return list;
        root.get_object ().get_array_member ("data").foreach_element ((a, i, n) => {
            if (n.get_node_type () != Json.NodeType.OBJECT || !n.get_object ().has_member ("id")) return;
            var o = n.get_object ();
            list += new CloudModel (o.get_string_member ("id"),
                o.has_member ("display_name") ? o.get_string_member ("display_name") : o.get_string_member ("id"));
        });
        return list;
    }

    public override Soup.Message chat_message (Json.Object request, string model, string key) {
        var node = new Json.Node.alloc ();
        node.init_object (translate_request (request, model));
        var m = post (base_url + "/messages", node);
        headers (m, key);
        return m;
    }

    // ---- request: OpenAI -> Messages ----

    static void add_message (Json.Array messages, string role, Json.Array blocks) {
        if (blocks.get_length () == 0) return;
        var n = messages.get_length ();
        if (n > 0) {
            var last = messages.get_object_element (n - 1);
            if (last.get_string_member ("role") == role) {
                var into = last.get_array_member ("content");
                blocks.foreach_element ((a, i, b) => { into.add_element (b.copy ()); });
                return;
            }
        }
        var o = new Json.Object ();
        o.set_string_member ("role", role);
        o.set_array_member ("content", blocks);
        messages.add_object_element (o);
    }

    static Json.Object text_block (string text) {
        var b = new Json.Object ();
        b.set_string_member ("type", "text");
        b.set_string_member ("text", text);
        return b;
    }

    static Json.Array content_blocks (Json.Node? content) {
        var blocks = new Json.Array ();
        if (content == null || content.get_node_type () == Json.NodeType.NULL) return blocks;
        if (content.get_node_type () == Json.NodeType.VALUE) {
            if (content.get_string () != "") blocks.add_object_element (text_block (content.get_string ()));
            return blocks;
        }
        if (content.get_node_type () != Json.NodeType.ARRAY) return blocks;
        content.get_array ().foreach_element ((a, i, part) => {
            if (part.get_node_type () != Json.NodeType.OBJECT) return;
            var o = part.get_object ();
            var type = o.has_member ("type") ? o.get_string_member ("type") : "text";
            if (type == "text" && o.has_member ("text")) {
                if (o.get_string_member ("text") != "") blocks.add_object_element (text_block (o.get_string_member ("text")));
            } else if (type == "image_url" && o.has_member ("image_url")) {
                var iu = o.get_member ("image_url");
                var url = iu.get_node_type () == Json.NodeType.OBJECT ? iu.get_object ().get_string_member ("url") : iu.get_string ();
                var src = new Json.Object ();
                if (url.has_prefix ("data:") && url.contains (";base64,")) {
                    var at = url.index_of (";base64,");
                    src.set_string_member ("type", "base64");
                    src.set_string_member ("media_type", url.substring (5, at - 5));
                    src.set_string_member ("data", url.substring (at + 8));
                } else {
                    src.set_string_member ("type", "url");
                    src.set_string_member ("url", url);
                }
                var b = new Json.Object ();
                b.set_string_member ("type", "image");
                b.set_object_member ("source", src);
                blocks.add_object_element (b);
            }
        });
        return blocks;
    }

    static Json.Node arguments_object (string? text) {
        try {
            var p = new Json.Parser ();
            p.load_from_data (text ?? "{}");
            if (p.get_root ().get_node_type () == Json.NodeType.OBJECT) return p.get_root ().copy ();
        } catch (Error e) {
            // Not JSON: the model gets an empty input rather than a failed request
        }
        var empty = new Json.Node.alloc ();
        empty.init_object (new Json.Object ());
        return empty;
    }

    public static Json.Object translate_request (Json.Object req, string model) {
        var o = new Json.Object ();
        o.set_string_member ("model", model);
        int64 max = 4096;
        if (req.has_member ("max_completion_tokens") && !req.get_null_member ("max_completion_tokens")) max = req.get_int_member ("max_completion_tokens");
        else if (req.has_member ("max_tokens") && !req.get_null_member ("max_tokens")) max = req.get_int_member ("max_tokens");
        o.set_int_member ("max_tokens", max);

        var system = new StringBuilder ();
        var messages = new Json.Array ();
        if (req.has_member ("messages")) {
            req.get_array_member ("messages").foreach_element ((a, i, n) => {
                var m = n.get_object ();
                var role = m.get_string_member ("role");
                var content = m.get_member ("content");
                switch (role) {
                    case "system":
                    case "developer":
                        var t = text_of (content) ?? "";
                        if (t != "") {
                            if (system.len > 0) system.append ("\n\n");
                            system.append (t);
                        }
                        break;
                    case "assistant":
                        var blocks = content_blocks (content);
                        if (m.has_member ("tool_calls") && !m.get_null_member ("tool_calls")) {
                            m.get_array_member ("tool_calls").foreach_element ((a2, i2, tc) => {
                                var f = tc.get_object ().get_object_member ("function");
                                var b = new Json.Object ();
                                b.set_string_member ("type", "tool_use");
                                b.set_string_member ("id", tc.get_object ().get_string_member ("id"));
                                b.set_string_member ("name", f.get_string_member ("name"));
                                b.set_member ("input", arguments_object (f.has_member ("arguments") ? f.get_string_member ("arguments") : null));
                                blocks.add_object_element (b);
                            });
                        }
                        add_message (messages, "assistant", blocks);
                        break;
                    case "tool":
                        var res = new Json.Object ();
                        res.set_string_member ("type", "tool_result");
                        res.set_string_member ("tool_use_id", m.get_string_member ("tool_call_id"));
                        res.set_string_member ("content", text_of (content) ?? "");
                        var rb = new Json.Array ();
                        rb.add_object_element (res);
                        add_message (messages, "user", rb);
                        break;
                    default:
                        add_message (messages, "user", content_blocks (content));
                        break;
                }
            });
        }
        if (system.len > 0) o.set_string_member ("system", system.str);
        o.set_array_member ("messages", messages);

        bool no_tools = false;
        if (req.has_member ("tool_choice") && req.get_member ("tool_choice").get_node_type () == Json.NodeType.VALUE
            && req.get_string_member ("tool_choice") == "none") no_tools = true;
        if (!no_tools && req.has_member ("tools") && !req.get_null_member ("tools") && req.get_array_member ("tools").get_length () > 0) {
            var tools = new Json.Array ();
            req.get_array_member ("tools").foreach_element ((a, i, t) => {
                var f = t.get_object ().get_object_member ("function");
                var tool = new Json.Object ();
                tool.set_string_member ("name", f.get_string_member ("name"));
                if (f.has_member ("description")) tool.set_string_member ("description", f.get_string_member ("description"));
                if (f.has_member ("parameters")) {
                    tool.set_member ("input_schema", f.get_member ("parameters").copy ());
                } else {
                    var s = new Json.Object ();
                    s.set_string_member ("type", "object");
                    tool.set_object_member ("input_schema", s);
                }
                tools.add_object_element (tool);
            });
            o.set_array_member ("tools", tools);
            if (req.has_member ("tool_choice")) {
                var tc = req.get_member ("tool_choice");
                var choice = new Json.Object ();
                if (tc.get_node_type () == Json.NodeType.VALUE) {
                    choice.set_string_member ("type", tc.get_string () == "required" ? "any" : "auto");
                } else if (tc.get_node_type () == Json.NodeType.OBJECT) {
                    choice.set_string_member ("type", "tool");
                    choice.set_string_member ("name", tc.get_object ().get_object_member ("function").get_string_member ("name"));
                }
                if (choice.has_member ("type")) o.set_object_member ("tool_choice", choice);
            }
        }
        if (req.has_member ("temperature") && !req.get_null_member ("temperature")) {
            o.set_double_member ("temperature", double.min (1.0, req.get_double_member ("temperature")));
        }
        if (req.has_member ("top_p") && !req.get_null_member ("top_p")) o.set_double_member ("top_p", req.get_double_member ("top_p"));
        if (req.has_member ("stop") && !req.get_null_member ("stop")) {
            var stops = new Json.Array ();
            var s = req.get_member ("stop");
            if (s.get_node_type () == Json.NodeType.ARRAY) {
                s.get_array ().foreach_element ((a, i, e) => { stops.add_string_element (e.get_string ()); });
            } else {
                stops.add_string_element (s.get_string ());
            }
            o.set_array_member ("stop_sequences", stops);
        }
        if (req.has_member ("stream") && req.get_boolean_member ("stream")) o.set_boolean_member ("stream", true);
        return o;
    }

    // ---- answer: Messages -> OpenAI ----

    public static string finish_reason (string? stop) {
        switch (stop) {
            case "max_tokens": return "length";
            case "tool_use": return "tool_calls";
            case "refusal": return "content_filter";
            default: return "stop";
        }
    }

    static Json.Object usage_of (Json.Object? u) {
        var r = new Json.Object ();
        int64 i = 0, o = 0;
        if (u != null) {
            if (u.has_member ("input_tokens")) i = u.get_int_member ("input_tokens");
            if (u.has_member ("output_tokens")) o = u.get_int_member ("output_tokens");
        }
        r.set_int_member ("prompt_tokens", i);
        r.set_int_member ("completion_tokens", o);
        r.set_int_member ("total_tokens", i + o);
        return r;
    }

    public override Json.Node translate_response (Json.Node body, int64 created) {
        var src = body.get_object ();
        var text = new StringBuilder ();
        var calls = new Json.Array ();
        if (src.has_member ("content")) {
            src.get_array_member ("content").foreach_element ((a, i, n) => {
                var b = n.get_object ();
                var type = b.get_string_member ("type");
                if (type == "text") {
                    text.append (b.get_string_member ("text"));
                } else if (type == "tool_use") {
                    var gen = new Json.Generator ();
                    gen.root = b.get_member ("input");
                    var f = new Json.Object ();
                    f.set_string_member ("name", b.get_string_member ("name"));
                    f.set_string_member ("arguments", gen.to_data (null));
                    var c = new Json.Object ();
                    c.set_string_member ("id", b.get_string_member ("id"));
                    c.set_string_member ("type", "function");
                    c.set_object_member ("function", f);
                    calls.add_object_element (c);
                }
            });
        }
        var message = new Json.Object ();
        message.set_string_member ("role", "assistant");
        if (text.len > 0 || calls.get_length () == 0) message.set_string_member ("content", text.str);
        else message.set_null_member ("content");
        if (calls.get_length () > 0) message.set_array_member ("tool_calls", calls);
        var choice = new Json.Object ();
        choice.set_int_member ("index", 0);
        choice.set_object_member ("message", message);
        choice.set_string_member ("finish_reason", finish_reason (src.has_member ("stop_reason") && !src.get_null_member ("stop_reason") ? src.get_string_member ("stop_reason") : null));
        var choices = new Json.Array ();
        choices.add_object_element (choice);
        var res = new Json.Object ();
        res.set_string_member ("id", src.has_member ("id") ? src.get_string_member ("id") : "msg");
        res.set_string_member ("object", "chat.completion");
        res.set_int_member ("created", created);
        res.set_string_member ("model", src.has_member ("model") ? src.get_string_member ("model") : "");
        res.set_array_member ("choices", choices);
        res.set_object_member ("usage", usage_of (src.has_member ("usage") ? src.get_object_member ("usage") : null));
        var node = new Json.Node.alloc ();
        node.init_object (res);
        return node;
    }

    public override StreamTranslator? translator (string model, int64 created) {
        return new AnthropicStream (model, created);
    }
}

public class AnthropicStream : StreamTranslator {
    string model;
    int64 created;
    string id = "msg";
    int tools = 0;
    HashTable<int, int> tool_of = new HashTable<int, int> (direct_hash, direct_equal);
    string? stop = null;

    public AnthropicStream (string model, int64 created) {
        this.model = model;
        this.created = created;
    }

    string chunk (Json.Object delta, string? finish) {
        var choice = new Json.Object ();
        choice.set_int_member ("index", 0);
        choice.set_object_member ("delta", delta);
        if (finish != null) choice.set_string_member ("finish_reason", finish);
        else choice.set_null_member ("finish_reason");
        var choices = new Json.Array ();
        choices.add_object_element (choice);
        var o = new Json.Object ();
        o.set_string_member ("id", id);
        o.set_string_member ("object", "chat.completion.chunk");
        o.set_int_member ("created", created);
        o.set_string_member ("model", model);
        o.set_array_member ("choices", choices);
        var gen = new Json.Generator ();
        var node = new Json.Node.alloc ();
        node.init_object (o);
        gen.root = node;
        return "data: %s\n\n".printf (gen.to_data (null));
    }

    public override string[] feed (string data) {
        string[] res = {};
        Json.Object e;
        try {
            var p = new Json.Parser ();
            p.load_from_data (data);
            if (p.get_root ().get_node_type () != Json.NodeType.OBJECT) return res;
            e = p.get_root ().get_object ();
        } catch (Error err) {
            return res;
        }
        var type = e.has_member ("type") ? e.get_string_member ("type") : "";
        switch (type) {
            case "message_start":
                var m = e.get_object_member ("message");
                if (m.has_member ("id")) id = m.get_string_member ("id");
                var d = new Json.Object ();
                d.set_string_member ("role", "assistant");
                d.set_string_member ("content", "");
                res += chunk (d, null);
                break;
            case "content_block_start":
                var cb = e.get_object_member ("content_block");
                if (cb.get_string_member ("type") == "tool_use") {
                    tool_of[(int) e.get_int_member ("index")] = tools;
                    var f = new Json.Object ();
                    f.set_string_member ("name", cb.get_string_member ("name"));
                    f.set_string_member ("arguments", "");
                    var c = new Json.Object ();
                    c.set_int_member ("index", tools);
                    c.set_string_member ("id", cb.get_string_member ("id"));
                    c.set_string_member ("type", "function");
                    c.set_object_member ("function", f);
                    var arr = new Json.Array ();
                    arr.add_object_element (c);
                    var d2 = new Json.Object ();
                    d2.set_array_member ("tool_calls", arr);
                    res += chunk (d2, null);
                    tools++;
                }
                break;
            case "content_block_delta":
                var delta = e.get_object_member ("delta");
                var dt = delta.get_string_member ("type");
                if (dt == "text_delta") {
                    var d3 = new Json.Object ();
                    d3.set_string_member ("content", delta.get_string_member ("text"));
                    res += chunk (d3, null);
                } else if (dt == "input_json_delta") {
                    int idx = tool_of.contains ((int) e.get_int_member ("index")) ? tool_of[(int) e.get_int_member ("index")] : 0;
                    var f = new Json.Object ();
                    f.set_string_member ("arguments", delta.get_string_member ("partial_json"));
                    var c = new Json.Object ();
                    c.set_int_member ("index", idx);
                    c.set_object_member ("function", f);
                    var arr = new Json.Array ();
                    arr.add_object_element (c);
                    var d4 = new Json.Object ();
                    d4.set_array_member ("tool_calls", arr);
                    res += chunk (d4, null);
                }
                break;
            case "message_delta":
                if (e.has_member ("delta") && e.get_object_member ("delta").has_member ("stop_reason")
                    && !e.get_object_member ("delta").get_null_member ("stop_reason")) {
                    stop = e.get_object_member ("delta").get_string_member ("stop_reason");
                }
                break;
            case "message_stop":
                res += chunk (new Json.Object (), AnthropicProvider.finish_reason (stop));
                res += "data: [DONE]\n\n";
                finished = true;
                break;
            case "error":
                var er = e.get_object_member ("error");
                var eo = new Json.Object ();
                var inner = new Json.Object ();
                inner.set_string_member ("message", er.has_member ("message") ? er.get_string_member ("message") : "The provider stopped the answer.");
                inner.set_string_member ("type", er.has_member ("type") ? er.get_string_member ("type") : "provider_error");
                eo.set_object_member ("error", inner);
                var gen = new Json.Generator ();
                var node = new Json.Node.alloc ();
                node.init_object (eo);
                gen.root = node;
                res += "data: %s\n\n".printf (gen.to_data (null));
                res += "data: [DONE]\n\n";
                finished = true;
                break;
        }
        return res;
    }
}

}
