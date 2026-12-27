//! Core of the offline dictation app: load models, transcribe a file, and run a
//! live microphone session. The command line tool and the Flutter app both use
//! this library (the app through the C API in `ffi.rs`).

pub mod audio;
mod ffi;
#[cfg(target_os = "android")]
mod jni;

use std::path::{Path, PathBuf};
use tinyasr::{Event, Models, Options, Session, Transcription, Word};

/// Loaded models plus the language and beam width used for recognition.
///
/// The models live in a leaked box so that a `LiveSession` can hold a
/// `Session<'static>` that borrows them. `Drop` reclaims the box, so free the
/// engine only after every session it started is freed.
pub struct Engine {
    raw: *mut Models,
    models: &'static Models,
    lang: String,
    beam: usize,
}

impl Drop for Engine {
    fn drop(&mut self) {
        unsafe { drop(Box::from_raw(self.raw)) };
    }
}

/// A finished file transcription.
pub struct Transcript {
    pub text: String,
    pub pieces: Vec<Piece>,
    pub audio_secs: f32,
    pub took_secs: f32,
}

/// One piece of a transcript with its time range, in seconds.
pub struct Piece {
    pub start: f32,
    pub end: f32,
    pub text: String,
}

impl Engine {
    /// Load the language pack and the shared models from `dir`.
    pub fn load(dir: &Path, lang: &str, beam: usize, para: bool) -> Result<Engine, String> {
        let asr = dir.join(format!("{lang}.tzf"));
        if !asr.is_file() {
            if dir.join(format!("{lang}.tzf.gz")).is_file() {
                return Err(format!(
                    "{lang}.tzf is still compressed in {}. Extract it first.",
                    dir.display()
                ));
            }
            return Err(format!(
                "language model not found: {}. Download it in the app.",
                asr.display()
            ));
        }
        let vad = dir.join("silero_vad.onnx");
        if !vad.is_file() {
            return Err(format!(
                "silero_vad.onnx not found in {}. Download it in the app.",
                dir.display()
            ));
        }
        let mut models = Models::load_file(&asr, &vad).map_err(|e| format!("cannot load model: {e}"))?;
        let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
        models.set_threads(threads);
        if para {
            let p = dir.join("tinypar.tpar");
            if p.is_file() {
                if let Err(e) = models.set_para_file(Some(&p)) {
                    eprintln!("warning: paragraph model not loaded: {e}");
                }
            }
        }
        let raw = Box::into_raw(Box::new(models));
        // Safe: `raw` stays valid until `Engine::drop`, and sessions never
        // outlive the engine (the app frees sessions first).
        let models: &'static Models = unsafe { &*raw };
        Ok(Engine {
            raw,
            models,
            lang: lang.to_string(),
            beam,
        })
    }

    /// Languages in the loaded pack, e.g. `["fa"]`.
    pub fn languages(&self) -> Vec<String> {
        self.models.langs().into_iter().map(str::to_string).collect()
    }

    /// Transcribe a whole audio file. `ffmpeg` must be installed.
    pub fn transcribe_file(&self, path: &Path) -> Result<Transcript, String> {
        let pcm = audio::decode_file(path)?;
        let audio_secs = pcm.len() as f32 / audio::SAMPLE_RATE as f32;
        let mut t = Transcription::new(&self.models, &self.lang, self.beam)
            .map_err(|e| format!("cannot start transcription: {e}"))?;
        let mut all: Vec<Word> = Vec::new();
        let mut pieces: Vec<Piece> = Vec::new();
        let started = std::time::Instant::now();
        let step = audio::SAMPLE_RATE as usize * 5;
        let mut collect = |piece: Vec<Word>, all: &mut Vec<Word>| {
            if piece.is_empty() {
                return;
            }
            pieces.push(Piece {
                start: piece[0].start,
                end: piece[piece.len() - 1].end,
                text: join_words(&piece),
            });
            all.extend(piece);
        };
        for chunk in pcm.chunks(step) {
            t.push(chunk);
            while let Some(piece) = t.next() {
                collect(piece, &mut all);
            }
        }
        t.finish();
        while let Some(piece) = t.next() {
            collect(piece, &mut all);
        }
        Ok(Transcript {
            text: join_words(&all),
            pieces,
            audio_secs,
            took_secs: started.elapsed().as_secs_f32(),
        })
    }

    /// Start a live session on the default microphone.
    pub fn start_session(&self) -> Result<LiveSession, String> {
        let session = Session::new(
            self.models,
            &self.lang,
            Options {
                beam: self.beam,
                ..Default::default()
            },
        )
        .map_err(|e| format!("cannot start session: {e}"))?;
        let mic = audio::Mic::start()?;
        // Small chunks keep the live text and the stop reaction quick; the
        // recognizer accepts any chunk size.
        let chunk_ms = (self.models.chunk_ms() as usize).clamp(20, 200);
        let chunk = chunk_ms * (audio::SAMPLE_RATE as usize / 1000);
        Ok(LiveSession {
            session,
            mic: Some(mic),
            committed: Vec::new(),
            partial: String::new(),
            chunk,
            finished: false,
        })
    }

