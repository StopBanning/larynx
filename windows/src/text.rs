//! The text cleanup: LarynxText (Swift, the same code the Mac runs), as `larynx-text`, a small process that cleans
//! one JSON line at a time. It starts once and stays up; a round trip over the pipes takes well under a millisecond.
//! (Loading Swift as a DLL into this process hung on Windows; a separate process also means a crash in the cleanup
//! can never take the app down: the words then go out as the model heard them.)

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::sync::Mutex;
use std::time::Duration;

/// How long one cleanup may take before larynx-text is taken to be stuck. A round trip is well under a millisecond;
/// this only has to be long enough for a very long dictation on a slow, busy PC.
const LIMIT: Duration = Duration::from_secs(5);

struct Proc {
    child: Child,
    stdin: ChildStdin,
    /// Its reply lines, read on a thread of their own so a stuck larynx-text can't hold up a dictation past `LIMIT`.
    replies: Receiver<String>,
}

pub struct Cleanup {
    path: PathBuf,
    proc: Mutex<Option<Proc>>,
}

#[derive(Serialize, Default, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Options {
    pub mode: String,
    pub style: String,
    #[serde(skip_serializing_if = "HashMap::is_empty")]
    pub dictionary: HashMap<String, String>,
    #[serde(skip_serializing_if = "HashMap::is_empty")]
    pub snippets: HashMap<String, String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stages: Option<Vec<String>>,
}

#[derive(Serialize)]
struct Request<'a> {
    text: &'a str,
    #[serde(flatten)]
    options: &'a Options,
}

#[derive(Deserialize, Debug, Clone)]
pub struct Cleaned {
    pub text: String,
    pub snippet: Option<String>,
}

pub fn library_name() -> &'static str {
    if cfg!(windows) {
        "larynx-text.exe"
    } else {
        "larynx-text"
    }
}

/// Where to look: `LARYNX_TEXT_BIN`, then next to the executable.
pub fn find_library() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("LARYNX_TEXT_BIN") {
        return Some(PathBuf::from(p));
    }
    let exe = std::env::current_exe().ok()?;
    let p = exe.parent()?.join(library_name());
    p.exists().then_some(p)
}

/// JSON with every non-ASCII character as a \u escape (only strings can hold them), so no code page can garble it.
pub(crate) fn ascii_json(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c.is_ascii() {
            out.push(c);
        } else {
            let mut buf = [0u16; 2];
            for unit in c.encode_utf16(&mut buf) {
                out.push_str(&format!("\\u{:04x}", unit));
            }
        }
    }
    out
}

fn spawn(path: &Path) -> Result<Proc, String> {
    let mut cmd = Command::new(path);
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    let mut child = cmd.spawn().map_err(|e| format!("{}: {e}", path.display()))?;
    let stdin = child.stdin.take().ok_or("no stdin")?;
    let mut stdout = BufReader::new(child.stdout.take().ok_or("no stdout")?);
    let (tx, replies) = std::sync::mpsc::channel();
    std::thread::spawn(move || loop {
        let mut line = String::new();
        match stdout.read_line(&mut line) {
            Ok(n) if n > 0 => {
                if tx.send(line).is_err() { return; }
            }
            _ => return, // it exited or was killed: the channel closes
        }
    });
    let line = replies.recv_timeout(LIMIT * 2).unwrap_or_default();
    if !line.contains("ready") {
        let _ = child.kill();
        let mut err = String::new();
        if let Some(mut e) = child.stderr.take() {
            let _ = std::io::Read::read_to_string(&mut e, &mut err);
        }
        let status = child.wait().map(|s| s.to_string()).unwrap_or_default();
        return Err(format!("larynx-text did not start (said {line:?}; {status}; stderr {err:?})"));
    }
    // Nothing reads its stderr from here on; drop it so a chatty child can never block on a full pipe.
    drop(child.stderr.take());
    Ok(Proc { child, stdin, replies })
}

impl Cleanup {
    pub fn load(path: &Path) -> Result<Self, String> {
        let proc = spawn(path)?;
        Ok(Cleanup { path: path.to_path_buf(), proc: Mutex::new(Some(proc)) })
    }

