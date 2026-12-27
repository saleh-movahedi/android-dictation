//! Audio input: decode a file with ffmpeg, and capture the microphone.
//!
//! The recognizer wants mono f32 at 16 kHz in [-1, 1]. Only the microphone part
//! is OS specific. File decoding goes through ffmpeg, which exists on Linux,
//! Windows and macOS.

use std::io::Read;
use std::path::Path;
use std::process::{Child, Command, Stdio};

pub const SAMPLE_RATE: u32 = 16_000;

/// Decode any audio/video file to mono f32 at 16 kHz with ffmpeg.
pub fn decode_file(path: &Path) -> Result<Vec<f32>, String> {
    if !path.exists() {
        return Err(format!("audio file not found: {}", path.display()));
    }
    let out = Command::new("ffmpeg")
        .args(["-hide_banner", "-loglevel", "error", "-nostdin", "-i"])
        .arg(path)
        .args(["-f", "f32le", "-ac", "1", "-ar", "16000", "-"])
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .stdout(Stdio::piped())
        .output()
        .map_err(|e| format!("cannot run ffmpeg (is it installed?): {e}"))?;
    if !out.status.success() {
        let msg = String::from_utf8_lossy(&out.stderr);
        return Err(format!("ffmpeg could not decode {}: {}", path.display(), msg.trim()));
    }
    let bytes = out.stdout;
    if bytes.len() % 4 != 0 {
        return Err("ffmpeg gave an incomplete sample".into());
    }
    Ok(bytes
        .chunks_exact(4)
        .map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]]))
        .collect())
}

/// A running microphone capture that yields mono f32 at 16 kHz.
pub struct Mic {
    child: Child,
}

impl Mic {
    /// Start capturing from the default microphone.
    pub fn start() -> Result<Mic, String> {
        start_platform()
    }

    /// Read up to `samples` samples. An empty vector means the capture ended.
    pub fn read(&mut self, samples: usize) -> Result<Vec<f32>, String> {
        let mut buf = vec![0u8; samples * 2];
        let stdout = self.child.stdout.as_mut().ok_or("microphone pipe is closed")?;
        let mut got = 0;
        while got < buf.len() {
            match stdout.read(&mut buf[got..]) {
                Ok(0) => break,
                Ok(n) => got += n,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(format!("microphone read failed: {e}")),
            }
        }
        buf.truncate(got - got % 2);
        Ok(buf
            .chunks_exact(2)
            .map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0)
            .collect())
    }
}

impl Mic {
    /// Stop the capture and return the PCM that is still buffered in the pipe.
    pub fn stop_and_drain(self) -> Vec<f32> {
        let mut this = self;
        let _ = this.child.kill();
        let _ = this.child.wait();
        let mut bytes = Vec::new();
        if let Some(out) = this.child.stdout.as_mut() {
            let _ = out.read_to_end(&mut bytes);
        }
        bytes
            .chunks_exact(2)
            .map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0)
            .collect()
    }
}

impl Drop for Mic {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

// Linux: ALSA's `arecord` (alsa-utils). Works with plain ALSA and with the
// PulseAudio/PipeWire ALSA plugin. For Windows and macOS, add another
// `start_platform` (cpal or a native command) and keep the same Mic interface.
#[cfg(target_os = "linux")]
fn start_platform() -> Result<Mic, String> {
    let child = Command::new("arecord")
        .args(["-q", "-t", "raw", "-f", "S16_LE", "-r", "16000", "-c", "1"])
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot start arecord (install alsa-utils): {e}"))?;
    Ok(Mic { child })
}

#[cfg(not(target_os = "linux"))]
fn start_platform() -> Result<Mic, String> {
    Err("microphone capture is implemented for Linux only for now; `dictate file` works everywhere".into())
}
