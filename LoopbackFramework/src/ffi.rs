use crate::{Identity, LoopbackServer};
use std::{
    ffi::{CStr, CString, c_char},
    ptr,
};

#[unsafe(no_mangle)]
pub extern "C" fn stik_loopback_generate_identity() -> *mut c_char {
    Identity::generate()
        .ok()
        .and_then(|identity| serde_json::to_string(&identity).ok())
        .map_or(ptr::null_mut(), into_c_string)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_profile(identity: *const c_char, port: u16) -> *mut c_char {
    // The C caller supplies a live, NUL-terminated UTF-8 identity string.
    unsafe { decode_identity(identity) }.map_or(ptr::null_mut(), |identity| {
        into_c_string(identity.profile(port))
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_start(
    identity: *const c_char,
    port: u16,
    error: *mut *mut c_char,
) -> *mut LoopbackServer {
    let result = unsafe { decode_identity(identity) }
        .ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidData, "Invalid loopback identity")
        })
        .and_then(|identity| LoopbackServer::start(&identity, port));

    unsafe { start_result(result, error) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_start_shared(
    error: *mut *mut c_char,
) -> *mut LoopbackServer {
    unsafe { start_result(LoopbackServer::start_shared(), error) }
}

unsafe fn start_result(
    result: std::io::Result<LoopbackServer>,
    error: *mut *mut c_char,
) -> *mut LoopbackServer {
    match result {
        Ok(server) => {
            if !error.is_null() {
                unsafe { error.write(ptr::null_mut()) };
            }
            Box::into_raw(Box::new(server))
        }
        Err(reason) => {
            if !error.is_null() {
                unsafe { error.write(into_c_string(reason.to_string())) };
            }
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_stop(server: *mut LoopbackServer) {
    if let Some(server) = unsafe { server.as_ref() } {
        server.stop();
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_reflected_packets(server: *const LoopbackServer) -> u64 {
    unsafe { server.as_ref() }.map_or(0, LoopbackServer::reflected_packets)
}

#[unsafe(no_mangle)]
pub extern "C" fn stik_loopback_check() -> *mut c_char {
    crate::test_round_trip()
        .err()
        .map_or(ptr::null_mut(), |error| into_c_string(error.to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_free(server: *mut LoopbackServer) {
    if !server.is_null() {
        drop(unsafe { Box::from_raw(server) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn stik_loopback_free_string(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

unsafe fn decode_identity(identity: *const c_char) -> Option<Identity> {
    if identity.is_null() {
        return None;
    }
    serde_json::from_slice(unsafe { CStr::from_ptr(identity) }.to_bytes()).ok()
}

fn into_c_string(value: String) -> *mut c_char {
    CString::new(value).map_or(ptr::null_mut(), CString::into_raw)
}
