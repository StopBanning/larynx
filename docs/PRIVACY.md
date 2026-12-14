# Privacy

Larynx runs entirely on your Mac. After the speech models download (once, from Hugging Face), dictation opens no
network connections: audio, transcripts, your dictionary and history never leave the machine. There are no accounts,
no analytics and no telemetry.

**Tested, not just promised**: `python3 tests/privacy.py --prove` runs speech to text three ways (`transcribe`, a
`serve` request and `listen --feed`) under a macOS sandbox that denies every network connection
(`sandbox-exec` with `(deny network*)`), with a throwaway data folder. All three must produce text. `--prove` then
runs a deliberate web request under the same sandbox, which must fail, so a pass means the block was really there.
Last run Nov 12 with the installed app's binary: all four checks pass. The test covers the speech and cleanup path;
the microphone and paste need macOS permissions a script cannot grant, and the optional on-device AI rewrite is off.

## Meeting notes: the one thing that can leave

Meeting mode is the exception, and only for the summary. The recording and the transcript are made on your computer
and the audio never leaves it. To write the notes (summary, decisions, to-dos), the **transcript text** is sent to the
AI you pick: Claude (through Claude Code on your own plan, or your Anthropic key) or, on Windows, Gemini with your
own key. On a Mac that is Settings → Meetings → Notes written by, and it is "This Mac" until you change it, even with
Claude Code installed (saving a Claude key picks Claude). With none picked, nothing is sent: on a Mac the notes come from Apple's on-device model, and the meeting page
also offers a button that copies the transcript for you to paste into an AI yourself. Dictation never sends anything.

## What is stored, and where

Everything lives under `~/Library/Application Support/Larynx/` unless noted. Folders are created readable by your
user account only.

| What | File | Kept | Turn off |
| --- | --- | --- | --- |
| Dictation text, with the app it went to, timings and the cleanup steps | `history.sqlite` | 30 days (`historyDays`) | `history: off` |
| Audio of a dictation while it is being transcribed (crash spool) | `history/spool/<id>.wav` | Until the transcript is saved, normally well under a second | `history: off` |
| Audio after transcription | `history/audio/<id>.flac` | Not kept unless you set `keepAudio` to a number of days | `keepAudio: off` (default) |
| Your fix to a dictation (a word you edited after the paste, said again, or fixed in the History window) | `history.sqlite`, table `corrections` | As long as the dictation | `learn: off` |
| Text on screen at each press (around the cursor, the visible window text) to spell names | Memory only, for that one dictation | Never kept or logged | `context: off` |
| Golden set: recordings with what you meant. A clip joins when you add it (`larynx golden add`) or when you fix a dictation in the History window while its recording is still kept (the window says so) | `golden/` | Until you remove them (`larynx golden remove <id>`); not affected by `keepAudio` | Keep `keepAudio: off` (the default), or remove clips |
| Your words | `dictionary.json`, `vocabulary.txt`, `snippets.json` | Until you edit them | - |
| Settings | `settings.json` (and the `com.automatedworkflow.larynx` defaults) | - | - |
| Log | `~/Library/Logs/Larynx.log` | Grows until you delete it | Transcript text is not logged unless `debugText: on`. A word Larynx learns from your fix is logged as "heard -> fixed" |

Settings are described in [SETTINGS.md](SETTINGS.md). `larynx history` prints and searches what is kept.

## Never stored

- Anything dictated while a password field has focus (macOS Secure Input is on, or the focused field is a secure
  text field): no audio spool, no history row.
- Anything dictated into a password manager or keychain app. The built-in list covers Keychain Access, Passwords,
  1Password, Bitwarden, Dashlane, LastPass, Enpass, KeePassXC and Proton Pass. Add bundle ids in `privacy.json`
  (a JSON array, for example `["com.example.vault"]`).
- With `history: off`: nothing at all. Recent then lives in memory and disappears when Larynx quits. The trade-off is
  that a crash during transcription loses that dictation.

## Crash recovery

When `history` is on, a finished recording is written to the spool the moment you let go of the key, alongside
transcription (a few milliseconds; the test measured 2). If Larynx quits or crashes before the transcript is saved, the next launch transcribes the spooled audio, saves it as a recovered
dictation (marked "Recovered" in the Recent menu and `[recovered]` in `larynx history`) and deletes the audio.
`larynx recover` does the same from the command line. A spool file that cannot be read is renamed `.unreadable`
rather than deleted, so nothing is thrown away silently.

## Deleting your data

Quit Larynx, then delete `history.sqlite` (and `history.sqlite-wal`, `history.sqlite-shm`), the `history/` folder and the `golden/` folder.
To remove everything, delete `~/Library/Application Support/Larynx/` (this includes the downloaded models) and
`~/Library/Logs/Larynx.log`.
