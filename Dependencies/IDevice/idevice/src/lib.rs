#![cfg_attr(docsrs, doc = include_str!("../README.md"))]
#![warn(missing_debug_implementations)]
#![warn(missing_copy_implementations)]
// Jackson Coxson

#[cfg(feature = "pair")]
mod ca;
pub mod cursor;
pub mod darwin_errno;
#[cfg(feature = "_http")]
pub mod http;
#[cfg(feature = "mdns")]
pub mod mdns;
mod obfuscation;
pub mod pairing_file;
pub mod provider;
#[cfg(feature = "remote_pairing")]
pub mod remote_pairing;
#[cfg(feature = "rustls")]
mod sni;
#[cfg(feature = "tunnel_tcp_stack")]
pub mod tcp;
#[cfg(feature = "tss")]
pub mod tss;
#[cfg(feature = "tunneld")]
pub mod tunneld;
#[cfg(feature = "usbmuxd")]
pub mod usbmuxd;
pub mod utils;
#[cfg(feature = "xpc")]
pub mod xpc;

pub mod services;
pub use services::*;

/// Time primitives that work across native and wasm32-unknown-unknown.
///
/// On native targets this is `tokio::time`. On wasm32 we route to `wasmtimer`
/// because `tokio::time` panics at runtime there (no timer backend).
#[allow(unused_imports)]
pub(crate) mod time {
    #[cfg(not(target_arch = "wasm32"))]
    pub use tokio::time::*;
    #[cfg(target_arch = "wasm32")]
    pub use wasmtimer::std::Instant;
    #[cfg(target_arch = "wasm32")]
    pub use wasmtimer::tokio::*;
}

#[cfg(any(feature = "core_device_proxy", feature = "remote_pairing"))]
pub mod tunnel;

#[cfg(feature = "xpc")]
pub use xpc::RemoteXpcClient;

use plist_macro::{plist, pretty_print_dictionary, pretty_print_plist};
use provider::{IdeviceProvider, RsdProvider};
#[cfg(feature = "rustls")]
use rustls::{crypto::CryptoProvider, pki_types::ServerName};
use std::io::{self, BufWriter};
#[cfg(feature = "rustls")]
use std::sync::Arc;
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tracing::{debug, trace};

use crate::services::lockdown::LockdownClient;

/// A trait combining all required characteristics for a device communication socket
///
/// This serves as a convenience trait for any type that can be used as an asynchronous
/// read/write socket for device communication. Combines common async I/O traits with
/// thread safety and debugging requirements.
///
/// Tokio's TcpStream and UnixStream implement this trait.
pub trait ReadWrite: AsyncRead + AsyncWrite + Unpin + Send + Sync + std::fmt::Debug {}

// Blanket implementation for any compatible type
impl<T: AsyncRead + AsyncWrite + Unpin + Send + Sync + std::fmt::Debug> ReadWrite for T {}

/// Authorization policy for the transport opened after Lockdown StartService.
///
/// The Lockdown response is still validated against this policy. Plaintext is
/// accepted only when both the selected service and connection provider opt in.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ServiceTransportPolicy {
    /// Require the service connection to establish paired TLS.
    TlsRequired,
    /// Permit a service connection without TLS when the peer explicitly reports
    /// `EnableServiceSSL = false` or omits the field.
    PlaintextExplicitlyPermitted,
}

impl ServiceTransportPolicy {
    pub(crate) fn combine(self, route: Self) -> Self {
        match (self, route) {
            (Self::PlaintextExplicitlyPermitted, Self::PlaintextExplicitlyPermitted) => {
                Self::PlaintextExplicitlyPermitted
            }
            _ => Self::TlsRequired,
        }
    }
}

/// Interface for services that can be connected to on an iOS device
///
/// Implement this trait to define new services that can be accessed through the
/// device connection protocol.
pub trait IdeviceService: Sized {
    /// Returns the service name as advertised by the device
    fn service_name() -> std::borrow::Cow<'static, str>;

    /// Returns the policy for this service's separate connection. The secure
    /// default preserves source compatibility while refusing unqualified
    /// plaintext; a service must opt in explicitly to permit it.
    fn service_transport_policy() -> ServiceTransportPolicy {
        ServiceTransportPolicy::TlsRequired
    }

    /// Establishes a connection to this service
    ///
    /// # Arguments
    /// * `provider` - The device provider that can supply connections
    ///
    // From the docs
    // │ │ ├╴  use of `async fn` in public traits is discouraged as auto trait bounds cannot be specified
    // │ │ │    you can suppress this lint if you plan to use the trait only in your own code, or do not care about auto traits like `Send` on the `Future`
    // │ │ │    `#[warn(async_fn_in_trait)]` on by default rustc (async_fn_in_trait) [66, 5]
    #[allow(async_fn_in_trait)]
    async fn connect(provider: &dyn IdeviceProvider) -> Result<Self, IdeviceError> {
        let mut lockdown = LockdownClient::connect(provider).await?;

        // Freeze one pairing record for the entire Lockdown/service connection.
        // A provider that changes records while awaits are in flight must not
        // silently switch the certificate authority between the two sessions.
        let pairing_file = provider.get_pairing_file().await?;
        let legacy = lockdown.start_session(&pairing_file).await?;
        // Best-effort fetch UDID for downstream defaults (e.g., MobileBackup2 Target/Source identifiers)
        let udid_value = match lockdown.get_value(Some("UniqueDeviceID"), None).await {
            Ok(v) => v.as_string().map(|s| s.to_string()),
            Err(_) => None,
        };

        if pairing_file
            .udid
            .as_deref()
            .zip(udid_value.as_deref())
            .is_some_and(|(paired, observed)| paired != observed)
        {
            return Err(IdeviceError::UnexpectedResponse(
                "Lockdown device identity does not match the pairing record".into(),
            ));
        }

        let service_name = Self::service_name();
        let transport_policy = Self::service_transport_policy()
            .combine(provider.service_transport_policy(service_name.as_ref()));
        let (port, ssl) = lockdown
            .start_service_with_policy(service_name, None, transport_policy)
            .await?;

        let mut idevice = provider.connect(port).await?;
        if ssl {
            idevice.start_session(&pairing_file, legacy).await?;
        }

        if let Some(udid) = udid_value {
            idevice.set_udid(udid);
        }

        Self::from_stream(idevice).await
    }

