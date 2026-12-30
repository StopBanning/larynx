//! The app: a tray icon, the talk key, and a small state machine.
//!
//!   idle --key down--> listening (pill shows the waveform and the words as they come)
//!   listening --key up--> finishing (on a worker thread: last piece of speech, cleanup, paste, check)
//!   listening --another key / a tap--> cancelled
//!
//! A new dictation can start while the last one is still finishing.
//!
//! The UI thread only ever does quick things (ticks every 33 ms, repaints), so the pill keeps moving while the
//! worker waits on the model or the target app.

use super::audio::Recorder;
use super::focus::{self, Target, Uia};
use super::hotkey::{self, KeyEvent};
use super::insert::{self, Delivery};
use super::meeting::{self as meet, Panel, Recording, Show};
use super::pill::{Mode, Pill};
use super::tray::{self, Tray};
use super::welcome::{self, State as Welcome};
use crate::asr::{default_threads, Parakeet, Provider};
use crate::engine::{Dictation, Engine};
use crate::stream::Config;
use crate::text::{self, Cleanup, Options};
use crate::{data_dir, model_dir, wav, Args};
use std::cell::RefCell;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use windows::core::w;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::*;

const WAKE: u32 = WM_APP + 1;
const FINISHED: u32 = WM_APP + 2;
const READY: u32 = WM_APP + 4;
const MEETING_DONE: u32 = WM_APP + 10;
/// The model download moved on: WPARAM is the bytes so far, LPARAM the bytes in all.
const PROGRESS: u32 = WM_APP + 12;
/// The model is downloaded and now loading.
const LOADING: u32 = WM_APP + 13;
/// Show the welcome window (posted by a second start of Larynx, which then quits).
pub const SHOW_WELCOME: u32 = WM_APP + 14;
const WM_APP_REPORTED: u32 = WM_APP + 11;
const TICK: usize = 1;
const HIDE: usize = 2;
const MEETING_TICK: usize = 3;

/// JSON-lines log: timings always; the dictated words only with --log (tests), never by default.
struct Log {
    file: Option<std::fs::File>,
    words: bool,
}

impl Log {
    fn write(&mut self, v: serde_json::Value) {
        let mut v = v;
        if let Some(o) = v.as_object_mut() {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0);
            o.insert("t".into(), serde_json::json!(now));
            if !self.words {
                for k in ["raw", "text"] {
                    if o.contains_key(k) {
                        o.insert(k.into(), serde_json::json!("(not logged)"));
                    }
                }
            }
        }
        if let Some(f) = &mut self.file {
            let _ = writeln!(f, "{v}");
            let _ = f.flush();
        }
    }
}

/// Held from key-down until a dictation's words are out of the speech engine. A meeting being transcribed waits for it
/// between two pieces, so a dictation isn't held up for the length of the meeting.
struct Dictating(Arc<AtomicUsize>);

impl Dictating {
    fn new(count: &Arc<AtomicUsize>) -> Self {
        count.fetch_add(1, Ordering::SeqCst);
        Dictating(count.clone())
    }
}

