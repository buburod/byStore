//! iOS Mobile Installation Agent (misagent) Client
//!
//! Provides functionality for interacting with the misagent service on iOS devices,
//! which manages provisioning profiles and certificates.

use tracing::warn;

use crate::{Idevice, IdeviceError, IdeviceService, MutationKind, MutationUnknownReason, obf};

fn validate_mutation_response(
    response: &plist::Dictionary,
    kind: MutationKind,
) -> Result<(), IdeviceError> {
    if response.contains_key("Error") || response.contains_key("ErrorDescription") {
        return Err(IdeviceError::MutationOutcomeUnknown {
            kind,
            reason: MutationUnknownReason::ContradictoryAcknowledgement,
        });
    }

    let status = response
        .get("Status")
        .and_then(plist::Value::as_unsigned_integer)
        .ok_or(IdeviceError::MutationOutcomeUnknown {
            kind,
            reason: MutationUnknownReason::MalformedAcknowledgement,
        })?;

    if status == 0 {
        Ok(())
    } else {
        Err(IdeviceError::MisagentFailure)
    }
}

/// Client for interacting with the iOS misagent service
///
/// The misagent service handles:
/// - Installation of provisioning profiles
/// - Removal of provisioning profiles
/// - Querying installed profiles
#[derive(Debug)]
pub struct MisagentClient {
    /// The underlying device connection with established misagent service
    pub idevice: Idevice,
}

#[cfg(feature = "rsd")]
impl crate::RsdService for MisagentClient {
    fn rsd_service_name() -> std::borrow::Cow<'static, str> {
        obf!("com.apple.misagent.shim.remote")
    }

    async fn from_stream(stream: Box<dyn crate::ReadWrite>) -> Result<Self, IdeviceError> {
        let mut stream = Idevice::new(stream, "");
        stream.rsd_checkin().await?;
        Ok(Self::new(stream))
    }
}

impl IdeviceService for MisagentClient {
    /// Returns the misagent service name as registered with lockdownd
    fn service_name() -> std::borrow::Cow<'static, str> {
        obf!("com.apple.misagent")
    }

    async fn from_stream(idevice: Idevice) -> Result<Self, crate::IdeviceError> {
        Ok(Self::new(idevice))
    }
}

impl MisagentClient {
    /// Creates a new misagent client from an existing device connection
    ///
    /// # Arguments
    /// * `idevice` - Pre-established device connection
    pub fn new(idevice: Idevice) -> Self {
        Self { idevice }
    }

    /// Installs a provisioning profile on the device
    ///
    /// # Arguments
    /// * `profile` - The provisioning profile data to install
    ///
    /// # Returns
    /// `Ok(())` on successful installation
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The profile is invalid
    /// - Installation is not permitted
    ///
    /// # Example
    /// ```rust
    /// let profile_data = std::fs::read("profile.mobileprovision")?;
    /// client.install(profile_data).await?;
    /// ```
    pub async fn install(&mut self, profile: Vec<u8>) -> Result<(), IdeviceError> {
        let req = crate::plist!({
            "MessageType": "Install",
            "Profile": profile,
            "ProfileType": "Provisioning"
        });

        let kind = MutationKind::ProvisioningProfileInstall;
        self.idevice.send_mutation_plist(req, kind).await?;

        let res =
            self.idevice
                .read_plist()
                .await
                .map_err(|_| IdeviceError::MutationOutcomeUnknown {
                    kind,
                    reason: MutationUnknownReason::ResponseLost,
                })?;
        validate_mutation_response(&res, kind)
    }

    /// Removes a provisioning profile from the device
    ///
    /// # Arguments
    /// * `id` - The UUID of the profile to remove
    ///
    /// # Returns
    /// `Ok(())` on successful removal
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The profile doesn't exist
    /// - Removal is not permitted
    ///
    /// # Example
    /// ```rust
    /// client.remove("asdf").await?;
    /// ```
    pub async fn remove(&mut self, id: &str) -> Result<(), IdeviceError> {
        let req = crate::plist!({
            "MessageType": "Remove",
            "ProfileID": id,
            "ProfileType": "Provisioning"
        });

        let kind = MutationKind::ProvisioningProfileRemove;
        self.idevice.send_mutation_plist(req, kind).await?;

        let res =
            self.idevice
                .read_plist()
                .await
                .map_err(|_| IdeviceError::MutationOutcomeUnknown {
                    kind,
                    reason: MutationUnknownReason::ResponseLost,
                })?;
        validate_mutation_response(&res, kind)
    }

