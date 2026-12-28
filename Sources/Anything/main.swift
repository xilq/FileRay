import AppKit
import AnythingCore

if CommandLine.arguments.contains("--mcp") {
    MCPBridge().runStdioLoop()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