    /// Start a session without opening a microphone. Audio is pushed by the
    /// caller through `LiveSession::push_audio`. Used on platforms such as
    /// Android where capture happens in the app.
    pub fn start_session_no_mic(&self) -> Result<LiveSession, String> {
        let session = Session::new(
            self.models,
            &self.lang,
            Options {
                beam: self.beam,
                ..Default::default()
            },
        )
        .map_err(|e| format!("cannot start session: {e}"))?;
        Ok(LiveSession {
            session,
            mic: None,
            committed: Vec::new(),
            partial: String::new(),
            chunk: 0,
            finished: false,
        })
    }
}

/// A running microphone dictation.
pub struct LiveSession {
    session: Session<'static>,
    mic: Option<audio::Mic>,
    committed: Vec<Word>,
    partial: String,
    chunk: usize,
    finished: bool,
}

impl LiveSession {
    /// Read one chunk from the microphone and update the text.
    pub fn step(&mut self) -> Result<String, String> {
        if self.finished {
            return Ok(self.text());
        }
        let Some(mic) = self.mic.as_mut() else {
            return Ok(self.text());
        };
        let pcm = mic.read(self.chunk)?;
        if pcm.is_empty() {
            self.finish()?;
            return Ok(self.text());
        }
        let events = self.session.push(&pcm);
        self.apply(events);
        Ok(self.text())
    }

    /// Committed text plus the current live guess.
    pub fn text(&self) -> String {
        let base = join_words(&self.committed);
        match (base.is_empty(), self.partial.is_empty()) {
            (true, true) => String::new(),
            (_, true) => base,
            (true, false) => self.partial.clone(),
            (false, false) => format!("{base} {}", self.partial),
        }
    }

    /// Push externally captured audio into the recognizer and return the
    /// current text. Used when the microphone is not owned by the core.
    pub fn push_audio(&mut self, samples: &[f32]) -> Result<String, String> {
        if self.finished {
            return Ok(self.text());
        }
        if samples.is_empty() {
            return Ok(self.text());
        }
        let events = self.session.push(samples);
        self.apply(events);
        Ok(self.text())
    }

    /// Stop the microphone, finish recognition and return the final text.
    ///
    /// Audio that is still inside the capture pipe counts as heard, so it is
    /// pushed into the recognizer before the final pass.
    pub fn finish(&mut self) -> Result<String, String> {
        if self.finished {
            return Ok(self.text());
        }
        let leftover = match self.mic.take() {
            Some(mic) => mic.stop_and_drain(),
            None => Vec::new(),
        };
        if !leftover.is_empty() {
            let events = self.session.push(&leftover);
            self.apply(events);
        }
        let events = self.session.finish();
        self.apply(events);
        self.partial.clear();
        self.finished = true;
        Ok(join_words(&self.committed))
    }

    /// Words that are final.
    pub fn committed_text(&self) -> String {
        join_words(&self.committed)
    }

    /// Words of the current unfinished guess.
    pub fn partial_text(&self) -> String {
        self.partial.clone()
    }

    pub fn is_finished(&self) -> bool {
        self.finished
    }

    fn apply(&mut self, events: Vec<Event>) {
        for ev in events {
            match ev {
                Event::Commit(words) => {
                    self.committed.extend(words);
                    self.partial.clear();
                }
                Event::Replace(words) => {
                    self.committed = words;
                    self.partial.clear();
                }
                Event::Partial { open, tail } => {
                    let mut all = open;
                    all.extend(tail);
                    self.partial = join_words(&all);
                }
                Event::Eou { .. } => {}
            }
        }
    }
}

/// Join recognized words into text. `join` means no space before the word;
/// tinypar marks breaks with words that are just "\n" or "\n\n".
pub fn join_words(words: &[Word]) -> String {
    let mut out = String::new();
    for w in words {
        if w.text.chars().all(|c| c == '\n' || c == '\r') {
            while out.ends_with(' ') {
                out.pop();
            }
            if !out.is_empty() && !out.ends_with('\n') {
                out.push('\n');
            }
            continue;
        }
        let need_space = !out.is_empty() && !w.join && !out.ends_with('\n') && !out.ends_with(' ');
        if need_space {
            out.push(' ');
        }
        out.push_str(&w.text);
    }
    out.trim().to_string()
}

/// Default model directory: `$DICTATION_MODELS`, else
/// `$XDG_DATA_HOME/system-dictation/models`, else `~/.local/share/...`.
pub fn default_models_dir() -> PathBuf {
    if let Some(p) = std::env::var_os("DICTATION_MODELS") {
        return PathBuf::from(p);
    }
    if let Some(p) = std::env::var_os("XDG_DATA_HOME") {
        return PathBuf::from(p).join("system-dictation/models");
    }
    if let Some(home) = std::env::var_os("HOME") {
        return PathBuf::from(home).join(".local/share/system-dictation/models");
    }
    PathBuf::from("models")
}

/// Data directory for settings and history.
pub fn default_data_dir() -> PathBuf {
    if let Some(p) = std::env::var_os("XDG_DATA_HOME") {
        return PathBuf::from(p).join("system-dictation");
    }
    if let Some(home) = std::env::var_os("HOME") {
        return PathBuf::from(home).join(".local/share/system-dictation");
    }
    PathBuf::from(".")
}