    /// Retrieves all provisioning profiles from the device
    ///
    /// # Returns
    /// A vector containing raw profile data for each installed profile
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The response is malformed
    ///
    /// # Example
    /// ```rust
    /// let profiles = client.copy_all().await?;
    /// for profile in profiles {
    ///     println!("Profile size: {} bytes", profile.len());
    /// }
    /// ```
    pub async fn copy_all(&mut self) -> Result<Vec<Vec<u8>>, IdeviceError> {
        self.copy_all_bounded(u32::MAX, usize::MAX).await
    }

    pub async fn copy_all_bounded(
        &mut self, max_reply_bytes: u32, max_items: usize,
    ) -> Result<Vec<Vec<u8>>, IdeviceError> {
        let req = crate::plist!({
            "MessageType": "CopyAll",
            "ProfileType": "Provisioning"
        });

        self.idevice.send_plist(req).await?;

        let mut res = self.idevice.read_plist_bounded(max_reply_bytes).await?;
        if res.get("Status").is_some_and(|status| status.as_unsigned_integer() != Some(0)) {
            return Err(IdeviceError::MisagentFailure);
        }
        match res.remove("Payload") {
            Some(plist::Value::Array(a)) if a.len() <= max_items => {
                let mut res = Vec::with_capacity(a.len());
                for profile in a {
                    if let Some(profile) = profile.into_data() {
                        res.push(profile);
                    } else {
                        warn!("Misagent CopyAll did not return data plists");
                        return Err(IdeviceError::UnexpectedResponse(
                            "CopyAll Payload array contains non-data entry".into(),
                        ));
                    }
                }
                Ok(res)
            }
            _ => {
                warn!("Did not get a payload of provisioning profiles as an array");
                Err(IdeviceError::UnexpectedResponse(
                    "missing Payload array in CopyAll response".into(),
                ))
            }
        }
    }
}

#[cfg(all(test, feature = "misagent"))]
mod tests {
    use super::*;

    fn response(status: Option<plist::Value>) -> plist::Dictionary {
        let mut response = plist::Dictionary::new();
        if let Some(status) = status {
            response.insert("Status".into(), status);
        }
        response
    }

    #[test]
    fn only_unsigned_zero_status_is_profile_mutation_success() {
        assert!(
            validate_mutation_response(
                &response(Some(plist::Value::Integer(0.into()))),
                MutationKind::ProvisioningProfileInstall,
            )
            .is_ok()
        );

        assert!(matches!(
            validate_mutation_response(
                &response(Some(plist::Value::Integer(7.into()))),
                MutationKind::ProvisioningProfileInstall,
            ),
            Err(IdeviceError::MisagentFailure)
        ));
    }

    #[test]
    fn missing_wrong_typed_and_negative_statuses_remain_unknown() {
        for response in [
            response(None),
            response(Some(plist::Value::String("0".into()))),
            response(Some(plist::Value::Integer((-1).into()))),
        ] {
            assert!(matches!(
                validate_mutation_response(&response, MutationKind::ProvisioningProfileInstall),
                Err(IdeviceError::MutationOutcomeUnknown {
                    reason: MutationUnknownReason::MalformedAcknowledgement,
                    ..
                })
            ));
        }
    }

    #[test]
    fn contradictory_error_fields_cannot_override_success_status() {
        let mut response = response(Some(plist::Value::Integer(0.into())));
        response.insert("Error".into(), plist::Value::String("failure".into()));
        assert!(matches!(
            validate_mutation_response(&response, MutationKind::ProvisioningProfileInstall),
            Err(IdeviceError::MutationOutcomeUnknown {
                reason: MutationUnknownReason::ContradictoryAcknowledgement,
                ..
            })
        ));
    }
}
