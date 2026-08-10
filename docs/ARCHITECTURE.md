# Architecture

How Cowork fits together, and the reasoning behind the choices that aren't
obvious from the code.

```
┌─────────────────────────────── App target (SwiftUI) ───────────────────────────────┐
│  RootView → SessionListView → ChatScreen → ChatView                                │
│  ChatViewModel   AppModel   FilesView   SettingsView   FolderPicker                │
│  (UIKit lives only here: document picker, background task, notifications)          │
└────────────────────────────────────┬───────────────────────────────────────────────┘
                                     │
┌────────────────────────────── CoworkKit (no UIKit) ────────────────────────────────┐
│                                                                                     │
│   Agent/          AgentRunner ── PermissionEngine ── SystemPromptBuilder            │
│                   TranscriptBuilder                                                 │
│   Tools/          Tool protocol · file tools · glob/grep · JS sandbox · load_skill  │
│   Anthropic/      AnthropicClient → SSEParser → MessageStreamDecoder → JSONValue    │
│   Workspace/      WorkspaceManager → WorkspaceAccess → WorkspacePath (the sandbox)  │
│   Skills/         SkillLoader → SkillCatalog                                        │
│   Storage/        SessionStore (JSON) · Keychain · AppSettings                      │
└─────────────────────────────────────────────────────────────────────────────────────┘
```

`CoworkKit` imports no UIKit on purpose: `swift test --package-path
Packages/CoworkKit` then runs from the terminal with no simulator, which is where
almost all of the testable behaviour lives.

<br>

## 1. Content blocks stay as raw JSON

`JSONValue` is a lossless `Codable` representation of arbitrary JSON, and the
entire conversation history is stored in it rather than in typed Swift enums.

This is the single most important correctness decision in the app.

An assistant turn can contain `thinking` blocks carrying a `signature` the server
validates, `server_tool_use` and `web_search_tool_result` blocks from web tools,
and `compaction` blocks from server-side compaction. **All of them must go back
to the API byte-for-byte on the next request.** A closed Swift enum would
silently drop any block type it didn't know about — including ones Anthropic ships
after this code was written — and the next request would fail, or worse, quietly
lose the model's reasoning state.

So the wire format stays JSON, and typed *view models* (`TranscriptBuilder`) are
parsed off it for rendering only. `JSONValueTests` pins this down: a thinking
block, an unknown future block type, and a server tool result all survive a
decode → encode → decode cycle unchanged.

One consequence worth noting: `JSONValue.makeEncoder()` sets `.sortedKeys`. Swift
dictionaries have a randomised iteration order, so without it the same logical
system prompt would serialise to different bytes on every launch and never hit
the prompt cache.

<br>

## 2. Prompt caching shapes the request

Caching is a prefix match over `tools → system → messages`. Any byte that changes
invalidates everything after it. Two places in the code exist because of this:

**`SystemPromptBuilder` returns two blocks.** Block 0 is everything stable and
carries the `cache_control` breakpoint — which, because tools render first,
caches the tool definitions along with it. Block 1 is today's date, *unmarked*,
therefore after the breakpoint. Putting the date in the cached block would throw
away the whole prefix every midnight; leaving it out makes the agent wrong about
anything time-relative. Two blocks buys both. `AgentRunnerTests` asserts the
split.

**`PromptCache` only marks user messages.** `cache_control` is not valid on a
`thinking` block, and assistant turns frequently end with one. User turns contain
only `text` and `tool_result` blocks, both of which accept it. Assistant turns
are still cached — they sit inside the prefix — the marker just doesn't go there.
Two rolling breakpoints on the most recent user turns mean hits accrue as a
conversation grows, rather than only once it stops changing.

<br>

## 3. The agent loop

`AgentRunner.execute` is a hand-written `while` loop — there is no SDK tool
runner for Swift. Four things in it are easy to get subtly wrong:

1. **The assistant turn is appended verbatim, before tools run.** Thinking
   signatures and server-tool blocks have to survive unchanged.
2. **Every `tool_use` gets exactly one `tool_result`, and they all go back in a
   single user message.** Splitting them across messages teaches the model to
   stop making parallel calls; dropping one makes the next request a 400.
3. **A tool that fails still returns a result**, with `is_error: true`. A bad
   path or a missing file is information the model recovers from, not a reason to
   abandon the turn.
4. **Read-only tools run concurrently, mutating tools serially.** Two edits to
   the same file must not interleave, and two approval prompts must not race.

Stop reasons are all handled explicitly: `tool_use` loops, `pause_turn` re-sends
(bounded at five resumes), `refusal` surfaces a notice, `max_tokens` and
`model_context_window_exceeded` explain themselves, everything else ends the run.

The `MessagesStreaming` protocol exists so `AgentRunnerTests` can script turns.
Result pairing, ordering, `pause_turn` resumption and the iteration cap are
exactly the behaviours you cannot test reliably against a live model.

<br>

## 4. The path sandbox

