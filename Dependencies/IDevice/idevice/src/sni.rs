//! Lockdown TLS verification for a frozen pairing record.
//!
//! Lockdown device certificates are paired identities, not public DNS server
//! certificates. Verification therefore checks the exact `DeviceCertificate`
//! from the supplied pairing record and its validity/path to that record's
//! `RootCertificate`; it does not treat a UDID, SNI name, or completed TLS
//! handshake as peer authority.

use std::fmt;
use std::sync::Arc;

use rustls::{
    ClientConfig, DigitallySignedStruct,
    client::{
        WebPkiServerVerifier,
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
        verify_server_cert_signed_by_trust_anchor,
    },
    pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime, pem::PemObject},
    server::ParsedCertificate,
};

use crate::{IdeviceError, pairing_file::PairingFile};

pub(crate) struct PairedDeviceCertificateVerifier {
    inner: Arc<WebPkiServerVerifier>,
    roots: rustls::RootCertStore,
    expected_device_certificate: CertificateDer<'static>,
}

impl fmt::Debug for PairedDeviceCertificateVerifier {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PairedDeviceCertificateVerifier")
            .field("trusted_root_count", &self.roots.len())
            .field("paired_certificate", &"<redacted>")
            .finish()
    }
}

impl PairedDeviceCertificateVerifier {
    fn new(
        inner: Arc<WebPkiServerVerifier>,
        roots: rustls::RootCertStore,
        expected_device_certificate: CertificateDer<'static>,
    ) -> Self {
        Self {
            inner,
            roots,
            expected_device_certificate,
        }
    }
}

impl ServerCertVerifier for PairedDeviceCertificateVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        // Pairing records bind a particular leaf certificate to a device. A
        // valid chain or matching textual UDID alone is not sufficient.
        if end_entity.as_ref() != self.expected_device_certificate.as_ref() {
            return Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::ApplicationVerificationFailure,
            ));
        }

        let parsed = ParsedCertificate::try_from(end_entity)?;
        let provider = rustls::crypto::CryptoProvider::get_default().ok_or_else(|| {
            rustls::Error::General("TLS crypto provider is unavailable".to_owned())
        })?;

        // This validates the certificate's time window, server-auth usage when
        // specified, signatures, and chain to the pairing record's root without
        // imposing a DNS-name check that the Lockdown pairing protocol does not
        // define. The exact leaf pin above supplies the peer identity check.
        verify_server_cert_signed_by_trust_anchor(
            &parsed,
            &self.roots,
            intermediates,
            now,
            provider.signature_verification_algorithms.all,
        )?;

        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.inner.supported_verify_schemes()
    }
}

pub fn create_client_config(pairing_file: &PairingFile) -> Result<ClientConfig, IdeviceError> {
    let mut roots = rustls::RootCertStore::empty();
    roots.add(pairing_file.root_certificate.clone())?;
    let private_key = PrivateKeyDer::from_pem_slice(&pairing_file.host_private_key)?;

    let mut config = ClientConfig::builder()
        .with_root_certificates(roots.clone())
        .with_client_auth_cert(vec![pairing_file.host_certificate.clone()], private_key)?;

    let inner = WebPkiServerVerifier::builder(Arc::new(roots.clone())).build()?;
    let verifier = Arc::new(PairedDeviceCertificateVerifier::new(
        inner,
        roots,
        pairing_file.device_certificate.clone(),
    ));
    config.dangerous().set_certificate_verifier(verifier);

    Ok(config)
}

#[cfg(all(test, feature = "pair"))]
mod tests {
    use std::{
        str::FromStr,
        sync::Arc,
        time::{Duration, SystemTime, UNIX_EPOCH},
    };

    use rsa::{
        RsaPrivateKey, RsaPublicKey,
        pkcs1v15::SigningKey,
        pkcs8::{EncodePrivateKey, LineEnding, SubjectPublicKeyInfo},
    };
    use sha2::Sha256;
    use x509_cert::{
        Certificate,
        builder::{Builder, CertificateBuilder, Profile},
        der::{Encode, asn1::GeneralizedTime},
        name::Name,
        serial_number::SerialNumber,
        time::{Time, Validity},
    };

    use super::*;

