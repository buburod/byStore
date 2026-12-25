// byStore scoped, read-only Installation Proxy and Misagent ABI.

use std::{collections::BTreeMap, ptr, slice, str, time::Duration};

use idevice::IdeviceError;
use plist::{Dictionary, Value};

use crate::{
    IdeviceFfiError, installation_proxy::InstallationProxyClientHandle,
    misagent::MisagentClientHandle, run_sync_local,
};

const MAX_ROWS: usize = 1_024;
const MAX_IDENTIFIER: usize = 255;
const MAX_VALUE: usize = 255;
const MAX_REPLY_BYTES: u32 = 16 * 1024 * 1024;
const MAX_PROFILE_BYTES: usize = 1024 * 1024;
const MAX_QUERY_BYTES: usize = MAX_ROWS * (MAX_IDENTIFIER + 1);

/// Opaque owned inventory. Each item returned by the accessor borrows this allocation.
pub struct IdeviceReadbackResult(Vec<Vec<u8>>);

fn error(value: IdeviceError) -> *mut IdeviceFfiError {
    Box::into_raw(Box::new(IdeviceFfiError {
        code: value.code(),
        sub_code: value.sub_code(),
        message: c"IDevice readback failed".to_owned().into_raw(),
    }))
}

fn malformed() -> IdeviceError {
    IdeviceError::UnexpectedResponse("malformed device readback".into())
}

fn valid_token(value: &str, max_bytes: usize) -> bool {
    !value.is_empty()
        && value.len() <= max_bytes
        && value.bytes().all(|byte| (0x21..=0x7e).contains(&byte))
}

fn identifiers(bytes: &[u8]) -> Result<Vec<String>, IdeviceError> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let input = str::from_utf8(bytes).map_err(|_| IdeviceError::FfiInvalidString)?;
    let mut ids = Vec::new();
    for token in input.split('\n') {
        if ids.len() == MAX_ROWS || !valid_token(token, MAX_IDENTIFIER) {
            return Err(IdeviceError::FfiInvalidArg);
        }
        ids.push(token.to_owned());
    }
    ids.sort_unstable();
    if ids.windows(2).any(|pair| pair[0] == pair[1]) {
        return Err(IdeviceError::FfiInvalidArg);
    }
    Ok(ids)
}

fn app_row(key: Option<&str>, row: Value) -> Result<(String, Vec<u8>), IdeviceError> {
    let source = row.as_dictionary().ok_or_else(malformed)?;
    let explicit = match source.get("CFBundleIdentifier") {
        None => None,
        Some(value) => Some(value.as_string().ok_or_else(malformed)?),
    };
    if key.zip(explicit).is_some_and(|(key, bundle)| key != bundle) {
        return Err(malformed());
    }
    let id = key
        .or(explicit)
        .filter(|id| valid_token(id, MAX_IDENTIFIER))
        .ok_or_else(malformed)?;
    let mut projected = Dictionary::new();
    projected.insert("CFBundleIdentifier".into(), Value::String(id.to_owned()));
    for name in ["CFBundleShortVersionString", "CFBundleVersion"] {
        if let Some(value) = source.get(name) {
            let text = value
                .as_string()
                .filter(|v| valid_token(v, MAX_VALUE))
                .ok_or_else(malformed)?;
            projected.insert(name.into(), Value::String(text.to_owned()));
        }
    }

    let mut encoded = Vec::new();
    plist::to_writer_binary(&mut encoded, &projected)?;
    Ok((id.to_owned(), encoded))
}

fn project_apps(
    rows: impl IntoIterator<Item = (Option<String>, Value)>,
    admitted: &[String],
) -> Result<IdeviceReadbackResult, IdeviceError> {
    let mut projected = BTreeMap::new();
    for (key, value) in rows {
        if projected.len() == MAX_ROWS {
            return Err(malformed());
        }
        let (id, fields) = app_row(key.as_deref(), value)?;
        if (!admitted.is_empty() && admitted.binary_search(&id).is_err())
            || projected.insert(id, fields).is_some()
        {
            return Err(malformed());
        }
    }
    Ok(IdeviceReadbackResult(projected.into_values().collect()))
}

async fn installed_apps(
    client: &mut InstallationProxyClientHandle,
    ids: Vec<String>,
) -> Result<IdeviceReadbackResult, IdeviceError> {
    if ids.is_empty() {
        let pages = client
            .0
            .browse_bounded(None, MAX_REPLY_BYTES, MAX_ROWS)
            .await?;
        project_apps(pages.into_iter().map(|value| (None, value)), &[])
    } else {
        let apps = client
            .0
            .get_apps_bounded(None, Some(ids.clone()), MAX_REPLY_BYTES)
            .await?;
        project_apps(
            apps.into_iter().map(|(key, value)| (Some(key), value)),
            &ids,
        )
    }
}

