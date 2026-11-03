// MCPServer.swift - MCP JSON-RPC server over stdio
//
// Speaks the Model Context Protocol over stdin/stdout.
// Auto-detects transport: Content-Length framing (Claude Code) or NDJSON (Claude Desktop).
// stdout is captured at init for exclusive MCP use; all other output goes to stderr.

import ApplicationServices
import AXorcist
import Foundation

/// MCP server that handles JSON-RPC messages over stdio.
/// @MainActor ensures CoreGraphics server connection is initialized on the
/// main thread. Without this, ScreenCaptureKit crashes with CGS_REQUIRE_INIT.
@MainActor
public final class MCPServer {

    /// Dedicated file handle for MCP protocol output (the real stdout).
    private let mcpOutput: FileHandle

    /// Agent instructions content (served via initialize).
    private let instructions: String

    /// Transport format detected from first message.
    private var transport: Transport = .unknown

    private enum Transport {
        case unknown
        case contentLength  // Content-Length: N\r\n\r\n{json}
        case ndjson         // {json}\n
    }

    public init() {
        // Save the real stdout fd for MCP protocol, then redirect stdout -> stderr.
        // This ensures print()/Swift.print()/any library output goes to stderr,
        // keeping the MCP protocol channel clean.
        let savedFD = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        self.mcpOutput = FileHandle(fileDescriptor: savedFD, closeOnDealloc: true)
        if SimpleProfile.isEnabled {
            self.instructions = SimpleProfile.instructions
        } else {
            self.instructions = MCPTools.isFullProfile ? Self.loadInstructions() : MCPTools.coreInstructions
        }

        // Set global AX messaging timeout. Without this, any AXUIElement
        // call to a hung/frozen app blocks FOREVER (the default timeout is 0
        // which means infinite). This is the #1 cause of "MCP gets stuck."
        // 5 seconds is generous — most AX calls complete in <100ms.
        AXTimeoutConfiguration.setGlobalTimeout(5.0)
    }

    /// Run the MCP server. Blocks forever reading stdin, dispatching tool calls,
    /// and writing responses. Exits when stdin closes.
    private static let accessibilityTimeoutSeconds: Float = 3.0

    public func run() {
        Log.info("YouxPC v\(Product.version) MCP server starting")
        if !AXIsProcessTrusted() {
            Log.warn("Accessibility permission is not granted to this process; tool calls will be refused until it is")
        }

        // One accessibility call to an app that has stopped answering blocks for the
        // system default of about six seconds. Halve that for every call this process makes.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.accessibilityTimeoutSeconds)

        // The main thread never runs an AppKit event loop, so nothing drains the
        // autorelease pool on its own. Without a pool per message, every object
        // autoreleased while handling a call (screenshot PNG data and decoded
        // images, JSON writers, NSRunningApplication lists, AX values) is kept
        // until the process exits: about 2.7 MB per pc_screenshot of a small
        // window and 30 to 70 KB per snapshot, read or state call.
        while autoreleasepool(invoking: { () -> Bool in
            guard let message = readMessage() else { return false }
            handle(message)
            return true
        }) {}

        Log.info("stdin closed, shutting down")
        TerminalSessions.shutdown()
        Snapshot.restoreApps()
        Receipts.serverStopped()
    }

