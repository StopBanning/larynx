# Integrating Larynx into a host app (Locust)

Larynx runs as a child process. The host owns the UI and the hotkey; Larynx owns the microphone, the speech
model and, if asked, pasting into other apps. No network, no accounts.

## Shipping it

1. Build: `swift build -c release` in this repo, then copy `.build/release/larynx` into the host app's
   resources (for Electron: `extraResource` in Forge, or `extraResources` in electron-builder). Keep
   `.build/release/Larynx_LarynxText.bundle` beside the CLI executable, or in the host app's Resources folder;
   it contains the portable spelling fallback and its licence notices.
2. Sign it with the host's Developer ID; macOS will attribute the microphone prompt to the host app.
3. The first `ready` takes about 45 s on a new machine while the model downloads (about 500 MB). Show a
   "preparing dictation" state until then. Pass `--models-dir` to keep the model inside the host's data folder.

## Protocol

Spawn `larynx serve [--models-dir <path>]`. Write one JSON object per line to stdin, read one per line from
stdout. stderr is human-readable logging only. Add an `id` to any request; it comes back on the reply.

| Request | Effect | Replies |
| --- | --- | --- |
| `{"cmd":"start"}` | Start recording | `recording`, or `error` if the mic is refused |
| `{"cmd":"stop","mode":"ai","paste":false}` | Stop and transcribe. `mode` is `ai`, `correspondence` or `standard` (default); `verbatim: true` skips the tidy rules; `clean: true` runs the experimental Apple-model pass; `paste` pastes into the focused app | `processing`, then `result` |
| `{"cmd":"cancel"}` | Stop and discard | `cancelled` |
| `{"cmd":"transcribe","path":"/abs/file.m4a"}` | Transcribe a file | `result` |
| `{"cmd":"status"}` | Report state | `status` |
| `{"cmd":"quit"}` | Exit | none |

Events:

```json
{"event":"ready","model":"parakeet-ultra","cleanup":true,"pasteAllowed":false}
{"event":"result","id":7,"text":"Ship it on Monday.","raw":"Ship it on Monday.","audioSeconds":1.9,"asrMs":41,"totalMs":41}
{"event":"error","id":7,"message":"microphone access was refused"}
```

Each result carries `steps`: one entry per cleanup stage (`snippet`, `dictionary`, `vocabularyCase`, `tidy`,
`numbers`, `rewrite`) with `before`, `after` and `applied`.

`result.delivered` (`inserted` or `copied`), `result.pasted` and `result.pasteError` appear only when `paste` was
requested. If pasting is impossible (no Accessibility permission, a password field, any error) the text is left on
the clipboard and `delivered` is `copied`, so a transcript is never lost. `result.engine` says which speech model
produced the text: when the main model returns nothing for a clip that clearly has speech in it, Larynx retries with
the other model if it is already downloaded.

### Typed transcript fields (Phase Zero 0.3)

All existing result keys keep their names and types. `finish` now returns a Codable `Transcript`, with
`Step` records (`stage`, `before`, `after`, `applied`). The wire result adds `steps`, populated in pipeline order:
snippet, dictionary, vocabularyCase, tidy, rewrite. A matched snippet ends the pipeline after its own step.
Off/bypassed stages have equal before/after and `applied: false`; shadow stages record the proposed output with
`applied: false` while delivery and subsequent stages use the original text. See [Settings](SETTINGS.md). `confidence` is optional and omitted while the existing string-only
speech wrapper does not expose a score. No score is fabricated. `snippet` remains present only for a matched
snippet; delivery fields remain present only after a delivery attempt. Unknown fields should be ignored.

The typed decoder can also read pre-0.3 result records: absent steps become an empty array. Envelope fields
such as `id` and `event` remain outside Transcript. `tests/fixtures/serve-before-transcript.json` captures a
fixed file result before this change, from the same `main.swift` as commit `8927727`. `swift test` checks its
round trip; `python3 tests/protocol.py` transcribes the fixture through the real release CLI, serve and MCP
paths and checks the legacy keys, types and text. This smoke uses downloaded models and no microphone/paste.