impl Drop for Dictating {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

struct Listening {
    dictation: Dictation,
    busy: Dictating,
    started: Instant,
    target: Option<Target>,
    mode: &'static str,
}

enum Phase {
    Idle,
    Listening(Box<Listening>),
}

struct Finished {
    raw: String,
    text: String,
    asr_ms: f64,
    clean_ms: f64,
    paste_sent_ms: f64,
    confirmed_ms: Option<f64>,
    delivery: Delivery,
    tail_seconds: f32,
    segments: usize,
    previews: usize,
    seconds: f32,
    error: Option<String>,
}

struct FinishJob {
    dictation: Dictation,
    busy: Dictating,
    key_up: Instant,
    target: Option<Target>,
    mode: &'static str,
    seconds: f32,
}

struct App {
    hwnd: HWND,
    pill: Pill,
    tray: Tray,
    keys: Receiver<KeyEvent>,
    recorder: Recorder,
    engine: Option<Arc<Mutex<Engine>>>,
    finisher: Option<Sender<FinishJob>>,
    finished: Receiver<Finished>,
    finished_tx: Sender<Finished>,
    ready: Receiver<Loaded>,
    phase: Phase,
    /// Dictations let go of whose words haven't been delivered yet.
    finishing: usize,
    dictating: Arc<AtomicUsize>,
    log: Log,
    log_path: PathBuf,
    key_name: &'static str,
    talk_key: u32,
    provider: String,
    last_text: String,
    last_latency: Option<f64>,
    status: String,
    taskbar_created: u32,
    panel: Option<Panel>,
    meeting: Option<Recording>,
    /// The recording panel's last note about the audio, so a change is logged once.
    meeting_note: Option<String>,
    meeting_busy: bool,
    call_feed: Option<Arc<Vec<f32>>>,
    meeting_done: Receiver<meet::Outcome>,
    meeting_tx: Sender<meet::Outcome>,
    /// What the welcome window shows when it is opened: the download, loading, ready or what went wrong.
    welcome: Welcome,
}

thread_local! {
    static APP: RefCell<Option<App>> = const { RefCell::new(None) };
}

fn with_app(f: impl FnOnce(&mut App)) {
    APP.with(|a| {
        if let Ok(mut a) = a.try_borrow_mut() {
            if let Some(app) = a.as_mut() {
                f(app);
            }
        }
    });
}

/// Asks the app something. For what must not run while the app is borrowed: anything with a message loop of its own.
fn ask_app<T>(f: impl FnOnce(&mut App) -> T) -> Option<T> {
    APP.with(|a| a.try_borrow_mut().ok().and_then(|mut a| a.as_mut().map(f)))
}

fn is_taskbar_created(msg: u32) -> bool {
    let mut hit = false;
    APP.with(|a| {
        if let Ok(a) = a.try_borrow() {
            hit = a.as_ref().is_some_and(|x| x.taskbar_created == msg);
        }
    });
    hit
}

unsafe extern "system" fn proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WAKE => with_app(|a| a.on_keys()),
        PROGRESS => with_app(|a| a.on_progress(wparam.0 as u64, lparam.0 as u64)),
        LOADING => with_app(|a| {
            a.welcome = Welcome::Loading;
            welcome::set(Welcome::Loading);
            a.tray.set("Larynx: loading the speech model", false);
        }),
        SHOW_WELCOME => with_app(|a| a.show_welcome()),
        FINISHED => with_app(|a| a.on_finished()),
        READY => with_app(|a| {
            while let Ok(result) = a.ready.try_recv() {
                a.on_ready(result);
            }
        }),
        MEETING_DONE => with_app(|a| a.on_meeting_done()),
        WM_APP_REPORTED => with_app(|a| a.log.write(serde_json::json!({"event": "report_saved", "ok": wparam.0 == 1}))),
        WM_TIMER if wparam.0 == MEETING_TICK => with_app(|a| a.on_meeting_tick()),
        WM_TIMER if wparam.0 == TICK => with_app(|a| a.on_tick()),
        WM_TIMER if wparam.0 == HIDE => with_app(|a| {
            unsafe {
                let _ = KillTimer(Some(a.hwnd), HIDE);
            }
            if matches!(a.phase, Phase::Idle) && a.finishing == 0 {
                a.pill.hide();
            }
        }),
        tray::CALLBACK => {
            let event = (lparam.0 & 0xFFFF) as u32;
            if event == WM_RBUTTONUP {
                // The menu runs a message loop until it closes, and the messages that arrive meanwhile (a dictation
                // finished, the model ready, the talk key) come back here: with the app borrowed they were dropped.
                if let Some((hwnd, lines, meeting, key)) = ask_app(|a| a.menu()) {
                    tray::menu(hwnd, &lines, &meeting, key);
                }
            } else if event == WM_LBUTTONUP {
                with_app(|a| a.show_welcome());
            }
        }
        WM_COMMAND => match wparam.0 & 0xFFFF {
            tray::ID_QUIT => unsafe { PostQuitMessage(0) },
            tray::ID_WELCOME => with_app(|a| a.show_welcome()),
            id if (tray::ID_KEY..tray::ID_KEY + hotkey::CHOICES.len()).contains(&id) => {
                with_app(|a| a.choose_key(hotkey::CHOICES[id - tray::ID_KEY]))
            }
            tray::ID_COPY_LAST => with_app(|a| {
                if !a.last_text.is_empty() {
                    insert::copy_only(&a.last_text);
                }
            }),
            tray::ID_MEETING | meet::ID_PANEL_STOP => with_app(|a| a.meeting_button()),
            meet::ID_PANEL_MUTE => with_app(|a| a.toggle_mute()),
            tray::ID_MEETING_RETRY => with_app(|a| a.retry_notes()),
            tray::ID_CLAUDE_KEY => meet::ask_for_key(meet::KeyFor::Claude),
            tray::ID_GEMINI_KEY => meet::ask_for_key(meet::KeyFor::Gemini),
            tray::ID_CLAUDE_CODE => {
                // The tick is read from the file each time the menu opens, so a failed write simply shows unticked.
                let choice = crate::meeting::claude_code_choice_file();
                let _ = crate::meeting::set_picked(&choice, !crate::meeting::picked(&choice));
            }
            tray::ID_STARTUP => {
                // The menu's tick is read from the registry each time it opens, so a failed write simply shows unticked.
                let _ = super::startup::set(!super::startup::is_on());
            }
            tray::ID_MEETINGS => {
                let dir = crate::meeting::folder();
                let _ = std::fs::create_dir_all(&dir);
                let _ = crate::meeting::write_index(&dir);
                meet::open(&dir.join("index.html"));
            }
            tray::ID_REPORT => with_app(|a| a.send_report()),
            tray::ID_OPEN_LOGS => {
                let dir: Vec<u16> = data_dir().to_string_lossy().encode_utf16().chain(std::iter::once(0)).collect();
                unsafe {
                    ShellExecuteW(None, w!("open"), windows::core::PCWSTR(dir.as_ptr()), None, None, SW_SHOWNORMAL);
                }
            }
            _ => {}
        },
        m if m >= 0xC000 && is_taskbar_created(m) => with_app(|a| a.tray.readd()),
        _ => return unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
    LRESULT(0)
}

