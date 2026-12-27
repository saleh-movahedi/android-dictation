//! dictate: offline speech-to-text on tinyasr.
//!
//!   dictate file <audio> [--lang fa] [--beam 4] [--timestamps]
//!   dictate mic  [--lang fa] [--beam 4] [--seconds N]
//!   dictate toggle
//!
//! Common flags: --models <dir> (default: $DICTATION_MODELS or ./models),
//! --no-para (disable paragraph/line-break formatting).

use std::io::{IsTerminal, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;
use dictation::Engine;

struct Args {
    command: String,
    audio: Option<PathBuf>,
    lang: String,
    beam: usize,
    models: PathBuf,
    timestamps: bool,
    para: bool,
    seconds: Option<f64>,
}

fn usage() -> &'static str {
    "Usage:
  dictate file <audio> [--lang fa] [--beam 4] [--timestamps] [--no-para] [--models DIR]
  dictate mic          [--lang fa] [--beam 4] [--seconds N] [--no-para] [--models DIR]
  dictate toggle       Ask the running app window to start or stop recording

Flags:
  --lang CODE      Language code of the language pack (default: fa)
  --beam N         Accuracy/speed trade-off of the final pass (default: 4; 1 = fastest)
  --timestamps     Print each piece with its start and end time (file mode)
  --seconds N      Record for N seconds instead of stopping on Enter (mic mode)
  --no-para        Do not use tinypar (paragraph / line-break formatting)
  --models DIR     Directory with fa.tzf, silero_vad.onnx and optional tinypar.tpar
                   (default: $DICTATION_MODELS, else ./models)
  -h, --help       Show this help"
}

fn parse_args() -> Result<Args, String> {
    let mut it = std::env::args().skip(1);
    let command = it.next().ok_or("missing command")?;
    if command == "-h" || command == "--help" || command == "help" {
        println!("{}", usage());
        std::process::exit(0);
    }
    if command != "file" && command != "mic" && command != "toggle" {
        return Err(format!("unknown command: {command}"));
    }
    let mut a = Args {
        command,
        audio: None,
        lang: "fa".into(),
        beam: tinyasr::DEFAULT_BEAM,
        models: std::env::var_os("DICTATION_MODELS")
            .or_else(|| std::env::var_os("TINYASR_MODELS"))
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("models")),
        timestamps: false,
        para: true,
        seconds: None,
    };
    while let Some(arg) = it.next() {
        let mut value = |name: &str| it.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--lang" => a.lang = value("--lang")?,
            "--beam" => a.beam = value("--beam")?.parse().map_err(|_| "--beam needs a number")?,
            "--models" => a.models = PathBuf::from(value("--models")?),
            "--seconds" => a.seconds = Some(value("--seconds")?.parse().map_err(|_| "--seconds needs a number")?),
            "--timestamps" => a.timestamps = true,
            "--no-para" => a.para = false,
            "-h" | "--help" => {
                println!("{}", usage());
                std::process::exit(0);
            }
            other if other.starts_with("--") => return Err(format!("unknown flag: {other}")),
            other if a.audio.is_none() && a.command == "file" => a.audio = Some(PathBuf::from(other)),
            other => return Err(format!("unexpected argument: {other}")),
        }
    }
    if a.command == "file" && a.audio.is_none() {
        return Err("missing audio file".into());
    }
    if a.seconds.is_some_and(|s| s <= 0.0 || !s.is_finite()) {
        return Err("--seconds must be a positive number".into());
    }
    Ok(a)
}

fn fmt_time(sec: f32) -> String {
    let m = (sec / 60.0).floor() as u32;
    format!("{:02}:{:05.2}", m, sec - m as f32 * 60.0)
}

fn load(a: &Args) -> Result<Engine, String> {
    let engine = Engine::load(&a.models, &a.lang, a.beam, a.para)?;
    eprintln!(
        "model loaded: {} (languages: {})",
        a.models.join(format!("{}.tzf", a.lang)).display(),
        engine.languages().join(", ")
    );
    Ok(engine)
}

fn transcribe_file(a: &Args) -> Result<(), String> {
    let engine = load(a)?;
    let path = a.audio.as_ref().unwrap();
    let t = engine.transcribe_file(path)?;
    eprintln!("audio: {} ({:.1} s)", path.display(), t.audio_secs);
    if a.timestamps {
        for p in &t.pieces {
            println!("[{} - {}] {}", fmt_time(p.start), fmt_time(p.end), p.text);
        }
    } else {
        println!("{}", t.text);
    }
    eprintln!(
        "done in {:.2} s ({:.1}x realtime)",
        t.took_secs,
        t.audio_secs / t.took_secs.max(0.001)
    );
    Ok(())
}

fn dictate_mic(a: &Args) -> Result<(), String> {
    let engine = load(a)?;
    let mut session = engine.start_session()?;

    let stop = Arc::new(AtomicBool::new(false));
    if let Some(secs) = a.seconds {
        eprintln!("recording for {secs} s ...");
    } else if std::io::stdin().is_terminal() {
        eprintln!("recording ... press Enter to stop");
        let stop = Arc::clone(&stop);
        std::thread::spawn(move || {
            let mut line = String::new();
            let _ = std::io::stdin().read_line(&mut line);
            stop.store(true, Ordering::Relaxed);
        });
    } else {
        return Err("stdin is not a terminal; pass --seconds N for a fixed recording length".into());
    }
    let started = Instant::now();
    let mut last = String::new();
    while !stop.load(Ordering::Relaxed) && !a.seconds.is_some_and(|s| started.elapsed().as_secs_f64() >= s) {
        let text = session.step()?;
        if text != last {
            let mut err = std::io::stderr().lock();
            let _ = write!(err, "\r\x1b[K… {text}");
            let _ = err.flush();
            last = text;
        }
        if session.is_finished() {
            break;
        }
    }
    let text = session.finish()?;
    let mut err = std::io::stderr().lock();
    let _ = write!(err, "\r\x1b[K");
    let _ = err.flush();
    if text.is_empty() {
        eprintln!("no speech recognized");
    } else {
        println!("{text}");
    }
    eprintln!("recorded {:.1} s", started.elapsed().as_secs_f32());
    Ok(())
}

#[cfg(unix)]
fn toggle() -> Result<(), String> {
    use std::io::Read;
    use std::os::unix::net::UnixStream;
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir);
    let path = runtime.join("system-dictation.sock");
    let mut stream = UnixStream::connect(&path)
        .map_err(|e| format!("cannot reach the app ({}) : {e}. Is the app open?", path.display()))?;
    stream.write_all(b"toggle\n").map_err(|e| e.to_string())?;
    let mut reply = String::new();
    stream.read_to_string(&mut reply).map_err(|e| e.to_string())?;
    println!("{}", reply.trim());
    Ok(())
}

#[cfg(not(unix))]
fn toggle() -> Result<(), String> {
    Err("the toggle command is for Linux only".into())
}

fn run() -> Result<(), String> {
    let a = parse_args()?;
    match a.command.as_str() {
        "file" => transcribe_file(&a),
        "mic" => dictate_mic(&a),
        "toggle" => toggle(),
        _ => unreachable!(),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("dictate: {e}");
            ExitCode::FAILURE
        }
    }
}