`WorkspacePath.resolve(_:)` is the only way any tool reaches the filesystem. Every
path the model produces is untrusted input, and two different escapes need two
different defences:

- **Lexical** (`../../../etc/passwd`) — caught by standardising the path and
  comparing prefixes against the canonical root.
- **Symbolic** (a symlink inside the workspace pointing out of it) — invisible
  lexically. The resolver walks up to the deepest *existing* ancestor, resolves
  symlinks there, and re-checks containment. Checking only the leaf would miss a
  symlinked parent directory; checking only existing paths would let a write to a
  not-yet-created file through.

A leading `/` is treated as workspace-absolute rather than filesystem-absolute,
because that is what a model almost always means and the alternative reading is
an escape attempt anyway. `WorkspacePathTests` covers all of these.

The JavaScript host functions route through the same gate — the JS bridge is not
a side door around the sandbox, and `JavaScriptSandboxTests` asserts it.

<br>

## 5. The JavaScript sandbox, and its one real limitation

iOS forbids executing downloaded native code and offers no shell, so
JavaScriptCore is the closest legitimate equivalent to a bash tool. It is App
Store legal: the interpreter is a system framework and the script never becomes
native code.

Each call gets a dedicated thread and a fresh `JSVirtualMachine`, so no state
leaks between tool calls.

**`JSContextGroupSetExecutionTimeLimit` lives in a private JavaScriptCore header
and is unavailable to App Store apps, so an infinite loop cannot be cleanly
killed.** What happens instead: a watchdog reports a timeout back to the model
after the configured interval and abandons the thread along with its virtual
machine. The agent keeps working; one thread leaks until the app is relaunched.

That is a genuine limitation, not a hidden one. **The upgrade path if it ever
bites:** host the evaluator in a `WKWebView` and drive it with
`callAsyncJavaScript`. Its JavaScript runs out-of-process in a content process
that *can* be terminated, at the cost of making every host function
(`readFile`, `writeFile`, …) asynchronous over `WKScriptMessageHandler`. That is
a real amount of work for a failure mode that only shows up when the model writes
an unbounded loop, so v1 takes the simpler path and documents it.

<br>

## 6. Sessions are files, and the transcript is derived

`SessionStore` writes plain JSON: `<uuid>.json` for the conversation and
`<uuid>.meta.json` for the list-screen header. No SwiftData, so there are no
schema migrations to get wrong as content-block shapes evolve, and a conversation
stays a file the user can export or diff. The sidecar means the session list
decodes a few hundred bytes per row instead of whole transcripts, with no central
index file to corrupt.

`ChatSession.messages` is the only source of truth. `TranscriptBuilder` renders
it into display rows on demand rather than maintaining a parallel display model,
so what the user sees is by construction what the model sees. Out-of-band events
that have no place in the wire history — errors, refusals, cancellations — live in
a small `notices` array keyed by message index.

Turns are persisted as they arrive (`AgentEvent.messageAppended`), so a crash
mid-run loses at most one turn.

<br>

## 7. Permissions

`PermissionEngine` is an actor holding the per-tool policy and the set of tools
allowed for the current session. An `ask` suspends the agent loop on a
continuation while an approval card renders inline in the transcript.

A denial is **not** an error: it comes back to the model as a normal
`tool_result` explaining what happened, so it can choose another approach rather
than stalling. `PendingPermission` is a class specifically so its resume-once
guard is shared — the card can be tapped, the run cancelled, and the view
rebuilt without ever resuming the same continuation twice, which would trap.

<br>

## 8. Security notes

- The API key is in the Keychain with
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` — readable to a run after
  the first unlock following a reboot, never leaves the device, excluded from
  encrypted backups. It is read per request rather than cached, so removing it in
  Settings takes effect on the very next call. It is never written to a session
  file and never logged.
- External workspaces are reached through security-scoped bookmarks. The scope is
  held for a whole agent run rather than per tool call, so a half-finished
  multi-file edit can't lose access midway.
- **Skills are agent instructions.** Anything in a workspace `SKILL.md` is
  loaded into the model's context with real tool access behind it. A skill from
  an untrusted source deserves the same scrutiny as a script from an untrusted
  source.
- Web content fetched by the server-side tools is untrusted text. The system
  prompt does not grant it authority, but a sufficiently adversarial page is
  still a prompt-injection surface — which is part of why write tools ask first
  by default.

<br>

## 9. Deliberately out of scope for v1

- **Subagent delegation.** Real value on long tasks, but it multiplies cost and
  latency, and on a phone the single-agent loop is the right default.
- **App Intents / Shortcuts.** "Ask Cowork" from Siri or a Shortcut is a natural
  fit; it just isn't needed to make the app work.
- **A share extension** for sending files into the workspace from other apps.
- **MCP connectors.** The Messages API supports them, and they'd fit the tool
  registry cleanly, but they need credential storage and a connection UI.
- **iPad-optimised layout.** It runs; it just isn't designed for the space.