impl App {
    fn status_lines(&self) -> Vec<String> {
        let mut v = vec![format!("Hold {} to talk", self.key_name), self.status.clone()];
        if let Some(ms) = self.last_latency {
            v.push(format!("Last dictation: {:.2} s after you let go", ms / 1000.0));
        }
        v
    }

    /// A new talk key from the tray: used at once, remembered for next time, and shown everywhere it is named.
    fn choose_key(&mut self, vk: u32) {
        hotkey::set_key(vk);
        hotkey::save(vk);
        self.talk_key = vk;
        self.key_name = hotkey::key_name(vk);
        self.log.write(serde_json::json!({"event": "talk_key", "key": hotkey::key_id(vk)}));
        if self.engine.is_some() {
            self.tray.set(&format!("Larynx: hold {} to talk", self.key_name), true);
        }
        welcome::set_key(self.key_name);
    }

    fn show_welcome(&mut self) {
        welcome::open(self.key_name, self.welcome.clone());
    }

    fn on_progress(&mut self, done: u64, total: u64) {
        self.welcome = Welcome::Downloading { done, total };
        welcome::set(self.welcome.clone());
        let pct = if total > 0 { done * 100 / total } else { 0 };
        self.status = format!("Downloading the speech model ({pct}%)");
        self.tray.set(&format!("Larynx: downloading the speech model, {pct}%"), false);
    }

    fn menu(&self) -> (HWND, Vec<String>, tray::MeetingMenu, u32) {
        let meeting = tray::MeetingMenu {
            recording: self.meeting.is_some(),
            busy: self.meeting_busy,
            can_retry: meet::latest_without_notes().is_some(),
        };
        (self.hwnd, self.status_lines(), meeting, self.talk_key)
    }

    fn show(&mut self, show: Show) {
        if let Some(p) = &mut self.panel {
            p.show = show;
            p.render();
        }
    }

    /// The tray item and the panel's button: start, stop, or (on a problem) dismiss.
    fn meeting_button(&mut self) {
        let showing = self.panel.as_ref().map(|p| p.show.clone()).unwrap_or(Show::Hidden);
        match showing {
            Show::Problem(_) if self.meeting.is_none() => self.show(Show::Hidden),
            _ if self.meeting.is_some() => self.stop_meeting(),
            _ if self.meeting_busy => {
                self.log.write(serde_json::json!({"event": "meeting_start_ignored", "why": "the last meeting is still being finished"}));
            }
            _ => self.start_meeting(),
        }
    }

    fn start_meeting(&mut self) {
        if !matches!(self.phase, Phase::Idle) || self.finishing > 0 {
            self.log.write(serde_json::json!({"event": "meeting_start_ignored", "why": "a dictation is in progress"}));
            return;
        }
        if self.engine.is_none() {
            self.show(Show::Problem("Larynx is still getting ready. Try again in a minute.".into()));
            return;
        }
        let you = self.recorder.begin();
        match Recording::start(you, self.call_feed.clone()) {
            Ok(rec) => {
                self.log.write(serde_json::json!({"event": "meeting_start", "id": rec.info.id}));
                self.show(Show::Recording { since: rec.began, note: None, muted: false });
                self.meeting = Some(rec);
                self.tray.set("Larynx: recording a meeting", true);
                unsafe {
                    SetTimer(Some(self.hwnd), MEETING_TICK, 1000, None);
                }
            }
            Err(e) => {
                self.recorder.end();
                self.log.write(serde_json::json!({"event": "meeting_start_failed", "error": e}));
                self.show(Show::Problem(format!("The meeting couldn't start recording ({e}).")));
            }
        }
    }

    fn on_meeting_tick(&mut self) {
        let Some(rec) = &self.meeting else {
            if let Some(p) = &mut self.panel {
                p.render();
            }
            return;
        };
        let mic_error = self.recorder.last_error.lock().unwrap().clone();
        let note = if let Some(e) = mic_error {
            Some(crate::meeting::mic_note(&e))
        } else if rec.call_problem.lock().unwrap().is_some() {
            Some("Only the microphone is being recorded: the computer's sound couldn't be captured.".to_string())
        } else {
            None
        };
        if note != self.meeting_note {
            self.log.write(serde_json::json!({"event": "meeting_audio", "problem": note,
                "mic_error": *self.recorder.last_error.lock().unwrap(), "call_error": *rec.call_problem.lock().unwrap()}));
            self.meeting_note = note.clone();
        }
        let (since, muted) = (rec.began, rec.muted.load(std::sync::atomic::Ordering::SeqCst));
        self.show(Show::Recording { since, note, muted });
    }