    #[allow(async_fn_in_trait)]
    async fn from_stream(idevice: Idevice) -> Result<Self, IdeviceError>;
}

#[cfg(feature = "rsd")]
pub trait RsdService: Sized {
    fn rsd_service_name() -> std::borrow::Cow<'static, str>;
    fn from_stream(
        stream: Box<dyn ReadWrite>,
    ) -> impl std::future::Future<Output = Result<Self, IdeviceError>> + Send;
    fn connect_rsd(
        provider: &mut impl RsdProvider,
        handshake: &mut rsd::RsdHandshake,
    ) -> impl std::future::Future<Output = Result<Self, IdeviceError>>
    where
        Self: crate::RsdService,
    {
        handshake.connect(provider)
    }
}

/// Type alias for boxed device connection sockets
///
/// Used to enable dynamic dispatch of different connection types while maintaining
/// the required ReadWrite characteristics.
pub type IdeviceSocket = Box<dyn ReadWrite>;

/// Installs a process-default rustls [`CryptoProvider`] matching the selected
/// crypto backend (`ring` / `aws-lc` / `rustcrypto`), unless one is already
/// installed.
///
/// When more than one backend feature is enabled, the priority is
/// `ring` > `aws-lc` > `rustcrypto`. `rustcrypto` is pure Rust and works on
/// every target (including wasm32), while `ring`/`aws-lc` require a C toolchain.
pub(crate) fn ensure_default_crypto_provider() {
    #[cfg(all(
        feature = "rustls",
        any(feature = "ring", feature = "aws-lc", feature = "rustcrypto")
    ))]
    {
        if CryptoProvider::get_default().is_none() {
            // rust-analyzer will choke on this block, don't worry about it
            let crypto_provider: CryptoProvider = {
                #[cfg(feature = "ring")]
                {
                    #[cfg(any(feature = "aws-lc", feature = "rustcrypto"))]
                    tracing::warn!(
                        "Multiple crypto backends selected; using ring (priority ring > aws-lc > rustcrypto)"
                    );
                    debug!("Using ring crypto backend");
                    rustls::crypto::ring::default_provider()
                }

                #[cfg(all(feature = "aws-lc", not(feature = "ring")))]
                {
                    #[cfg(feature = "rustcrypto")]
                    tracing::warn!(
                        "Multiple crypto backends selected; using aws-lc (priority ring > aws-lc > rustcrypto)"
                    );
                    debug!("Using aws-lc crypto backend");
                    rustls::crypto::aws_lc_rs::default_provider()
                }

                #[cfg(all(feature = "rustcrypto", not(any(feature = "ring", feature = "aws-lc"))))]
                {
                    debug!("Using rustls-rustcrypto (pure Rust) crypto backend");
                    rustls_rustcrypto::provider()
                }
            };

            if let Err(e) = CryptoProvider::install_default(crypto_provider) {
                // For whatever reason, getting the default provider will return None on iOS at
                // random. Installing the default provider a second time will return an error, so
                // we will log it but not propogate it. An issue should be opened with rustls.
                tracing::error!("Failed to set crypto provider: {e:?}");
            }
        }
    }

    // `rustls` is enabled (directly, or by a rustls-based feature) but no rustls
    // provider backend was selected. openssl supplies no rustls provider, so this
    // only ever fires without it.
    #[cfg(all(
        feature = "rustls",
        not(any(feature = "ring", feature = "aws-lc", feature = "rustcrypto"))
    ))]
    compile_error!(
        "The `rustls` TLS backend is enabled but no crypto provider was selected. Enable one of `aws-lc`, `ring`, or `rustcrypto` (`rustcrypto` is pure Rust and the only option on wasm32)."
    );
}

/// Main handle for communicating with an iOS device
///
/// Manages the connection socket and provides methods for common device operations
/// and message exchange.
#[derive(Debug)]
pub struct Idevice {
    /// The underlying connection socket, boxed for dynamic dispatch
    socket: Option<Box<dyn ReadWrite>>,
    /// Unique label identifying this connection
    label: String,
    /// Cached device UDID for convenience in higher-level protocols
    udid: Option<String>,
}

/// The mutation whose device-side completion may require reconciliation.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MutationKind {
    ProvisioningProfileInstall,
    ProvisioningProfileRemove,
    ApplicationInstall,
    ApplicationUpgrade,
    ApplicationUninstall,
}

/// Why a submitted mutation cannot be reported as committed or failed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MutationUnknownReason {
    SubmissionUncertain,
    ResponseLost,
    MalformedAcknowledgement,
    ContradictoryAcknowledgement,
}

impl Idevice {
    /// Creates a new device connection handle
    ///
    /// # Arguments
    /// * `socket` - The established connection socket
    /// * `label` - Unique identifier for this connection
    pub fn new(socket: Box<dyn ReadWrite>, label: impl Into<String>) -> Self {
        Self {
            socket: Some(socket),
            label: label.into(),
            udid: None,
        }
    }

    pub fn get_socket(self) -> Option<Box<dyn ReadWrite>> {
        self.socket
    }

    /// Sets cached UDID
    pub fn set_udid(&mut self, udid: impl Into<String>) {
        self.udid = Some(udid.into());
    }

    /// Returns cached UDID if available
    pub fn udid(&self) -> Option<&str> {
        self.udid.as_deref()
    }

    /// Queries the device type
    ///
    /// Sends a QueryType request and parses the response
    ///
    /// # Returns
    /// The device type string on success
    ///
    /// # Errors
    /// Returns `IdeviceError` if communication fails or response is invalid
    pub async fn get_type(&mut self) -> Result<String, IdeviceError> {
        let req = plist!({
            "Label": self.label.clone(),
            "Request": "QueryType",
        });
        self.send_plist(req).await?;

        let message: plist::Dictionary = self.read_plist().await?;
        match message.get("Type") {
            Some(m) => Ok(plist::from_value(m)?),
            None => Err(IdeviceError::UnexpectedResponse(
                "missing Type in QueryType response".to_string(),
            )),
        }
    }

