//! iOS Installation Proxy Service Client
//!
//! Provides functionality for interacting with the installation_proxy service on iOS devices,
//! which allows querying and managing installed applications.

use std::collections::HashMap;

use plist::Dictionary;
use tracing::warn;

use crate::{Idevice, IdeviceError, IdeviceService, MutationKind, MutationUnknownReason, obf};

enum CompletionUpdate {
    Progress(Option<u64>),
    Complete,
}

// Observed Apple installation_proxy progress values. The pinned C client treats
// only `Complete` as terminal and forwards the remaining status string without
// validating an enum; keeping a local finite allowlist ensures future or
// malformed values cannot be mistaken for progress.
const INSTALLATION_PROXY_PROGRESS_STATUSES: &[&str] = &[
    "CreatingStagingDirectory",
    "ExtractingPackage",
    "InspectingPackage",
    "TakingInstallLock",
    "PreflightingApplication",
    "InstallingEmbeddedProfile",
    "VerifyingApplication",
    "CreatingContainer",
    "InstallingApplication",
    "PostflightingApplication",
    "SandboxingApplication",
    "GeneratingApplicationMap",
];

const INSTALLATION_PROXY_FAILURE_STATUSES: &[&str] =
    &["Error", "Failed", "Failure", "Canceled", "Cancelled"];

fn is_explicit_device_failure(error: &IdeviceError) -> bool {
    match error {
        IdeviceError::UnknownErrorType(_)
        | IdeviceError::GetProhibited
        | IdeviceError::InvalidHostID
        | IdeviceError::SessionInactive
        | IdeviceError::DeviceLocked
        | IdeviceError::DeveloperModeNotEnabled
        | IdeviceError::UnsupportedWatchKey
        | IdeviceError::MalformedCommand
        | IdeviceError::InternalError(_)
        | IdeviceError::ApplicationVerificationFailed(_) => true,
        #[cfg(feature = "pair")]
        IdeviceError::PairingDialogResponsePending
        | IdeviceError::UserDeniedPairing
        | IdeviceError::PasswordProtected => true,
        _ => false,
    }
}

fn classify_completion_update(
    response: &Dictionary,
    kind: MutationKind,
) -> Result<CompletionUpdate, IdeviceError> {
    let status_value = response.get("Status");
    let status = status_value.and_then(plist::Value::as_string);

    let error = match response.get("Error") {
        Some(plist::Value::String(error)) if !error.trim().is_empty() => Some(error.as_str()),
        Some(_) => {
            return Err(IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::MalformedAcknowledgement,
            });
        }
        None => None,
    };
    let error_description = match response.get("ErrorDescription") {
        Some(plist::Value::String(description)) if !description.trim().is_empty() => {
            Some(description.as_str())
        }
        Some(_) => {
            return Err(IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::MalformedAcknowledgement,
            });
        }
        None => None,
    };

    if error_description.is_some() {
        if status == Some("Complete")
            || status.is_some_and(|status| INSTALLATION_PROXY_PROGRESS_STATUSES.contains(&status))
        {
            return Err(IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
            });
        }
        // The pinned client treats a non-empty ErrorDescription as an explicit
        // device rejection even when Error is absent. Unknown status-only
        // responses remain uncertain; this is the protocol's rejection field.
        return Err(InstallationProxyError::OperationFailed(
            "device rejected the operation".into(),
        )
        .into());
    }

    if let Some(_error) = error {
        if status == Some("Complete")
            || status.is_some_and(|status| INSTALLATION_PROXY_PROGRESS_STATUSES.contains(&status))
        {
            return Err(IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
            });
        }
        if status.is_some_and(|status| INSTALLATION_PROXY_FAILURE_STATUSES.contains(&status)) {
            return Err(InstallationProxyError::OperationFailed(
                "device rejected the operation".into(),
            )
            .into());
        }
        return Err(IdeviceError::MutationOutcomeUnknown {
            kind,
            reason: MutationUnknownReason::MalformedAcknowledgement,
        });
    }

    let status = status.filter(|status| !status.trim().is_empty()).ok_or(
        IdeviceError::MutationOutcomeUnknown {
            kind,
            reason: MutationUnknownReason::MalformedAcknowledgement,
        },
    )?;

    let percent = match response.get("PercentComplete") {
        Some(value) => match value.as_unsigned_integer() {
            Some(value) if value <= 100 => Some(value),
            _ => {
                return Err(IdeviceError::MutationOutcomeUnknown {
                    kind,
                    reason: MutationUnknownReason::MalformedAcknowledgement,
                });
            }
        },
        None => None,
    };

    if status == "Complete" {
        if percent.is_some_and(|percent| percent != 100) {
            return Err(IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
            });
        }
        return Ok(CompletionUpdate::Complete);
    }

    if INSTALLATION_PROXY_FAILURE_STATUSES.contains(&status) {
        return Err(InstallationProxyError::OperationFailed(
            "device rejected the operation".into(),
        )
        .into());
    }

    if INSTALLATION_PROXY_PROGRESS_STATUSES.contains(&status) {
        if percent == Some(100) {
            return Err(IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
            });
        }
        return Ok(CompletionUpdate::Progress(percent));
    }

    Err(IdeviceError::MutationOutcomeUnknown {
        kind,
        reason: MutationUnknownReason::MalformedAcknowledgement,
    })
}

