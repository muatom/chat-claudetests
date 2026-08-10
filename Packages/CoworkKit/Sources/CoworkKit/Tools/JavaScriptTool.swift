import Foundation
import JavaScriptCore

/// Runs JavaScript on the device, sandboxed to the workspace.
///
/// iOS forbids executing downloaded native code and offers no shell, so
/// JavaScriptCore is the closest legitimate equivalent to a bash tool — and it
/// is App Store legal, because the interpreter is a system framework and the
/// script never becomes native code.
///
/// ## The timeout caveat, stated plainly
///
/// `JSContextGroupSetExecutionTimeLimit` lives in a private JavaScriptCore
/// header and is unavailable to App Store apps, so **an infinite loop cannot be
/// cleanly killed**. What happens instead: a watchdog reports a timeout back to
/// the model after `javascriptTimeout` seconds and the runaway thread is
/// abandoned, along with its `JSVirtualMachine`. The agent keeps working; one
/// thread leaks until the app is relaunched.
///
/// That is a real limitation, not a hidden one. If it ever bites in practice,
/// the upgrade path is a `WKWebView`-hosted evaluator — its content process runs
/// out-of-process and *can* be terminated — at the cost of asynchronous host
/// bridging. See `docs/ARCHITECTURE.md`.
public struct JavaScriptTool: Tool {
    public let name = "run_javascript"
    public var isReadOnly: Bool { false }

    public let description = """
        Run JavaScript on the device for computation, text processing, data \
        transformation, and bulk file work. Reach for this when a task needs real \
        logic — parsing, aggregating, reformatting many files — rather than a \
        single read or edit.

        Available host functions, all sandboxed to the workspace:
          log(value)                 print a value (also console.log)
          readFile(path) -> string   read a UTF-8 text file
          writeFile(path, text)      create or overwrite a file
          listDir(path) -> string[]  list a directory
          exists(path) -> boolean    test for a file or directory

        The script runs synchronously: there is no setTimeout, no fetch, no \
        network, and no module system. End with an expression to return it, or use \
        log(). Long-running scripts are cut off, so keep loops bounded.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "code": Schema.string("JavaScript source to execute."),
            ],
            required: ["code"]
        )
    }

    public init() {}

    public func approvalSummary(for input: JSONValue) -> String {
        let code = input.optionalString("code") ?? ""
        let firstLine = code.split(separator: "\n").first.map(String.init) ?? "script"
        let preview = firstLine.count > 60 ? String(firstLine.prefix(60)) + "…" : firstLine
        return "Run JavaScript: \(preview)"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let code = try input.requiredString("code")
        return await JavaScriptSandbox.run(
            code: code,
            workspace: context.workspace,
            timeout: context.javascriptTimeout
        )
    }
}

// MARK: - Sandbox

enum JavaScriptSandbox {
    static func run(code: String, workspace: WorkspacePath, timeout: TimeInterval) async -> ToolOutput {
        await withCheckedContinuation { continuation in
            let box = ContinuationBox(continuation)

            // A dedicated thread with a fresh virtual machine per call: no state
            // leaks between tool calls, and an abandoned run takes its whole
            // world with it rather than poisoning the next one.
            let thread = Thread {
                box.resume(with: evaluate(code: code, workspace: workspace))
            }
            thread.name = "cowork.javascript-sandbox"
            thread.stackSize = 4 * 1024 * 1024
            thread.start()

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                box.resume(with: .failure("""
                    The script was still running after \(Int(timeout))s and was stopped.