    /// Performs RSD (Remote Service Discovery) check-in procedure
    ///
    /// Establishes the basic service connection protocol
    ///
    /// # Errors
    /// Returns `IdeviceError` if the protocol sequence isn't followed correctly
    pub async fn rsd_checkin(&mut self) -> Result<(), IdeviceError> {
        let req = plist!({
            "Label": self.label.clone(),
            "ProtocolVersion": "2",
            "Request": "RSDCheckin",
        });

        self.send_plist(req).await?;
        let res = self.read_plist().await?;
        match res.get("Request").and_then(|x| x.as_string()) {
            Some(r) => {
                if r != "RSDCheckin" {
                    return Err(IdeviceError::UnexpectedResponse(
                        "RSDCheckin request field mismatch".to_string(),
                    ));
                }
            }
            None => {
                return Err(IdeviceError::UnexpectedResponse(
                    "missing Request field in RSDCheckin response".to_string(),
                ));
            }
        }

        let res = self.read_plist().await?;
        match res.get("Request").and_then(|x| x.as_string()) {
            Some(r) => {
                if r != "StartService" {
                    return Err(IdeviceError::UnexpectedResponse(
                        "StartService request field mismatch".to_string(),
                    ));
                }
            }
            None => {
                return Err(IdeviceError::UnexpectedResponse(
                    "missing Request field in StartService response".to_string(),
                ));
            }
        }

        Ok(())
    }

    /// Sends a plist-formatted message to the device
    ///
    /// # Arguments
    /// * `message` - The plist value to send
    ///
    /// # Errors
    /// Returns `IdeviceError` if serialization or transmission fails
    async fn send_plist(&mut self, message: plist::Value) -> Result<(), IdeviceError> {
        if let Some(socket) = &mut self.socket {
            // Plist payloads can contain escrow bags, pairing material and account/device data.
            // Keep diagnostics to protocol metadata and never serialize the payload into logs.
            debug!("Sending plist request");

            let buf = Vec::new();
            let mut writer = BufWriter::new(buf);
            message.to_writer_xml(&mut writer)?;
            let message = writer.into_inner().unwrap();
            let message = String::from_utf8(message)?;
            let len = message.len() as u32;
            socket.write_all(&len.to_be_bytes()).await?;
            socket.write_all(message.as_bytes()).await?;
            socket.flush().await?;
            Ok(())
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Sends a mutating plist without logging its payload. Once transport write
    /// begins, an error can follow a partial submission and therefore remains an
    /// unknown effect for the operation owner to reconcile.
    async fn send_mutation_plist(
        &mut self,
        message: plist::Value,
        kind: MutationKind,
    ) -> Result<(), IdeviceError> {
        let Some(socket) = &mut self.socket else {
            return Err(IdeviceError::NoEstablishedConnection);
        };

        let mut encoded = Vec::new();
        message.to_writer_xml(&mut encoded)?;
        let length = u32::try_from(encoded.len()).map_err(|_| IdeviceError::IntegerOverflow)?;
        let prefix = length.to_be_bytes();

        socket
            .write_all(&prefix)
            .await
            .map_err(|_| IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::SubmissionUncertain,
            })?;
        socket
            .write_all(&encoded)
            .await
            .map_err(|_| IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::SubmissionUncertain,
            })?;
        socket
            .flush()
            .await
            .map_err(|_| IdeviceError::MutationOutcomeUnknown {
                kind,
                reason: MutationUnknownReason::SubmissionUncertain,
            })?;

        Ok(())
    }