/// Errors specific to installation proxy operations
#[derive(thiserror::Error, Debug)]
#[non_exhaustive]
pub enum InstallationProxyError {
    #[error("installation proxy operation failed: {0}")]
    OperationFailed(String),
    #[error("malformed package archive: {0}")]
    MalformedPackageArchive(#[from] async_zip::error::ZipError),
}

impl InstallationProxyError {
    pub fn sub_code(&self) -> i32 {
        match self {
            Self::OperationFailed(_) => 1,
            Self::MalformedPackageArchive(_) => 2,
        }
    }
}

/// Client for interacting with the iOS installation proxy service
///
/// This service provides access to information about installed applications
/// and can perform application management operations.
#[derive(Debug)]
pub struct InstallationProxyClient {
    /// The underlying device connection with established installation_proxy service
    pub idevice: Idevice,
}

impl IdeviceService for InstallationProxyClient {
    /// Returns the installation proxy service name as registered with lockdownd
    fn service_name() -> std::borrow::Cow<'static, str> {
        obf!("com.apple.mobile.installation_proxy")
    }

    async fn from_stream(idevice: Idevice) -> Result<Self, crate::IdeviceError> {
        Ok(Self::new(idevice))
    }
}

impl InstallationProxyClient {
    /// Creates a new installation proxy client from an existing device connection
    ///
    /// # Arguments
    /// * `idevice` - Pre-established device connection
    pub fn new(idevice: Idevice) -> Self {
        Self { idevice }
    }

    /// Retrieves information about installed applications
    ///
    /// # Arguments
    /// * `application_type` - Optional filter for application type:
    ///   - "System" for system applications
    ///   - "User" for user-installed applications
    ///   - "Any" for all applications (default)
    /// * `bundle_identifiers` - Optional list of specific bundle IDs to query
    ///
    /// # Returns
    /// A HashMap mapping bundle identifiers to application information plist values
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The response is malformed
    /// - The service returns an error
    ///
    /// # Example
    /// ```rust
    /// let apps = client.get_apps(Some("User".to_string()), None).await?;
    /// for (bundle_id, info) in apps {
    ///     println!("{}: {:?}", bundle_id, info);
    /// }
    /// ```
    pub async fn get_apps(
        &mut self,
        application_type: Option<&str>,
        bundle_identifiers: Option<Vec<String>>,
    ) -> Result<HashMap<String, plist::Value>, IdeviceError> {
        self.get_apps_bounded(application_type, bundle_identifiers, u32::MAX).await
    }

