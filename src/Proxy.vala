namespace OculusModels {

// Forwards chat and completion requests to the running model server, passing streamed answers through as they arrive.
// The body goes through untouched, so "tools" in a request and "tool_calls" in the answer (llama-server runs with --jinja) reach
// the client as they are. The one check: a model the catalog says cannot call tools is refused a request that has them.
public class Proxy : Object {
    public Runner runner { get; construct; }
    public Cloud? cloud { get; set; default = null; }
    public Installer? installer { get; set; default = null; }

    public Proxy (Runner runner) {
        Object (runner: runner);
    }

    public static bool handles (string method, string path) {
        return method == "POST" && (path == "/v1/chat/completions" || path == "/v1/completions" || is_agent_protocol (path));
    }

    // The wire formats coding agents speak: Claude Code calls the Anthropic Messages API, Codex the OpenAI Responses API.
    // llama-server serves both itself, so they go through like chat does (a model run by the OpenVINO helper has neither,
    // and answers 404).
    public static bool is_agent_protocol (string path) {
        return path == "/v1/messages" || path == "/v1/messages/count_tokens" || path == "/v1/responses" || path == "/v1/responses/input_tokens";
    }

    public async void forward (Soup.ServerMessage msg, string path) {
        var request_body = msg.get_request_body ();
        var bytes = request_body.flatten ();

        string? requested = null;
        Json.Object? whole = null;
        bool wants_tools = false;
        try {
            var parser = new Json.Parser ();
            parser.load_from_data ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
            var o = parser.get_root ().get_object ();
            whole = o;
            if (o.has_member ("model")) requested = o.get_string_member ("model");
            wants_tools = o.has_member ("tools") && !o.get_null_member ("tools") && o.get_array_member ("tools").get_length () > 0;
        } catch (Error e) {
            fail (msg, 400, "The request body is not valid JSON.", "invalid_request_error");
            return;
        }

        // A model named "<provider>:<id>" is a cloud model: the cloud checks decide, nothing else runs it
        string cloud_model = "";
        Provider? provider = null;
        if (cloud != null && requested != null) provider = cloud.owner (requested, out cloud_model);
        if (provider != null && path == "/v1/chat/completions") {
            var headers = msg.get_request_headers ();
            var flag = headers.get_one ("X-Oculus-Private");
            yield cloud.chat (msg, provider, cloud_model, whole, Server.caller_app (msg),
                              flag == "1" || flag == "true", headers.get_one ("X-Oculus-Consent") == "yes");
            return;
        }

        var id = runner.resolve (requested);
        if (id == null && installer != null) {
            var installing = installer.installing_of_kind ({ "chat", "coding" });
            if (installing != null) {
                fail (msg, 409, "A model is still being installed. Look at /oculus/v1/installs.", "model_installing");
                return;
            }
        }
        if (id == null) {
            fail (msg, 404, "Name an installed model in \"model\".", "model_not_found");
            return;
        }

        if (wants_tools) {
            var info = runner.catalog.find (id);
            if (info != null && !info.tools) {
                fail (msg, 400, "This model answers in text only; send the request without tools.", "tools_unsupported");
                return;
            }
        }

        Soup.Session session;
        try {
            session = yield runner.acquire (id);
        } catch (RunError.NOT_INSTALLED e) {
            if (installer != null && installer.installing (id)) {
                fail (msg, 409, "%s is still being installed. Look at /oculus/v1/installs.".printf (id), "model_installing");
                return;
            }
            fail (msg, 404, e.message, "model_not_found");
            return;
        } catch (Error e) {
            fail (msg, 503, e.message, "model_unavailable");
            return;
        }

        try {
            var out_msg = new Soup.Message ("POST", "http://localhost" + path);
            out_msg.set_request_body_from_bytes ("application/json", bytes);
            var input = yield session.send_async (out_msg, Priority.DEFAULT, null);

            msg.set_status (out_msg.status_code, null);
            var ct = out_msg.get_response_headers ().get_content_type (null);
            msg.get_response_headers ().set_content_type (ct ?? "application/json", null);
            msg.get_response_headers ().set_encoding (Soup.Encoding.CHUNKED);

            var buf = new uint8[8192];
            while (true) {
                var n = yield input.read_async (buf, Priority.DEFAULT, null);
                if (n <= 0) break;
                msg.get_response_body ().append (Soup.MemoryUse.COPY, buf[0:n]);
                msg.unpause ();
            }
            msg.get_response_body ().complete ();
            msg.unpause ();
        } catch (Error e) {
            warning ("Request to the model server failed: %s", e.message);
            msg.get_response_body ().complete ();
            msg.unpause ();
        } finally {
            runner.release (id);
        }
    }

    void fail (Soup.ServerMessage msg, uint status, string message, string type) {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("error").begin_object ();
        b.set_member_name ("message").add_string_value (message);
        b.set_member_name ("type").add_string_value (type);
        b.end_object ().end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        msg.set_status (status, null);
        msg.set_response ("application/json", Soup.MemoryUse.COPY, gen.to_data (null).data);
        msg.unpause ();
    }
}

}