    /// Sends a binary plist-formatted message to the device
    ///
    /// # Arguments
    /// * `message` - The plist value to send
    ///
    /// # Errors
    /// Returns `IdeviceError` if serialization or transmission fails
    #[allow(dead_code)]
    async fn send_bplist(&mut self, message: plist::Value) -> Result<(), IdeviceError> {
        if let Some(socket) = &mut self.socket {
            debug!("Sending binary plist request");

            let buf = Vec::new();
            let mut writer = BufWriter::new(buf);
            message.to_writer_binary(&mut writer)?;
            let message = writer.into_inner().unwrap();
            let len = message.len() as u32;
            socket.write_all(&len.to_be_bytes()).await?;
            socket.write_all(&message).await?;
            socket.flush().await?;
            Ok(())
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Sends raw binary data to the device
    ///
    /// # Arguments
    /// * `message` - The bytes to send
    ///
    /// # Errors
    /// Returns `IdeviceError` if transmission fails
    pub async fn send_raw(&mut self, message: &[u8]) -> Result<(), IdeviceError> {
        self.send_raw_with_progress(message, |_| async {}, ()).await
    }

    /// Sends raw binary data via vectored I/O
    ///
    /// # Arguments
    /// * `bufs` - The buffers to send
    ///
    /// # Errors
    /// Returns `IdeviceError` if transmission fails
    pub async fn send_raw_vectored(
        &mut self,
        bufs: &[std::io::IoSlice<'_>],
    ) -> Result<(), IdeviceError> {
        if let Some(socket) = &mut self.socket {
            let mut curr_idx = 0;
            let mut curr_offset = 0;

            while curr_idx < bufs.len() {
                let mut iovec = Vec::new();
                let mut accumulated_len = 0;
                let max_chunk = 1024 * 64;

                // Add partial first slice
                let first_avail = bufs[curr_idx].len() - curr_offset;
                let to_take_first = std::cmp::min(first_avail, max_chunk);
                iovec.push(std::io::IoSlice::new(
                    &bufs[curr_idx][curr_offset..curr_offset + to_take_first],
                ));
                accumulated_len += to_take_first;

                // Add others up to max_chunk
                let mut temp_idx = curr_idx + 1;
                while temp_idx < bufs.len() && accumulated_len < max_chunk {
                    let needed = max_chunk - accumulated_len;
                    let avail = bufs[temp_idx].len();
                    let take = std::cmp::min(avail, needed);
                    iovec.push(std::io::IoSlice::new(&bufs[temp_idx][..take]));
                    accumulated_len += take;
                    temp_idx += 1;
                }

                let n = socket.write_vectored(&iovec).await?;
                if n == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "failed to write whole buffer",
                    )
                    .into());
                }

                // Advance cursor by n
                let mut advanced = n;
                while advanced > 0 && curr_idx < bufs.len() {
                    let available = bufs[curr_idx].len() - curr_offset;
                    if advanced < available {
                        curr_offset += advanced;
                        advanced = 0;
                    } else {
                        advanced -= available;
                        curr_idx += 1;
                        curr_offset = 0;
                    }
                }
            }
            socket.flush().await?;
            Ok(())
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Sends raw binary data with progress callbacks
    ///
    /// # Arguments
    /// * `message` - The bytes to send
    /// * `callback` - Progress callback invoked after each chunk
    /// * `state` - Arbitrary state passed to callback
    ///
    /// # Type Parameters
    /// * `Fut` - Future type returned by callback
    /// * `S` - Type of state passed to callback
    ///
    /// # Errors
    /// Returns `IdeviceError` if transmission fails
    pub async fn send_raw_with_progress<Fut, S>(
        &mut self,
        message: &[u8],
        callback: impl Fn(((usize, usize), S)) -> Fut,
        state: S,
    ) -> Result<(), IdeviceError>
    where
        Fut: std::future::Future<Output = ()>,
        S: Clone,
    {
        if let Some(socket) = &mut self.socket {
            let message_parts = message.chunks(1024 * 64);
            let part_len = message_parts.len() - 1;

            for (i, part) in message_parts.enumerate() {
                trace!("Writing {i}/{part_len}");
                socket.write_all(part).await?;
                callback(((i, part_len), state.clone())).await;
            }
            socket.flush().await?;
            Ok(())
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Reads exactly `len` bytes from the device
    ///
    /// # Arguments
    /// * `len` - Exact number of bytes to read
    ///
    /// # Returns
    /// The received bytes
    ///
    /// # Errors
    /// Returns `IdeviceError` if reading fails or connection is closed prematurely
    pub async fn read_raw(&mut self, len: usize) -> Result<Vec<u8>, IdeviceError> {
        if let Some(socket) = &mut self.socket {
            let mut buf = vec![0; len];
            socket.read_exact(&mut buf).await?;
            Ok(buf)
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Reads up to `max_size` bytes from the device
    ///
    /// # Arguments
    /// * `max_size` - Maximum number of bytes to read
    ///
    /// # Returns
    /// The received bytes (may be shorter than max_size)
    ///
    /// # Errors
    /// Returns `IdeviceError` if reading fails
    pub async fn read_any(&mut self, max_size: u32) -> Result<Vec<u8>, IdeviceError> {
        if let Some(socket) = &mut self.socket {
            let mut buf = vec![0; max_size as usize];
            let len = socket.read(&mut buf).await?;
            Ok(buf[..len].to_vec())
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Reads a plist-formatted message from the device
    ///
    /// # Returns
    /// The parsed plist dictionary
    ///
    /// # Errors
    /// Returns `IdeviceError` if reading, parsing fails, or device reports an error
    async fn read_plist(&mut self) -> Result<plist::Dictionary, IdeviceError> {
        self.read_plist_bounded(u32::MAX).await
    }

    /// The caller sets the largest reply it is prepared to allocate.
    pub(crate) async fn read_plist_bounded(&mut self, mut max_bytes: u32) -> Result<plist::Dictionary, IdeviceError> {
        self.read_plist_from_budget(&mut max_bytes).await
    }

    pub(crate) async fn read_plist_from_budget(&mut self, remaining: &mut u32) -> Result<plist::Dictionary, IdeviceError> {
        let res = self.read_plist_value_bounded(remaining).await?;
        let res: plist::Dictionary = plist::from_value(&res)?;
        // Responses can contain certificates, escrow material and private device data.
        debug!("Received plist response");

        if let Some(error) = device_error_from_response(&res)? {
            return Err(error);
        }
        Ok(res)
    }

    async fn read_plist_value(&mut self) -> Result<plist::Value, IdeviceError> {
        let mut remaining = u32::MAX;
        self.read_plist_value_bounded(&mut remaining).await
    }

    async fn read_plist_value_bounded(&mut self, remaining: &mut u32) -> Result<plist::Value, IdeviceError> {
        if let Some(socket) = &mut self.socket {
            debug!("Reading response size");
            let mut buf = [0u8; 4];
            socket.read_exact(&mut buf).await?;
            let len = u32::from_be_bytes(buf);
            *remaining = remaining.checked_sub(len).ok_or_else(||
                IdeviceError::UnexpectedResponse("plist reply exceeds its readback limit".into()))?;
            let mut buf = vec![0; len as usize];
            socket.read_exact(&mut buf).await?;
            let res: plist::Value = plist::from_bytes(&buf)?;
            Ok(res)
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Reads from the socket until `delimiter` is found, returning the data before it.
    ///
    /// `buffer` is owned by the caller and persists across calls. Any data read past the
    /// first delimiter is retained in `buffer`. The caller must reuse the same buffer for a given stream.
    #[cfg(feature = "syslog_relay")]
    async fn read_until_delim(
        &mut self,
        buffer: &mut bytes::BytesMut,
        delimiter: &[u8],
    ) -> Result<Option<bytes::BytesMut>, IdeviceError> {
        if let Some(socket) = &mut self.socket {
            let mut temp = [0u8; 1024];

            loop {
                // Check for the delimiter in data already buffered (including any
                // remainder carried over from a previous call) before reading more.
                if let Some(pos) = buffer.windows(delimiter.len()).position(|w| w == delimiter) {
                    let mut line = buffer.split_to(pos + delimiter.len());
                    line.truncate(line.len() - delimiter.len()); // remove delimiter
                    return Ok(Some(line));
                }

                let n = socket.read(&mut temp).await?;
                if n == 0 {
                    if buffer.is_empty() {
                        return Ok(None); // EOF and no data
                    } else {
                        // EOF but return partial data, draining the buffer so a
                        // subsequent call reports EOF.
                        return Ok(Some(buffer.split()));
                    }
                }

                buffer.extend_from_slice(&temp[..n]);
            }
        } else {
            Err(IdeviceError::NoEstablishedConnection)
        }
    }

    /// Upgrades the connection to TLS using device pairing credentials
    ///
    /// # Arguments
    /// * `pairing_file` - Contains the device's identity and certificates
    ///
    /// # Errors
    /// Returns `IdeviceError` if TLS handshake fails or credentials are invalid
    pub async fn start_session(
        &mut self,
        pairing_file: &pairing_file::PairingFile,
        legacy: bool,
    ) -> Result<(), IdeviceError> {
        #[cfg(feature = "rustls")]
        {
            if legacy {
                tracing::warn!(
                    "Compiled with rustls, but connecting to legacy device! rustls does not support old SSL, this will fail."
                );
            }

            ensure_default_crypto_provider();
            let config = sni::create_client_config(pairing_file)?;
            let connector = tokio_rustls::TlsConnector::from(Arc::new(config));

            let socket = self
                .socket
                .take()
                .ok_or(IdeviceError::NoEstablishedConnection)?;
            let server_name = ServerName::try_from("Device").map_err(|_| {
                IdeviceError::UnexpectedResponse("invalid Lockdown TLS server name".into())
            })?;
            let socket = connector.connect(server_name, socket).await?;

            self.socket = Some(Box::new(socket));

            Ok(())
        }
        #[cfg(all(feature = "openssl", not(feature = "rustls")))]
        {
            let mut connector =
                openssl::ssl::SslConnector::builder(openssl::ssl::SslMethod::tls())?;
            connector
                .cert_store_mut()
                .add_cert(pairing_file.root_certificate.clone())?;
            if legacy {
                connector.set_min_proto_version(Some(openssl::ssl::SslVersion::SSL3))?;
                connector.set_max_proto_version(Some(openssl::ssl::SslVersion::TLS1))?;
                connector.set_cipher_list("ALL:!aNULL:!eNULL:@SECLEVEL=0")?;
                connector.set_options(openssl::ssl::SslOptions::ALLOW_UNSAFE_LEGACY_RENEGOTIATION);
            }

            let mut connector = connector
                .build()
                .configure()?
                // Pairing authenticates the exact leaf certificate below; the
                // protocol does not define a DNS name for Lockdown devices.
                .verify_hostname(false)
                .into_ssl("Device")?;

            connector.set_certificate(&pairing_file.host_certificate)?;
            connector.set_private_key(&pairing_file.host_private_key)?;
            connector.set_verify(openssl::ssl::SslVerifyMode::PEER);
            let socket = self
                .socket
                .take()
                .ok_or(IdeviceError::NoEstablishedConnection)?;
            let mut ssl_stream = tokio_openssl::SslStream::new(connector, socket)?;
            std::pin::Pin::new(&mut ssl_stream).connect().await?;

            if ssl_stream.ssl().verify_result() != openssl::x509::X509VerifyResult::OK {
                return Err(IdeviceError::UnexpectedResponse(
                    "paired device certificate chain verification failed".into(),
                ));
            }
            let peer_certificate = ssl_stream.ssl().peer_certificate().ok_or_else(|| {
                IdeviceError::UnexpectedResponse("TLS peer omitted its certificate".into())
            })?;
            if peer_certificate.to_der()? != pairing_file.device_certificate.to_der()? {
                return Err(IdeviceError::UnexpectedResponse(
                    "TLS peer certificate does not match the pairing record".into(),
                ));
            }

            self.socket = Some(Box::new(ssl_stream));

            Ok(())
        }
    }
}

/// Errors specific to the CDTunnel protocol
#[derive(Error, Debug)]
#[non_exhaustive]
pub enum CdTunnelError {
    #[error("CDTunnel packet too short")]
    PacketTooShort,
    #[error("CDTunnel packet invalid magic")]
    InvalidMagic,
    #[error("proclaimed packet size does not match actual size")]
    SizeMismatch,
}

impl CdTunnelError {
    pub fn sub_code(&self) -> i32 {
        match self {
            Self::PacketTooShort => 1,
            Self::InvalidMagic => 2,
            Self::SizeMismatch => 3,
        }
    }
}

/// Errors specific to the heartbeat service
#[derive(Error, Debug)]
#[non_exhaustive]
pub enum HeartbeatError {
    #[error("device went to sleep")]
    SleepyTime,
    #[error("heartbeat timeout")]
    Timeout,
}

impl HeartbeatError {
    pub fn sub_code(&self) -> i32 {
        match self {
            Self::SleepyTime => 1,
            Self::Timeout => 2,
        }
    }
}

/// Comprehensive error type for all device communication failures
#[derive(Error, Debug)]
#[non_exhaustive]
pub enum IdeviceError {
    // 1: I/O and transport errors
    #[error("device socket io failed")]
    Socket(#[from] io::Error),
    #[cfg(feature = "rustls")]
    #[error("PEM parse failed")]
    PemParseFailed(#[from] rustls::pki_types::pem::Error),
    #[cfg(feature = "rustls")]
    #[error("TLS error")]
    Rustls(#[from] rustls::Error),
    #[cfg(all(feature = "openssl", not(feature = "rustls")))]
    #[error("TLS error")]
    Rustls(#[from] openssl::ssl::Error),
    #[cfg(feature = "rustls")]
    #[error("TLS verification build failed")]
    TlsBuilderFailed(#[from] rustls::server::VerifierBuilderError),
    #[cfg(all(feature = "openssl", not(feature = "rustls")))]
    #[error("TLS verification build failed")]
    TlsBuilderFailed(#[from] openssl::error::ErrorStack),
    #[error("Operation Timeout")]
    Timeout,

    // 2: Data format errors
    #[error("io on plist")]
    Plist(#[from] plist::Error),
    #[error("can't convert bytes to utf8")]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error("failed to parse bytes as valid utf8")]
    Utf8Error,
    #[cfg(feature = "_serde_json")]
    #[error("JSON serialization failed")]
    Json(#[from] serde_json::Error),
    #[error("cannot parse string as IpAddr")]
    AddrParseError(#[from] std::net::AddrParseError),
    #[error("not enough bytes, expected {1}, got {0}")]
    NotEnoughBytes(usize, usize),
    #[error("integer overflow")]
    IntegerOverflow,
    #[error("mutation outcome is unknown and requires reconciliation")]
    MutationOutcomeUnknown {
        kind: MutationKind,
        reason: MutationUnknownReason,
    },
    #[cfg(feature = "_http")]
    #[error("HTTP request failed: {0}")]
    Http(String),

    // 3: Protocol/device response errors
    #[error("unexpected response from device: {0}")]
    UnexpectedResponse(String),
    #[error("this request was prohibited")]
    GetProhibited,
    #[error("unknown error `{0}` returned from device")]
    UnknownErrorType(String),
    #[error("internal error")]
    InternalError(String),

    // 4: Connection/session state errors
    #[error("no SSL session is active")]
    SessionInactive,
    #[error("device does not have pairing file")]
    InvalidHostID,
    #[error("no established connection")]
    NoEstablishedConnection,

    // 5: Device state errors
    #[error("not found")]
    NotFound,
    #[error("service not found")]
    ServiceNotFound,
    #[error("device not found")]
    DeviceNotFound,
    #[error("device locked")]
    DeviceLocked,
    #[error("Developer mode is not enabled")]
    DeveloperModeNotEnabled,
    #[error("unsupported watch key")]
    UnsupportedWatchKey,
    #[error("malformed command")]
    MalformedCommand,
    #[error("canceled by user")]
    CanceledByUser,
    #[error("bad build manifest")]
    BadBuildManifest,
    #[error("image not mounted")]
    ImageNotMounted,
    #[cfg(any(feature = "restore", feature = "preboard_service"))]
    #[error(transparent)]
    Restore(#[from] services::restore::RestoreError),

    // 6: Pairing errors (lockdown)
    #[cfg(feature = "pair")]
    #[error("pairing trust dialog pending")]
    PairingDialogResponsePending,
    #[cfg(feature = "pair")]
    #[error("user denied pairing trust")]
    UserDeniedPairing,
    #[cfg(feature = "pair")]
    #[error("device is locked")]
    PasswordProtected,

    // 7: FFI-specific errors
    #[error("invalid arguments were passed")]
    FfiInvalidArg,
    #[error("invalid string was passed")]
    FfiInvalidString,
    #[error("buffer passed is too small - needs {0}, got {1}")]
    FfiBufferTooSmall(usize, usize),

    #[cfg(any(
        feature = "debug_proxy",
        all(feature = "afc", feature = "installation_proxy")
    ))]
    #[error("invalid argument passed")]
    InvalidArgument,

    // Service-specific sub-error enums
    #[error(transparent)]
    Heartbeat(#[from] HeartbeatError),
    #[error(transparent)]
    CdTunnel(#[from] CdTunnelError),
    #[cfg(feature = "usbmuxd")]
    #[error(transparent)]
    Usbmuxd(#[from] usbmuxd::errors::UsbmuxdError),
    #[cfg(feature = "remote_pairing")]
    #[error(transparent)]
    RemotePairing(#[from] remote_pairing::errors::RemotePairingError),
    #[cfg(feature = "xpc")]
    #[error(transparent)]
    Xpc(#[from] xpc::errors::XpcError),
    #[cfg(feature = "dvt")]
    #[error(transparent)]
    Dvt(#[from] services::dvt::errors::DvtError),
    #[cfg(feature = "afc")]
    #[error("afc error: {0}")]
    Afc(#[from] afc::errors::AfcError),
    #[cfg(feature = "installation_proxy")]
    #[error(transparent)]
    InstallationProxy(#[from] services::installation_proxy::InstallationProxyError),
    #[cfg(feature = "core_device")]
    #[error(transparent)]
    CoreDevice(#[from] services::core_device::CoreDeviceError),
    #[cfg(feature = "cryptexd")]
    #[error(transparent)]
    Cryptexd(#[from] services::cryptexd::CryptexdError),

    // Feature-gated service errors (single-variant, not worth a sub-enum)
    #[cfg(feature = "misagent")]
    #[error("misagent operation failed")]
    MisagentFailure,
    #[cfg(feature = "crashreportcopymobile")]
    #[error("crash report mover sent the wrong response")]
    CrashReportMoverBadResponse(Vec<u8>),
    #[cfg(feature = "notification_proxy")]
    #[error("notification proxy died")]
    NotificationProxyDeath,
    #[cfg(feature = "installation_proxy")]
    #[error("Application verification failed: {0}")]
    ApplicationVerificationFailed(String),

    #[cfg(feature = "xctest")]
    #[error("application is not installed on the device")]
    AppNotInstalled,

    #[cfg(feature = "xctest")]
    #[error("test runner did not connect within the timeout")]
    TestRunnerTimeout,

    #[cfg(feature = "xctest")]
    #[error("test runner disconnected before the test plan completed")]
    TestRunnerDisconnected,

    #[cfg(feature = "xctest")]
    #[error("xctest session timed out after {0:.1}s")]
    XcTestTimeout(f64),
}

impl IdeviceError {
    /// Converts a device-reported error string to a typed error
    ///
    /// # Arguments
    /// * `e` - The error string from device
    /// * `context` - Full plist context containing additional error details
    ///
    /// # Returns
    /// Some(IdeviceError) if the string maps to a known error type, None otherwise
    fn from_device_error_type(e: &str, context: &plist::Dictionary) -> Option<Self> {
        if e.contains("NSDebugDescription=Canceled by user.") {
            return Some(Self::CanceledByUser);
        } else if e.contains("Developer mode is not enabled.") {
            return Some(Self::DeveloperModeNotEnabled);
        }
        match e {
            "GetProhibited" => Some(Self::GetProhibited),
            "InvalidHostID" => Some(Self::InvalidHostID),
            "SessionInactive" => Some(Self::SessionInactive),
            "DeviceLocked" => Some(Self::DeviceLocked),
            #[cfg(feature = "pair")]
            "PairingDialogResponsePending" => Some(Self::PairingDialogResponsePending),
            #[cfg(feature = "pair")]
            "UserDeniedPairing" => Some(Self::UserDeniedPairing),
            #[cfg(feature = "pair")]
            "PasswordProtected" => Some(Self::PasswordProtected),
            "UnsupportedWatchKey" => Some(Self::UnsupportedWatchKey),
            "MalformedCommand" => Some(Self::MalformedCommand),
            "InternalError" => {
                let detailed_error = context
                    .get("DetailedError")
                    .and_then(|d| d.as_string())
                    .unwrap_or("No context");

                if detailed_error.contains("There is no matching entry in the device map for") {
                    Some(Self::ImageNotMounted)
                } else {
                    // Device-controlled details can include sensitive paths or identifiers.
                    Some(Self::InternalError(
                        "device reported an internal error".into(),
                    ))
                }
            }
            #[cfg(feature = "installation_proxy")]
            "ApplicationVerificationFailed" => Some(Self::ApplicationVerificationFailed(
                "device rejected application verification".into(),
            )),
            _ => None,
        }
    }

    /// Returns the top-level error category code for FFI consumers.
    pub fn code(&self) -> i32 {
        match self {
            // 1: I/O and transport
            IdeviceError::Socket(_) => 1,
            #[cfg(feature = "rustls")]
            IdeviceError::PemParseFailed(_) => 2,
            #[cfg(any(feature = "rustls", feature = "openssl"))]
            IdeviceError::Rustls(_) => 3,
            #[cfg(any(feature = "rustls", feature = "openssl"))]
            IdeviceError::TlsBuilderFailed(_) => 4,
            IdeviceError::Timeout => 109,

            // 5: Data format
            IdeviceError::Plist(_) => 5,
            IdeviceError::Utf8(_) => 6,
            IdeviceError::Utf8Error => 7,
            #[cfg(feature = "_serde_json")]
            IdeviceError::Json(_) => 8,
            IdeviceError::AddrParseError(_) => 9,
            IdeviceError::NotEnoughBytes(_, _) => 10,
            IdeviceError::IntegerOverflow => 11,
            IdeviceError::MutationOutcomeUnknown { .. } => 209,
            #[cfg(feature = "_http")]
            IdeviceError::Http(_) => 12,

            // 13: Protocol/device response
            IdeviceError::UnexpectedResponse(_) => 13,
            IdeviceError::GetProhibited => 14,
            IdeviceError::UnknownErrorType(_) => 15,
            IdeviceError::InternalError(_) => 16,

            // 17: Connection/session state
            IdeviceError::SessionInactive => 17,
            IdeviceError::InvalidHostID => 18,
            IdeviceError::NoEstablishedConnection => 19,

            // 20: Device state
            IdeviceError::NotFound => 20,
            IdeviceError::ServiceNotFound => 21,
            IdeviceError::DeviceNotFound => 22,
            IdeviceError::DeviceLocked => 23,
            IdeviceError::DeveloperModeNotEnabled => 24,
            IdeviceError::UnsupportedWatchKey => 25,
            IdeviceError::MalformedCommand => 26,
            IdeviceError::CanceledByUser => 27,
            IdeviceError::BadBuildManifest => 28,
            IdeviceError::ImageNotMounted => 29,

            // 30: Pairing (lockdown)
            #[cfg(feature = "pair")]
            IdeviceError::PairingDialogResponsePending => 30,
            #[cfg(feature = "pair")]
            IdeviceError::UserDeniedPairing => 31,
            #[cfg(feature = "pair")]
            IdeviceError::PasswordProtected => 32,

            // 33: FFI
            IdeviceError::FfiInvalidArg => 33,
            IdeviceError::FfiInvalidString => 34,
            IdeviceError::FfiBufferTooSmall(_, _) => 35,
            #[cfg(any(
                feature = "debug_proxy",
                all(feature = "afc", feature = "installation_proxy")
            ))]
            IdeviceError::InvalidArgument => 36,

            // 100+: Service sub-error enums
            IdeviceError::Heartbeat(_) => 100,
            IdeviceError::CdTunnel(_) => 101,
            #[cfg(feature = "usbmuxd")]
            IdeviceError::Usbmuxd(_) => 102,
            #[cfg(feature = "remote_pairing")]
            IdeviceError::RemotePairing(_) => 103,
            #[cfg(feature = "xpc")]
            IdeviceError::Xpc(_) => 104,
            #[cfg(feature = "dvt")]
            IdeviceError::Dvt(_) => 105,
            #[cfg(feature = "afc")]
            IdeviceError::Afc(_) => 106,
            #[cfg(feature = "installation_proxy")]
            IdeviceError::InstallationProxy(_) => 107,
            #[cfg(feature = "core_device")]
            IdeviceError::CoreDevice(_) => 108,
            #[cfg(feature = "cryptexd")]
            IdeviceError::Cryptexd(_) => 110,

            // 200+: Feature-gated single-variant service errors
            #[cfg(feature = "misagent")]
            IdeviceError::MisagentFailure => 200,
            #[cfg(feature = "crashreportcopymobile")]
            IdeviceError::CrashReportMoverBadResponse(_) => 201,
            #[cfg(feature = "notification_proxy")]
            IdeviceError::NotificationProxyDeath => 202,
            #[cfg(feature = "installation_proxy")]
            IdeviceError::ApplicationVerificationFailed(_) => 203,
            #[cfg(feature = "xctest")]
            IdeviceError::AppNotInstalled => 204,
            #[cfg(feature = "xctest")]
            IdeviceError::TestRunnerTimeout => 205,
            #[cfg(feature = "xctest")]
            IdeviceError::TestRunnerDisconnected => 206,
            #[cfg(feature = "xctest")]
            IdeviceError::XcTestTimeout(_) => 207,

            // 208: Restore (see RestoreError::sub_code for the specific failure)
            #[cfg(any(feature = "restore", feature = "preboard_service"))]
            IdeviceError::Restore(_) => 208,
        }
    }

    /// Returns the sub-error code within a category, or 0 if there is no sub-error.
    pub fn sub_code(&self) -> i32 {
        match self {
            IdeviceError::Heartbeat(e) => e.sub_code(),
            IdeviceError::CdTunnel(e) => e.sub_code(),
            #[cfg(feature = "usbmuxd")]
            IdeviceError::Usbmuxd(e) => e.sub_code(),
            #[cfg(feature = "remote_pairing")]
            IdeviceError::RemotePairing(e) => e.sub_code(),
            #[cfg(feature = "xpc")]
            IdeviceError::Xpc(e) => e.sub_code(),
            #[cfg(feature = "dvt")]
            IdeviceError::Dvt(e) => e.sub_code(),
            #[cfg(feature = "afc")]
            IdeviceError::Afc(e) => e.sub_code(),
            #[cfg(feature = "installation_proxy")]
            IdeviceError::InstallationProxy(e) => e.sub_code(),
            #[cfg(feature = "core_device")]
            IdeviceError::CoreDevice(e) => e.sub_code(),
            #[cfg(feature = "cryptexd")]
            IdeviceError::Cryptexd(e) => e.sub_code(),
            #[cfg(any(feature = "restore", feature = "preboard_service"))]
            IdeviceError::Restore(e) => e.sub_code(),
            _ => 0,
        }
    }
}

/// Converts a response's explicit Lockdown/device error field to a typed failure without
/// returning device-controlled free text in diagnostics. `ErrorString`, `DetailedError` and
/// `ErrorDescription` may help classify known errors, but unknown values are never echoed.
fn device_error_from_response(
    response: &plist::Dictionary,
) -> Result<Option<IdeviceError>, IdeviceError> {
    let Some(error) = response.get("Error") else {
        return Ok(None);
    };

    let error_name = match error {
        plist::Value::String(error) => error.as_str(),
        plist::Value::Integer(_) => match response
            .get("ErrorString")
            .and_then(plist::Value::as_string)
        {
            Some(error_string) => error_string,
            None => {
                return Ok(Some(IdeviceError::UnknownErrorType(
                    "unrecognized device error".into(),
                )));
            }
        },
        _ => {
            return Err(IdeviceError::UnexpectedResponse(
                "error value is not a string or integer".to_string(),
            ));
        }
    };

    let typed = IdeviceError::from_device_error_type(error_name, response)
        .unwrap_or_else(|| IdeviceError::UnknownErrorType("unrecognized device error".into()));
    Ok(Some(typed))
}

#[cfg(all(test, feature = "misagent"))]
mod bst_dev_0032_tests {
    use std::{
        io,
        pin::Pin,
        task::{Context, Poll},
    };

    use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

    use super::*;

    #[test]
    fn device_error_responses_keep_typed_failures_and_redact_free_text() {
        let sensitive = "synthetic-sensitive-device-diagnostic";

        let mut internal = plist::Dictionary::new();
        internal.insert("Error".into(), plist::Value::String("InternalError".into()));
        internal.insert(
            "DetailedError".into(),
            plist::Value::String(sensitive.into()),
        );
        let internal_error = device_error_from_response(&internal)
            .expect("valid error envelope")
            .expect("explicit device error");
        assert!(matches!(internal_error, IdeviceError::InternalError(_)));
        assert!(!format!("{internal_error:?} {internal_error}").contains(sensitive));

        let mut known = plist::Dictionary::new();
        known.insert("Error".into(), plist::Value::String("DeviceLocked".into()));
        known.insert(
            "ErrorDescription".into(),
            plist::Value::String(sensitive.into()),
        );
        let known_error = device_error_from_response(&known)
            .expect("valid error envelope")
            .expect("explicit device error");
        assert!(matches!(known_error, IdeviceError::DeviceLocked));
        assert!(!format!("{known_error:?} {known_error}").contains(sensitive));

        let mut unknown = plist::Dictionary::new();
        unknown.insert("Error".into(), plist::Value::String(sensitive.into()));
        unknown.insert(
            "ErrorDescription".into(),
            plist::Value::String(sensitive.into()),
        );
        let unknown_error = device_error_from_response(&unknown)
            .expect("valid error envelope")
            .expect("explicit device error");
        assert!(matches!(
            &unknown_error,
            IdeviceError::UnknownErrorType(value) if value == "unrecognized device error"
        ));
        assert!(!format!("{unknown_error:?} {unknown_error}").contains(sensitive));

        let mut integer_error = plist::Dictionary::new();
        integer_error.insert("Error".into(), plist::Value::Integer(42.into()));
        integer_error.insert("ErrorString".into(), plist::Value::String(sensitive.into()));
        let integer_error = device_error_from_response(&integer_error)
            .expect("valid error envelope")
            .expect("explicit device error");
        assert!(matches!(
            &integer_error,
            IdeviceError::UnknownErrorType(value) if value == "unrecognized device error"
        ));
        assert!(!format!("{integer_error:?} {integer_error}").contains(sensitive));

        let mut malformed = plist::Dictionary::new();
        malformed.insert("Error".into(), plist::Value::Boolean(true));
        let malformed_error = device_error_from_response(&malformed)
            .expect_err("malformed Error must reject the response");
        assert!(!format!("{malformed_error:?} {malformed_error}").contains(sensitive));
    }

    #[cfg(feature = "installation_proxy")]
    #[test]
    fn application_verification_diagnostic_does_not_echo_device_text() {
        let mut response = plist::Dictionary::new();
        response.insert(
            "Error".into(),
            plist::Value::String("ApplicationVerificationFailed".into()),
        );
        response.insert(
            "ErrorDescription".into(),
            plist::Value::String("synthetic-sensitive-device-diagnostic".into()),
        );
        let error = device_error_from_response(&response)
            .expect("valid error envelope")
            .expect("explicit device error");
        assert!(matches!(
            error,
            IdeviceError::ApplicationVerificationFailed(_)
        ));
        assert!(!format!("{error:?} {error}").contains("synthetic-sensitive-device-diagnostic"));
    }

    #[derive(Debug)]
    struct PartialWriteThenFail {
        wrote_one_byte: bool,
    }

    impl AsyncRead for PartialWriteThenFail {
        fn poll_read(
            self: Pin<&mut Self>,
            _context: &mut Context<'_>,
            _buffer: &mut ReadBuf<'_>,
        ) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    impl AsyncWrite for PartialWriteThenFail {
        fn poll_write(
            mut self: Pin<&mut Self>,
            _context: &mut Context<'_>,
            buffer: &[u8],
        ) -> Poll<io::Result<usize>> {
            if !self.wrote_one_byte {
                self.wrote_one_byte = true;
                Poll::Ready(Ok(buffer.len().min(1)))
            } else {
                Poll::Ready(Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "synthetic transport failure",
                )))
            }
        }

        fn poll_flush(self: Pin<&mut Self>, _context: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }

        fn poll_shutdown(self: Pin<&mut Self>, _context: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn partial_mutation_submission_is_unknown_and_redacted() {
        let transport = PartialWriteThenFail {
            wrote_one_byte: false,
        };
        let mut device = Idevice::new(Box::new(transport), "synthetic");
        let result = device
            .send_mutation_plist(
                plist!({ "MessageType": "Install", "Profile": "synthetic-sensitive-fixture" }),
                MutationKind::ProvisioningProfileInstall,
            )
            .await;

        let Err(
            error @ IdeviceError::MutationOutcomeUnknown {
                kind: MutationKind::ProvisioningProfileInstall,
                reason: MutationUnknownReason::SubmissionUncertain,
            },
        ) = result
        else {
            panic!("partial mutation submission must remain unknown")
        };
        assert!(!format!("{error:?}").contains("synthetic-sensitive-fixture"));
        assert_eq!(error.code(), 209);
    }

    #[tokio::test]
    async fn mutation_without_a_connection_is_rejected_before_submission() {
        let mut device = Idevice {
            socket: None,
            label: "synthetic".into(),
            udid: None,
        };
        assert!(matches!(
            device
                .send_mutation_plist(
                    plist!({ "MessageType": "Install", "Profile": "synthetic" }),
                    MutationKind::ProvisioningProfileInstall,
                )
                .await,
            Err(IdeviceError::NoEstablishedConnection)
        ));
    }
}