    /// Lookup uses the exact requested installed bundle IDs.
    pub async fn get_apps_bounded(
        &mut self,
        application_type: Option<&str>,
        bundle_identifiers: Option<Vec<String>>,
        max_reply_bytes: u32,
    ) -> Result<HashMap<String, plist::Value>, IdeviceError> {
        let application_type = application_type.unwrap_or("Any");
        let req = crate::plist!({
            "Command": "Lookup",
            "ClientOptions": {
                "ApplicationType": application_type,
                "BundleIDs":? bundle_identifiers,
            }
        });
        self.idevice.send_plist(req).await?;

        let mut res = self.idevice.read_plist_bounded(max_reply_bytes).await?;
        if res.get("Status").is_some_and(|status| status.as_string() != Some("Complete")) {
            return Err(IdeviceError::UnexpectedResponse("Lookup did not complete".into()));
        }
        match res.remove("LookupResult") {
            Some(plist::Value::Dictionary(res)) => {
                Ok(res.into_iter().collect::<HashMap<String, plist::Value>>())
            }
            _ => Err(IdeviceError::UnexpectedResponse(
                "missing LookupResult dictionary in response".into(),
            )),
        }
    }

    /// Installs an application package on the device
    ///
    /// # Arguments
    /// * `package_path` - Path to the .ipa package in the AFC jail (device's installation directory)
    /// * `options` - Optional installation options as a plist dictionary
    ///
    /// # Returns
    /// `Ok(())` on successful installation
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The installation fails
    /// - The service returns an error
    ///
    /// # Note
    /// The package_path should be relative to the AFC jail root
    pub async fn install(
        &mut self,
        package_path: impl Into<String>,
        options: Option<plist::Value>,
    ) -> Result<(), IdeviceError> {
        self.install_with_callback(package_path, options, |_| async {}, ())
            .await
    }

    /// Installs an application package on the device
    ///
    /// # Arguments
    /// * `package_path` - Path to the .ipa package in the AFC jail (device's installation directory)
    /// * `options` - Optional installation options as a plist dictionary
    /// * `callback` - Progress callback that receives (percent_complete, state)
    /// * `state` - State to pass to the callback
    ///
    /// # Returns
    /// `Ok(())` on successful installation
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The installation fails
    /// - The service returns an error
    ///
    /// # Note
    /// The package_path should be relative to the AFC jail root
    pub async fn install_with_callback<Fut, S>(
        &mut self,
        package_path: impl Into<String>,
        options: Option<plist::Value>,
        callback: impl Fn((u64, S)) -> Fut,
        state: S,
    ) -> Result<(), IdeviceError>
    where
        Fut: std::future::Future<Output = ()>,
        S: Clone,
    {
        let package_path = package_path.into();
        let options = options.unwrap_or(plist::Value::Dictionary(Dictionary::new()));

        let command = crate::plist!({
            "Command": "Install",
            "ClientOptions": options,
            "PackagePath": package_path,
        });

        let kind = MutationKind::ApplicationInstall;
        self.idevice.send_mutation_plist(command, kind).await?;

        self.watch_completion(callback, state, kind).await
    }

    /// Upgrades an existing application on the device
    ///
    /// # Arguments
    /// * `package_path` - Path to the .ipa package in the AFC jail (device's installation directory)
    /// * `options` - Optional upgrade options as a plist dictionary
    ///
    /// # Returns
    /// `Ok(())` on successful upgrade
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The upgrade fails
    /// - The service returns an error
    pub async fn upgrade(
        &mut self,
        package_path: impl Into<String>,
        options: Option<plist::Value>,
    ) -> Result<(), IdeviceError> {
        self.upgrade_with_callback(package_path, options, |_| async {}, ())
            .await
    }