    /// "Send a report…": a text file for whoever helps with Larynx (win/report.rs).
    fn send_report(&mut self) {
        let app = format!(
            "Larynx {} for Windows\nStatus: {}\nTalk key: {}\nSpeech on: {}\nClaude Code: {}\nClaude key saved: {}\nGemini key saved: {}",
            env!("CARGO_PKG_VERSION"),
            self.status,
            self.key_name,
            self.provider,
            if crate::meeting::claude_code_path().is_some() { "installed" } else { "not found" },
            if crate::credential::claude_key().is_some() { "yes" } else { "no" },
            if crate::credential::gemini_key().is_some() { "yes" } else { "no" },
        );
        self.log.write(serde_json::json!({"event": "report_requested"}));
        let hwnd = self.hwnd.0 as isize;
        super::report::send(app, self.log_path.clone(), move |r| {
            let ok = r.is_ok();
            unsafe {
                let _ = PostMessageW(Some(HWND(hwnd as *mut _)), WM_APP_REPORTED, WPARAM(ok as usize), LPARAM(0));
            }
        });
    }

    /// "Mute me" / "Unmute" on the recording panel.
    fn toggle_mute(&mut self) {
        let Some(rec) = &self.meeting else { return };
        let now = !rec.muted.load(std::sync::atomic::Ordering::SeqCst);
        rec.muted.store(now, std::sync::atomic::Ordering::SeqCst);
        self.log.write(serde_json::json!({"event": "meeting_mute", "muted": now}));
        self.on_meeting_tick();
    }

    fn stop_meeting(&mut self) {
        let Some(rec) = self.meeting.take() else { return };
        self.recorder.end();
        let minutes = rec.began.elapsed().as_secs() / 60;
        let info = rec.stop();
        self.log.write(serde_json::json!({"event": "meeting_stop", "id": info.id, "minutes": minutes}));
        let wait = match minutes {
            0..=10 => "This takes under a minute.",
            11..=40 => "This takes a minute or two.",
            _ => "This takes a few minutes for a long meeting.",
        };
        self.show(Show::Working(format!("{wait} The notes will open by themselves.")));
        self.tray.set(&format!("Larynx: hold {} to talk", self.key_name), true);
        self.finish_in_background(info);
    }

