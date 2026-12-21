//! `larynx serve`: JSON lines on stdin and stdout, for host apps (Locust, Wilco). The Windows twin of the Mac's
//! `Sources/larynx/App/Serve.swift`, and the same protocol (docs/INTEGRATION.md):
//!
//!   in:  {"cmd":"transcribe","path":"C:\\...\\piece.wav","mode":"ai","id":1}
//!   out: {"event":"ready","model":"parakeet-tdt-0.6b-v3-onnx",...}       once, at the start
//!        {"event":"result","id":1,"text":"Open Notepad.","raw":...}      exactly one line per request
//!        {"event":"error","message":"..."}                             when the model can't be had, or a request fails
//!
//! It only reads: no history, no dictionary changes, no paste. Files only for now; the microphone commands (`start`,
//! `stop`, `cancel`) answer with an error. Every line is ASCII (anything else as a \u escape: the same JSON, and valid
//! UTF-8 with no BOM), so a host reading the pipe in any code page gets the same text. Each line is flushed.

use crate::text;
use crate::wav;
use serde_json::{json, Map, Value};
use std::io::{self, BufRead, Write};
use std::path::Path;
use std::time::Instant;

/// The cleanup modes the Swift library knows (`CleanupMode`); anything else is `standard`, as on the Mac.
const MODES: &[&str] = &["ai", "correspondence", "standard", "email"];

/// The speech model and the cleanup, as serve uses them. Kept as two plain functions so the protocol can be tested
/// without the model.
pub struct Speech<'a> {
    /// The model's name, for `ready` and each result's `engine`.
    pub model: String,
    /// 16 kHz mono audio in, the words the model heard out.
    pub hear: Box<dyn FnMut(&[f32]) -> Result<String, String> + 'a>,
    /// (words heard, mode) to the cleaned text. `None` when larynx-text is missing: the words then go out as heard.
    pub clean: Option<Box<dyn Fn(&str, &str) -> String + 'a>>,
}

fn emit(out: &mut impl Write, body: &Value) -> io::Result<()> {
    out.write_all(text::ascii_json(&body.to_string()).as_bytes())?;
    out.write_all(b"\n")?;
    out.flush()
}

fn error(message: impl Into<String>) -> Value {
    let message = message.into();
    // `message` is the Mac's key; `error` the same words, for hosts written against stt.ps1 (Wilco's stopgap).
    json!({"event": "error", "message": message, "error": message})
}

/// Reads requests until `quit` or the end of `input`, answering each with one line. `start` is the model, or why it
/// couldn't be loaded: then `error` comes first instead of `ready`, and every request gets an error with its id.
pub fn serve(mut input: impl BufRead, out: &mut impl Write, start: Result<Speech, String>) -> io::Result<()> {
    let mut speech = match start {
        Ok(s) => {
            emit(out, &json!({"event": "ready", "model": s.model, "cleanup": s.clean.is_some(),
                              "rewriteAvailable": false, "pasteAllowed": false}))?;
            Ok(s)
        }
        Err(e) => {
            emit(out, &error(format!("model failed to load: {e}")))?;
            Err(e)
        }
    };
    let mut bytes = Vec::new();
    loop {
        bytes.clear();
        if input.read_until(b'\n', &mut bytes)? == 0 {
            return Ok(());
        }
        // A bad byte can't end the loop; a host on Windows may send \r\n, and a PowerShell host a BOM.
        let line = String::from_utf8_lossy(&bytes);
        let line = line.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
        if line.is_empty() {
            continue;
        }
        let request: Map<String, Value> = match serde_json::from_str::<Value>(line) {
            Ok(Value::Object(m)) if m.get("cmd").is_some_and(Value::is_string) => m,
            _ => {
                emit(out, &error("expected a JSON object with a cmd"))?;
                continue;
            }
        };
        let cmd = request["cmd"].as_str().unwrap_or_default();
        let body = match cmd {
            "transcribe" => transcribe(&request, &mut speech),
            "status" => json!({"event": "status", "loaded": speech.is_ok(), "recording": false,
                               "rewriteAvailable": false, "pasteAllowed": false}),
            "warm" => {
                let ran = match &mut speech {
                    Ok(s) => (s.hear)(&vec![0.0; wav::RATE as usize]).is_ok(),
                    Err(_) => false,
                };
                json!({"event": "warmed", "ran": ran})
            }
            "start" | "stop" | "cancel" => error(format!(
                "{cmd}: serve on Windows doesn't record from the microphone yet; send transcribe with a WAV file")),
            "quit" => return Ok(()),
            _ => error(format!("unknown cmd {cmd}")),
        };
        let mut body = body;
        if let (Some(id), Value::Object(m)) = (request.get("id"), &mut body) {
            m.insert("id".into(), id.clone());
        }
        emit(out, &body)?;
    }
}