    /// Upgrades an existing application on the device
    ///
    /// # Arguments
    /// * `package_path` - Path to the .ipa package in the AFC jail (device's installation directory)
    /// * `options` - Optional upgrade options as a plist dictionary
    /// * `callback` - Progress callback that receives (percent_complete, state)
    /// * `state` - State to pass to the callback
    ///
    /// # Returns
    /// `Ok(())` on successful upgrade
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The upgrade fails
    /// - The service returns an error
    pub async fn upgrade_with_callback<Fut, S>(
        &mut self,
        package_path: impl Into<String>,
        options: Option<plist::Value>,
        callback: impl Fn((u64, S)) -> Fut,
        state: S,
    ) -> Result<(), IdeviceError>
    where
        Fut: std::future::Future<Output = ()>,
        S: Clone,
    {
        let package_path = package_path.into();
        let options = options.unwrap_or(plist::Value::Dictionary(Dictionary::new()));

        let command = crate::plist!({
            "Command": "Upgrade",
            "ClientOptions": options,
            "PackagePath": package_path,
        });

        let kind = MutationKind::ApplicationUpgrade;
        self.idevice.send_mutation_plist(command, kind).await?;

        self.watch_completion(callback, state, kind).await
    }

    /// Uninstalls an application from the device
    ///
    /// # Arguments
    /// * `bundle_id` - Bundle identifier of the application to uninstall
    /// * `options` - Optional uninstall options as a plist dictionary
    ///
    /// # Returns
    /// `Ok(())` on successful uninstallation
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The uninstallation fails
    /// - The service returns an error
    pub async fn uninstall(
        &mut self,
        bundle_id: impl Into<String>,
        options: Option<plist::Value>,
    ) -> Result<(), IdeviceError> {
        self.uninstall_with_callback(bundle_id, options, |_| async {}, ())
            .await
    }

    /// Uninstalls an application from the device
    ///
    /// # Arguments
    /// * `bundle_id` - Bundle identifier of the application to uninstall
    /// * `options` - Optional uninstall options as a plist dictionary
    /// * `callback` - Progress callback that receives (percent_complete, state)
    /// * `state` - State to pass to the callback
    ///
    /// # Returns
    /// `Ok(())` on successful uninstallation
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The uninstallation fails
    /// - The service returns an error
    pub async fn uninstall_with_callback<Fut, S>(
        &mut self,
        bundle_id: impl Into<String>,
        options: Option<plist::Value>,
        callback: impl Fn((u64, S)) -> Fut,
        state: S,
    ) -> Result<(), IdeviceError>
    where
        Fut: std::future::Future<Output = ()>,
        S: Clone,
    {
        let bundle_id = bundle_id.into();
        let options = options.unwrap_or(plist::Value::Dictionary(Dictionary::new()));

        let command = crate::plist!({
            "Command": "Uninstall",
            "ApplicationIdentifier": bundle_id,
            "ClientOptions": options,
        });

        let kind = MutationKind::ApplicationUninstall;
        self.idevice.send_mutation_plist(command, kind).await?;

        self.watch_completion(callback, state, kind).await
    }

    /// Checks if the device capabilities match the required capabilities
    ///
    /// # Arguments
    /// * `capabilities` - List of required capabilities as plist values
    /// * `options` - Optional check options as a plist dictionary
    ///
    /// # Returns
    /// `true` if all capabilities are supported, `false` otherwise
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The service returns an error
    pub async fn check_capabilities_match(
        &mut self,
        capabilities: Vec<plist::Value>,
        options: Option<plist::Value>,
    ) -> Result<bool, IdeviceError> {
        let options = options.unwrap_or(plist::Value::Dictionary(Dictionary::new()));

        let command = crate::plist!({
            "Command": "CheckCapabilitiesMatch",
            "ClientOptions": options,
            "Capabilities": capabilities
        });

        self.idevice.send_plist(command).await?;
        let mut res = self.idevice.read_plist().await?;

        if let Some(caps) = res.remove("LookupResult").and_then(|x| x.as_boolean()) {
            Ok(caps)
        } else {
            Err(IdeviceError::UnexpectedResponse(
                "missing LookupResult boolean in CheckCapabilitiesMatch response".into(),
            ))
        }
    }

