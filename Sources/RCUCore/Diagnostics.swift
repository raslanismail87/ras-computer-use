import Foundation

/// Diagnostic output. Everything goes to standard error (standard output of the server carries only JSON-RPC), and a
/// reader that went away must not end the process: with SIGPIPE ignored, the plain write raises on a closed pipe.
public enum Diagnostics {
    public static func write(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
    }
}
