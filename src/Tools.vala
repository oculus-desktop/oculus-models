namespace OculusModels {

// Helpers for the programs the service starts (llama-server, ace-server, sd-server).
public class Tools : Object {
    // The path of a program, or null when it is not installed. A name with a slash is taken as it is.
    public static string? locate (string name) {
        if (name.contains ("/")) return FileUtils.test (name, FileTest.IS_EXECUTABLE) ? name : null;
        return Environment.find_program_in_path (name);
    }
}

// Keeps the last lines a child program wrote to its error output, and drains the pipe so the child never blocks on it.
public class Tail : Object {
    string[] lines = {};

    public void follow (Subprocess child) {
        var pipe = child.get_stderr_pipe ();
        if (pipe == null) return;
        var input = new DataInputStream (pipe);
        read_lines.begin (input);
    }

    async void read_lines (DataInputStream input) {
        try {
            while (true) {
                var line = yield input.read_line_async ();
                if (line == null) break;
                var text = line.strip ();
                if (text == "") continue;
                lines += text;
                if (lines.length > 20) lines = lines[lines.length - 20:lines.length];
            }
        } catch (Error e) {
            // The pipe closed with the child
        }
    }

    // The last line that looks like a failure, else the last line; empty when the child said nothing.
    public string reason () {
        for (int i = lines.length - 1; i >= 0; i--) {
            var l = lines[i].down ();
            if (l.contains ("error") || l.contains ("out of memory") || l.contains ("failed") || l.contains ("cannot")) {
                return lines[i];
            }
        }
        return lines.length > 0 ? lines[lines.length - 1] : "";
    }
}

}
