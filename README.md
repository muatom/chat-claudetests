# Cowork for iPhone

A native iOS agent that works on real files on your phone. The agent loop, the
tools, and the file access all run **on the device**; only the model is remote,
reached directly from the phone with your own Anthropic API key.

It is what Claude Code and Claude Cowork do on a desktop, shaped for a phone.

<br>

## What it can do

| | |
|---|---|
| **Files** | Read, write, edit, list, glob and grep inside a workspace folder. The built-in workspace shows up in the Files app under *On My iPhone → Cowork*, and you can point it at any other folder — iCloud Drive, an external drive — through the document picker. |
| **Code** | `run_javascript` executes JavaScript on-device for computation, parsing, and bulk file work, with sandboxed `readFile` / `writeFile` / `listDir` host functions. |
| **Skills** | Folders of instructions under `Skills/`. Only names and descriptions go into the prompt; the agent pulls in the full text when a task matches. Three starter skills ship with the app. |
| **Web** | Server-side web search and fetch, with sources listed in the transcript. |
| **Permissions** | Anything that changes the device asks first, inline in the conversation. Read-only tools run without interrupting you. |

Sessions are stored as plain JSON, the API key lives in the Keychain, and
nothing is sent anywhere except `api.anthropic.com`.

<br>

## Building it

You need a Mac with Xcode 15 or newer (iOS 17 SDK), and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) to generate the project file.

```bash
brew install xcodegen          # once
xcodegen generate              # writes Cowork.xcodeproj
open Cowork.xcodeproj
```

In Xcode, select the **Cowork** target → *Signing & Capabilities* → pick your
team, and change the bundle identifier from `com.example.cowork` to something of
your own. Then run on a simulator or a device.

The core is a local Swift package with no UI and no third-party dependencies, so
its tests run straight from the terminal — no simulator, no project file:

```bash
swift test --package-path Packages/CoworkKit
```

> **Note on provenance.** This app was written in a Linux container with no Swift
> toolchain, so **none of it has been compiled yet**. It was reviewed line by
> line against the current Anthropic API contract and for internal consistency,
> but expect to fix a handful of compile errors on the first build. The tests
> above are the fastest way to find them.

<br>

## First run

1. **Settings → Anthropic API key.** Paste a key from
   [console.anthropic.com](https://console.anthropic.com/settings/keys). It goes
   into the Keychain and is never written to a session file.
2. **Chats → new chat.** Try these in order — they exercise every subsystem:

   - *"What's in my workspace?"* → `list_dir`
   - *"Create notes.md with three bullets about this app."* → an approval card
     appears; allow it, then check the Files tab
   - *"Compute the first 20 primes in JavaScript."* → `run_javascript`
   - *"Search the web for the latest Swift release and summarise it."* →
     server-side search with sources
   - *"Load the daily-notes skill and add an entry for today."* → skills

3. Watch the bar at the top of the conversation for tokens, cache hits, and
   estimated cost.

<br>

## Settings worth knowing about

**Model** — Opus 5 by default. Sonnet 5 is meaningfully cheaper and close in
quality; Haiku 4.5 is for simple edits.

**Effort** — how much the model thinks and spends per turn. `high` is the
default; `xhigh` is worth it for heavy multi-file work; `low` and `medium` are
genuinely good on current models and are the main cost lever.

**Thinking** — on by default, with a readable summary in the transcript. Turning
it off restricts effort to `high` or below, because the API rejects the other
combinations.

**Tool permissions** — per-tool `Allow` / `Ask` / `Block`. Reads default to
Allow; `write_file`, `edit_file` and `run_javascript` default to Ask.

**Automatic compaction** — lets a long session survive the context window by
summarising old turns server-side. Leave it on.

<br>

## Known limitations

These are real, and stated here rather than discovered later:

- **A runaway script can't be killed.** iOS keeps JavaScriptCore's execution
  time limit behind a private header, so `run_javascript` reports a timeout to
  the model and abandons the thread. One thread leaks until the app is
  relaunched. See `docs/ARCHITECTURE.md` for the fix if it ever matters.
- **No true background execution.** iOS gives a backgrounded app a short grace
  period, which the app claims, plus a local notification when a run finishes
  inside it. A long run will still be suspended if you leave the app.
- **iPhone-first.** It runs on iPad but the layout isn't adapted for it.
- **Skills are trusted input.** A `SKILL.md` in your workspace is agent
  instructions with real tool access behind them. Treat one you didn't write the
  way you'd treat a script you didn't write.

<br>

## Layout

```
project.yml                  XcodeGen spec
App/                         SwiftUI views and view models
Packages/CoworkKit/          all logic: API client, agent loop, tools, sandbox
Resources/Skills/            starter skills, copied into the workspace on first launch
docs/ARCHITECTURE.md         how it fits together, and why
```

<br>

## Naming

The product is called *Cowork* and the bundle id is a placeholder. If you ever
submit this to the App Store, don't put "Claude" in the app name or identifier —
it's Anthropic's trademark. Personal use and sideloading are unaffected.