    struct TestIdentity {
        root_key: RsaPrivateKey,
        pairing: PairingFile,
        peer_certificate: CertificateDer<'static>,
        peer_key: PrivateKeyDer<'static>,
    }

    fn validity(expired: bool) -> Validity {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("test clock is after Unix epoch");
        let (not_before, not_after) = if expired {
            (
                Duration::from_secs(1_500_000_000),
                Duration::from_secs(1_600_000_000),
            )
        } else {
            (
                now.saturating_sub(Duration::from_secs(60)),
                now + Duration::from_secs(3600),
            )
        };
        Validity {
            not_before: Time::GeneralTime(
                GeneralizedTime::from_unix_duration(not_before).expect("valid notBefore"),
            ),
            not_after: Time::GeneralTime(
                GeneralizedTime::from_unix_duration(not_after).expect("valid notAfter"),
            ),
        }
    }

    fn identity(root_key: Option<RsaPrivateKey>, expired: bool, udid: &str) -> TestIdentity {
        let mut rng = rsa::rand_core::OsRng;
        let root_key =
            root_key.unwrap_or_else(|| RsaPrivateKey::new(&mut rng, 2048).expect("root key"));
        let root_signer = SigningKey::<Sha256>::new(root_key.clone());
        let root_name = Name::from_str("CN=Pairing Root").expect("root name");
        let root_public = RsaPublicKey::from(&root_key);
        let root_spki = SubjectPublicKeyInfo::from_key(root_public.clone()).expect("root SPKI");
        let root_certificate: Certificate = CertificateBuilder::new(
            Profile::Root,
            SerialNumber::new(&[1]).expect("root serial"),
            validity(false),
            root_name.clone(),
            root_spki,
            &root_signer,
        )
        .expect("root builder")
        .build()
        .expect("root certificate");

        let peer_key = RsaPrivateKey::new(&mut rng, 2048).expect("peer key");
        let peer_public = RsaPublicKey::from(&peer_key);
        let peer_spki = SubjectPublicKeyInfo::from_key(peer_public).expect("peer SPKI");
        let peer_signer = SigningKey::<Sha256>::new(root_key.clone());
        let peer_certificate = CertificateBuilder::new(
            Profile::Leaf {
                issuer: root_name,
                enable_key_agreement: false,
                enable_key_encipherment: true,
            },
            SerialNumber::new(&[2]).expect("peer serial"),
            validity(expired),
            Name::from_str("CN=Device").expect("peer name"),
            peer_spki,
            &peer_signer,
        )
        .expect("peer builder")
        .build()
        .expect("peer certificate");

        let root_der = root_certificate.to_der().expect("root DER");
        let peer_der = peer_certificate.to_der().expect("peer DER");
        let pem_key = root_key.to_pkcs8_pem(LineEnding::LF).expect("host key PEM");
        let peer_key_der = peer_key.to_pkcs8_der().expect("peer key DER");

        TestIdentity {
            root_key,
            pairing: PairingFile {
                device_certificate: CertificateDer::from(peer_der.clone()),
                host_private_key: pem_key.as_bytes().to_vec(),
                host_certificate: CertificateDer::from(root_der.clone()),
                root_private_key: pem_key.as_bytes().to_vec(),
                root_certificate: CertificateDer::from(root_der),
                system_buid: "synthetic-system-buid".into(),
                host_id: "synthetic-host-id".into(),
                escrow_bag: None,
                wifi_mac_address: "00:00:00:00:00:00".into(),
                udid: Some(udid.into()),
            },
            peer_certificate: CertificateDer::from(peer_der),
            peer_key: PrivateKeyDer::try_from(peer_key_der.as_bytes().to_vec())
                .expect("PKCS8 peer key"),
        }
    }

    fn verifier(pairing: &PairingFile) -> PairedDeviceCertificateVerifier {
        crate::ensure_default_crypto_provider();
        let mut roots = rustls::RootCertStore::empty();
        roots
            .add(pairing.root_certificate.clone())
            .expect("paired root certificate");
        let inner = WebPkiServerVerifier::builder(Arc::new(roots.clone()))
            .build()
            .expect("signature verifier");
        PairedDeviceCertificateVerifier::new(inner, roots, pairing.device_certificate.clone())
    }

