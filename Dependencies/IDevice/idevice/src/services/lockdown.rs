//! iOS Lockdown Service Client
//!
//! Provides functionality for interacting with the lockdown service on iOS devices,
//! which is the primary service for device management and service discovery.

use plist::Value;

use crate::{Idevice, IdeviceError, IdeviceService, ServiceTransportPolicy, obf, pairing_file};

/// Validates the standard Lockdown acknowledgement envelope used by operations whose
/// compatibility reference calls `lockdown_check_result`. `Result` is optional on newer
/// devices, but when supplied only the exact `Success` token is accepted.
fn validate_lockdown_result(
    response: &plist::Dictionary,
    expected_requests: &[&str],
) -> Result<(), IdeviceError> {
    match response.get("Request") {
        Some(Value::String(request)) if expected_requests.contains(&request.as_str()) => {}
        Some(Value::String(_)) => {
            return Err(IdeviceError::UnexpectedResponse(
                "Lockdown response Request does not match the operation".into(),
            ));
        }
        Some(_) => {
            return Err(IdeviceError::UnexpectedResponse(
                "Lockdown response Request is not a string".into(),
            ));
        }
        None => {
            return Err(IdeviceError::UnexpectedResponse(
                "Lockdown response is missing Request".into(),
            ));
        }
    }

    if response.contains_key("Error") {
        return Err(IdeviceError::UnexpectedResponse(
            "Lockdown response contains Error".into(),
        ));
    }

    if let Some(result) = response.get("Result") {
        match result {
            Value::String(value) if value == "Success" => {}
            Value::String(value) if value == "Failure" => {
                return Err(IdeviceError::UnexpectedResponse(
                    "Lockdown response reports Failure".into(),
                ));
            }
            Value::String(_) => {
                return Err(IdeviceError::UnexpectedResponse(
                    "Lockdown response Result is unrecognized".into(),
                ));
            }
            _ => {
                return Err(IdeviceError::UnexpectedResponse(
                    "Lockdown response Result is not a string".into(),
                ));
            }
        }
    }

    Ok(())
}

fn service_tls_enabled(
    response: &plist::Dictionary,
    policy: ServiceTransportPolicy,
) -> Result<bool, IdeviceError> {
    match response.get("EnableServiceSSL") {
        Some(Value::Boolean(true)) => Ok(true),
        Some(Value::Boolean(false))
            if policy == ServiceTransportPolicy::PlaintextExplicitlyPermitted =>
        {
            Ok(false)
        }
        Some(Value::Boolean(false)) => Err(IdeviceError::UnexpectedResponse(
            "EnableServiceSSL is false for a TLS-required service route".into(),
        )),
        Some(_) => Err(IdeviceError::UnexpectedResponse(
            "EnableServiceSSL is not a boolean in StartService response".into(),
        )),
        None if policy == ServiceTransportPolicy::PlaintextExplicitlyPermitted => Ok(false),
        None => Err(IdeviceError::UnexpectedResponse(
            "missing EnableServiceSSL in StartService response for a TLS-required service route"
                .into(),
        )),
    }
}

fn parse_service_port(response: &plist::Dictionary) -> Result<u16, IdeviceError> {
    let port = match response.get("Port") {
        Some(Value::Integer(port)) => port.as_unsigned().ok_or_else(|| {
            IdeviceError::UnexpectedResponse(
                "Port is not an unsigned integer in StartService response".into(),
            )
        })?,
        Some(_) => {
            return Err(IdeviceError::UnexpectedResponse(
                "Port is not an integer in StartService response".into(),
            ));
        }
        None => {
            return Err(IdeviceError::UnexpectedResponse(
                "missing Port in StartService response".into(),
            ));
        }
    };

    let port = u16::try_from(port).map_err(|_| {
        IdeviceError::UnexpectedResponse(
            "Port is outside the valid 1..=65535 range in StartService response".into(),
        )
    })?;
    if port == 0 {
        return Err(IdeviceError::UnexpectedResponse(
            "Port is zero in StartService response".into(),
        ));
    }
    Ok(port)
}

fn parse_start_service_response(
    response: &plist::Dictionary,
    policy: ServiceTransportPolicy,
) -> Result<(u16, bool), IdeviceError> {
    validate_start_service_response(response)?;
    let tls_enabled = service_tls_enabled(response, policy)?;
    let port = parse_service_port(response)?;
    Ok((port, tls_enabled))
}

/// Validates Lockdown's success envelope before interpreting endpoint fields.
///
/// `Result` is optional in the protocol implementation used as the compatibility reference
/// (iOS 5+ replies may omit it), but when present only the exact `Success` value is affirmative.
/// The `Status` key has no established StartService meaning in the pinned protocol references;
/// accepting it as a success signal would invent semantics, so its presence is rejected.
fn validate_start_service_response(response: &plist::Dictionary) -> Result<(), IdeviceError> {
    validate_lockdown_result(response, &["StartService"])?;

    if response.contains_key("Status") {
        return Err(IdeviceError::UnexpectedResponse(
            "Status is not defined for StartService in the pinned protocol references".into(),
        ));
    }

    Ok(())
}

/// Client for interacting with the iOS lockdown service
///
/// This is the primary service for device management and provides:
/// - Access to device information and settings
/// - Service discovery and port allocation
/// - Session management and security
#[derive(Debug)]
pub struct LockdownClient {
    /// The underlying device connection with established lockdown service
    pub idevice: crate::Idevice,
    pub session_id: Option<String>,
}

