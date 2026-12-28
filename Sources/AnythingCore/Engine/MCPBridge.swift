import Foundation

/// 标准 MCP (Model Context Protocol) JSON-RPC 2.0 over stdio 桥接器。
/// 通过 `Anything --mcp` 启动，零 GUI 依赖，将 AI Agent 的工具调用转发到本机 Anything IPC Socket。
public final class MCPBridge {
    private let socketPath: String

    public init(socketPath: String = LocalIPCServer.defaultSocketPath) {
        self.socketPath = socketPath
    }

    /// 阻塞式运行标准 stdio JSON-RPC 主循环（仅向 stdout 输出合法 JSON-RPC 行）
    public func runStdioLoop() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let responseLine = handleJSONLine(trimmed) {
                if let data = (responseLine + "\n").data(using: .utf8) {
                    FileHandle.standardOutput.write(data)
                }
            }
        }
    }

    /// 处理单行 JSON-RPC 2.0 消息；通知类消息（无 id）返回 nil
    public func handleJSONLine(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let msg = obj as? [String: Any] else {
            return encodeJSON(errorResponse(id: NSNull(), code: -32700, message: "Parse error"))
        }

        let id = msg["id"]
        guard let method = msg["method"] as? String else {
            if let id {
                return encodeJSON(errorResponse(id: id, code: -32600, message: "Invalid Request"))
            }
            return nil
        }

        // JSON-RPC 通知（无 id）不返回响应
        if id == nil {
            return nil
        }
        let reqID = id!

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": "2024-11-05",
                "capabilities": [
                    "tools": [:] as [String: Any]
                ],
                "serverInfo": [
                    "name": "anything-mcp",
                    "version": "0.0.1"
                ]
            ]
            return encodeJSON(successResponse(id: reqID, result: result))

        case "ping":
            return encodeJSON(successResponse(id: reqID, result: [:] as [String: Any]))

        case "tools/list":
            let result: [String: Any] = [
                "tools": Self.toolDefinitions
            ]
            return encodeJSON(successResponse(id: reqID, result: result))

        case "tools/call":
            let params = msg["params"] as? [String: Any] ?? [:]
            guard let toolName = params["name"] as? String else {
                return encodeJSON(errorResponse(id: reqID, code: -32602, message: "Missing tool name"))
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = callTool(name: toolName, arguments: args)
            return encodeJSON(successResponse(id: reqID, result: toolResult))

        default:
            return encodeJSON(errorResponse(id: reqID, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private func callTool(name: String, arguments: [String: Any]) -> [String: Any] {
        switch name {
        case "search_files":
            var req: [String: Any] = ["command": "search"]
            for key in ["query", "match_path", "match_case", "use_regex", "category", "extensions", "path_prefix", "sort_by", "sort_order", "limit", "offset"] {
                if let val = arguments[key] {
                    req[key] = val
                }
            }
            let resp = LocalIPCClient.send(request: req, socketPath: socketPath)
            return formatToolResponse(resp)

        case "get_index_status":
            let resp = LocalIPCClient.send(request: ["command": "status"], socketPath: socketPath)
            return formatToolResponse(resp)

        default:
            return [
                "isError": true,
                "content": [
                    ["type": "text", "text": "Unknown tool: \(name)"]
                ]
            ]
        }
    }

    private func formatToolResponse(_ resp: [String: Any]) -> [String: Any] {
        let ok = (resp["ok"] as? Bool) ?? false
        let text: String
        if let pretty = try? JSONSerialization.data(withJSONObject: resp, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: pretty, encoding: .utf8) {
            text = str
        } else {
            text = "\(resp)"
        }
        return [
            "isError": !ok,
            "content": [
                ["type": "text", "text": text]
            ]
        ]
    }

    private func successResponse(id: Any, result: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
    }

    private func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ]
    }

    private func encodeJSON(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 供设置面板一键复制的 MCP 客户端配置 JSON
    public static func sampleMCPConfigJSON(executablePath: String) -> String {
        let config: [String: Any] = [
            "mcpServers": [
                "anything": [
                    "command": executablePath,
                    "args": ["--mcp"]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static let toolDefinitions: [[String: Any]] = [
        [
            "name": "search_files",
            "description": "Ultra-fast read-only file & folder search across the user's macOS disk via Anything's in-memory index (typically 1-5 ms). Supports Everything syntax (space=AND, |=OR, !=NOT, * and ? wildcards, quoted phrases), regex, path matching, category/extension filtering, and sorting by name/size/mtime/ctime.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Search query string (e.g. 'report *.pdf !draft', or regex pattern when use_regex is true). Empty string lists files matching other filters."
                    ],
                    "match_path": [
                        "type": "boolean",
                        "description": "Match against full directory path in addition to filename. Default false."
                    ],
                    "match_case": [
                        "type": "boolean",
                        "description": "Enable case-sensitive matching. Default false."
                    ],
                    "use_regex": [
                        "type": "boolean",
                        "description": "Treat query as a regular expression. Default false."
                    ],
                    "category": [
                        "type": "string",
                        "enum": ["all", "folder", "image", "video", "audio", "document", "archive", "executable"],
                        "description": "Built-in file category filter. Default 'all'."
                    ],
                    "extensions": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional list of file extensions to include (e.g. ['swift', 'md'])."
                    ],
                    "path_prefix": [
                        "type": "string",
                        "description": "Optional directory prefix to restrict results (e.g. '/Users/alice/Downloads')."
                    ],
                    "sort_by": [
                        "type": "string",
                        "enum": ["name", "path", "size", "mtime", "ctime"],
                        "description": "Field to sort results by. Default 'name'."
                    ],
                    "sort_order": [
                        "type": "string",
                        "enum": ["asc", "desc"],
                        "description": "Sort direction. Defaults to 'desc' for size/mtime, 'asc' otherwise."
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Maximum number of results to return (1-200). Default 50."
                    ],
                    "offset": [
                        "type": "integer",
                        "description": "Pagination offset. Default 0."
                    ]
                ]
            ]
        ],
        [
            "name": "get_index_status",
            "description": "Get Anything's current file index statistics (total indexed files, directories, last sync time, and active MCP directory security policy).",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any]
            ]
        ]
    ]
}
