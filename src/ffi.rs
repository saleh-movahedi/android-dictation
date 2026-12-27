//! C API for the Flutter app (dart:ffi). Every call catches panics, so a Rust
//! panic never crosses the FFI boundary. Errors go to `dictation_last_error`.

use crate::{Engine, LiveSession};
use std::cell::RefCell;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::default());
}

fn set_error(msg: &str) {
    LAST_ERROR.with(|e| {
        *e.borrow_mut() = CString::new(msg.replace('\0', " ")).unwrap_or_default();
    });
}

fn to_c(s: &str) -> *mut c_char {
    CString::new(s.replace('\0', " "))
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// Run `f`, turn a panic or an error into `null` / a message.
fn guard<T>(fallback: T, f: impl FnOnce() -> Result<T, String>) -> T {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => {
            set_error(&e);
            fallback
        }
        Err(_) => {
            set_error("internal error in the dictation core");
            fallback
        }
    }
}

unsafe fn text_arg(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string argument".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_load(
    models_dir: *const c_char,
    lang: *const c_char,
    beam: u32,
    para: bool,
) -> *mut Engine {
    guard(std::ptr::null_mut(), || {
        let dir = unsafe { text_arg(models_dir) }?;
        let lang = unsafe { text_arg(lang) }?;
        let engine = Engine::load(Path::new(&dir), &lang, beam as usize, para)?;
        Ok(Box::into_raw(Box::new(engine)))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_engine_free(engine: *mut Engine) {
    if engine.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe { drop(Box::from_raw(engine)) }));
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_transcribe_file(engine: *const Engine, path: *const c_char) -> *mut c_char {
    guard(std::ptr::null_mut(), || {
        if engine.is_null() {
            return Err("engine is not loaded".into());
        }
        let path = unsafe { text_arg(path) }?;
        let engine = unsafe { &*engine };
        let t = engine.transcribe_file(Path::new(&path))?;
        Ok(to_c(&t.text))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_start_session(engine: *const Engine) -> *mut LiveSession {
    guard(std::ptr::null_mut(), || {
        if engine.is_null() {
            return Err("engine is not loaded".into());
        }
        let engine = unsafe { &*engine };
        let s = engine.start_session()?;
        Ok(Box::into_raw(Box::new(s)))
    })
}

/// Read one audio chunk and return `committed\x1fpartial`. The string must be
/// freed with `dictation_free_string`.
#[unsafe(no_mangle)]
pub extern "C" fn dictation_start_session_no_mic(engine: *const Engine) -> *mut LiveSession {
    guard(std::ptr::null_mut(), || {
        if engine.is_null() {
            return Err("engine is not loaded".into());
        }
        let engine = unsafe { &*engine };
        let s = engine.start_session_no_mic()?;
        Ok(Box::into_raw(Box::new(s)))
    })
}

/// Push `len` f32 samples (16 kHz mono) into a session that has no
/// microphone of its own. Returns `committed\x1fpartial`.
#[unsafe(no_mangle)]
pub extern "C" fn dictation_session_push(
    session: *mut LiveSession,
    samples: *const f32,
    len: usize,
) -> *mut c_char {
    guard(std::ptr::null_mut(), || {
        if session.is_null() {
            return Err("session is not running".into());
        }
        if samples.is_null() && len > 0 {
            return Err("null samples".into());
        }
        let s = unsafe { &mut *session };
        let slice = if len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(samples, len) }
        };
        s.push_audio(slice)?;
        Ok(to_c(&format!("{}\u{1f}{}", s.committed_text(), s.partial_text())))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_session_poll(session: *mut LiveSession) -> *mut c_char {
    guard(std::ptr::null_mut(), || {
        if session.is_null() {
            return Err("session is not running".into());
        }
        let s = unsafe { &mut *session };
        s.step()?;
        Ok(to_c(&format!("{}\u{1f}{}", s.committed_text(), s.partial_text())))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_session_stop(session: *mut LiveSession) -> *mut c_char {
    guard(std::ptr::null_mut(), || {
        if session.is_null() {
            return Err("session is not running".into());
        }
        let s = unsafe { &mut *session };
        let text = s.finish()?;
        Ok(to_c(&text))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_session_free(session: *mut LiveSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        let mut s = Box::from_raw(session);
        let _ = s.finish();
        drop(s);
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_free_string(s: *mut c_char) {
    if !s.is_null() {
        unsafe { drop(CString::from_raw(s)) };
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn dictation_last_error() -> *const c_char {
    LAST_ERROR.with(|e| e.borrow().as_ptr())
}