#[cfg(feature = "rsd")]
impl crate::RsdService for LockdownClient {
    fn rsd_service_name() -> std::borrow::Cow<'static, str> {
        crate::obf!("com.apple.mobile.lockdown.remote.trusted")
    }
    async fn from_stream(stream: Box<dyn crate::ReadWrite>) -> Result<Self, crate::IdeviceError> {
        let mut idevice = crate::Idevice::new(stream, "");
        idevice.rsd_checkin().await?;
        Ok(Self::new(idevice))
    }
}

impl IdeviceService for LockdownClient {
    /// Returns the lockdown service name as registered with the device
    fn service_name() -> std::borrow::Cow<'static, str> {
        obf!("com.apple.mobile.lockdown")
    }

    /// Establishes a connection to the lockdown service
    ///
    /// # Arguments
    /// * `provider` - Device connection provider
    ///
    /// # Returns
    /// A connected `LockdownClient` instance
    ///
    /// # Errors
    /// Returns `IdeviceError` if connection fails
    async fn connect(
        provider: &dyn crate::provider::IdeviceProvider,
    ) -> Result<Self, IdeviceError> {
        let idevice = provider.connect(Self::LOCKDOWND_PORT).await?;
        Ok(Self::new(idevice))
    }

    async fn from_stream(idevice: Idevice) -> Result<Self, crate::IdeviceError> {
        Ok(Self::new(idevice))
    }
}

impl LockdownClient {
    /// The default TCP port for the lockdown service
    pub const LOCKDOWND_PORT: u16 = 62078;

    /// Creates a new lockdown client from an existing device connection
    ///
    /// # Arguments
    /// * `idevice` - Pre-established device connection
    pub fn new(idevice: Idevice) -> Self {
        Self {
            idevice,
            session_id: None,
        }
    }