                    Nothing it wrote after that point is guaranteed. Check for an unbounded \
                    loop, or split the work into smaller chunks across several calls.
                    """))
            }
        }
    }

    private static func evaluate(code: String, workspace: WorkspacePath) -> ToolOutput {
        guard let machine = JSVirtualMachine(), let context = JSContext(virtualMachine: machine) else {
            return .failure("Could not start the JavaScript engine.")
        }

        let collector = OutputCollector()
        context.exceptionHandler = { _, exception in
            collector.exception = exception?.toString() ?? "unknown JavaScript error"
        }
        install(in: context, workspace: workspace, collector: collector)

        let result = context.evaluateScript(code)

        if let exception = collector.exception {
            let transcript = collector.transcript()
            let detail = transcript.isEmpty ? "" : "\n\nOutput before the error:\n\(transcript)"
            return .failure("JavaScript error: \(exception)\(detail)")
        }

        var sections: [String] = []
        let transcript = collector.transcript()
        if !transcript.isEmpty { sections.append(transcript) }

        if let result, !result.isUndefined, !result.isNull {
            sections.append("Result: \(describe(result))")
        }
        if !collector.writtenPaths.isEmpty {
            sections.append("Files written: \(collector.writtenPaths.joined(separator: ", "))")
        }
        if sections.isEmpty {
            sections.append(
                "The script ran and produced no output. Call log(…) to print values, "
                    + "or end the script with an expression to return it."
            )
        }

        return ToolOutput(sections.joined(separator: "\n\n").truncatedForModel(limit: 20_000))
    }

    // MARK: Host API

    private static func install(in context: JSContext, workspace: WorkspacePath, collector: OutputCollector) {
        // Variadic via `currentArguments()`, so `console.log("a", b, c)` behaves
        // the way anyone typing it expects rather than silently dropping all but
        // the first value.
        let log: @convention(block) () -> Void = {
            let arguments = JSContext.currentArguments() as? [JSValue] ?? []
            collector.append(arguments.map { describe($0) }.joined(separator: " "))
        }
        context.setObject(log, forKeyedSubscript: "log" as NSString)

        // `console.log` too, because that is what everyone types by reflex.
        if let console = JSValue(newObjectIn: context) {
            for method in ["log", "info", "warn", "error", "debug"] {
                console.setObject(log, forKeyedSubscript: method as NSString)
            }
            context.setObject(console, forKeyedSubscript: "console" as NSString)
        }

        let readFile: @convention(block) (String) -> String? = { path in
            guard let current = JSContext.current() else { return nil }
            do {
                // Same sandbox gate as every other tool — the JS bridge is not a
                // side door around `WorkspacePath.resolve`.
                let url = try workspace.resolve(path)
                return try FileToolSupport.readText(at: url, displayPath: workspace.displayPath(for: url))
            } catch {
                current.exception = JSValue(newErrorFromMessage: describeError(error), in: current)
                return nil
            }
        }
        context.setObject(readFile, forKeyedSubscript: "readFile" as NSString)

        let writeFile: @convention(block) (String, String) -> Void = { path, text in
            guard let current = JSContext.current() else { return }
            do {
                let url = try workspace.resolve(path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(text.utf8).write(to: url, options: .atomic)
                collector.recordWrite(workspace.displayPath(for: url))
            } catch {
                current.exception = JSValue(newErrorFromMessage: describeError(error), in: current)
            }
        }
        context.setObject(writeFile, forKeyedSubscript: "writeFile" as NSString)

        let listDir: @convention(block) (String) -> [String]? = { path in
            guard let current = JSContext.current() else { return nil }
            do {
                let url = try workspace.resolve(path)
                return try FileManager.default
                    .contentsOfDirectory(atPath: WorkspacePath.fsPath(url))
                    .sorted()
            } catch {
                current.exception = JSValue(newErrorFromMessage: describeError(error), in: current)
                return nil
            }
        }
        context.setObject(listDir, forKeyedSubscript: "listDir" as NSString)

        let exists: @convention(block) (String) -> Bool = { path in
            guard let url = try? workspace.resolve(path) else { return false }
            return FileManager.default.fileExists(atPath: WorkspacePath.fsPath(url))
        }
        context.setObject(exists, forKeyedSubscript: "exists" as NSString)
    }

    private static func describeError(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// Renders a JS value the way a developer expects to see it printed.
    private static func describe(_ value: JSValue?) -> String {
        guard let value else { return "undefined" }
        if value.isUndefined { return "undefined" }
        if value.isNull { return "null" }
        if value.isString || value.isNumber || value.isBoolean {
            return value.toString() ?? ""
        }
        // Objects and arrays read far better as JSON than as "[object Object]".
        if let context = value.context,
           let stringify = context.objectForKeyedSubscript("JSON")?.objectForKeyedSubscript("stringify"),
           let encoded = stringify.call(withArguments: [value, JSValue(nullIn: context) as Any, 2]),
           !encoded.isUndefined,
           let text = encoded.toString() {
            return text
        }
        return value.toString() ?? ""
    }

    /// Collects log output on the sandbox thread. Single-threaded by
    /// construction — every callback runs on the thread that owns the context —
    /// so it needs no locking.
    private final class OutputCollector {
        private static let maxEntries = 2_000

        private(set) var lines: [String] = []
        private(set) var writtenPaths: [String] = []
        private var droppedEntries = 0
        var exception: String?

        func append(_ line: String) {
            guard lines.count < Self.maxEntries else {
                droppedEntries += 1
                return
            }
            lines.append(line)
        }

        func recordWrite(_ path: String) {
            if !writtenPaths.contains(path) { writtenPaths.append(path) }
        }

        func transcript() -> String {
            var text = lines.joined(separator: "\n")
            if droppedEntries > 0 {
                text += "\n… \(droppedEntries) further log lines suppressed."
            }
            return text
        }
    }

    /// Delivers the result exactly once, whichever of the sandbox thread and the
    /// watchdog gets there first.
    private final class ContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ToolOutput, Never>?

        init(_ continuation: CheckedContinuation<ToolOutput, Never>) {
            self.continuation = continuation
        }

        func resume(with output: ToolOutput) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: output)
        }
    }
}