    fn ask(proc: &mut Proc, request: &str) -> Result<String, RecvTimeoutError> {
        let sent = proc.stdin.write_all(request.as_bytes()).and_then(|_| proc.stdin.write_all(b"\n")).and_then(|_| proc.stdin.flush());
        if sent.is_err() { return Err(RecvTimeoutError::Disconnected); }
        proc.replies.recv_timeout(LIMIT)
    }

    pub fn clean(&self, text: &str, options: &Options) -> Cleaned {
        let fallback = Cleaned { text: text.to_string(), snippet: None };
        let request = ascii_json(&serde_json::to_string(&Request { text, options }).unwrap_or_default());
        let mut guard = self.proc.lock().unwrap();
        for _ in 0..2 {
            if guard.is_none() {
                *guard = spawn(&self.path).ok();
            }
            let Some(proc) = guard.as_mut() else { break };
            let answer = Self::ask(proc, &request);
            if let Ok(reply) = answer {
                return serde_json::from_str(reply.trim()).unwrap_or(fallback);
            }
            // It died or is stuck: stop it, and the next dictation starts a fresh one.
            let _ = proc.child.kill();
            let _ = proc.child.wait();
            *guard = None;
            // A stuck one already cost `LIMIT`: these words go out as heard rather than waiting that long again.
            if answer == Err(RecvTimeoutError::Timeout) { break; }
        }
        fallback
    }
}

impl Drop for Cleanup {
    fn drop(&mut self) {
        if let Ok(mut g) = self.proc.lock() {
            if let Some(p) = g.as_mut() {
                let _ = p.child.kill();
            }
        }
    }
}

/// Runs tests/cases.json through the library exactly as the Swift tests do: every `text` case through tidy alone in
/// its mode, and every `numbers` case through the numbers stage. Returns (passed, failures).
pub fn conformance(lib: &Cleanup, cases_path: &Path) -> Result<(usize, Vec<String>), String> {
    let raw = std::fs::read_to_string(cases_path).map_err(|e| e.to_string())?;
    let cases: serde_json::Value = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
    let mut passed = 0;
    let mut failures = Vec::new();
    let mut check = |id: &str, input: &str, expect: &str, mode: &str, stage: &str| {
        let opts = Options { mode: mode.into(), style: "casual".into(), stages: Some(vec![stage.into()]), ..Default::default() };
        let got = lib.clean(input, &opts).text;
        if got == expect {
            passed += 1;
        } else {
            failures.push(format!("{id}: {input:?} -> {got:?}, expected {expect:?}"));
        }
    };
    for c in cases["text"].as_array().ok_or("no text cases")? {
        let s = |k: &str| c[k].as_str().unwrap_or_default().to_string();
        check(&s("id"), &s("in"), &s("expect"), &s("mode"), "tidy");
    }
    for c in cases["numbers"]["change"].as_array().ok_or("no number cases")? {
        let (i, e) = (c["in"].as_str().unwrap_or_default(), c["expect"].as_str().unwrap_or_default());
        check("numbers", i, e, "standard", "numbers");
    }
    for k in cases["numbers"]["keep"].as_array().ok_or("no number keeps")? {
        let s = k.as_str().unwrap_or_default();
        check("numbers-keep", s, s, "standard", "numbers");
    }
    Ok((passed, failures))
}