    /// Retrieves a specific value from the device
    ///
    /// # Arguments
    /// * `value` - The name of the value to retrieve (e.g., "DeviceName")
    ///
    /// # Returns
    /// The requested value as a plist Value
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The requested value doesn't exist
    /// - The response is malformed
    ///
    /// # Example
    /// ```rust
    /// let device_name = client.get_value("DeviceName").await?;
    /// println!("Device name: {:?}", device_name);
    /// ```
    pub async fn get_value(
        &mut self,
        key: Option<&str>,
        domain: Option<&str>,
    ) -> Result<Value, IdeviceError> {
        let request = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "GetValue",
            "Key":? key,
            "Domain":? domain
        });
        self.idevice.send_plist(request).await?;
        let message: plist::Dictionary = self.idevice.read_plist().await?;
        validate_lockdown_result(&message, &["GetValue"])?;
        match message.get("Value") {
            Some(m) => Ok(m.to_owned()),
            None => Err(IdeviceError::UnexpectedResponse(
                "missing Value in GetValue response".into(),
            )),
        }
    }

    /// Sets a value on the device
    ///
    /// # Arguments
    /// * `key` - The key to set
    /// * `value` - The plist value to set
    /// * `domain` - An optional domain to set by
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - Communication fails
    /// - The response is malformed
    ///
    /// # Example
    /// ```rust
    /// client.set_value("EnableWifiDebugging", true.into(), Some("com.apple.mobile.wireless_lockdown".to_string())).await?;
    /// ```
    pub async fn set_value(
        &mut self,
        key: impl Into<String>,
        value: Value,
        domain: Option<&str>,
    ) -> Result<(), IdeviceError> {
        let key = key.into();

        let req = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "SetValue",
            "Key": key,
            "Value": value,
            "Domain":? domain
        });

        self.idevice.send_plist(req).await?;
        let response = self.idevice.read_plist().await?;
        validate_lockdown_result(&response, &["SetValue"])?;

        Ok(())
    }

    /// Removes a value on the device
    ///
    /// Sends a lockdown `RemoveValue` request. Wire format matches Apple's
    /// `AMDeviceRemoveValue`: `{ "Request": "RemoveValue", "Domain"?: domain, "Key": key }`.
    ///
    /// # Arguments
    /// * `key` - The key to remove
    /// * `domain` - An optional domain to remove from
    ///
    /// # Errors
    /// Returns `IdeviceError` if communication fails or the device replies with an `Error`
    pub async fn remove_value(
        &mut self,
        key: impl Into<String>,
        domain: Option<&str>,
    ) -> Result<(), IdeviceError> {
        let key = key.into();

        let req = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "RemoveValue",
            "Key": key,
            "Domain":? domain
        });

        self.idevice.send_plist(req).await?;
        let response: plist::Dictionary = self.idevice.read_plist().await?;
        validate_lockdown_result(&response, &["RemoveValue"])?;

        Ok(())
    }

    /// Unpairs the host from the device
    ///
    /// Sends a lockdown `Unpair` request carrying the host pair-record identity.
    ///
    /// Note this only removes the pairing from the device side. The host-side pairing record
    /// (stored by usbmuxd) should be removed separately via
    /// [`crate::usbmuxd::UsbmuxdConnection::delete_pair_record`].
    ///
    /// # Arguments
    /// * `host_id` - The `HostID` from the pairing record (see
    ///   [`crate::pairing_file::PairingFile::host_id`])
    ///
    /// # Errors
    /// Returns `IdeviceError` if communication fails or the device replies with an `Error`.
    pub async fn unpair(&mut self, host_id: impl Into<String>) -> Result<(), IdeviceError> {
        let host_id = host_id.into();

        let req = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "Unpair",
            "PairRecord": {
                "HostID": host_id
            }
        });

        self.idevice.send_plist(req).await?;
        let response: plist::Dictionary = self.idevice.read_plist().await?;
        // Some device firmware replies with a ValidatePair Request to Unpair; the pinned
        // libimobiledevice implementation intentionally accepts that response.
        validate_lockdown_result(&response, &["Unpair", "ValidatePair"])?;

        Ok(())
    }

    /// Starts a secure TLS session with the device
    ///
    /// # Arguments
    /// * `pairing_file` - Contains the device's identity and certificates
    ///
    /// # Returns
    /// `Ok(legacy)` on successful session establishment, where `legacy` indicates
    /// whether the device is running iOS < 5 and requires legacy TLS settings
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - No connection is established
    /// - The session request is denied
    /// - TLS handshake fails
    pub async fn start_session(
        &mut self,
        pairing_file: &pairing_file::PairingFile,
    ) -> Result<bool, IdeviceError> {
        if self.idevice.socket.is_none() {
            return Err(IdeviceError::NoEstablishedConnection);
        }

        let legacy = self
            .get_value(Some("ProductVersion"), None)
            .await
            .ok()
            .as_ref()
            .and_then(|x| x.as_string())
            .and_then(|x| x.split(".").next())
            .and_then(|x| x.parse::<u8>().ok())
            .map(|x| x < 5)
            .unwrap_or(false);

        let request = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "StartSession",
            "HostID": pairing_file.host_id.clone(),
            "SystemBUID": pairing_file.system_buid.clone()

        });
        self.idevice.send_plist(request).await?;

        let response = self.idevice.read_plist().await?;
        validate_lockdown_result(&response, &["StartSession"])?;
        match response.get("EnableSessionSSL") {
            Some(plist::Value::Boolean(enable)) => {
                if !enable {
                    return Err(IdeviceError::UnexpectedResponse(
                        "EnableSessionSSL is false in StartSession response".into(),
                    ));
                }
            }
            _ => {
                return Err(IdeviceError::UnexpectedResponse(
                    "missing EnableSessionSSL in StartSession response".into(),
                ));
            }
        }

        // Keep the identifier local until TLS authentication succeeds. A failed handshake
        // consumes the stream and must not leave a stale session handle on this client.
        let session_id = response
            .get("SessionID")
            .and_then(|v| v.as_string())
            .map(String::from);

        self.idevice.start_session(pairing_file, legacy).await?;
        self.session_id = session_id;
        Ok(legacy)
    }

    /// Stops the secure lockdown session previously started with [`start_session`](Self::start_session).
    ///
    /// Sends a lockdown `StopSession` request carrying the `SessionID` the device returned when the
    /// session was started. Note this does NOT tear down the TLS socket in place, the caller is
    /// expected to drop the connection.
    ///
    /// # Errors
    /// Returns `IdeviceError` if communication fails or the device replies with an `Error`.
    pub async fn stop_session(&mut self) -> Result<(), IdeviceError> {
        let mut req = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "StopSession"
        });
        if let (Some(id), plist::Value::Dictionary(d)) = (&self.session_id, &mut req) {
            d.insert("SessionID".into(), plist::Value::String(id.clone()));
        }

        self.idevice.send_plist(req).await?;
        let response: plist::Dictionary = self.idevice.read_plist().await?;
        validate_lockdown_result(&response, &["StopSession"])?;

        self.session_id = None;
        Ok(())
    }

    /// Requests to start a service on the device
    ///
    /// # Arguments
    /// * `identifier` - The service identifier (e.g., "com.apple.debugserver")
    ///
    /// # Returns
    /// A tuple containing:
    /// - The port number where the service is available
    /// - A boolean indicating whether SSL should be used
    ///
    /// # Errors
    /// Returns `IdeviceError` if:
    /// - The service cannot be started
    /// - The response is malformed
    /// - The requested service doesn't exist
    pub async fn start_service(
        &mut self,
        identifier: impl Into<String>,
    ) -> Result<(u16, bool), IdeviceError> {
        self.start_service_with_policy(identifier.into(), None, ServiceTransportPolicy::TlsRequired)
            .await
    }

    /// Requests to start a service, optionally presenting an escrow keybag so the device unlocks
    /// its data protection for the service session.
    ///
    /// This mirrors Apple's `AMDeviceSecureStartService` with `UnlockEscrowBag = true`: the
    /// `StartService` lockdown request gains an `EscrowBag` key. Without it the device leaves data
    /// protection locked, so a service that must write protection-class files (mobilebackup2
    /// restore of an *encrypted* backup, house_arrest) fails device-side with
    /// "setting protection class (device locked?)" (MBErrorDomain 208). Non-protected data is
    /// unaffected, which is why a non-encrypted restore succeeds without the escrow bag.
    ///
    /// # Arguments
    /// * `identifier` - The service identifier (e.g., "com.apple.mobilebackup2")
    /// * `escrow_bag` - The device's escrow keybag from the pairing record; `None` behaves exactly
    ///   like [`start_service`](Self::start_service).
    pub async fn start_service_with_escrow(
        &mut self,
        identifier: impl Into<String>,
        escrow_bag: Option<Vec<u8>>,
    ) -> Result<(u16, bool), IdeviceError> {
        self.start_service_with_policy(
            identifier.into(),
            escrow_bag,
            ServiceTransportPolicy::TlsRequired,
        )
        .await
    }

    /// Starts a service under the conjunction of its service and route policy.
    /// This internal boundary is used by `IdeviceService::connect` after both
    /// the service type and provider have made their policy explicit.
    pub(crate) async fn start_service_with_policy(
        &mut self,
        identifier: impl Into<String>,
        escrow_bag: Option<Vec<u8>>,
        policy: ServiceTransportPolicy,
    ) -> Result<(u16, bool), IdeviceError> {
        let identifier = identifier.into();
        let mut req = crate::plist!({
            "Request": "StartService",
            "Service": identifier,
        });
        if let (Some(bag), plist::Value::Dictionary(d)) = (escrow_bag, &mut req) {
            d.insert("EscrowBag".into(), plist::Value::Data(bag));
        }
        self.idevice.send_plist(req).await?;
        let response = self.idevice.read_plist().await?;

        parse_start_service_response(&response, policy)
    }

    /// Generates a pairing file and sends it to the device for trusting.
    /// Note that this does NOT save the file to usbmuxd's cache. That's a responsibility of the
    /// caller.
    /// Note that this function is computationally heavy in a debug build.
    ///
    /// # Arguments
    /// * `host_id` - The host ID, in the form of a UUID. Typically generated from the host name
    /// * `system_buid` - UUID fetched from usbmuxd. Doesn't appear to affect function.
    ///
    /// # Returns
    /// The newly generated pairing record
    ///
    /// # Errors
    /// Returns `IdeviceError`
    #[cfg(feature = "pair")]
    pub async fn pair(
        &mut self,
        host_id: impl Into<String>,
        system_buid: impl Into<String>,
        host_name: Option<&str>,
    ) -> Result<crate::pairing_file::PairingFile, IdeviceError> {
        let host_id = host_id.into();
        let system_buid = system_buid.into();

        let (req, mut pair_record, private_key) = self
            .build_pair_request(&host_id, &system_buid, host_name)
            .await?;

        loop {
            self.idevice.send_plist(req.clone()).await?;
            match self.idevice.read_plist().await {
                Ok(escrow) => {
                    validate_lockdown_result(&escrow, &["Pair"])?;
                    pair_record.insert(
                        "HostPrivateKey".into(),
                        plist::Value::Data(private_key.clone()),
                    );
                    if let Some(escrow) = escrow.get("EscrowBag").and_then(|x| x.as_data()) {
                        pair_record.insert("EscrowBag".into(), plist::Value::Data(escrow.to_vec()));
                    }

                    let p = crate::pairing_file::PairingFile::from_value(
                        &plist::Value::Dictionary(pair_record),
                    )?;

                    break Ok(p);
                }
                Err(IdeviceError::PairingDialogResponsePending) => {
                    crate::time::sleep(std::time::Duration::from_secs(1)).await;
                }
                Err(e) => break Err(e),
            }
        }
    }

    /// Builds the lockdown `Pair` request and the accompanying host pair record.
    ///
    /// This fetches the device public key and WiFi MAC, generates the pairing certificates, and
    /// assembles the pair record (WITHOUT `HostPrivateKey`, which is inserted only after the device
    /// accepts the pairing) plus the outgoing request.
    ///
    /// # Returns
    /// A tuple of `(request, pair_record_without_host_private_key, ca_private_key)`.
    #[cfg(feature = "pair")]
    async fn build_pair_request(
        &mut self,
        host_id: &str,
        system_buid: &str,
        host_name: Option<&str>,
    ) -> Result<(plist::Value, plist::Dictionary, Vec<u8>), IdeviceError> {
        let pub_key = self.get_value(Some("DevicePublicKey"), None).await?;
        let pub_key = match pub_key.as_data().map(|x| x.to_vec()) {
            Some(p) => p,
            None => {
                tracing::warn!("Did not get public key data response");
                return Err(IdeviceError::UnexpectedResponse(
                    "missing DevicePublicKey data in pair response".into(),
                ));
            }
        };

        let wifi_mac = self.get_value(Some("WiFiAddress"), None).await?;
        let wifi_mac = match wifi_mac.as_string() {
            Some(w) => w,
            None => {
                tracing::warn!("Did not get WiFiAddress string");
                return Err(IdeviceError::UnexpectedResponse(
                    "missing WiFiAddress string in pair response".into(),
                ));
            }
        };

        let ca = crate::ca::generate_certificates(&pub_key, None).unwrap();
        let pair_record = crate::plist!(dict {
            "DevicePublicKey": pub_key,
            "DeviceCertificate": ca.dev_cert,
            "HostCertificate": ca.host_cert.clone(),
            "HostID": host_id,
            "RootCertificate": ca.host_cert,
            "RootPrivateKey": ca.private_key.clone(),
            "WiFiMACAddress": wifi_mac,
            "SystemBUID": system_buid,
        });

        let req = crate::plist!({
            "Label": self.idevice.label.clone(),
            "Request": "Pair",
            "HostName":? host_name,
            "PairRecord": pair_record.clone(),
            "ProtocolVersion": "2",
            "PairingOptions": {
                "ExtendedPairingErrors": true
            }
        });

        Ok((req, pair_record, ca.private_key))
    }

    /// Attempts to pair with the device exactly ONCE, without looping or sleeping.
    ///
    /// Unlike [`LockdownClient::pair`], this does NOT block on
    /// [`IdeviceError::PairingDialogResponsePending`]: the pending/denied/password-protected
    /// errors are propagated directly to the caller so it can drive its own retry/UI flow (e.g.
    /// showing a "Trust This Computer" prompt). The lockdown "Error" field is mapped to the
    /// corresponding [`IdeviceError`] variant by `read_plist`.
    ///
    /// Note that this does NOT save the file to usbmuxd's cache. That's a responsibility of the
    /// caller.
    ///
    /// # Arguments
    /// * `host_id` - The host ID, in the form of a UUID. Typically generated from the host name
    /// * `system_buid` - UUID fetched from usbmuxd. Doesn't appear to affect function.
    ///
    /// # Returns
    /// The newly generated pairing record on success.
    ///
    /// # Errors
    /// Returns `IdeviceError`, including `PairingDialogResponsePending`, `UserDeniedPairing`, and
    /// `PasswordProtected` surfaced directly from the device.
    #[cfg(feature = "pair")]
    pub async fn pair_once(
        &mut self,
        host_id: impl Into<String>,
        system_buid: impl Into<String>,
        host_name: Option<&str>,
    ) -> Result<crate::pairing_file::PairingFile, IdeviceError> {
        let host_id = host_id.into();
        let system_buid = system_buid.into();

        let (req, mut pair_record, private_key) = self
            .build_pair_request(&host_id, &system_buid, host_name)
            .await?;

        self.idevice.send_plist(req).await?;
        // Propagates Err(PairingDialogResponsePending)/UserDeniedPairing/PasswordProtected etc.
        let escrow = self.idevice.read_plist().await?;
        validate_lockdown_result(&escrow, &["Pair"])?;

        pair_record.insert("HostPrivateKey".into(), plist::Value::Data(private_key));
        if let Some(escrow) = escrow.get("EscrowBag").and_then(|x| x.as_data()) {
            pair_record.insert("EscrowBag".into(), plist::Value::Data(escrow.to_vec()));
        }

        crate::pairing_file::PairingFile::from_value(&plist::Value::Dictionary(pair_record))
    }

    /// Tell the device to enter recovery mode
    pub async fn enter_recovery(&mut self) -> Result<(), IdeviceError> {
        self.idevice
            .send_plist(crate::plist!({
                "Request": "EnterRecovery"
            }))
            .await?;

        let res = self.idevice.read_plist().await?;

        validate_lockdown_result(&res, &["EnterRecovery"])
    }
}