    /// Answer one JSON-RPC message.
    private func handle(_ message: [String: Any]) {
        guard let method = message["method"] as? String else {
            if let id = message["id"] {
                writeError(id: id, code: -32600, message: "Invalid request: missing method")
            }
            return
        }

        let id = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            if let id {
                writeResponse(id: id, result: handleInitialize(params))
            }

        case "notifications/initialized":
            Log.info("Client initialized")

        case "tools/list":
            if let id {
                writeResponse(id: id, result: ["tools": MCPTools.definitions()])
            }

        case "tools/call":
            if let id {
                writeResponse(id: id, result: MCPDispatch.handle(params))
            }

        case "ping":
            if let id {
                writeResponse(id: id, result: [:] as [String: Any])
            }

        default:
            if let id {
                writeError(id: id, code: -32601, message: "Method not found: \(method)")
            }
        }
    }

    // MARK: - MCP Handlers

    private func handleInitialize(_ params: [String: Any]) -> [String: Any] {
        let client = params["clientInfo"] as? [String: Any]
        Receipts.serverStarted(client: client?["name"] as? String)
        return [
            "protocolVersion": "2024-11-05",
            "capabilities": ["tools": [:] as [String: Any]],
            "serverInfo": ["name": Product.name, "version": Product.version],
            "instructions": instructions,
        ]
    }

    // MARK: - Message I/O

    /// Read one JSON-RPC message from stdin, auto-detecting transport on first call.
    private func readMessage() -> [String: Any]? {
        if transport == .unknown {
            // Peek at first byte to detect transport
            guard let firstByte = readByte() else { return nil }
            if firstByte == UInt8(ascii: "C") {
                transport = .contentLength
                // Read rest of "ontent-Length: N\r\n\r\n"
                return readContentLengthMessage(afterFirstByte: firstByte)
            } else if firstByte == UInt8(ascii: "{") {
                transport = .ndjson
                return readNDJSONMessage(afterFirstByte: firstByte)
            } else {
                Log.error("Unknown transport: first byte = \(firstByte)")
                return nil
            }
        }

        switch transport {
        case .contentLength:
            return readContentLengthMessage(afterFirstByte: nil)
        case .ndjson:
            return readNDJSONMessage(afterFirstByte: nil)
        case .unknown:
            return nil
        }
    }

    private func readContentLengthMessage(afterFirstByte: UInt8?) -> [String: Any]? {
        // Read the "Content-Length: N\r\n\r\n" header
        var header = ""
        if let byte = afterFirstByte {
            header.append(Character(UnicodeScalar(byte)))
        }

        // Read until we find \r\n\r\n
        while true {
            guard let byte = readByte() else { return nil }
            header.append(Character(UnicodeScalar(byte)))
            if header.hasSuffix("\r\n\r\n") { break }
            if header.count > 256 {
                Log.error("Content-Length header too long")
                return nil
            }
        }

        // Parse content length
        guard let range = header.range(of: "Content-Length: "),
              let endRange = header.range(of: "\r\n", range: range.upperBound..<header.endIndex)
        else {
            Log.error("Malformed Content-Length header: \(header)")
            return nil
        }
        let lengthStr = String(header[range.upperBound..<endRange.lowerBound])
        guard let length = Int(lengthStr), length > 0 else {
            Log.error("Invalid content length: \(lengthStr)")
            return nil
        }

        // Read exactly `length` bytes
        var body = Data()
        body.reserveCapacity(length)
        while body.count < length {
            guard let byte = readByte() else { return nil }
            body.append(byte)
        }

        return parseJSON(body)
    }

    private func readNDJSONMessage(afterFirstByte: UInt8?) -> [String: Any]? {
        var line = Data()
        if let byte = afterFirstByte {
            line.append(byte)
        }

        while true {
            guard let byte = readByte() else { return nil }
            if byte == UInt8(ascii: "\n") { break }
            line.append(byte)
        }

        return parseJSON(line)
    }

    /// Wait until stdin has data, servicing the virtual cursor while idle. The
    /// main thread otherwise sits in read() between tool calls, which would
    /// leave the overlay on screen forever with no chance to fade out.
    private func waitForInput() {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        // 0 means the 100ms timeout elapsed. Anything else (readable, hangup,
        // error) is for read() to report.
        while poll(&descriptor, 1, 100) == 0 {
            // Ten ticks a second for as long as the server is idle: drain each one.
            autoreleasepool {
                VirtualCursor.shared.idleTick()
                TerminalSessions.idleTick()
            }
        }
    }

    private func readByte() -> UInt8? {
        waitForInput()
        var byte: UInt8 = 0
        let bytesRead = read(STDIN_FILENO, &byte, 1)
        return bytesRead == 1 ? byte : nil
    }

    private func parseJSON(_ data: Data) -> [String: Any]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Log.error("Failed to parse JSON: \(String(data: data, encoding: .utf8) ?? "<binary>")")
            return nil
        }
        return json
    }

    /// Write a JSON-RPC success response.
    private func writeResponse(id: Any, result: [String: Any]) {
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ]
        writeMessage(response)
    }

    /// Write a JSON-RPC error response.
    private func writeError(id: Any, code: Int, message: String) {
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message],
        ]
        writeMessage(response)
    }

    /// Write a JSON-RPC message using the detected transport format.
    /// Must match the input transport: NDJSON in = NDJSON out, Content-Length in = Content-Length out.
    private func writeMessage(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else {
            Log.error("Failed to serialize response")
            return
        }

        switch transport {
        case .ndjson, .unknown:
            // NDJSON: just the JSON followed by newline
            mcpOutput.write(data)
            mcpOutput.write(Data("\n".utf8))
        case .contentLength:
            // Content-Length framing: header + body
            let header = "Content-Length: \(data.count)\r\n\r\n"
            mcpOutput.write(Data(header.utf8))
            mcpOutput.write(data)
        }
    }

    // MARK: - Instructions

    private static func loadInstructions() -> String {
        // Try loading from YOUXPC-MCP.md next to the binary
        let binaryPath = ProcessInfo.processInfo.arguments[0]
        let binaryDir = (binaryPath as NSString).deletingLastPathComponent
        let instructionsPath = (binaryDir as NSString).appendingPathComponent("YOUXPC-MCP.md")

        if let content = try? String(contentsOfFile: instructionsPath, encoding: .utf8) {
            return content
        }

        // Try Homebrew share paths
        let sharePaths = [
            "/opt/homebrew/share/YOUXPC-MCP.md",
            "/opt/homebrew/share/youxpc/YOUXPC-MCP.md",
            "/usr/local/share/YOUXPC-MCP.md",
            "/usr/local/share/youxpc/YOUXPC-MCP.md",
        ]
        for path in sharePaths {
            if let content = try? String(contentsOfFile: path, encoding: .utf8) {
                return content
            }
        }

        // Try loading from the source directory (development)
        let binaryAncestor = ((binaryDir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let devPath = (binaryAncestor as NSString).appendingPathComponent("YOUXPC-MCP.md")
        if let content = try? String(contentsOfFile: devPath, encoding: .utf8) {
            return content
        }

        // Fallback minimal instructions
        return """
        YouxPC gives you eyes and hands on macOS. Call pc_recipes first for multi-step tasks. \
        Call pc_context before acting. Use pc_find to locate elements. \
        Always pass the app parameter to action tools.
        """
    }
}
