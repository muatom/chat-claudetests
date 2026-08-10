import Foundation

/// Anthropic-hosted tools: declared in the request, executed on Anthropic's
/// side, results delivered as content blocks.
///
/// Nothing here ever runs on the device. The agent loop must not try to execute
/// a `server_tool_use` block — that is why `ToolUseRequest` matches only
/// `tool_use` and ignores `server_tool_use`.
public enum ServerTools {
    /// Web search with dynamic filtering. The `_20260209` variant runs code
    /// server-side to filter results before they reach the context window, which
    /// is also why the server `code_execution` tool must **not** be declared
    /// alongside it — two execution environments confuse the model. Our
    /// `run_javascript` is a distinct client tool and does not collide.
    public static func webSearch(maxUses: Int = 8) -> JSONValue {
        [
            "type": "web_search_20260209",
            "name": "web_search",
            "max_uses": .int(maxUses),
        ]
    }

    public static func webFetch(maxUses: Int = 8) -> JSONValue {
        [
            "type": "web_fetch_20260209",
            "name": "web_fetch",
            "max_uses": .int(maxUses),
            "citations": ["enabled": true],
        ]
    }
}

/// The set of client tools the agent can call.
public struct ToolRegistry: Sendable {
    public let tools: [any Tool]

    public init(tools: [any Tool] = ToolRegistry.defaultTools) {
        self.tools = tools
    }

    public static var defaultTools: [any Tool] {
        [
            ReadFileTool(),
            WriteFileTool(),
            EditFileTool(),
            ListDirectoryTool(),
            GlobTool(),
            GrepTool(),
            JavaScriptTool(),
            LoadSkillTool(),
        ]
    }

    public func tool(named name: String) -> (any Tool)? {
        tools.first { $0.name == name }
    }

    /// The `tools` array for the request body.
    ///
    /// Order is fixed and deterministic. Tools render first in the cached
    /// prefix, so reordering them between requests would invalidate the whole
    /// prompt cache for no benefit.
    public func definitions(includeWebTools: Bool) -> [JSONValue] {
        var definitions = tools.map(\.definition)
        if includeWebTools {
            definitions.append(ServerTools.webSearch())
            definitions.append(ServerTools.webFetch())
        }
        return definitions
    }

    /// Default policy per tool, for seeding the Settings screen.
    public var defaultPolicies: [String: PermissionPolicy] {
        Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0.defaultPolicy) })
    }
}