/// Which cleanup mode suits the app the words are going to, by its executable name (the Windows twin of
/// `CleanupMode.forApp(bundleID:)` on the Mac).
pub fn mode_for_exe(exe: &str) -> &'static str {
    let e = exe.to_ascii_lowercase();
    let e = e.rsplit(['\\', '/']).next().unwrap_or(&e);
    const AI: &[&str] = &[
        "claude.exe", "chatgpt.exe", "locust.exe", "cursor.exe", "code.exe", "zed.exe", "windowsterminal.exe",
        "wt.exe", "cmd.exe", "powershell.exe", "pwsh.exe", "conhost.exe", "warp.exe", "alacritty.exe", "wezterm-gui.exe",
    ];
    const EMAIL: &[&str] = &["outlook.exe", "olk.exe", "thunderbird.exe", "hxoutlook.exe"];
    const PEOPLE: &[&str] = &[
        "slack.exe", "teams.exe", "ms-teams.exe", "discord.exe", "whatsapp.exe", "telegram.exe", "notion.exe",
        "winword.exe", "signal.exe", "onenote.exe",
    ];
    if AI.contains(&e) {
        "ai"
    } else if EMAIL.contains(&e) {
        "email"
    } else if PEOPLE.contains(&e) {
        "correspondence"
    } else {
        "standard"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A stand-in larynx-text that says ready, then answers each line by `reply` (a shell command).
    #[cfg(unix)]
    fn fake(name: &str, reply: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("larynx-text-fake-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("larynx-text");
        std::fs::write(&p, format!("#!/bin/sh\necho ready\nwhile read line; do {reply}; done\n")).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    }

    /// A larynx-text that hangs (rather than crashing) gives the words back as heard within the time limit, and the
    /// next dictation is cleaned by a fresh one instead of waiting on the stuck one.
    #[cfg(unix)]
    #[test]
    fn a_hung_cleanup_gives_up_and_starts_again() {
        let flag = std::env::temp_dir().join(format!("larynx-text-hung-{}", std::process::id()));
        let _ = std::fs::remove_file(&flag);
        // The first one to answer hangs; the one started after it answers.
        let path = fake("hung", &format!(
            "if [ -e {f} ]; then echo '{{\"text\":\"cleaned\"}}'; else touch {f}; exec sleep 600; fi", f = flag.display()));
        let lib = std::sync::Arc::new(Cleanup::load(&path).unwrap());
        let opts = Options { mode: "standard".into(), style: "casual".into(), ..Default::default() };
        let (tx, rx) = std::sync::mpsc::channel();
        let (l, o) = (lib.clone(), opts.clone());
        std::thread::spawn(move || {
            let t0 = std::time::Instant::now();
            let first = l.clean("as heard", &o).text;
            let second = l.clean("as heard", &o).text;
            let _ = tx.send((first, second, t0.elapsed()));
        });
        let (first, second, took) = rx.recv_timeout(std::time::Duration::from_secs(10)).expect("clean() hung");
        assert_eq!(first, "as heard");
        assert_eq!(second, "cleaned");
        assert!(took < std::time::Duration::from_secs(8), "{took:?}");
        let _ = std::fs::remove_file(&flag);
    }

    #[test]
    fn modes() {
        assert_eq!(mode_for_exe(r"C:\Program Files\Slack\slack.exe"), "correspondence");
        assert_eq!(mode_for_exe("Code.exe"), "ai");
        assert_eq!(mode_for_exe("notepad.exe"), "standard");
        assert_eq!(mode_for_exe("OUTLOOK.EXE"), "email");
    }

    /// Runs when LARYNX_TEXT_BIN points at a built larynx-text (CI on Windows; `swift build` on a Mac).
    #[test]
    fn swift_library_matches_cases() {
        let Some(path) = std::env::var_os("LARYNX_TEXT_BIN").map(PathBuf::from) else {
            eprintln!("LARYNX_TEXT_BIN not set: skipped");
            return;
        };
        let lib = Cleanup::load(&path).unwrap();
        let cases = Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/cases.json");
        let (passed, failures) = conformance(&lib, &cases).unwrap();
        assert!(failures.is_empty(), "{} passed, failures:\n{}", passed, failures.join("\n"));
        assert!(passed > 100, "{passed}");
        let full = lib.clean("um so I think we should uh move the meeting to thursday", &Options {
            mode: "correspondence".into(),
            style: "casual".into(),
            ..Default::default()
        });
        assert_eq!(full.text, "So I think we should move the meeting to Thursday.");
        let accents = lib.clean("the café is open", &Options { mode: "standard".into(), style: "casual".into(), ..Default::default() });
        assert!(accents.text.contains("café"), "{}", accents.text);
    }
}