    /// Browses installed applications on the device
    ///
    /// # Arguments
    /// * `options` - Optional browse options as a plist dictionary
    ///
    /// # Returns
    /// A vector of plist values representing application information
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The service returns an error
    ///
    /// # Note
    /// This method streams application information in chunks and collects them into a single vector
    pub async fn browse(
        &mut self,
        options: Option<plist::Value>,
    ) -> Result<Vec<plist::Value>, IdeviceError> {
        self.browse_bounded(options, u32::MAX, usize::MAX).await
    }

    /// A complete inventory requires the terminal service response under the caller's limits.
    pub async fn browse_bounded(
        &mut self,
        options: Option<plist::Value>,
        max_reply_bytes: u32,
        max_items: usize,
    ) -> Result<Vec<plist::Value>, IdeviceError> {
        let options = options.unwrap_or(plist::Value::Dictionary(Dictionary::new()));
        let command = crate::plist!({
            "Command": "Browse",
            "ClientOptions": options,
        });

        self.idevice.send_plist(command).await?;

        let mut values = Vec::new();
        let mut remaining_bytes = max_reply_bytes;
        for _ in 0..max_items.saturating_add(1) {
            let mut response = self.idevice.read_plist_from_budget(&mut remaining_bytes).await?;
            let complete = response.get("Status").and_then(plist::Value::as_string) == Some("Complete");
            match response.remove("CurrentList") {
                Some(plist::Value::Array(items)) if items.len() <= max_items - values.len() => {
                    let misplaced = response.get("CurrentIndex")
                        .is_some_and(|index| index.as_unsigned_integer() != Some(values.len() as u64));
                    let truncated = response.get("CurrentAmount")
                        .is_some_and(|count| count.as_unsigned_integer() != Some(items.len() as u64));
                    if misplaced || truncated {
                        return Err(IdeviceError::UnexpectedResponse("Browse response page does not match the inventory".into()));
                    }
                    values.extend(items);
                }
                None if complete => {}
                _ => return Err(IdeviceError::UnexpectedResponse(
                    "Browse returned an incomplete or oversized inventory".into(),
                )),
            }
            if complete {
                return Ok(values);
            }
        }
        Err(IdeviceError::UnexpectedResponse("Browse response limit expired before completion".into()))
    }

    /// Watches for operation completion and handles progress callbacks
    ///
    /// # Arguments
    /// * `callback` - Optional progress callback that receives (percent_complete, state)
    /// * `state` - Optional state to pass to the callback
    ///
    /// # Returns
    /// `Ok(())` when the operation completes successfully
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The operation fails
    /// - The service returns an error
    async fn watch_completion<Fut, S>(
        &mut self,
        callback: impl Fn((u64, S)) -> Fut,
        state: S,
        kind: MutationKind,
    ) -> Result<(), IdeviceError>
    where
        Fut: std::future::Future<Output = ()>,
        S: Clone,
    {
        let mut last_percent = None;
        loop {
            let response = match self.idevice.read_plist().await {
                Ok(response) => response,
                Err(error) if is_explicit_device_failure(&error) => {
                    return Err(InstallationProxyError::OperationFailed(
                        "device rejected the operation".into(),
                    )
                    .into());
                }
                Err(_) => {
                    return Err(IdeviceError::MutationOutcomeUnknown {
                        kind,
                        reason: MutationUnknownReason::ResponseLost,
                    });
                }
            };

            match classify_completion_update(&response, kind)? {
                CompletionUpdate::Progress(Some(percent)) => {
                    if last_percent.is_some_and(|previous| percent < previous) {
                        return Err(IdeviceError::MutationOutcomeUnknown {
                            kind,
                            reason: MutationUnknownReason::ContradictoryAcknowledgement,
                        });
                    }
                    last_percent = Some(percent);
                    callback((percent, state.clone())).await;
                }
                CompletionUpdate::Progress(None) => {}
                CompletionUpdate::Complete => break,
            }
        }
        Ok(())
    }
}

#[cfg(all(test, feature = "installation_proxy"))]
mod tests {
    use super::*;
    use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

