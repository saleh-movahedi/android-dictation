//! JNI API for the Android keyboard (InputMethodService).
//! Android only; the desktop and Flutter paths use the C API in `ffi.rs`.

use crate::{Engine, LiveSession};
use jni::objects::{JFloatArray, JObject, JString};
use jni::sys::{jlong, jstring};
use jni::JNIEnv;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::{Mutex, OnceLock};

static LAST_ERROR: OnceLock<Mutex<String>> = OnceLock::new();

fn error_slot() -> &'static Mutex<String> {
    LAST_ERROR.get_or_init(|| Mutex::new(String::new()))
}

fn set_error(msg: impl Into<String>) {
    if let Ok(mut e) = error_slot().lock() {
        *e = msg.into();
    }
}

fn get_error() -> String {
    error_slot().lock().map(|e| e.clone()).unwrap_or_default()
}

fn jstring_from(env: &mut JNIEnv, text: String) -> jstring {
    match env.new_string(text) {
        Ok(s) => s.into_raw(),
        Err(e) => {
            set_error(format!("cannot create java string: {e}"));
            std::ptr::null_mut()
        }
    }
}

fn jstring_to(env: &mut JNIEnv, s: &JString) -> Result<String, String> {
    env.get_string(s)
        .map(|s| s.into())
        .map_err(|e| format!("invalid string argument: {e}"))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_load(
    mut env: JNIEnv,
    _this: JObject,
    dir: JString,
    lang: JString,
) -> jlong {
    let r = catch_unwind(AssertUnwindSafe(|| -> Result<jlong, String> {
        let dir = jstring_to(&mut env, &dir)?;
        let lang = jstring_to(&mut env, &lang)?;
        let engine = Engine::load(Path::new(&dir), &lang, 4, true)?;
        Ok(Box::into_raw(Box::new(engine)) as jlong)
    }));
    match r {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => {
            set_error(e);
            0
        }
        Err(_) => {
            set_error("internal error in the dictation core");
            0
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_freeEngine(
    _env: JNIEnv,
    _this: JObject,
    engine: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if engine != 0 {
            unsafe { drop(Box::from_raw(engine as usize as *mut Engine)) };
        }
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_start(
    _env: JNIEnv,
    _this: JObject,
    engine: jlong,
) -> jlong {
    let r = catch_unwind(AssertUnwindSafe(|| -> Result<jlong, String> {
        if engine == 0 {
            return Err("engine is not loaded".into());
        }
        let engine = unsafe { &*(engine as usize as *const Engine) };
        let session = engine.start_session_no_mic()?;
        Ok(Box::into_raw(Box::new(session)) as jlong)
    }));
    match r {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => {
            set_error(e);
            0
        }
        Err(_) => {
            set_error("internal error in the dictation core");
            0
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_push(
    mut env: JNIEnv,
    _this: JObject,
    session: jlong,
    samples: JFloatArray,
) -> jstring {
    let r = catch_unwind(AssertUnwindSafe(|| -> Result<String, String> {
        if session == 0 {
            return Err("session is not running".into());
        }
        let len = env
            .get_array_length(&samples)
            .map_err(|e| format!("invalid samples: {e}"))? as usize;
        let mut buf = vec![0f32; len];
        if len > 0 {
            env.get_float_array_region(&samples, 0, &mut buf)
                .map_err(|e| format!("cannot read samples: {e}"))?;
        }
        let s = unsafe { &mut *(session as usize as *mut LiveSession) };
        s.push_audio(&buf)?;
        Ok(format!("{}\u{1f}{}", s.committed_text(), s.partial_text()))
    }));
    match r {
        Ok(Ok(text)) => jstring_from(&mut env, text),
        Ok(Err(e)) => {
            set_error(e);
            std::ptr::null_mut()
        }
        Err(_) => {
            set_error("internal error in the dictation core");
            std::ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_stop(
    mut env: JNIEnv,
    _this: JObject,
    session: jlong,
) -> jstring {
    let r = catch_unwind(AssertUnwindSafe(|| -> Result<String, String> {
        if session == 0 {
            return Err("session is not running".into());
        }
        let s = unsafe { &mut *(session as usize as *mut LiveSession) };
        s.finish()
    }));
    match r {
        Ok(Ok(text)) => jstring_from(&mut env, text),
        Ok(Err(e)) => {
            set_error(e);
            std::ptr::null_mut()
        }
        Err(_) => {
            set_error("internal error in the dictation core");
            std::ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_freeSession(
    _env: JNIEnv,
    _this: JObject,
    session: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if session != 0 {
            let mut s = unsafe { Box::from_raw(session as usize as *mut LiveSession) };
            let _ = s.finish();
            drop(s);
        }
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_system_1dictation_DictationNative_lastError(
    mut env: JNIEnv,
    _this: JObject,
) -> jstring {
    jstring_from(&mut env, get_error())
}