fn transcribe(request: &Map<String, Value>, speech: &mut Result<Speech, String>) -> Value {
    let Some(path) = request.get("path").and_then(Value::as_str) else {
        return error("transcribe needs a path");
    };
    let speech = match speech {
        Ok(s) => s,
        Err(e) => return error(format!("the speech model isn't loaded: {e}")),
    };
    let audio = match wav::read(Path::new(path)) {
        Ok(a) => a,
        Err(e) => return error(e),
    };
    let mode = request.get("mode").and_then(Value::as_str).filter(|m| MODES.contains(m)).unwrap_or("standard");
    let verbatim = request.get("verbatim").and_then(Value::as_bool).unwrap_or(false);
    let t = Instant::now();
    let raw = match (speech.hear)(&audio) {
        Ok(words) => words.trim().to_string(),
        Err(e) => return error(e),
    };
    let asr_ms = t.elapsed().as_millis() as u64;
    let text = match &speech.clean {
        Some(clean) if !verbatim && !raw.is_empty() => clean(&raw, mode),
        _ => raw.clone(),
    };
    let seconds = audio.len() as f64 / wav::RATE as f64;
    json!({
        "event": "result", "text": text, "raw": raw, "engine": speech.model, "mode": mode,
        "audioSeconds": (seconds * 100.0).round() / 100.0, "asrMs": asr_ms, "totalMs": t.elapsed().as_millis() as u64,
        "rewrite": "off", "rewriteMs": 0, "rewritten": false, "steps": [],
    })
}

/// `larynx serve [--model <dir> | --models-dir <dir>] [--provider cpu|directml]`: the model (downloaded first if it
/// isn't there yet, as on the Mac), on the CPU unless `--provider` says otherwise.
#[cfg(feature = "asr")]
pub fn run(args: &crate::Args) -> Result<(), String> {
    let start = load(args);
    let mut out = io::stdout().lock();
    serve(io::stdin().lock(), &mut out, start).map_err(|e| e.to_string())
}