async fn profiles(
    client: &mut MisagentClientHandle,
) -> Result<IdeviceReadbackResult, IdeviceError> {
    let rows = client.0.copy_all_bounded(MAX_REPLY_BYTES, MAX_ROWS).await?;
    let mut remaining = MAX_REPLY_BYTES as usize;
    for row in &rows {
        if row.is_empty() || row.len() > MAX_PROFILE_BYTES || row.len() > remaining {
            return Err(malformed());
        }
        remaining -= row.len();
    }
    Ok(IdeviceReadbackResult(rows))
}

/// Read the exact installed IDs in a UTF-8 LF-delimited request. A zero-byte request browses.
/// Items are bounded binary plists containing only the effective ID and observed version fields.
///
/// # Safety
/// Keep the service handle exclusively borrowed on its owner lane for the entire call.
/// The input, when non-empty, and the output slot must point to valid storage. The caller
/// sets the remaining operation deadline in milliseconds and retires a service after an
/// interrupted read. Free the result with `idevice_readback_free` and errors with `idevice_error_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn idevice_query_installed_apps(
    client: *mut InstallationProxyClientHandle,
    requested_ids: *const u8,
    requested_ids_len: libc::size_t,
    timeout_ms: u32,
    result: *mut *mut IdeviceReadbackResult,
) -> *mut IdeviceFfiError {
    if result.is_null() {
        return error(IdeviceError::FfiInvalidArg);
    }
    unsafe { *result = ptr::null_mut() };
    if client.is_null()
        || (requested_ids.is_null() && requested_ids_len != 0)
        || requested_ids_len > MAX_QUERY_BYTES
        || timeout_ms == 0
    {
        return error(IdeviceError::FfiInvalidArg);
    }
    let bytes = if requested_ids_len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(requested_ids, requested_ids_len) }
    };
    let ids = match identifiers(bytes) {
        Ok(ids) => ids,
        Err(failure) => return error(failure),
    };

    let reply = run_sync_local(async {
        tokio::time::timeout(
            Duration::from_millis(timeout_ms.into()),
            installed_apps(unsafe { &mut *client }, ids),
        )
        .await
        .unwrap_or(Err(IdeviceError::Timeout))
    });
    match reply {
        Ok(rows) => {
            unsafe { *result = Box::into_raw(Box::new(rows)) };
            ptr::null_mut()
        }
        Err(failure) => error(failure),
    }
}

/// Read the selected Misagent service. Items contain its original bounded profile bytes.
/// Keep these bytes inside the scoped projection and expose only identified metadata.
///
/// # Safety
/// The service handle must be exclusively borrowed and the output slot writable. Retire
/// the service after an interrupted read. Release results and errors through the matching ABI.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn idevice_query_profiles(
    client: *mut MisagentClientHandle,
    timeout_ms: u32,
    result: *mut *mut IdeviceReadbackResult,
) -> *mut IdeviceFfiError {
    if result.is_null() {
        return error(IdeviceError::FfiInvalidArg);
    }
    unsafe { *result = ptr::null_mut() };
    if client.is_null() || timeout_ms == 0 {
        return error(IdeviceError::FfiInvalidArg);
    }
    let reply = run_sync_local(async {
        tokio::time::timeout(
            Duration::from_millis(timeout_ms.into()),
            profiles(unsafe { &mut *client }),
        )
        .await
        .unwrap_or(Err(IdeviceError::Timeout))
    });
    match reply {
        Ok(rows) => {
            unsafe { *result = Box::into_raw(Box::new(rows)) };
            ptr::null_mut()
        }
        Err(failure) => error(failure),
    }
}

/// Count items in a successful query result.
///
/// # Safety
/// The result must remain alive during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn idevice_readback_count(
    result: *const IdeviceReadbackResult,
) -> libc::size_t {
    unsafe { result.as_ref() }.map_or(0, |result| result.0.len())
}

/// Borrow one item. The result retains ownership of the bytes.
///
/// # Safety
/// Pass a live result and separate writable output slots. Do not retain the pointer after
/// freeing the result or pass it to a different allocator.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn idevice_readback_item(
    result: *const IdeviceReadbackResult,
    index: libc::size_t,
    bytes: *mut *const u8,
    length: *mut libc::size_t,
) -> bool {
    if bytes.is_null() || length.is_null() {
        return false;
    }
    unsafe {
        *bytes = ptr::null();
        *length = 0
    };
    let Some(item) = (unsafe { result.as_ref() }).and_then(|result| result.0.get(index)) else {
        return false;
    };
    unsafe {
        *bytes = item.as_ptr();
        *length = item.len()
    };
    true
}