    fn verify(
        verifier: &PairedDeviceCertificateVerifier,
        certificate: &CertificateDer<'_>,
    ) -> Result<ServerCertVerified, rustls::Error> {
        verifier.verify_server_cert(
            certificate,
            &[],
            &ServerName::try_from("Device").expect("fixed test server name"),
            &[],
            UnixTime::now(),
        )
    }

    #[test]
    fn paired_leaf_chains_to_frozen_root_and_is_accepted() {
        let device = identity(None, false, "synthetic-udid");
        let verifier = verifier(&device.pairing);
        assert!(verify(&verifier, &device.peer_certificate).is_ok());
    }

    #[test]
    fn wrong_peer_is_rejected_even_when_cached_udid_matches() {
        let expected = identity(None, false, "same-synthetic-udid");
        let wrong = identity(
            Some(expected.root_key.clone()),
            false,
            "same-synthetic-udid",
        );
        let verifier = verifier(&expected.pairing);
        assert!(verify(&verifier, &wrong.peer_certificate).is_err());
    }

    #[test]
    fn expired_and_untrusted_peer_certificates_are_rejected() {
        let expired = identity(None, true, "expired-synthetic-udid");
        assert!(verify(&verifier(&expired.pairing), &expired.peer_certificate).is_err());

        let expected = identity(None, false, "expected-synthetic-udid");
        let other_root = identity(None, false, "other-synthetic-udid");
        let mut mismatched_record = expected.pairing.clone();
        mismatched_record.device_certificate = other_root.pairing.device_certificate.clone();
        let verifier = verifier(&mismatched_record);
        // The leaf pin matches the record, but its chain does not reach that
        // record's root, so the peer remains untrusted.
        assert!(verify(&verifier, &other_root.peer_certificate).is_err());
    }

    #[tokio::test]
    async fn handshake_requires_the_exact_paired_leaf() {
        crate::ensure_default_crypto_provider();
        let expected = identity(None, false, "shared-synthetic-udid");
        let wrong = identity(
            Some(expected.root_key.clone()),
            false,
            "shared-synthetic-udid",
        );
        let server_config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![wrong.peer_certificate.clone()], wrong.peer_key)
            .expect("synthetic peer server config");
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server_config));
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let server = tokio::spawn(async move { acceptor.accept(server_io).await });

        let mut device = crate::Idevice::new(Box::new(client_io), "synthetic");
        let result = device.start_session(&expected.pairing, false).await;
        assert!(
            result.is_err(),
            "matching UDID cannot authenticate another certificate"
        );
        assert!(
            device.socket.is_none(),
            "unverified TLS stream is never published"
        );
        assert!(server.await.expect("server task").is_err());
    }

    #[tokio::test]
    async fn verified_handshake_publishes_the_authenticated_stream() {
        crate::ensure_default_crypto_provider();
        let expected = identity(None, false, "synthetic-udid");
        let server_config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![expected.peer_certificate.clone()], expected.peer_key)
            .expect("synthetic paired peer server config");
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server_config));
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let server = tokio::spawn(async move { acceptor.accept(server_io).await });

        let mut device = crate::Idevice::new(Box::new(client_io), "synthetic");
        assert!(device.start_session(&expected.pairing, false).await.is_ok());
        assert!(device.socket.is_some());
        assert!(server.await.expect("server task").is_ok());
    }

    #[tokio::test]
    async fn missing_peer_certificate_is_rejected_without_publishing_stream() {
        crate::ensure_default_crypto_provider();
        let expected = identity(None, false, "synthetic-udid");
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        drop(server_io);

        let mut device = crate::Idevice::new(Box::new(client_io), "synthetic");
        assert!(
            device
                .start_session(&expected.pairing, false)
                .await
                .is_err()
        );
        assert!(
            device.socket.is_none(),
            "missing peer identity is never published"
        );
    }

    #[test]
    fn verifier_debug_redacts_pairing_certificate_material() {
        let device = identity(None, false, "synthetic-udid");
        let verifier = verifier(&device.pairing);
        let description = format!("{verifier:?}");
        assert!(description.contains("<redacted>"));
        assert!(!description.contains("synthetic-udid"));
        assert!(!description.contains(&format!("{:?}", device.peer_certificate.as_ref())));
    }
}