    fn response(status: Option<plist::Value>) -> Dictionary {
        let mut response = Dictionary::new();
        if let Some(status) = status {
            response.insert("Status".into(), status);
        }
        response
    }

    fn framed(value: plist::Value) -> Vec<u8> {
        let mut payload = Vec::new();
        value.to_writer_xml(&mut payload).expect("serialize plist");
        let mut bytes = (payload.len() as u32).to_be_bytes().to_vec();
        bytes.extend_from_slice(&payload);
        bytes
    }

    async fn read_frame(reader: &mut (impl AsyncRead + Unpin)) {
        let mut length = [0u8; 4];
        reader
            .read_exact(&mut length)
            .await
            .expect("mutation frame length");
        let mut payload = vec![0; u32::from_be_bytes(length) as usize];
        reader
            .read_exact(&mut payload)
            .await
            .expect("mutation frame");
    }

    async fn write_frame(writer: &mut (impl AsyncWrite + Unpin), value: plist::Value) {
        writer
            .write_all(&framed(value))
            .await
            .expect("write installation response");
    }

    #[test]
    fn only_exact_complete_is_a_confirmed_terminal_success() {
        assert!(matches!(
            classify_completion_update(
                &response(Some(plist::Value::String("Complete".into()))),
                MutationKind::ApplicationInstall,
            ),
            Ok(CompletionUpdate::Complete)
        ));
        let mut complete_with_error = response(Some(plist::Value::String("Complete".into())));
        complete_with_error.insert("Error".into(), plist::Value::String("Failure".into()));
        assert!(matches!(
            classify_completion_update(&complete_with_error, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));

        let mut complete_with_invalid_percent =
            response(Some(plist::Value::String("Complete".into())));
        complete_with_invalid_percent
            .insert("PercentComplete".into(), plist::Value::Integer(99.into()));
        assert!(matches!(
            classify_completion_update(
                &complete_with_invalid_percent,
                MutationKind::ApplicationInstall,
            ),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));
    }

    #[test]
    fn accepts_only_observed_installation_proxy_progress_states() {
        assert_eq!(INSTALLATION_PROXY_PROGRESS_STATUSES.len(), 12);
        for status in INSTALLATION_PROXY_PROGRESS_STATUSES {
            assert!(
                matches!(
                    classify_completion_update(
                        &response(Some(plist::Value::String((*status).into()))),
                        MutationKind::ApplicationInstall,
                    ),
                    Ok(CompletionUpdate::Progress(None))
                ),
                "status {status} should be accepted as known progress"
            );
        }
    }

    #[test]
    fn unknown_missing_and_malformed_statuses_remain_unknown() {
        let cases = [
            response(None),
            response(Some(plist::Value::Boolean(true))),
            response(Some(plist::Value::String(String::new()))),
            response(Some(plist::Value::String("CopyingApplication".into()))),
            response(Some(plist::Value::String("FutureStatus".into()))),
        ];
        for response in cases {
            assert!(matches!(
                classify_completion_update(&response, MutationKind::ApplicationInstall),
                Err(IdeviceError::MutationOutcomeUnknown {
                    reason: MutationUnknownReason::MalformedAcknowledgement,
                    ..
                })
            ));
        }
    }

    #[test]
    fn malformed_and_contradictory_responses_are_unknown() {
        let cases = [
            response(None),
            response(Some(plist::Value::Boolean(true))),
            response(Some(plist::Value::String(String::new()))),
        ];
        for response in cases {
            assert!(matches!(
                classify_completion_update(&response, MutationKind::ApplicationInstall),
                Err(IdeviceError::MutationOutcomeUnknown { .. })
            ));
        }

        let mut contradictory = response(Some(plist::Value::String("Complete".into())));
        contradictory.insert("Error".into(), plist::Value::String("failed".into()));
        assert!(matches!(
            classify_completion_update(&contradictory, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));
    }

    #[test]
    fn explicit_failure_and_invalid_progress_do_not_report_success() {
        assert!(matches!(
            classify_completion_update(
                &response(Some(plist::Value::String("Failed".into()))),
                MutationKind::ApplicationInstall,
            ),
            Err(IdeviceError::InstallationProxy(
                InstallationProxyError::OperationFailed(_)
            ))
        ));

        let mut invalid_percent = response(Some(plist::Value::String("ExtractingPackage".into())));
        invalid_percent.insert("PercentComplete".into(), plist::Value::Integer(101.into()));
        assert!(matches!(
            classify_completion_update(&invalid_percent, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::MalformedAcknowledgement,
                ..
            })
        ));

        let mut progress_at_complete =
            response(Some(plist::Value::String("ExtractingPackage".into())));
        progress_at_complete.insert("PercentComplete".into(), plist::Value::Integer(100.into()));
        assert!(matches!(
            classify_completion_update(&progress_at_complete, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));

        let mut malformed_percent =
            response(Some(plist::Value::String("ExtractingPackage".into())));
        malformed_percent.insert("PercentComplete".into(), plist::Value::String("15".into()));
        assert!(matches!(
            classify_completion_update(&malformed_percent, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::MalformedAcknowledgement,
                ..
            })
        ));

        for status in INSTALLATION_PROXY_FAILURE_STATUSES {
            assert!(matches!(
                classify_completion_update(
                    &response(Some(plist::Value::String((*status).into()))),
                    MutationKind::ApplicationInstall,
                ),
                Err(IdeviceError::InstallationProxy(
                    InstallationProxyError::OperationFailed(_)
                ))
            ));
        }
    }

    #[test]
    fn contradictory_and_malformed_error_fields_do_not_confirm_completion() {
        let mut progress_with_error =
            response(Some(plist::Value::String("ExtractingPackage".into())));
        progress_with_error.insert("Error".into(), plist::Value::String("Failure".into()));
        assert!(matches!(
            classify_completion_update(&progress_with_error, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));

        let mut description_without_error = response(None);
        description_without_error.insert(
            "ErrorDescription".into(),
            plist::Value::String("synthetic failure".into()),
        );
        assert!(matches!(
            classify_completion_update(
                &description_without_error,
                MutationKind::ApplicationInstall
            ),
            Err(IdeviceError::InstallationProxy(
                InstallationProxyError::OperationFailed(_)
            ))
        ));

        let mut contradictory_description = response(Some(plist::Value::String("Complete".into())));
        contradictory_description.insert(
            "ErrorDescription".into(),
            plist::Value::String("synthetic failure".into()),
        );
        assert!(matches!(
            classify_completion_update(
                &contradictory_description,
                MutationKind::ApplicationInstall
            ),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));

        let mut unknown_status_error = response(Some(plist::Value::String("FutureStatus".into())));
        unknown_status_error.insert("Error".into(), plist::Value::String("failure".into()));
        assert!(matches!(
            classify_completion_update(&unknown_status_error, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::MalformedAcknowledgement,
                ..
            })
        ));

        let mut malformed_error = response(Some(plist::Value::String("Failed".into())));
        malformed_error.insert("Error".into(), plist::Value::Boolean(true));
        assert!(matches!(
            classify_completion_update(&malformed_error, MutationKind::ApplicationInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::MalformedAcknowledgement,
                ..
            })
        ));
    }