    fn finish_in_background(&mut self, info: meet::Started) {
        let Some(engine) = self.engine.clone() else { return };
        self.meeting_busy = true;
        let (tx, hwnd_raw, dictating) = (self.meeting_tx.clone(), self.hwnd.0 as isize, self.dictating.clone());
        std::thread::Builder::new()
            .name("larynx-meeting-finish".into())
            .spawn(move || {
                let outcome = meet::finish(&info, &engine, &dictating, &crate::meeting_email());
                let _ = tx.send(outcome);
                unsafe {
                    let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), MEETING_DONE, WPARAM(0), LPARAM(0));
                }
            })
            .ok();
    }

    fn retry_notes(&mut self) {
        let Some(mut m) = meet::latest_without_notes() else { return };
        self.meeting_busy = true;
        self.show(Show::Working("Trying the summary again.".into()));
        let (tx, hwnd_raw) = (self.meeting_tx.clone(), self.hwnd.0 as isize);
        std::thread::spawn(move || {
            // Claude Code on the person's plan first, the key as the backup: the same order as after Stop.
            let outcome = match crate::meeting::write_notes_any(&m, crate::meeting::claude_code_for_notes().as_deref(), crate::credential::claude_key().as_deref(), crate::credential::gemini_key().as_deref(), &crate::meeting::curl_post, &crate::meeting::sleep_seconds) {
                Ok(n) => {
                    m.notes = Some(n);
                    meet::Outcome { page: crate::meeting::save(&m, &crate::meeting_email()).ok(), problem: None }
                }
                Err(e) => meet::Outcome { page: None, problem: Some(format!("The summary couldn't be written. {e}")) },
            };
            let _ = tx.send(outcome);
            unsafe {
                let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), MEETING_DONE, WPARAM(0), LPARAM(0));
            }
        });
    }

    fn on_meeting_done(&mut self) {
        while let Ok(out) = self.meeting_done.try_recv() {
            self.meeting_busy = false;
            unsafe {
                let _ = KillTimer(Some(self.hwnd), MEETING_TICK);
            }
            self.log.write(serde_json::json!({"event": "meeting_done", "saved": out.page.is_some(), "problem": out.problem}));
            if let Some(page) = &out.page {
                meet::open(page);
            }
            self.show(match out.problem {
                Some(p) => Show::Problem(p),
                None => Show::Hidden,
            });
        }
    }

    fn on_keys(&mut self) {
        while let Ok(k) = self.keys.try_recv() {
            match k {
                KeyEvent::Down(at) => self.start(at),
                KeyEvent::Up(at) => self.stop(at),
                KeyEvent::Cancel => self.cancel("another key was pressed"),
            }
        }
    }

    fn start(&mut self, at: Instant) {
        if !matches!(self.phase, Phase::Idle) || self.meeting.is_some() {
            return; // the microphone belongs to the meeting while one is recording
        }
        if self.engine.is_none() {
            let status = self.status.clone();
            self.pill.update(|s| s.mode = Mode::Problem(status));
            self.pill.show_at(None, None);
            self.schedule_hide(2500);
            return;
        }
        // The engine may be busy with the last dictation or a piece of a meeting. The recording starts regardless, and
        // the words catch up (Dictation takes the engine only when it needs it).
        let busy = Dictating::new(&self.dictating);
        let target = focus::current();
        let exe = target.and_then(|t| focus::exe_path(t.pid)).unwrap_or_default();
        let mode = text::mode_for_exe(&exe);
        let app_name = std::path::Path::new(&exe).file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
        let buffer = self.recorder.begin();
        let dictation = Dictation::new(buffer, Config::default());
        self.log.write(serde_json::json!({"event": "key_down", "app": app_name, "mode": mode, "since_key_ms": at.elapsed().as_secs_f64() * 1000.0}));
        // Above the caret when the app reports one, else above the focused field, else above the taskbar.
        let anchor = target.and_then(|t| t.caret).or_else(|| Uia::new().and_then(|u| u.focused().bounds));
        self.pill.update(|s| {
            s.mode = Mode::Listening;
            s.words.clear();
            s.app = app_name.clone();
            s.levels.iter_mut().for_each(|l| *l = 0.0);
        });
        self.pill.show_at(anchor, target.map(|t| t.window));
        unsafe {
            let _ = KillTimer(Some(self.hwnd), HIDE);
            SetTimer(Some(self.hwnd), TICK, 33, None);
        }
        self.phase = Phase::Listening(Box::new(Listening { dictation, busy, started: at, target, mode }));
    }

    fn on_tick(&mut self) {
        let level = self.recorder.level();
        match &mut self.phase {
            Phase::Listening(l) => {
                // Never wait for the engine on this thread: if it's busy (a meeting being transcribed, the last
                // dictation finishing), the live words wait for the next tick.
                let words = match &self.engine {
                    Some(e) => match e.try_lock() {
                        Ok(mut e) => Some(l.dictation.tick(&mut e)),
                        Err(std::sync::TryLockError::Poisoned(e)) => Some(l.dictation.tick(&mut e.into_inner())),
                        Err(std::sync::TryLockError::WouldBlock) => None,
                    },
                    None => Some(String::new()),
                };
                self.pill.update(|s| {
                    s.levels.remove(0);
                    s.levels.push(level);
                    if let Some(words) = words {
                        s.words = words;
                    }
                });
            }
            Phase::Idle if self.finishing > 0 => self.pill.repaint(),
            Phase::Idle => unsafe {
                let _ = KillTimer(Some(self.hwnd), TICK);
            },
        }
    }

    fn stop(&mut self, at: Instant) {
        let Phase::Listening(l) = std::mem::replace(&mut self.phase, Phase::Idle) else { return };
        let l = *l;
        self.recorder.end();
        let held = at.duration_since(l.started);
        if held < Duration::from_millis(250) {
            // A tap, not a dictation.
            l.dictation.cancel();
            self.pill.hide();
            self.log.write(serde_json::json!({"event": "tap"}));
            return;
        }
        self.log.write(serde_json::json!({"event": "key_up", "held_s": held.as_secs_f64()}));
        self.pill.update(|s| s.mode = Mode::Thinking);
        if let Some(tx) = &self.finisher {
            self.finishing += 1;
            let _ = tx.send(FinishJob { dictation: l.dictation, busy: l.busy, key_up: at, target: l.target, mode: l.mode, seconds: held.as_secs_f32() });
        }
    }

    fn cancel(&mut self, why: &str) {
        if let Phase::Listening(l) = std::mem::replace(&mut self.phase, Phase::Idle) {
            self.recorder.end();
            l.dictation.cancel();
            self.pill.hide();
            self.log.write(serde_json::json!({"event": "cancel", "why": why}));
        }
    }

    fn schedule_hide(&self, ms: u32) {
        unsafe {
            SetTimer(Some(self.hwnd), HIDE, ms, None);
        }
    }

    fn on_finished(&mut self) {
        while let Ok(f) = self.finished.try_recv() {
            self.finishing = self.finishing.saturating_sub(1);
            let total = f.asr_ms + f.clean_ms + f.paste_sent_ms;
            self.log.write(serde_json::json!({
                "event": "dictation", "raw": f.raw, "text": f.text, "delivery": f.delivery, "error": f.error,
                "seconds": f.seconds, "asr_after_key_up_ms": f.asr_ms, "clean_ms": f.clean_ms,
                "key_up_to_paste_ms": total, "key_up_to_confirmed_ms": f.confirmed_ms.map(|c| f.asr_ms + f.clean_ms + c),
                "tail_seconds": f.tail_seconds, "segments": f.segments, "previews": f.previews, "provider": self.provider,
            }));
            if f.error.is_none() && !f.text.is_empty() {
                self.last_text = f.text.clone();
                self.last_latency = Some(total);
            }
            let (mode, hold) = match (&f.error, &f.delivery) {
                (Some(e), _) => (Mode::Problem(e.clone()), 2500),
                // Nothing heard because the microphone couldn't be opened: say why, and for longer.
                (None, _) if f.text.is_empty() => match self.recorder.last_error.lock().unwrap().clone() {
                    Some(e) => (Mode::Problem(crate::meeting::mic_note(&e)), 6000),
                    None => (Mode::Problem("Didn't hear anything".into()), 1500),
                },
                (None, Delivery::Inserted | Delivery::InsertedBy(_)) => (Mode::Done(f.text.clone()), 700),
                (None, Delivery::PastedAndCopied(_)) => (Mode::Done(format!("{}  (also on the clipboard)", f.text)), 1500),
                (None, Delivery::Copied(why)) => (Mode::Problem(format!("Copied, press Ctrl+V ({why})")), 3000),
            };
            // The pill belongs to whichever dictation is newest: one being spoken, or one still finishing.
            if matches!(self.phase, Phase::Idle) && self.finishing == 0 {
                self.pill.update(|s| s.mode = mode);
                self.schedule_hide(hold);
            }
        }
    }

    fn on_ready(&mut self, result: Result<(Engine, Option<Cleanup>, Vec<serde_json::Value>, f64), String>) {
        match result {
            Ok((engine, cleanup, notes, load_ms)) => {
                for n in notes {
                    self.log.write(n);
                }
                self.provider = engine.provider.to_string();
                self.status = format!(
                    "Speech: Parakeet v3 on {}{}",
                    if engine.provider == "directml" { "the GPU (DirectML)" } else { "the CPU" },
                    if cleanup.is_some() { "" } else { " (cleanup library missing)" }
                );
                self.log.write(serde_json::json!({"event": "ready", "provider": engine.provider, "load_ms": load_ms, "cleanup": cleanup.is_some(), "model": engine.describe}));
                let engine = Arc::new(Mutex::new(engine));
                self.finisher = Some(start_finisher(engine.clone(), cleanup, self.finished_tx.clone(), self.hwnd));
                self.engine = Some(engine);
                self.tray.set(&format!("Larynx: hold {} to talk", self.key_name), true);
                self.welcome = Welcome::Ready;
                welcome::set(Welcome::Ready);
                // A meeting that was recording when the app closed or crashed: finish it now.
                if let Some(info) = meet::interrupted().into_iter().next() {
                    self.show(Show::Working("Finishing a meeting that was interrupted.".into()));
                    self.finish_in_background(info);
                }
            }
            Err(e) => {
                self.status = format!("Speech model unavailable: {e}");
                self.log.write(serde_json::json!({"event": "error", "error": e}));
                self.tray.set(&format!("Larynx: {}", self.status), false);
                // A problem must be seen, not only sit in the tray's tooltip.
                self.welcome = Welcome::Failed(friendly_error(&e));
                welcome::open(self.key_name, self.welcome.clone());
            }
        }
    }
}