/// Release one result and all of its items.
///
/// # Safety
/// Pass null or one still-owned result from the corresponding query functions exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn idevice_readback_free(result: *mut IdeviceReadbackResult) {
    if !result.is_null() {
        drop(unsafe { Box::from_raw(result) });
    }
}

/// Read the stable native error category without exposing its diagnostic text.
///
/// # Safety
/// Pass null or a still-owned IdeviceFfiError returned to the caller.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn idevice_readback_error_code(failure: *const IdeviceFfiError) -> i32 {
    unsafe { failure.as_ref() }.map_or(0, |failure| failure.code)
}

#[cfg(test)]
mod tests {
    use super::*;
    use idevice::{Idevice, services::installation_proxy::InstallationProxyClient};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn app(id: &str) -> Value {
        Value::Dictionary(Dictionary::from_iter([
            ("CFBundleIdentifier", Value::String(id.into())),
            ("CFBundleShortVersionString", Value::String("1.2".into())),
            ("CFBundleVersion", Value::String("19".into())),
            (
                "SignerIdentity",
                Value::String("private-signing-metadata".into()),
            ),
        ]))
    }

    #[test]
    fn projection_contains_only_observed_identity_and_version() {
        let bundle = "example.synthetic.app";
        let result = project_apps([(None, app(bundle))], &[]).unwrap();
        let value: Dictionary = plist::from_bytes(&result.0[0]).unwrap();
        assert_eq!(value.len(), 3);
        assert_eq!(value["CFBundleIdentifier"].as_string(), Some(bundle));
        assert_eq!(value["CFBundleShortVersionString"].as_string(), Some("1.2"));
        assert_eq!(value["CFBundleVersion"].as_string(), Some("19"));
        assert!(!value.contains_key("SignerIdentity"));

        assert!(project_apps([(Some("example.different.app".into()), app(bundle))], &[]).is_err());
        assert!(project_apps([(None, app(bundle)), (None, app(bundle))], &[]).is_err());
        assert!(project_apps([(None, app(bundle))], &["example.different.app".into()]).is_err());
    }

    #[test]
    fn ffi_validates_count_out_parameters_and_exact_requested_identifiers() {
        let mut bytes = ptr::null();
        let mut length = 0;
        let result = Box::into_raw(Box::new(IdeviceReadbackResult(vec![vec![1, 2, 3]])));
        unsafe {
            assert_eq!(idevice_readback_count(result), 1);
            assert!(idevice_readback_item(result, 0, &mut bytes, &mut length));
            assert_eq!(slice::from_raw_parts(bytes, length), &[1, 2, 3]);
            assert!(!idevice_readback_item(result, 1, &mut bytes, &mut length));
            assert!(bytes.is_null());
            assert_eq!(length, 0);
            idevice_readback_free(result);
        }
        assert!(identifiers(b"example.synthetic.app\nexample.synthetic.app").is_err());
        assert!(identifiers(b"example.synthetic.app\n").is_err());
        assert_eq!(
            identifiers(b"example.z\nexample.a").unwrap(),
            ["example.a", "example.z"]
        );
    }

    #[tokio::test]
    async fn browse_only_publishes_inventory_after_the_terminal_reply() {
        for complete in [true, false] {
            let (socket, mut peer) = tokio::io::duplex(16 * 1024);
            let mut client = InstallationProxyClientHandle(InstallationProxyClient::new(
                Idevice::new(Box::new(socket), "readback-fixture"),
            ));
            let fixture = async {
                let request_len = peer.read_u32().await.unwrap();
                let mut request = vec![0; request_len as usize];
                peer.read_exact(&mut request).await.unwrap();
                let request: Dictionary = plist::from_bytes(&request).unwrap();
                assert_eq!(request["Command"].as_string(), Some("Browse"));

                let mut entries = vec![Dictionary::from_iter([
                    ("Status", Value::String("BrowsingApplications".into())),
                    (
                        "CurrentList",
                        Value::Array(vec![app("example.synthetic.app")]),
                    ),
                ])];
                if complete {
                    entries.push(Dictionary::from_iter([(
                        "Status",
                        Value::String("Complete".into()),
                    )]));
                }
                for packet in entries {
                    let mut data = Vec::new();
                    plist::to_writer_binary(&mut data, &packet).unwrap();
                    peer.write_u32(data.len() as u32).await.unwrap();
                    peer.write_all(&data).await.unwrap();
                }
                peer.shutdown().await.unwrap();
            };
            let (reply, _) = tokio::join!(installed_apps(&mut client, Vec::new()), fixture);
            assert_eq!(reply.is_ok(), complete);
        }
    }
}