## Two ways to use it in Locust

1. **Dictate into Locust's own composer** (no extra permissions): on hotkey down send `start`, on release
   send `stop`, insert `result.text` into the composer yourself. Only Microphone permission is needed.
2. **Dictate into any app** (later): send `stop` with `"paste":true`. This needs Accessibility permission
   for the host app; check `pasteAllowed` in `ready`/`status` and walk the user to the switch if it is false.

## Minimal Node example

```js
const { spawn } = require('node:child_process');
const readline = require('node:readline');

const larynx = spawn(larynxPath, ['serve', '--models-dir', modelsDir]);
readline.createInterface({ input: larynx.stdout }).on('line', (line) => {
  const msg = JSON.parse(line);
  if (msg.event === 'result') insertIntoComposer(msg.text);
  if (msg.event === 'error') console.warn('larynx:', msg.message);
});
const send = (obj) => larynx.stdin.write(JSON.stringify(obj) + '\n');

onHotkeyDown(() => send({ cmd: 'start' }));
onHotkeyUp(() => send({ cmd: 'stop', mode: 'ai' }));  // Locust's composer talks to AI teammates
app.on('before-quit', () => send({ cmd: 'quit' }));
```

## MCP server for agents

`larynx mcp` speaks the Model Context Protocol over stdio (JSON-RPC 2.0, one message per line), so agents can use
Larynx directly. Tools:

| Tool | Arguments | Returns |
| --- | --- | --- |
| `transcribe_file` | `path`, optional `mode` | The cleaned transcript of an audio file |
| `clean_text` | `text`, optional `mode` (default `correspondence`) | Dictionary and tidy rules, plus the AI rewrite when `rewrite` is `auto` |
| `add_dictionary_word` | `heard`, `written` | Adds an entry to `~/Library/Application Support/Larynx/dictionary.json` |
| `status` | none | Speech model, rewrite availability, dictionary size |

`transcribe_file` keeps its text content response and adds a `structuredContent` object containing the same
Transcript fields as serve (without the serve envelope). The other MCP tool responses are unchanged.

Claude Code, with the app installed (its binary uses the app's speech model, so nothing is downloaded twice):

```bash
claude mcp add larynx -- ~/Applications/Larynx.app/Contents/MacOS/larynx mcp
```

From a source build, add `--models-dir "$HOME/Library/Application Support/Larynx/models"`. Setup for other clients
and examples: [AGENTS.md](AGENTS.md).

## Not yet

- `serve` has no partial text while you speak (the menu bar app shows a live preview); the result arrives on
  `stop` (about 50 ms for a short clip).
- Mic recording through `serve` has been built but not yet tested live; file transcription is tested.
- Apple Silicon and macOS 15 or later only. On Windows, `larynx-cli.exe serve` speaks the same protocol for files
  (`transcribe`, `status`, `warm`, `quit`); `start`, `stop` and `cancel` answer with an error for now, and `steps` is
  empty. Its lines are ASCII, with anything else as `\u` escapes, so a host reading the pipe in any code page gets
  the same text.

## History (the menu bar app only)

`serve` and `mcp` never write history: a host app owns its own record of what was dictated. The menu bar app (and
`larynx listen`) keeps dictations in `~/Library/Application Support/Larynx/history.sqlite`; see
[PRIVACY.md](PRIVACY.md). `larynx history [--search words] [--limit n] [--json]` reads it; `--json` prints rows with
`id`, `time`, `app`, `mode`, `engine`, `raw`, `text`, `steps`, `audioSeconds`, `totalMs`, `delivery`, `audioPath`
and `flags` (`["recovered"]` for dictations rebuilt after a crash). `larynx recover` transcribes anything a crash left
in the spool. `larynx listen --feed <audio>` runs one dictation from a file through the listen path's spool,
pipeline and history with no microphone, key or paste, and prints JSON lines (`spooled`, then `result`).