/// The worker that finishes dictations: last piece of speech, cleanup, paste, check. Owns UI Automation and the
/// cleanup library, so neither is set up per dictation.
fn start_finisher(engine: Arc<Mutex<Engine>>, cleanup: Option<Cleanup>, out: Sender<Finished>, hwnd: HWND) -> Sender<FinishJob> {
    let (tx, rx) = channel::<FinishJob>();
    let hwnd_raw = hwnd.0 as isize;
    std::thread::Builder::new()
        .name("larynx-finish".into())
        .spawn(move || {
            let uia = Uia::new();
            for job in rx {
                let outcome = job.dictation.finish(&mut engine.lock().unwrap());
                drop(job.busy);
                let asr_ms = job.key_up.elapsed().as_secs_f64() * 1000.0;
                let mut f = Finished {
                    raw: String::new(),
                    text: String::new(),
                    asr_ms,
                    clean_ms: 0.0,
                    paste_sent_ms: 0.0,
                    confirmed_ms: None,
                    delivery: Delivery::Copied("nothing to insert".into()),
                    tail_seconds: 0.0,
                    segments: 0,
                    previews: 0,
                    seconds: job.seconds,
                    error: None,
                };
                match outcome {
                    Err(e) => f.error = Some(format!("Speech failed: {e}")),
                    Ok(o) => {
                        f.raw = o.text.clone();
                        f.tail_seconds = o.tail_seconds;
                        f.segments = o.segments;
                        f.previews = o.previews;
                        let t = Instant::now();
                        f.text = match &cleanup {
                            Some(c) if !o.text.is_empty() => {
                                c.clean(&o.text, &Options { mode: job.mode.into(), style: "casual".into(), ..Default::default() }).text
                            }
                            _ => o.text.clone(),
                        };
                        f.clean_ms = t.elapsed().as_secs_f64() * 1000.0;
                        if !f.text.is_empty() {
                            let r = insert::deliver(&f.text, job.target, &uia);
                            f.paste_sent_ms = r.paste_sent_ms;
                            f.confirmed_ms = r.confirmed_ms;
                            f.delivery = r.delivery;
                        }
                    }
                }
                if out.send(f).is_err() {
                    break;
                }
                unsafe {
                    let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), FINISHED, WPARAM(0), LPARAM(0));
                }
            }
        })
        .expect("finisher thread");
    tx
}

