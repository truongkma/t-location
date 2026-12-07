//! C bridge that fetches a fresh free-provisioning profile for an app that is
//! already installed, so TLocation can renew its own 7-day signature without
//! re-signing or reinstalling: Swift installs the returned profile through
//! `misagent_install` over the tunnel it already has.
//!
//! The only hosts this talks to are Apple's (GSA + developerservices2) and the
//! anisette server the caller names. Nothing here persists the password; the
//! storage directory only receives anisette provisioning state.

use std::ffi::{CStr, CString, c_char, c_void};
use std::path::PathBuf;
use std::sync::OnceLock;

use isideload::anisette::remote_v3::RemoteV3AnisetteProvider;
use isideload::auth::apple_account::{
    AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::app_ids::AppIdsApi;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::teams::TeamsApi;
use isideload::util::fs_storage::FsStorage;
use rootcause::prelude::*;

/// Asks the user for a 2FA code. `sms` is true when the code went to a phone
/// number rather than trusted devices; `last_error` is null or the previous
/// attempt's error. Write a NUL-terminated code into `out_code` (capacity
/// `out_cap`) and return true, or return false to abort the login.
/// Called on a background thread and may block until the user answers.
pub type TwoFactorCallback = extern "C" fn(
    ctx: *mut c_void,
    sms: bool,
    last_error: *const c_char,
    out_code: *mut c_char,
    out_cap: usize,
) -> bool;

pub const TLR_OK: i32 = 0;
pub const TLR_ERR_ARGUMENT: i32 = 1;
pub const TLR_ERR_LOGIN: i32 = 2;
pub const TLR_ERR_NO_APP_ID: i32 = 3;
pub const TLR_ERR_DEVELOPER: i32 = 4;

/// The caller's context pointer, carried across threads. Swift owns it and
/// keeps it alive for the duration of `tlr_fetch_profile`.
#[derive(Clone, Copy)]
struct Ctx(usize);

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

unsafe fn str_arg<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok().filter(|s| !s.is_empty())
}

fn set_error(out: *mut *mut c_char, message: String) {
    if out.is_null() {
        return;
    }
    let clean = message.replace('\0', " ");
    unsafe { *out = CString::new(clean).unwrap_or_default().into_raw() };
}

/// Logs in and downloads the team provisioning profile whose App ID is exactly
/// `bundle_id` (the identifier the installed app reports, team suffix included).
///
/// On `TLR_OK`, `*out_profile`/`*out_len` hold the raw profile; free it with
/// `tlr_free_bytes`. On failure, `*out_error` holds a message; free it with
/// `tlr_free_string`. Blocks the calling thread.
#[unsafe(no_mangle)]
pub extern "C" fn tlr_fetch_profile(
    email: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    storage_dir: *const c_char,
    bundle_id: *const c_char,
    two_factor: TwoFactorCallback,
    ctx: *mut c_void,
    out_profile: *mut *mut u8,
    out_len: *mut usize,
    out_error: *mut *mut c_char,
) -> i32 {
    let args = unsafe {
        (
            str_arg(email),
            str_arg(password),
            str_arg(anisette_url),
            str_arg(storage_dir),
            str_arg(bundle_id),
        )
    };
    let (Some(email), Some(password), Some(anisette_url), Some(storage_dir), Some(bundle_id)) =
        args
    else {
        set_error(out_error, "Missing Apple ID, password, anisette server, storage or bundle id".into());
        return TLR_ERR_ARGUMENT;
    };
    if out_profile.is_null() || out_len.is_null() {
        set_error(out_error, "Missing output pointers".into());
        return TLR_ERR_ARGUMENT;
    }

    let ctx = Ctx(ctx as usize);
    let result = runtime().block_on(fetch(
        email,
        password,
        anisette_url,
        PathBuf::from(storage_dir),
        bundle_id,
        two_factor,
        ctx,
    ));

    match result {
        Ok(bytes) => {
            let boxed = bytes.into_boxed_slice();
            unsafe {
                *out_len = boxed.len();
                *out_profile = Box::into_raw(boxed) as *mut u8;
            }
            TLR_OK
        }
        Err((code, message)) => {
            set_error(out_error, message);
            code
        }
    }
}

async fn fetch(
    email: &str,
    password: &str,
    anisette_url: &str,
    storage_dir: PathBuf,
    bundle_id: &str,
    two_factor: TwoFactorCallback,
    ctx: Ctx,
) -> Result<Vec<u8>, (i32, String)> {
    let login_err = |e: Report| (TLR_ERR_LOGIN, format!("{e}"));
    let dev_err = |e: Report| (TLR_ERR_DEVELOPER, format!("{e}"));

    let provider = RemoteV3AnisetteProvider::new(
        anisette_url,
        Box::new(FsStorage::new(storage_dir)),
        "0".to_string(),
    )
    .map_err(login_err)?;

    let ask_code = move |params: TwoFactorCallbackParams| async move {
        let answer = tokio::task::spawn_blocking(move || ask_user(two_factor, ctx, &params))
            .await
            .map_err(|e| report!("2FA prompt failed: {e}"))?;
        Ok::<_, Report>(answer)
    };

    let mut account = AppleAccount::builder(email)
        .anisette_provider(provider)
        .login(password, ask_code)
        .await
        .map_err(login_err)?;

    let mut session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(login_err)?;

    let teams = session.list_teams().await.map_err(dev_err)?;
    for team in &teams {
        let app_ids = session.list_app_ids(team, None).await.map_err(dev_err)?;
        if let Some(app_id) = app_ids.app_ids.iter().find(|a| a.identifier == bundle_id) {
            let profile = session
                .download_team_provisioning_profile(team, app_id, None)
                .await
                .map_err(dev_err)?;
            return Ok(profile.encoded_profile.as_ref().to_vec());
        }
    }

    Err((
        TLR_ERR_NO_APP_ID,
        format!(
            "No App ID \"{bundle_id}\" on this Apple ID ({} team(s) checked). Sign in with the Apple ID that installed TLocation.",
            teams.len()
        ),
    ))
}

/// Maps one C callback round onto isideload's 2FA state machine. Only the
/// device/SMS code path is offered; switching numbers is left to SideStore.
fn ask_user(
    two_factor: TwoFactorCallback,
    ctx: Ctx,
    params: &TwoFactorCallbackParams,
) -> TwoFactorCallbackResponse {
    // The last attempt failed and isideload does not know which method works:
    // trusted devices are the default every Apple ID has.
    if params.unknown {
        return TwoFactorCallbackResponse::SendToDevices;
    }
    let last_error = params
        .last_error
        .as_deref()
        .and_then(|e| CString::new(e.replace('\0', " ")).ok());
    let mut buf = [0 as c_char; 64];
    let ok = two_factor(
        ctx.0 as *mut c_void,
        params.sms,
        last_error.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
        buf.as_mut_ptr(),
        buf.len(),
    );
    if !ok {
        return TwoFactorCallbackResponse::Abort;
    }
    buf[buf.len() - 1] = 0;
    let code = unsafe { CStr::from_ptr(buf.as_ptr()) }
        .to_string_lossy()
        .trim()
        .to_string();
    if code.is_empty() {
        TwoFactorCallbackResponse::Abort
    } else {
        TwoFactorCallbackResponse::SubmitCode(code)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn tlr_free_bytes(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        unsafe { drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len))) };
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn tlr_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { drop(CString::from_raw(ptr)) };
    }
}