#[cfg(feature = "asr")]
fn load(args: &crate::Args) -> Result<Speech<'static>, String> {
    let dir = crate::model_dir(args);
    if !crate::model_ready(&dir) {
        // stdout carries only the protocol: progress goes to stderr, like all of serve's logging.
        let last = std::cell::Cell::new(u64::MAX);
        crate::download_model(args, &|done, total| {
            let tenth = done * 10 / total.max(1);
            if tenth != last.replace(tenth) {
                eprintln!("larynx: downloading the speech model: {} of {} MB", done / 1_000_000, total / 1_000_000);
            }
        })?;
    }
    let (mut engine, load_ms) = crate::bench::load_engine(args, crate::bench::provider(args)?)?;
    eprintln!("larynx: model loaded in {load_ms:.0} ms on {}: {}", engine.provider, engine.describe);
    let cleanup = match text::find_library() {
        Some(p) => text::Cleanup::load(&p).map_err(|e| eprintln!("larynx: no cleanup, words go out as heard: {e}")).ok(),
        None => {
            eprintln!("larynx: {} not found next to larynx: words go out as heard", text::library_name());
            None
        }
    };
    let model = dir.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "parakeet".into());
    Ok(Speech {
        model,
        hear: Box::new(move |audio| engine.transcribe_all(audio).map(|(words, _)| words)),
        clean: cleanup.map(|c| {
            Box::new(move |raw: &str, mode: &str| {
                c.clean(raw, &text::Options { mode: mode.into(), style: "casual".into(), ..Default::default() }).text
            }) as Box<dyn Fn(&str, &str) -> String>
        }),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> String {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/fixtures/report.wav").to_string_lossy().into_owned()
    }

    /// A stand-in for the model: checks it was given the fixture's audio and says what the real model says for it
    /// (CI's "Transcribe the fixture" step), with an accent to check the encoding. The cleanup marks its mode.
    fn fake<'a>(calls: &'a std::cell::Cell<usize>) -> Speech<'a> {
        Speech {
            model: "parakeet-tdt-0.6b-v3-onnx".into(),
            hear: Box::new(move |audio| {
                calls.set(calls.get() + 1);
                if audio.len() == wav::RATE as usize {
                    return Ok(String::new()); // warm
                }
                let seconds = audio.len() as f64 / wav::RATE as f64;
                assert!((seconds - 1.76).abs() < 0.01, "{seconds}");
                Ok(" Please send the café report tomorrow. ".into())
            }),
            clean: Some(Box::new(|raw, mode| format!("{raw} [{mode}]"))),
        }
    }

    /// Runs serve on `input` as stdin; returns the raw bytes it wrote and the lines parsed.
    fn run(input: &str, start: Result<Speech, String>) -> (Vec<u8>, Vec<Value>) {
        let mut out = Vec::new();
        serve(io::Cursor::new(input.as_bytes().to_vec()), &mut out, start).unwrap();
        let lines = out.split(|b| *b == b'\n').filter(|l| !l.is_empty()).map(|l| serde_json::from_slice(l).unwrap()).collect();
        (out, lines)
    }

    fn line(v: Value) -> String {
        format!("{v}\r\n") // Python's text mode on Windows sends \r\n
    }

    /// What Wilco's hear.py does: a WAV over stdin by path, mode "ai", a number id; it takes the first line with that
    /// id and reads its text. Every request gets exactly one line with its id, of the same JSON type.
    #[test]
    fn a_wav_over_stdin_gets_one_line_with_its_id_and_text() {
        let calls = std::cell::Cell::new(0);
        let input = [
            line(json!({"cmd": "transcribe", "path": fixture(), "mode": "ai", "id": 1})),
            line(json!({"cmd": "transcribe", "path": fixture(), "mode": "standard", "id": "two", "verbatim": true})),
            line(json!({"cmd": "transcribe", "path": fixture(), "mode": "shouting", "id": 3})),
            "\r\n".into(),
            "this is not json\r\n".into(),
            line(json!({"cmd": "transcribe", "path": "C:\\no\\such\\piece.wav", "id": 4})),
            line(json!({"cmd": "transcribe", "id": 5})),
            line(json!({"cmd": "start", "id": 6})),
            line(json!({"cmd": "dance", "id": 7})),
            line(json!({"cmd": "status", "id": 8})),
            line(json!({"cmd": "warm", "id": 9})),
            line(json!({"cmd": "quit"})),
            line(json!({"cmd": "transcribe", "path": fixture(), "id": 10})), // after quit: never read
        ]
        .concat();
        let (bytes, lines) = run(&input, Ok(fake(&calls)));

        assert!(bytes.is_ascii(), "{}", String::from_utf8_lossy(&bytes));
        assert!(!bytes.starts_with(&[0xEF, 0xBB, 0xBF]));
        assert!(bytes.ends_with(b"\n") && !bytes.contains(&b'\r'));
        assert!(String::from_utf8_lossy(&bytes).contains("caf\\u00e9"));

        assert_eq!(lines[0]["event"], "ready");
        assert_eq!(lines[0]["model"], "parakeet-tdt-0.6b-v3-onnx");
        assert_eq!(lines[0]["cleanup"], true);
        assert_eq!(lines.len(), 1 + 9 + 1, "{lines:#?}"); // ready, ids 1-9, the bad line

        let with_id = |id: Value| -> &Value {
            let hits: Vec<&Value> = lines.iter().filter(|l| l.get("id") == Some(&id)).collect();
            assert_eq!(hits.len(), 1, "id {id}: {hits:?}");
            hits[0]
        };
        let one = with_id(json!(1));
        assert_eq!(one["event"], "result");
        assert_eq!(one["text"], "Please send the café report tomorrow. [ai]");
        assert_eq!(one["raw"], "Please send the café report tomorrow.");
        assert_eq!(one["mode"], "ai");
        assert_eq!(one["engine"], "parakeet-tdt-0.6b-v3-onnx");
        assert_eq!(one["audioSeconds"], 1.76);
        assert!(one["asrMs"].is_u64() && one["totalMs"].is_u64());
        assert_eq!((one["rewrite"].as_str(), one["rewritten"].as_bool()), (Some("off"), Some(false)));

        let two = with_id(json!("two"));
        assert_eq!(two["text"], two["raw"], "verbatim skips the cleanup");
        assert_eq!(with_id(json!(3))["mode"], "standard");
        assert_eq!(with_id(json!(4))["event"], "error");
        assert!(with_id(json!(4))["message"].as_str().unwrap().contains("piece.wav"));
        assert_eq!(with_id(json!(5))["message"], "transcribe needs a path");
        assert_eq!(with_id(json!(6))["event"], "error");
        assert_eq!(with_id(json!(7))["message"], "unknown cmd dance");
        assert_eq!(with_id(json!(8))["event"], "status");
        assert_eq!(with_id(json!(8))["loaded"], true);
        assert_eq!(with_id(json!(9))["ran"], true);
        let bad: Vec<&Value> = lines.iter().filter(|l| l.get("id").is_none() && l["event"] == "error").collect();
        assert_eq!(bad.len(), 1);
        assert_eq!(bad[0]["message"], "expected a JSON object with a cmd");
        assert_eq!(calls.get(), 4, "three transcriptions and the warm-up; nothing after quit");
    }

    /// No cleanup library: the words go out as the model heard them.
    #[test]
    fn without_the_cleanup_the_words_go_out_as_heard() {
        let calls = std::cell::Cell::new(0);
        let mut speech = fake(&calls);
        speech.clean = None;
        let (_, lines) = run(&line(json!({"cmd": "transcribe", "path": fixture(), "mode": "ai", "id": 1})), Ok(speech));
        assert_eq!(lines[0]["cleanup"], false);
        assert_eq!(lines[1]["text"], "Please send the café report tomorrow.");
        assert_eq!(lines[1]["text"], lines[1]["raw"]);
    }

    /// The model can't be had: an error comes first instead of ready (what hear.py waits for), and each request
    /// still gets its one line, an error with its id, until stdin ends.
    #[test]
    fn a_model_that_fails_to_load_says_so_and_still_answers() {
        let input = [
            line(json!({"cmd": "transcribe", "path": fixture(), "mode": "ai", "id": 1})),
            line(json!({"cmd": "status", "id": 2})),
        ]
        .concat();
        let (_, lines) = run(&input, Err("download of encoder-model.int8.onnx failed".into()));
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0]["event"], "error");
        assert!(lines[0]["message"].as_str().unwrap().contains("model failed to load"));
        assert_eq!(lines[0]["error"], lines[0]["message"]);
        assert_eq!((lines[1]["id"].clone(), lines[1]["event"].clone()), (json!(1), json!("error")));
        assert_eq!((lines[2]["id"].clone(), lines[2]["loaded"].clone()), (json!(2), json!(false)));
    }
}