/// Loads the model on the chosen provider. "auto" tries DirectML and the CPU on a few seconds of sound and keeps
/// the faster, remembering the choice in provider.txt.
/// A remembered choice that no longer loads goes back to "auto".
fn load_engine(args: &Args, notes: &mut Vec<serde_json::Value>) -> Result<Engine, String> {
    let dir = model_dir(args);
    let threads = args.flag("threads").and_then(|t| t.parse().ok()).unwrap_or_else(default_threads);
    let choice_file = data_dir().join("provider.txt");
    let wanted = args
        .flag("provider")
        .map(str::to_string)
        .or_else(|| std::fs::read_to_string(&choice_file).ok())
        .unwrap_or_else(|| "auto".into());
    let probe: Vec<f32> = (0..wav::RATE as usize * 4).map(|i| ((i as f32 * 0.031).sin() + (i as f32 * 0.0007).sin()) * 0.05).collect();
    let time = |m: Parakeet| -> (Engine, f64) {
        let mut e = Engine::start(m);
        let _ = e.transcribe_all(&probe); // warm-up
        let t = Instant::now();
        let _ = e.transcribe_all(&probe);
        (e, t.elapsed().as_secs_f64() * 1000.0)
    };
    if let Some(p) = Provider::parse(wanted.trim()) {
        let t = Instant::now();
        match Parakeet::load(&dir, p, !args.has("fp32"), threads) {
            Ok(m) => {
                // Nothing to compare it with, so one run to warm it up is enough.
                let mut e = Engine::start(m);
                let _ = e.transcribe_all(&probe);
                notes.push(serde_json::json!({"event": "provider", "provider": p.name(), "load_ms": t.elapsed().as_secs_f64() * 1000.0}));
                return Ok(e);
            }
            // --provider asked for this one: say why it failed.
            Err(e) if args.flag("provider").is_some() => return Err(e),
            // Remembered in provider.txt, and it no longer loads (a graphics driver update, an eGPU unplugged): try
            // them all again, as on the first start, and remember the one that works.
            Err(e) => notes.push(serde_json::json!({"event": "provider", "provider": p.name(), "error": e, "then": "auto"})),
        }
    }
    let mut best: Option<(Engine, f64)> = None;
    for p in [Provider::DirectML, Provider::Cpu] {
        match Parakeet::load(&dir, p, !args.has("fp32"), threads) {
            Ok(m) => {
                let (e, ms) = time(m);
                notes.push(serde_json::json!({"event": "provider", "provider": p.name(), "probe_4s_ms": ms}));
                if best.as_ref().is_none_or(|b| ms < b.1) {
                    best = Some((e, ms));
                }
            }
            Err(e) => notes.push(serde_json::json!({"event": "provider", "provider": p.name(), "error": e})),
        }
    }
    let (engine, _) = best.ok_or("the speech model could not be loaded")?;
    let _ = std::fs::create_dir_all(data_dir());
    let _ = std::fs::write(&choice_file, engine.provider);
    Ok(engine)
}

/// What to tell a person when the model can't be had, in words they can act on.
fn friendly_error(e: &str) -> String {
    if e.starts_with("download") || e.contains("curl") {
        format!("Larynx couldn't download its speech model. Check that this PC is connected to the internet, then start Larynx again; the download picks up where it stopped.\n\n({e})")
    } else {
        format!("The speech model couldn't be loaded.\n\n({e})")
    }
}

type Loaded = Result<(Engine, Option<Cleanup>, Vec<serde_json::Value>, f64), String>;