    #[tokio::test]
    async fn premature_eof_and_truncated_acknowledgements_remain_unknown() {
        for truncated in [false, true] {
            let (client, mut server) = tokio::io::duplex(4096);
            let responder = tokio::spawn(async move {
                read_frame(&mut server).await;
                if truncated {
                    server
                        .write_all(&100u32.to_be_bytes())
                        .await
                        .expect("write truncated length");
                    server
                        .write_all(b"<plist>")
                        .await
                        .expect("write truncated body");
                }
                // Closing after submission or an incomplete response leaves the
                // external mutation outcome unknown.
            });

            let mut client =
                InstallationProxyClient::new(Idevice::new(Box::new(client), "synthetic"));
            assert!(matches!(
                client.install("PublicStaging/synthetic.ipa", None).await,
                Err(IdeviceError::MutationOutcomeUnknown {
                    kind: MutationKind::ApplicationInstall,
                    reason: MutationUnknownReason::ResponseLost,
                })
            ));
            responder.await.expect("synthetic response-loss peer");
        }
    }

    #[tokio::test]
    async fn explicit_device_error_is_not_downgraded_to_response_loss() {
        let (client, mut server) = tokio::io::duplex(4096);
        let mut failure = Dictionary::new();
        failure.insert(
            "Error".into(),
            plist::Value::String("ApplicationVerificationFailed".into()),
        );
        failure.insert(
            "ErrorDescription".into(),
            plist::Value::String("synthetic detail".into()),
        );
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, plist::Value::Dictionary(failure)).await;
        });

        let mut client = InstallationProxyClient::new(Idevice::new(Box::new(client), "synthetic"));
        let result = client.install("PublicStaging/synthetic.ipa", None).await;
        assert!(matches!(
            result,
            Err(IdeviceError::InstallationProxy(
                InstallationProxyError::OperationFailed(message)
            )) if message == "device rejected the operation"
        ));
        responder.await.expect("synthetic rejection peer");
    }

    #[tokio::test]
    async fn production_watcher_rejects_regressing_progress() {
        let (client, mut server) = tokio::io::duplex(4096);
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            for percent in [20u64, 10u64] {
                let mut progress = response(Some(plist::Value::String("ExtractingPackage".into())));
                progress.insert(
                    "PercentComplete".into(),
                    plist::Value::Integer(percent.into()),
                );
                write_frame(&mut server, plist::Value::Dictionary(progress)).await;
            }
        });

        let mut client = InstallationProxyClient::new(Idevice::new(Box::new(client), "synthetic"));
        assert!(matches!(
            client.install("PublicStaging/synthetic.ipa", None).await,
            Err(IdeviceError::MutationOutcomeUnknown {
                kind: MutationKind::ApplicationInstall,
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
            })
        ));
        responder.await.expect("synthetic progress peer");
    }

    #[tokio::test]
    async fn complete_response_is_the_only_success_from_the_production_watcher() {
        let (client, mut server) = tokio::io::duplex(4096);
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(
                &mut server,
                plist::Value::Dictionary(response(Some(plist::Value::String("Complete".into())))),
            )
            .await;
        });

        let mut client = InstallationProxyClient::new(Idevice::new(Box::new(client), "synthetic"));
        assert!(
            client
                .install("PublicStaging/synthetic.ipa", None)
                .await
                .is_ok()
        );
        responder.await.expect("synthetic completion peer");
    }

    #[tokio::test]
    async fn cancellation_after_submission_does_not_return_success() {
        let (client, mut server) = tokio::io::duplex(4096);
        let (submitted, was_submitted) = tokio::sync::oneshot::channel();
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            let _ = submitted.send(());
            std::future::pending::<()>().await;
        });

        let mut client = InstallationProxyClient::new(Idevice::new(Box::new(client), "synthetic"));
        let operation =
            tokio::spawn(async move { client.install("PublicStaging/synthetic.ipa", None).await });
        was_submitted
            .await
            .expect("mutation submitted before cancellation");
        operation.abort();
        let result = operation.await;
        assert!(result.is_err_and(|error| error.is_cancelled()));
        responder.abort();
    }
}

#[cfg(feature = "rsd")]
impl crate::RsdService for InstallationProxyClient {
    fn rsd_service_name() -> std::borrow::Cow<'static, str> {
        crate::obf!("com.apple.mobile.installation_proxy.shim.remote")
    }
    async fn from_stream(stream: Box<dyn crate::ReadWrite>) -> Result<Self, crate::IdeviceError> {
        let mut idevice = crate::Idevice::new(stream, "");
        idevice.rsd_checkin().await?;
        Ok(Self::new(idevice))
    }
}