#[cfg(test)]
mod bst_dev_0032_tests {
    use super::*;
    use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

    fn framed(value: Value) -> Vec<u8> {
        let mut payload = Vec::new();
        value.to_writer_xml(&mut payload).expect("serialize plist");
        let mut bytes = (payload.len() as u32).to_be_bytes().to_vec();
        bytes.extend_from_slice(&payload);
        bytes
    }

    fn port_response(port: Option<Value>) -> plist::Dictionary {
        let mut response = plist::Dictionary::new();
        response.insert("Request".into(), Value::String("StartService".into()));
        response.insert("EnableServiceSSL".into(), Value::Boolean(true));
        if let Some(port) = port {
            response.insert("Port".into(), port);
        }
        response
    }

    fn unsigned_port(value: u64) -> Value {
        Value::Integer(value.into())
    }

    #[test]
    fn lockdown_completion_requires_matching_request_and_exact_optional_result() {
        let mut response = plist::Dictionary::new();
        response.insert("Request".into(), Value::String("StopSession".into()));
        assert!(validate_lockdown_result(&response, &["StopSession"]).is_ok());

        response.insert("Result".into(), Value::String("Success".into()));
        assert!(validate_lockdown_result(&response, &["StopSession"]).is_ok());

        for invalid_result in [
            Value::String("Failure".into()),
            Value::String("Unknown".into()),
            Value::Boolean(true),
        ] {
            let mut invalid = response.clone();
            invalid.insert("Result".into(), invalid_result);
            assert!(matches!(
                validate_lockdown_result(&invalid, &["StopSession"]),
                Err(IdeviceError::UnexpectedResponse(_))
            ));
        }

        let mut with_error = response.clone();
        with_error.insert("Error".into(), Value::String("InvalidHostID".into()));
        assert!(validate_lockdown_result(&with_error, &["StopSession"]).is_err());

        let mut wrong_request = response.clone();
        wrong_request.insert("Request".into(), Value::String("StartService".into()));
        assert!(validate_lockdown_result(&wrong_request, &["StopSession"]).is_err());
        assert!(validate_lockdown_result(&response, &["Unpair", "ValidatePair"]).is_err());

        let mut firmware_unpair_reply = response;
        firmware_unpair_reply.insert("Request".into(), Value::String("ValidatePair".into()));
        assert!(
            validate_lockdown_result(&firmware_unpair_reply, &["Unpair", "ValidatePair"]).is_ok()
        );
    }