pub fn run(args: &Args) -> Result<(), String> {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        // One Larynx at a time.
        let _mutex = CreateMutexW(None, true, w!("Local\\LarynxDictation"));
        if windows::Win32::Foundation::GetLastError() == windows::Win32::Foundation::ERROR_ALREADY_EXISTS {
            // Started again while running (a second double-click): show the running one's welcome window, so the
            // click visibly does something, and quit.
            if let Ok(running) = FindWindowW(w!("LarynxApp"), None) {
                let _ = AllowSetForegroundWindow(ASFW_ANY);
                let _ = PostMessageW(Some(running), SHOW_WELCOME, WPARAM(0), LPARAM(0));
                return Ok(());
            }
            return Err("Larynx is already running".into());
        }
    }
    let _ = std::fs::create_dir_all(data_dir());
    let log_path: PathBuf = args.flag("log").map(PathBuf::from).unwrap_or_else(|| data_dir().join("larynx.log"));
    // A log past 5 MB keeps its newer half, so it never fills a disk.
    if let Some(t) = std::fs::read_to_string(&log_path).ok().and_then(|l| crate::report::trimmed(&l, 5_000_000)) {
        let _ = std::fs::write(&log_path, t);
    }
    let mut log = Log { file: std::fs::OpenOptions::new().create(true).append(true).open(&log_path).ok(), words: args.has("log") };
    // --key (tests, power users), else the key chosen in the tray last time, else Right Ctrl.
    let vk = args.flag("key").and_then(hotkey::parse_key).or_else(hotkey::saved).unwrap_or(0xA3);
    let feed = match args.flag("feed") {
        Some(p) => Some(wav::read(std::path::Path::new(p))?),
        None => None,
    };
    // Tests: the call's audio from a file, played in real time, instead of the speakers (CI machines have none).
    let call_feed = match args.flag("feed-call") {
        Some(p) => Some(Arc::new(wav::read(std::path::Path::new(p))?)),
        None => None,
    };

    let hwnd = unsafe {
        let instance = GetModuleHandleW(None).map_err(|e| e.to_string())?;
        let class = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(proc),
            hInstance: instance.into(),
            lpszClassName: w!("LarynxApp"),
            ..Default::default()
        };
        RegisterClassExW(&class);
        CreateWindowExW(WINDOW_EX_STYLE(0), w!("LarynxApp"), w!("Larynx"), WS_OVERLAPPED, 0, 0, 0, 0, None, None, Some(instance.into()), None)
            .map_err(|e| e.to_string())?
    };
    let taskbar_created = unsafe { RegisterWindowMessageW(w!("TaskbarCreated")) };
    let pill = Pill::create()?;
    let tray = Tray::add(hwnd, "Larynx: loading the speech model");

    let (key_tx, keys) = channel();
    let hwnd_raw = hwnd.0 as isize;
    hotkey::start(
        vk,
        key_tx,
        Box::new(move || unsafe {
            let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), WAKE, WPARAM(0), LPARAM(0));
        }),
    )?;

    let (finished_tx, finished) = channel();
    let (meeting_tx, meeting_done) = channel();
    let (ready_tx, ready_rx) = channel::<Loaded>();
    let panel = Panel::create(hwnd).ok();
    if let Some(p) = &panel {
        log.write(serde_json::json!({"event": "panel_look", "glass": p.look.glass, "rounded": p.look.rounded, "build": super::glass::build()}));
    }
    let app = App {
        hwnd,
        pill,
        tray,
        keys,
        recorder: Recorder::new(feed),
        call_feed,
        engine: None,
        finisher: None,
        finished,
        finished_tx,
        ready: ready_rx,
        phase: Phase::Idle,
        finishing: 0,
        dictating: Arc::new(AtomicUsize::new(0)),
        log,
        log_path: log_path.clone(),
        key_name: hotkey::key_name(vk),
        talk_key: vk,
        provider: String::new(),
        last_text: String::new(),
        last_latency: None,
        status: "Loading the speech model".into(),
        taskbar_created,
        panel,
        meeting: None,
        meeting_note: None,
        meeting_busy: false,
        meeting_done,
        meeting_tx,
        welcome: if crate::model_ready(&model_dir(args)) {
            Welcome::Loading
        } else {
            Welcome::Downloading { done: 0, total: crate::MODEL_SIZES_INT8.iter().sum() }
        },
    };
    // A person started Larynx: say so in a window. The tests (`--feed`) skip it unless they ask with `--welcome`.
    let show_welcome = !args.has("feed") || args.has("welcome");
    let first_state = app.welcome.clone();
    let key_for_welcome = app.key_name;
    APP.with(|a| *a.borrow_mut() = Some(app));
    if show_welcome {
        welcome::open(key_for_welcome, first_state);
    }

    // Load the model and the cleanup library off the UI thread; the tray says so meanwhile.
    {
        let flags = args.flags.clone();
        std::thread::spawn(move || {
            let args = Args { positional: vec![], flags };
            let t = Instant::now();
            let post = |msg: u32, w: usize, l: isize| unsafe {
                let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), msg, WPARAM(w), LPARAM(l));
            };
            if !crate::model_ready(&model_dir(&args)) {
                let last = std::cell::Cell::new((0u64, Instant::now()));
                let got = crate::download_model(&args, &|done, total| {
                    // About four updates a second is plenty for a progress bar.
                    let (prev, at) = last.get();
                    if done == total || (done != prev && at.elapsed() >= Duration::from_millis(200)) {
                        last.set((done, Instant::now()));
                        post(PROGRESS, done as usize, total as isize);
                    }
                });
                if let Err(e) = got {
                    let _ = ready_tx.send(Err(e));
                    post(READY, 0, 0);
                    return;
                }
                post(LOADING, 0, 0);
            }
            let mut notes = Vec::new();
            let result = load_engine(&args, &mut notes).map(|e| {
                let cleanup = text::find_library().and_then(|p| Cleanup::load(&p).ok());
                (e, cleanup, notes, t.elapsed().as_secs_f64() * 1000.0)
            });
            let _ = ready_tx.send(result);
            unsafe {
                let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), READY, WPARAM(0), LPARAM(0));
            }
        });
    }

    let mut msg = MSG::default();
    unsafe {
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    APP.with(|a| *a.borrow_mut() = None);
    Ok(())
}
