// Golden tests for the Anthropic adapter: tests/golden/<name>.request.json -> .anthropic.json (request), <name>.response.json
// (Messages answer) -> .openai.json, <name>.sse (Messages stream) -> .chunks.jsonl (one chunk per line). GOLDEN_UPDATE=1 rewrites
// the expected files from the current output so a change can be reviewed in the diff.
using OculusModels;

string dump (Json.Node n) {
    var g = new Json.Generator ();
    g.pretty = true;
    g.root = n;
    return g.to_data (null);
}

Json.Node parse (string text) throws Error {
    var p = new Json.Parser ();
    p.load_from_data (text);
    return p.get_root ().copy ();
}

int failures = 0;

void expect (string dir, string name, string suffix, string actual, bool lines) {
    var path = Path.build_filename (dir, name + suffix);
    if (Environment.get_variable ("GOLDEN_UPDATE") != null) {
        try { FileUtils.set_contents (path, actual); } catch (Error e) { stderr.printf ("%s\n", e.message); }
        return;
    }
    try {
        string text;
        FileUtils.get_contents (path, out text);
        bool same;
        if (lines) {
            same = text.strip () == actual.strip ();
        } else {
            same = parse (text).equal (parse (actual));
        }
        if (same) {
            print ("ok   %s%s\n", name, suffix);
        } else {
            failures++;
            print ("FAIL %s%s\n--- expected\n%s\n--- got\n%s\n", name, suffix, text, actual);
        }
    } catch (Error e) {
        failures++;
        print ("FAIL %s%s: %s\n", name, suffix, e.message);
    }
}

int main (string[] args) {
    var dir = args[1];
    try {
        var d = Dir.open (dir);
        string? f;
        string[] names = {};
        while ((f = d.read_name ()) != null) names += f;
        qsort_with_data<string> (names, sizeof (string), (a, b) => strcmp (a, b));
        foreach (var file in names) {
            string text;
            FileUtils.get_contents (Path.build_filename (dir, file), out text);
            if (file.has_suffix (".request.json")) {
                var name = file.replace (".request.json", "");
                var req = parse (text).get_object ();
                var node = new Json.Node.alloc ();
                node.init_object (AnthropicProvider.translate_request (req, "claude-test"));
                expect (dir, name, ".anthropic.json", dump (node), false);
            } else if (file.has_suffix (".response.json")) {
                var name = file.replace (".response.json", "");
                expect (dir, name, ".openai.json", dump (new AnthropicProvider ().translate_response (parse (text), 1700000000)), false);
            } else if (file.has_suffix (".sse")) {
                var name = file.replace (".sse", "");
                var tr = new AnthropicStream ("claude-test", 1700000000);
                var sb = new StringBuilder ();
                foreach (var line in text.split ("\n")) {
                    if (!line.has_prefix ("data:")) continue;
                    foreach (var piece in tr.feed (line.substring (5).strip ())) sb.append (piece);
                }
                expect (dir, name, ".chunks.txt", sb.str, true);
            }
        }
    } catch (Error e) {
        stderr.printf ("%s\n", e.message);
        return 1;
    }
    return failures == 0 ? 0 : 1;
}