    async fn read_frame(reader: &mut (impl AsyncRead + Unpin)) {
        let mut length = [0u8; 4];
        reader
            .read_exact(&mut length)
            .await
            .expect("request frame length");
        let mut payload = vec![0; u32::from_be_bytes(length) as usize];
        reader
            .read_exact(&mut payload)
            .await
            .expect("request frame");
    }

    async fn write_frame(writer: &mut (impl AsyncWrite + Unpin), value: Value) {
        writer
            .write_all(&framed(value))
            .await
            .expect("write response frame");
    }

    fn get_value_response(
        request: Option<Value>,
        result: Option<Value>,
        value: Option<Value>,
    ) -> Value {
        let mut response = plist::Dictionary::new();
        if let Some(request) = request {
            response.insert("Request".into(), request);
        }
        if let Some(result) = result {
            response.insert("Result".into(), result);
        }
        if let Some(value) = value {
            response.insert("Value".into(), value);
        }
        Value::Dictionary(response)
    }

    async fn run_get_value_response(response: Value) -> Result<Value, IdeviceError> {
        let (client, mut server) = tokio::io::duplex(64 * 1024);
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, response).await;
        });

        let mut lockdown = LockdownClient::new(Idevice::new(Box::new(client), "synthetic"));
        let result = lockdown.get_value(Some("UniqueDeviceID"), None).await;
        responder.await.expect("synthetic Lockdown responder");
        result
    }

    #[tokio::test]
    async fn get_value_accepts_valid_optional_result_and_nested_values() {
        let scalar = Value::String("synthetic-device-id".into());
        assert_eq!(
            run_get_value_response(get_value_response(
                Some(Value::String("GetValue".into())),
                None,
                Some(scalar.clone()),
            ))
            .await
            .unwrap(),
            scalar
        );

        let nested = Value::Dictionary(plist::Dictionary::from_iter([
            (
                String::from("ProductType"),
                Value::String("SyntheticPhone1,1".into()),
            ),
            (
                String::from("BuildVersion"),
                Value::String("SyntheticBuild".into()),
            ),
        ]));
        assert_eq!(
            run_get_value_response(get_value_response(
                Some(Value::String("GetValue".into())),
                Some(Value::String("Success".into())),
                Some(nested.clone()),
            ))
            .await
            .unwrap(),
            nested
        );
    }

    #[tokio::test]
    async fn get_value_rejects_invalid_envelopes_even_when_value_is_present() {
        let value = Value::String("synthetic-value".into());
        let mut explicit_error = match get_value_response(
            Some(Value::String("GetValue".into())),
            Some(Value::String("Failure".into())),
            Some(value.clone()),
        ) {
            Value::Dictionary(response) => response,
            _ => unreachable!(),
        };
        explicit_error.insert("Error".into(), Value::String("DeviceLocked".into()));

        let mut malformed_error = match get_value_response(
            Some(Value::String("GetValue".into())),
            None,
            Some(value.clone()),
        ) {
            Value::Dictionary(response) => response,
            _ => unreachable!(),
        };
        malformed_error.insert("Error".into(), Value::Array(vec![value.clone()]));

        let mut unknown_result = match get_value_response(
            Some(Value::String("GetValue".into())),
            Some(Value::String("Success".into())),
            Some(value.clone()),
        ) {
            Value::Dictionary(response) => response,
            _ => unreachable!(),
        };
        unknown_result.insert("Result".into(), Value::String("Maybe".into()));

        let mut malformed_result = match get_value_response(
            Some(Value::String("GetValue".into())),
            None,
            Some(value.clone()),
        ) {
            Value::Dictionary(response) => response,
            _ => unreachable!(),
        };
        malformed_result.insert("Result".into(), Value::Boolean(true));

        let cases = [
            (Value::Dictionary(explicit_error), "DeviceLocked"),
            (Value::Dictionary(malformed_error), "unexpected"),
            (
                get_value_response(
                    Some(Value::String("GetValue".into())),
                    Some(Value::String("Failure".into())),
                    Some(value.clone()),
                ),
                "unexpected",
            ),
            (Value::Dictionary(unknown_result), "unexpected"),
            (Value::Dictionary(malformed_result), "unexpected"),
            (
                get_value_response(None, None, Some(value.clone())),
                "unexpected",
            ),
            (
                get_value_response(
                    Some(Value::String("SetValue".into())),
                    None,
                    Some(value.clone()),
                ),
                "unexpected",
            ),
            (
                get_value_response(Some(Value::String("GetValue".into())), None, None),
                "unexpected",
            ),
            (Value::String("not-a-dictionary".into()), "malformed"),
            (
                get_value_response(Some(Value::Integer(7.into())), None, Some(value.clone())),
                "unexpected",
            ),
        ];

        for (response, expected) in cases {
            let result = run_get_value_response(response).await;
            match expected {
                "DeviceLocked" => assert!(matches!(result, Err(IdeviceError::DeviceLocked))),
                "malformed" => assert!(result.is_err()),
                _ => assert!(matches!(result, Err(IdeviceError::UnexpectedResponse(_)))),
            }
        }
    }

    #[tokio::test]
    async fn get_value_redacts_device_diagnostics_and_preserves_cached_identity() {
        let sensitive = "synthetic-sensitive-device-diagnostic";
        let mut response = match get_value_response(
            Some(Value::String("GetValue".into())),
            None,
            Some(Value::String("untrusted-other-device".into())),
        ) {
            Value::Dictionary(response) => response,
            _ => unreachable!(),
        };
        response.insert("Error".into(), Value::String("DeviceLocked".into()));
        response.insert("Result".into(), Value::String("Success".into()));
        response.insert("ErrorDescription".into(), Value::String(sensitive.into()));
        response.insert("DetailedError".into(), Value::String(sensitive.into()));

        let (client, mut server) = tokio::io::duplex(64 * 1024);
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, Value::Dictionary(response)).await;
        });

        let mut device = Idevice::new(Box::new(client), "synthetic");
        device.set_udid("last-good-device");
        let mut lockdown = LockdownClient::new(device);
        let error = lockdown
            .get_value(Some("UniqueDeviceID"), None)
            .await
            .expect_err("device error must reject Value");
        responder.await.expect("synthetic Lockdown responder");

        assert!(matches!(error, IdeviceError::DeviceLocked));
        assert!(!format!("{error:?} {error}").contains(sensitive));
        assert_eq!(lockdown.idevice.udid(), Some("last-good-device"));
    }

    #[test]
    fn validates_start_service_ports_without_narrowing() {
        assert_eq!(
            parse_service_port(&port_response(Some(unsigned_port(1)))).unwrap(),
            1
        );
        assert_eq!(
            parse_service_port(&port_response(Some(unsigned_port(u16::MAX as u64)))).unwrap(),
            u16::MAX
        );

        let invalid = [
            port_response(Some(unsigned_port(0))),
            port_response(Some(unsigned_port(65_536))),
            port_response(Some(unsigned_port(u64::MAX))),
            port_response(Some(Value::Integer((-1).into()))),
            port_response(Some(Value::Real(1.0))),
            port_response(Some(Value::String("62078".into()))),
            port_response(Some(Value::Boolean(true))),
            port_response(None),
        ];
        for response in invalid {
            assert!(matches!(
                parse_service_port(&response),
                Err(IdeviceError::UnexpectedResponse(_))
            ));
        }
    }

    #[test]
    fn start_service_accepts_optional_result_but_requires_exact_request_and_success() {
        let without_result = port_response(Some(unsigned_port(1)));
        assert_eq!(
            parse_start_service_response(&without_result, ServiceTransportPolicy::TlsRequired)
                .unwrap(),
            (1, true)
        );

        let mut success = port_response(Some(unsigned_port(65535)));
        success.insert("Result".into(), Value::String("Success".into()));
        assert_eq!(
            parse_start_service_response(&success, ServiceTransportPolicy::TlsRequired).unwrap(),
            (65535, true)
        );

        let mut missing_request = port_response(Some(unsigned_port(1)));
        missing_request.remove("Request");
        let mut wrong_request = port_response(Some(unsigned_port(1)));
        wrong_request.insert("Request".into(), Value::String("GetValue".into()));
        for response in [missing_request, wrong_request] {
            assert!(matches!(
                parse_start_service_response(&response, ServiceTransportPolicy::TlsRequired),
                Err(IdeviceError::UnexpectedResponse(_))
            ));
        }
    }

    #[test]
    fn start_service_rejects_error_failure_malformed_and_ambiguous_envelopes() {
        let mut explicit_error = port_response(Some(unsigned_port(1)));
        explicit_error.insert("Error".into(), Value::String("InvalidService".into()));

        let mut empty_error = port_response(Some(unsigned_port(1)));
        empty_error.insert("Error".into(), Value::String(String::new()));

        let mut malformed_error = port_response(Some(unsigned_port(1)));
        malformed_error.insert("Error".into(), Value::Array(Vec::new()));

        let mut numeric_error = port_response(Some(unsigned_port(1)));
        numeric_error.insert("Error".into(), unsigned_port(1));

        let mut failure = port_response(Some(unsigned_port(1)));
        failure.insert("Result".into(), Value::String("Failure".into()));

        let mut malformed_result = port_response(Some(unsigned_port(1)));
        malformed_result.insert("Result".into(), Value::Boolean(true));

        let mut unknown_result = port_response(Some(unsigned_port(1)));
        unknown_result.insert("Result".into(), Value::String("Maybe".into()));

        let mut contradictory = port_response(Some(unsigned_port(1)));
        contradictory.insert("Result".into(), Value::String("Success".into()));
        contradictory.insert("Error".into(), Value::String("InvalidService".into()));

        let mut unexpected_status = port_response(Some(unsigned_port(1)));
        unexpected_status.insert("Status".into(), Value::String("Success".into()));

        for response in [
            explicit_error,
            empty_error,
            malformed_error,
            numeric_error,
            failure,
            malformed_result,
            unknown_result,
            contradictory,
            unexpected_status,
        ] {
            assert!(matches!(
                parse_start_service_response(&response, ServiceTransportPolicy::TlsRequired),
                Err(IdeviceError::UnexpectedResponse(_))
            ));
        }
    }

    #[test]
    fn transport_policy_requires_both_route_and_service_opt_in_for_plaintext() {
        use ServiceTransportPolicy::{PlaintextExplicitlyPermitted as Plaintext, TlsRequired};

        assert_eq!(TlsRequired.combine(TlsRequired), TlsRequired);
        assert_eq!(TlsRequired.combine(Plaintext), TlsRequired);
        assert_eq!(Plaintext.combine(TlsRequired), TlsRequired);
        assert_eq!(Plaintext.combine(Plaintext), Plaintext);

        let tls_true = [
            (Some(Value::Boolean(true)), TlsRequired),
            (Some(Value::Boolean(true)), Plaintext),
        ];
        for (flag, policy) in tls_true {
            let mut response = plist::Dictionary::new();
            response.insert("EnableServiceSSL".into(), flag.unwrap());
            assert!(service_tls_enabled(&response, policy).unwrap());
        }

        for flag in [Some(Value::Boolean(false)), None] {
            let mut response = plist::Dictionary::new();
            if let Some(flag) = flag.clone() {
                response.insert("EnableServiceSSL".into(), flag);
            }
            assert!(matches!(
                service_tls_enabled(&response, TlsRequired),
                Err(IdeviceError::UnexpectedResponse(_))
            ));
            assert!(!service_tls_enabled(&response, Plaintext).unwrap());
        }

        let mut malformed = plist::Dictionary::new();
        malformed.insert("EnableServiceSSL".into(), Value::String("true".into()));
        assert!(matches!(
            service_tls_enabled(&malformed, TlsRequired),
            Err(IdeviceError::UnexpectedResponse(_))
        ));
        assert!(matches!(
            service_tls_enabled(&malformed, Plaintext),
            Err(IdeviceError::UnexpectedResponse(_))
        ));
    }

    #[tokio::test]
    async fn start_service_rejects_invalid_port_before_returning_a_service_endpoint() {
        let (client, mut server) = tokio::io::duplex(4096);
        let response = Value::Dictionary(port_response(Some(unsigned_port(65_536))));
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, response).await;
        });

        let mut lockdown = LockdownClient::new(Idevice::new(Box::new(client), "synthetic"));
        assert!(matches!(
            lockdown.start_service("com.example.synthetic").await,
            Err(IdeviceError::UnexpectedResponse(_))
        ));
        responder.await.expect("synthetic Lockdown responder");
    }

    #[tokio::test]
    async fn start_service_preserves_device_error_and_never_returns_its_valid_port() {
        let (client, mut server) = tokio::io::duplex(4096);
        let mut response = port_response(Some(unsigned_port(62078)));
        response.insert("Error".into(), Value::String("DeviceLocked".into()));
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, Value::Dictionary(response)).await;
        });

        let mut lockdown = LockdownClient::new(Idevice::new(Box::new(client), "synthetic"));
        assert!(matches!(
            lockdown.start_service("com.example.synthetic").await,
            Err(IdeviceError::DeviceLocked)
        ));
        responder.await.expect("synthetic Lockdown responder");
    }

    #[tokio::test]
    async fn start_service_rejects_a_non_dictionary_response() {
        let (client, mut server) = tokio::io::duplex(4096);
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, Value::Array(Vec::new())).await;
        });

        let mut lockdown = LockdownClient::new(Idevice::new(Box::new(client), "synthetic"));
        assert!(
            lockdown
                .start_service("com.example.synthetic")
                .await
                .is_err()
        );
        responder.await.expect("synthetic Lockdown responder");
    }

    #[cfg(all(feature = "openssl", not(feature = "rustls")))]
    fn synthetic_pairing_file() -> pairing_file::PairingFile {
        use openssl::{
            asn1::Asn1Time,
            hash::MessageDigest,
            pkey::PKey,
            rsa::Rsa,
            x509::{X509, X509NameBuilder},
        };

        let private_key = PKey::from_rsa(Rsa::generate(2048).expect("synthetic RSA key"))
            .expect("synthetic private key");
        let mut name = X509NameBuilder::new().expect("synthetic certificate name");
        name.append_entry_by_text("CN", "synthetic").unwrap();
        let name = name.build();
        let mut builder = X509::builder().expect("synthetic certificate builder");
        builder.set_version(2).unwrap();
        builder.set_subject_name(&name).unwrap();
        builder.set_issuer_name(&name).unwrap();
        builder.set_pubkey(&private_key).unwrap();
        builder
            .set_not_before(&Asn1Time::days_from_now(0).unwrap())
            .unwrap();
        builder
            .set_not_after(&Asn1Time::days_from_now(30).unwrap())
            .unwrap();
        builder.sign(&private_key, MessageDigest::sha256()).unwrap();
        let certificate = builder.build();

        pairing_file::PairingFile {
            device_certificate: certificate.clone(),
            host_private_key: private_key.clone(),
            host_certificate: certificate.clone(),
            root_private_key: private_key.clone(),
            root_certificate: certificate,
            system_buid: "synthetic-buid".into(),
            host_id: "synthetic-host".into(),
            escrow_bag: None,
            wifi_mac_address: "00:00:00:00:00:00".into(),
            udid: Some("synthetic-udid".into()),
        }
    }

    #[cfg(all(feature = "openssl", not(feature = "rustls")))]
    #[tokio::test]
    async fn failed_start_session_does_not_retain_a_stale_session_id_or_stream() {
        let (client, mut server) = tokio::io::duplex(4096);
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            let mut product_version = plist::Dictionary::new();
            product_version.insert("Value".into(), Value::String("17.0".into()));
            write_frame(&mut server, Value::Dictionary(product_version)).await;

            read_frame(&mut server).await;
            let mut session = plist::Dictionary::new();
            session.insert("Request".into(), Value::String("StartSession".into()));
            session.insert("EnableSessionSSL".into(), Value::Boolean(true));
            session.insert(
                "SessionID".into(),
                Value::String("synthetic-session".into()),
            );
            write_frame(&mut server, Value::Dictionary(session)).await;
            drop(server);
        });

        let mut lockdown = LockdownClient::new(Idevice::new(Box::new(client), "synthetic"));
        assert!(
            lockdown
                .start_session(&synthetic_pairing_file())
                .await
                .is_err()
        );
        assert!(lockdown.session_id.is_none());
        assert!(lockdown.idevice.socket.is_none());
        responder.await.expect("synthetic Lockdown responder");
    }

    #[tokio::test]
    async fn explicitly_permitted_plaintext_policy_requires_both_boundaries() {
        let (client, mut server) = tokio::io::duplex(4096);
        let mut response = port_response(Some(unsigned_port(1)));
        response.insert("EnableServiceSSL".into(), Value::Boolean(false));
        let responder = tokio::spawn(async move {
            read_frame(&mut server).await;
            write_frame(&mut server, Value::Dictionary(response)).await;
        });

        let mut lockdown = LockdownClient::new(Idevice::new(Box::new(client), "synthetic"));
        let endpoint = lockdown
            .start_service_with_policy(
                "com.example.synthetic",
                None,
                ServiceTransportPolicy::PlaintextExplicitlyPermitted,
            )
            .await
            .expect("policy-authorized plaintext endpoint");
        assert_eq!(endpoint, (1, false));
        responder.await.expect("synthetic Lockdown responder");
    }
}

impl From<Idevice> for LockdownClient {
    /// Converts an existing device connection into a lockdown client
    fn from(value: Idevice) -> Self {
        Self::new(value)
    }
}
