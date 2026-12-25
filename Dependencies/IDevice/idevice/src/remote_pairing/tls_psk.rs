// Jackson Coxson
//! Manual TLS 1.2 PSK-AES128-CBC-SHA implementation.
//!
//! This implements just enough of TLS 1.2 to negotiate
//! `TLS_PSK_WITH_AES_128_CBC_SHA` (0x008C) with no certificates or DH.
//! The result is an encrypted stream suitable for CDTunnel.
//! We did this ourselves because rustls won't :(

use aes::cipher::{BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use hmac::{Hmac, Mac};
use sha1::Sha1;
use sha2::Sha256;
use std::pin::Pin;
use std::task::{Context, Poll};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tracing::debug;

use super::errors::RemotePairingError;
use crate::IdeviceError;

// TLS 1.2 constants
const TLS_12: [u8; 2] = [0x03, 0x03];
const CT_HANDSHAKE: u8 = 0x16;
const CT_CHANGE_CIPHER_SPEC: u8 = 0x14;
const CT_APPLICATION_DATA: u8 = 0x17;
const CT_ALERT: u8 = 0x15;
/// Maximum plaintext bytes per TLS record (RFC 5246 §6.2.1)
const TLS_MAX_PLAINTEXT: usize = 16384;
const TLS_MAX_CIPHERTEXT: usize = TLS_MAX_PLAINTEXT + 2048;
const TLS_MAX_SERVER_FLIGHT: usize = 2 * (u16::MAX as usize + 64);
const FINISHED_TAG_LEN: usize = 12;
const HS_CLIENT_HELLO: u8 = 0x01;
const HS_SERVER_HELLO: u8 = 0x02;
const HS_SERVER_KEY_EXCHANGE: u8 = 0x0c;
const HS_SERVER_HELLO_DONE: u8 = 0x0E;
const HS_CLIENT_KEY_EXCHANGE: u8 = 0x10;
const HS_FINISHED: u8 = 0x14;
// Offer both; device typically picks AES256-CBC-SHA384
const PSK_CIPHER_SUITES: &[[u8; 2]] = &[
    [0x00, 0xAF], // TLS_PSK_WITH_AES_256_CBC_SHA384 (preferred by iOS)
    [0x00, 0x8C], // TLS_PSK_WITH_AES_128_CBC_SHA (fallback)
];

type HmacSha256 = Hmac<Sha256>;
type HmacSha1 = Hmac<Sha1>;
type HmacSha384 = Hmac<sha2::Sha384>;
type Aes128CbcEnc = cbc::Encryptor<aes::Aes128>;
type Aes128CbcDec = cbc::Decryptor<aes::Aes128>;
type Aes256CbcEnc = cbc::Encryptor<aes::Aes256>;
type Aes256CbcDec = cbc::Decryptor<aes::Aes256>;

/// Selected cipher suite parameters
#[derive(Clone, Copy, Debug)]
enum CipherSuite {
    Aes128CbcSha,    // 0x008C: 16-byte key, 20-byte MAC (SHA1), PRF=SHA256
    Aes256CbcSha384, // 0x00AF: 32-byte key, 48-byte MAC (SHA384), PRF=SHA384
}

impl CipherSuite {
    fn from_bytes(b: [u8; 2]) -> Option<Self> {
        match b {
            [0x00, 0x8C] => Some(Self::Aes128CbcSha),
            [0x00, 0xAF] => Some(Self::Aes256CbcSha384),
            _ => None,
        }
    }
    fn enc_key_len(self) -> usize {
        match self {
            Self::Aes128CbcSha => 16,
            Self::Aes256CbcSha384 => 32,
        }
    }
    fn mac_key_len(self) -> usize {
        match self {
            Self::Aes128CbcSha => 20,
            Self::Aes256CbcSha384 => 48,
        }
    }
}

struct KeyBlock {
    client_mac_key: Vec<u8>,
    server_mac_key: Vec<u8>,
    client_write_key: Vec<u8>,
    server_write_key: Vec<u8>,
    suite: CipherSuite,
}

fn hmac_compute(key: &[u8], data: &[u8], suite: CipherSuite) -> Vec<u8> {
    match suite {
        CipherSuite::Aes128CbcSha => {
            // PRF uses SHA256 for P_hash, but record MAC uses SHA1
            let mut mac = HmacSha256::new_from_slice(key).unwrap();
            mac.update(data);
            mac.finalize().into_bytes().to_vec()
        }
        CipherSuite::Aes256CbcSha384 => {
            let mut mac = HmacSha384::new_from_slice(key).unwrap();
            mac.update(data);
            mac.finalize().into_bytes().to_vec()
        }
    }
}

/// TLS 1.2 PRF: P_hash with the suite's PRF hash
fn prf(secret: &[u8], label: &[u8], seed: &[u8], len: usize, suite: CipherSuite) -> Vec<u8> {
    let mut label_seed = label.to_vec();
    label_seed.extend_from_slice(seed);

    let mut a = hmac_compute(secret, &label_seed, suite);
    let mut out = Vec::with_capacity(len);

    while out.len() < len {
        let mut input = a.clone();
        input.extend_from_slice(&label_seed);
        out.extend_from_slice(&hmac_compute(secret, &input, suite));
        a = hmac_compute(secret, &a, suite);
    }
    out.truncate(len);
    out
}

/// PSK premaster secret (RFC 4279 §2)
fn psk_premaster(psk: &[u8]) -> Vec<u8> {
    let psk_len = psk.len() as u16;
    let mut pm = Vec::with_capacity(4 + psk.len() * 2);
    pm.extend_from_slice(&psk_len.to_be_bytes());
    pm.extend(std::iter::repeat_n(0u8, psk.len()));
    pm.extend_from_slice(&psk_len.to_be_bytes());
    pm.extend_from_slice(psk);
    pm
}

fn derive_master_secret(
    psk: &[u8],
    client_random: &[u8; 32],
    server_random: &[u8; 32],
    suite: CipherSuite,
) -> Vec<u8> {
    let premaster = psk_premaster(psk);
    let mut seed = client_random.to_vec();
    seed.extend_from_slice(server_random);
    prf(&premaster, b"master secret", &seed, 48, suite)
}

fn derive_key_block(
    master: &[u8],
    client_random: &[u8; 32],
    server_random: &[u8; 32],
    suite: CipherSuite,
) -> KeyBlock {
    let mut seed = server_random.to_vec();
    seed.extend_from_slice(client_random);
    let mac_len = suite.mac_key_len();
    let key_len = suite.enc_key_len();
    let total = mac_len * 2 + key_len * 2;
    let kb = prf(master, b"key expansion", &seed, total, suite);
    let mut pos = 0;
    let client_mac_key = kb[pos..pos + mac_len].to_vec();
    pos += mac_len;
    let server_mac_key = kb[pos..pos + mac_len].to_vec();
    pos += mac_len;
    let client_write_key = kb[pos..pos + key_len].to_vec();
    pos += key_len;
    let server_write_key = kb[pos..pos + key_len].to_vec();
    KeyBlock {
        client_mac_key,
        server_mac_key,
        client_write_key,
        server_write_key,
        suite,
    }
}

fn record_mac_input(seq: u64, ct: u8, data: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(13 + data.len());
    buf.extend_from_slice(&seq.to_be_bytes());
    buf.extend_from_slice(&[ct, 0x03, 0x03]);
    buf.extend_from_slice(&(data.len() as u16).to_be_bytes());
    buf.extend_from_slice(data);
    buf
}

fn compute_mac(mac_key: &[u8], seq: u64, ct: u8, data: &[u8], suite: CipherSuite) -> Vec<u8> {
    let buf = record_mac_input(seq, ct, data);
    match suite {
        CipherSuite::Aes128CbcSha => {
            let mut mac = HmacSha1::new_from_slice(mac_key).unwrap();
            mac.update(&buf);
            mac.finalize().into_bytes().to_vec()
        }
        CipherSuite::Aes256CbcSha384 => {
            let mut mac = HmacSha384::new_from_slice(mac_key).unwrap();
            mac.update(&buf);
            mac.finalize().into_bytes().to_vec()
        }
    }
}

fn encrypt_record(keys: &KeyBlock, seq: u64, ct: u8, plaintext: &[u8]) -> Vec<u8> {
    let mac = compute_mac(&keys.client_mac_key, seq, ct, plaintext, keys.suite);

    let mut payload = plaintext.to_vec();
    payload.extend_from_slice(&mac);

    // PKCS#7 padding (block size = 16 for both AES-128 and AES-256)
    let pad_len = 16 - (payload.len() % 16);
    payload.extend(std::iter::repeat_n(pad_len as u8 - 1, pad_len));

    let mut iv = [0u8; 16];
    rand::fill(&mut iv);

    let ciphertext = match keys.suite {
        CipherSuite::Aes128CbcSha => {
            let enc = Aes128CbcEnc::new(keys.client_write_key[..16].into(), &iv.into());
            enc.encrypt_padded_vec_mut::<aes::cipher::block_padding::NoPadding>(&payload)
        }
        CipherSuite::Aes256CbcSha384 => {
            let enc = Aes256CbcEnc::new(keys.client_write_key[..32].into(), &iv.into());
            enc.encrypt_padded_vec_mut::<aes::cipher::block_padding::NoPadding>(&payload)
        }
    };

    let mut result = iv.to_vec();
    result.extend_from_slice(&ciphertext);
    result
}

fn decrypt_record(
    keys: &KeyBlock,
    is_server: bool,
    seq: u64,
    ct: u8,
    encrypted: &[u8],
) -> Result<Vec<u8>, IdeviceError> {
    if !(32..=TLS_MAX_CIPHERTEXT).contains(&encrypted.len()) || encrypted.len() % 16 != 0 {
        return Err(invalid_record());
    }

    let iv = &encrypted[..16];
    let ciphertext = &encrypted[16..];
    let read_key = if is_server {
        &keys.server_write_key
    } else {
        &keys.client_write_key
    };
    let mac_key = if is_server {
        &keys.server_mac_key
    } else {
        &keys.client_mac_key
    };

    let decrypted = match keys.suite {
        CipherSuite::Aes128CbcSha => {
            let dec = Aes128CbcDec::new(read_key[..16].into(), iv.into());
            dec.decrypt_padded_vec_mut::<aes::cipher::block_padding::NoPadding>(ciphertext)
                .map_err(|_| invalid_record())?
        }
        CipherSuite::Aes256CbcSha384 => {
            let dec = Aes256CbcDec::new(read_key[..32].into(), iv.into());
            dec.decrypt_padded_vec_mut::<aes::cipher::block_padding::NoPadding>(ciphertext)
                .map_err(|_| invalid_record())?
        }
    };

    let Some(&pad_value) = decrypted.last() else {
        return Err(invalid_record());
    };
    let content_len = decrypted
        .len()
        .checked_sub(pad_value as usize + 1)
        .ok_or_else(invalid_record)?;
    let plaintext_len = content_len
        .checked_sub(keys.suite.mac_key_len())
        .filter(|&count| count <= TLS_MAX_PLAINTEXT)
        .ok_or_else(invalid_record)?;
    let plaintext = &decrypted[..plaintext_len];
    let received_mac = &decrypted[plaintext_len..content_len];
    let input = record_mac_input(seq, ct, plaintext);
    let mac_result = match keys.suite {
        CipherSuite::Aes128CbcSha => HmacSha1::new_from_slice(mac_key)
            .expect("fixed HMAC key size")
            .chain_update(&input)
            .verify_slice(received_mac),
        CipherSuite::Aes256CbcSha384 => HmacSha384::new_from_slice(mac_key)
            .expect("fixed HMAC key size")
            .chain_update(&input)
            .verify_slice(received_mac),
    };
    if mac_result.is_err()
        || !decrypted[content_len..]
            .iter()
            .all(|&byte| byte == pad_value)
    {
        return Err(invalid_record());
    }

    Ok(plaintext.to_vec())
}

fn invalid_record() -> IdeviceError {
    IdeviceError::UnexpectedResponse("invalid TLS-PSK record".into())
}

fn finished_mac_input(
    master: &[u8],
    label: &[u8],
    transcript: &[u8],
    suite: CipherSuite,
) -> Vec<u8> {
    use sha2::Digest;
    let mut seed = label.to_vec();
    match suite {
        CipherSuite::Aes128CbcSha => seed.extend_from_slice(&Sha256::digest(transcript)),
        CipherSuite::Aes256CbcSha384 => seed.extend_from_slice(&sha2::Sha384::digest(transcript)),
    }
    let mut input = hmac_compute(master, &seed, suite);
    input.extend_from_slice(&seed);
    input
}

fn finished_verify_data(
    master: &[u8],
    label: &[u8],
    transcript: &[u8],
    suite: CipherSuite,
) -> [u8; FINISHED_TAG_LEN] {
    let input = finished_mac_input(master, label, transcript, suite);
    let mut tag = [0; FINISHED_TAG_LEN];
    tag.copy_from_slice(&hmac_compute(master, &input, suite)[..FINISHED_TAG_LEN]);
    tag
}

fn validate_server_finished(
    plaintext: &[u8],
    master: &[u8],
    transcript: &[u8],
    suite: CipherSuite,
) -> Result<(), IdeviceError> {
    let received = plaintext
        .strip_prefix(&[HS_FINISHED, 0, 0, FINISHED_TAG_LEN as u8])
        .filter(|tag| tag.len() == FINISHED_TAG_LEN)
        .ok_or(RemotePairingError::PairVerifyFailed)?;
    let input = finished_mac_input(master, b"server finished", transcript, suite);
    let verification = match suite {
        CipherSuite::Aes128CbcSha => HmacSha256::new_from_slice(master)
            .expect("fixed HMAC key size")
            .chain_update(&input)
            .verify_truncated_left(received),
        CipherSuite::Aes256CbcSha384 => HmacSha384::new_from_slice(master)
            .expect("fixed HMAC key size")
            .chain_update(&input)
            .verify_truncated_left(received),
    };
    verification.map_err(|_| RemotePairingError::PairVerifyFailed.into())
}

fn make_record(ct: u8, payload: &[u8]) -> Vec<u8> {
    let mut rec = vec![ct, 0x03, 0x03];
    rec.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    rec.extend_from_slice(payload);
    rec
}

fn make_handshake(msg_type: u8, body: &[u8]) -> Vec<u8> {
    let mut msg = vec![msg_type];
    let len = body.len() as u32;
    msg.extend_from_slice(&len.to_be_bytes()[1..]); // 3-byte length
    msg.extend_from_slice(body);
    msg
}

fn record_body_len(header: &[u8; 5], protected: bool) -> Result<usize, IdeviceError> {
    let body_len = u16::from_be_bytes([header[3], header[4]]) as usize;
    let valid_version = if protected {
        header[1..3] == TLS_12
    } else {
        header[1] == TLS_12[0] && (1..=TLS_12[1]).contains(&header[2])
    };
    let limit = if protected {
        TLS_MAX_CIPHERTEXT
    } else {
        TLS_MAX_PLAINTEXT
    };
    if !valid_version || !(1..=limit).contains(&body_len) {
        return Err(invalid_record());
    }
    Ok(body_len)
}

async fn read_record<S: AsyncRead + Unpin>(
    stream: &mut S,
    protected: bool,
) -> Result<(u8, Vec<u8>), IdeviceError> {
    let mut header = [0u8; 5];
    stream.read_exact(&mut header).await?;
    let mut payload = vec![0u8; record_body_len(&header, protected)?];
    stream.read_exact(&mut payload).await?;
    Ok((header[0], payload))
}

fn server_hello(body: &[u8]) -> Option<([u8; 32], CipherSuite)> {
    if !body.starts_with(&TLS_12) {
        return None;
    }
    let random = body.get(2..34)?.try_into().ok()?;
    let session_id_len = *body.get(34)? as usize;
    if session_id_len > 32 {
        return None;
    }
    let remaining = body.get(35 + session_id_len..)?;
    let (cipher, remaining) = remaining.split_first_chunk::<2>()?;
    let (compression, extensions) = remaining.split_first()?;
    if *compression != 0 {
        return None;
    }
    if !extensions.is_empty() {
        let (size, data) = extensions.split_first_chunk::<2>()?;
        if usize::from(u16::from_be_bytes(*size)) != data.len() {
            return None;
        }
    }
    Some((random, CipherSuite::from_bytes(*cipher)?))
}

async fn read_server_flight<S: AsyncRead + Unpin>(
    stream: &mut S,
    transcript: &mut Vec<u8>,
) -> Result<([u8; 32], CipherSuite), IdeviceError> {
    let mut hello = None;
    let mut saw_hint = false;
    let mut buffer = Vec::new();
    let mut parsed = 0;
    loop {
        let (ct, payload) = read_record(stream, false).await?;
        if ct != CT_HANDSHAKE || payload.len() > TLS_MAX_SERVER_FLIGHT - buffer.len() {
            return Err(invalid_record());
        }
        buffer.extend_from_slice(&payload);
        while let Some(header) = buffer[parsed..].first_chunk::<4>() {
            let length = u32::from_be_bytes([0, header[1], header[2], header[3]]) as usize;
            if length > TLS_MAX_SERVER_FLIGHT - parsed - header.len() {
                return Err(invalid_record());
            }
            let end = parsed + header.len() + length;
            let Some(body) = buffer.get(parsed + header.len()..end) else {
                break;
            };
            match header[0] {
                HS_SERVER_HELLO if hello.is_none() => {
                    hello = Some(server_hello(body).ok_or_else(invalid_record)?);
                }
                HS_SERVER_KEY_EXCHANGE if hello.is_some() && !saw_hint => {
                    let (size, hint) = body.split_first_chunk::<2>().ok_or_else(invalid_record)?;
                    if usize::from(u16::from_be_bytes(*size)) != hint.len() {
                        return Err(invalid_record());
                    }
                    saw_hint = true;
                }
                HS_SERVER_HELLO_DONE if body.is_empty() && end == buffer.len() => {
                    let result = hello.ok_or_else(invalid_record)?;
                    transcript.extend_from_slice(&buffer);
                    return Ok(result);
                }
                _ => return Err(invalid_record()),
            }
            parsed = end;
        }
    }
}

/// Perform TLS 1.2 PSK handshake and return an encrypted stream.
pub async fn tls_psk_handshake<S: AsyncRead + AsyncWrite + Unpin + Send>(
    mut stream: S,
    psk: &[u8],
) -> Result<TlsPskStream<S>, IdeviceError> {
    if psk.is_empty() || psk.len() > u16::MAX as usize {
        return Err(RemotePairingError::PairVerifyFailed.into());
    }
    let mut client_random = [0u8; 32];
    rand::fill(&mut client_random);
    let mut transcript = Vec::new();

    // 1. ClientHello
    let mut ch_body = Vec::new();
    ch_body.extend_from_slice(&TLS_12);
    ch_body.extend_from_slice(&client_random);
    ch_body.push(0x00); // session_id len = 0
    let suites_len = (PSK_CIPHER_SUITES.len() * 2) as u16;
    ch_body.extend_from_slice(&suites_len.to_be_bytes());
    for suite in PSK_CIPHER_SUITES {
        ch_body.extend_from_slice(suite);
    }
    ch_body.extend_from_slice(&[0x01, 0x00]); // compression: null
    let ch = make_handshake(HS_CLIENT_HELLO, &ch_body);
    transcript.extend_from_slice(&ch);
    stream.write_all(&make_record(CT_HANDSHAKE, &ch)).await?;
    debug!("Sent ClientHello");

    let (server_random, suite) = read_server_flight(&mut stream, &mut transcript).await?;

    let master = derive_master_secret(psk, &client_random, &server_random, suite);
    let keys = derive_key_block(&master, &client_random, &server_random, suite);

    // 4. ClientKeyExchange (empty PSK identity)
    let cke = make_handshake(HS_CLIENT_KEY_EXCHANGE, &[0x00, 0x00]);
    transcript.extend_from_slice(&cke);
    stream.write_all(&make_record(CT_HANDSHAKE, &cke)).await?;
    debug!("Sent ClientKeyExchange");

    // 5. ChangeCipherSpec
    stream
        .write_all(&make_record(CT_CHANGE_CIPHER_SPEC, &[0x01]))
        .await?;
    debug!("Sent ChangeCipherSpec");

    // 6. Client Finished (encrypted)
    let vd = finished_verify_data(&master, b"client finished", &transcript, suite);
    let fin = make_handshake(HS_FINISHED, &vd);
    transcript.extend_from_slice(&fin);
    let enc_fin = encrypt_record(&keys, 0, CT_HANDSHAKE, &fin);
    stream
        .write_all(&make_record(CT_HANDSHAKE, &enc_fin))
        .await?;
    stream.flush().await?;
    debug!("Sent encrypted Finished");

    // The change to encrypted records and the full authenticated Finished message must
    // both complete before the transport is handed to CDTunnel.
    let (content_type, payload) = read_record(&mut stream, true).await?;
    if content_type != CT_CHANGE_CIPHER_SPEC || payload != [1] {
        return Err(RemotePairingError::PairVerifyFailed.into());
    }
    let mut server_seq = 0;
    let mut finished = Vec::with_capacity(4 + FINISHED_TAG_LEN);
    while finished.len() < 4 + FINISHED_TAG_LEN {
        let (content_type, payload) = read_record(&mut stream, true).await?;
        if content_type != CT_HANDSHAKE {
            return Err(RemotePairingError::PairVerifyFailed.into());
        }
        let plaintext = decrypt_record(&keys, true, server_seq, CT_HANDSHAKE, &payload)?;
        if plaintext.is_empty() || plaintext.len() > 4 + FINISHED_TAG_LEN - finished.len() {
            return Err(RemotePairingError::PairVerifyFailed.into());
        }
        finished.extend_from_slice(&plaintext);
        server_seq += 1;
    }
    validate_server_finished(&finished, &master, &transcript, suite)?;

    debug!("TLS-PSK handshake complete");

    Ok(TlsPskStream {
        inner: stream,
        keys,
        write_seq: 1, // seq 0 was used for client Finished
        read_seq: server_seq,
        read_buf: Vec::new(),
        pending_record: Vec::new(),
        pending_record_total: 0,
        write_buf: Vec::new(),
        peer_closed: false,
    })
}

/// An encrypted TLS-PSK stream implementing AsyncRead + AsyncWrite.
pub struct TlsPskStream<S> {
    inner: S,
    keys: KeyBlock,
    write_seq: u64,
    read_seq: u64,
    /// Decrypted plaintext buffered for reads
    read_buf: Vec<u8>,
    /// Partial inbound TLS record being assembled
    pending_record: Vec<u8>,
    /// Expected total bytes for the current inbound record (5 + body_len), 0 if unknown
    pending_record_total: usize,
    /// Partial outbound TLS record waiting to be flushed
    write_buf: Vec<u8>,
    peer_closed: bool,
}

impl<S> std::fmt::Debug for TlsPskStream<S> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TlsPskStream")
            .field("write_seq", &self.write_seq)
            .field("read_seq", &self.read_seq)
            .finish()
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin + Send> TlsPskStream<S> {
    /// Encrypt and send application data, splitting into multiple TLS records if needed.
    pub async fn write_app_data(&mut self, data: &[u8]) -> Result<(), IdeviceError> {
        for chunk in data.chunks(TLS_MAX_PLAINTEXT) {
            let encrypted = encrypt_record(&self.keys, self.write_seq, CT_APPLICATION_DATA, chunk);
            self.write_seq += 1;
            self.inner
                .write_all(&make_record(CT_APPLICATION_DATA, &encrypted))
                .await?;
        }
        self.inner.flush().await?;
        Ok(())
    }

    /// Read and decrypt application data.
    pub async fn read_app_data(&mut self) -> Result<Vec<u8>, IdeviceError> {
        let (ct, payload) = read_record(&mut self.inner, true).await?;
        if ct != CT_APPLICATION_DATA {
            return Err(IdeviceError::InternalError(format!(
                "Expected application data, got ct={ct}"
            )));
        }
        let plaintext = decrypt_record(
            &self.keys,
            true,
            self.read_seq,
            CT_APPLICATION_DATA,
            &payload,
        )?;
        self.read_seq += 1;
        Ok(plaintext)
    }
}

// AsyncRead: assemble complete TLS records across multiple poll_read calls
impl<S: AsyncRead + AsyncWrite + Unpin + Send + Sync> AsyncRead for TlsPskStream<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        if this.peer_closed || buf.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }

        // 1. Serve from decrypted buffer first
        if !this.read_buf.is_empty() {
            let n = buf.remaining().min(this.read_buf.len());
            buf.put_slice(&this.read_buf[..n]);
            this.read_buf.drain(..n);
            return Poll::Ready(Ok(()));
        }

        std::task::ready!(this.poll_pending_write(cx))?;

        // 2. Continue assembling a TLS record
        loop {
            // If we have the header (5 bytes), compute total needed
            if this.pending_record.len() >= 5 && this.pending_record_total == 0 {
                let Some(header) = this.pending_record.first_chunk::<5>() else {
                    return Poll::Ready(Err(std::io::ErrorKind::InvalidData.into()));
                };
                if !matches!(header[0], CT_APPLICATION_DATA | CT_ALERT) {
                    return Poll::Ready(Err(std::io::ErrorKind::InvalidData.into()));
                }
                let length = record_body_len(header, true)
                    .map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidData))?;
                this.pending_record_total = header.len() + length;
            }

            // If we have a complete record, decrypt it
            if this.pending_record_total > 0
                && this.pending_record.len() >= this.pending_record_total
            {
                let ct = this.pending_record[0];
                let body = this.pending_record[5..this.pending_record_total].to_vec();
                this.pending_record.drain(..this.pending_record_total);
                this.pending_record_total = 0;

                match decrypt_record(&this.keys, true, this.read_seq, ct, &body) {
                    Ok(plaintext) => {
                        this.read_seq = this
                            .read_seq
                            .checked_add(1)
                            .ok_or_else(|| std::io::Error::from(std::io::ErrorKind::InvalidData))?;
                        if ct == CT_ALERT {
                            return Poll::Ready(if plaintext == [1, 0] {
                                this.peer_closed = true;
                                Ok(())
                            } else {
                                Err(std::io::ErrorKind::InvalidData.into())
                            });
                        }
                        if plaintext.is_empty() {
                            continue;
                        }
                        let n = buf.remaining().min(plaintext.len());
                        buf.put_slice(&plaintext[..n]);
                        if n < plaintext.len() {
                            this.read_buf.extend_from_slice(&plaintext[n..]);
                        }
                        return Poll::Ready(Ok(()));
                    }
                    Err(_) => return Poll::Ready(Err(std::io::ErrorKind::InvalidData.into())),
                }
            }

            // Need more data from the underlying stream
            let mut tmp = [0u8; 16384];
            let mut tmp_buf = ReadBuf::new(&mut tmp);
            match Pin::new(&mut this.inner).poll_read(cx, &mut tmp_buf) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Ready(Ok(())) => {
                    let n = tmp_buf.filled().len();
                    if n == 0 {
                        return Poll::Ready(if this.pending_record.is_empty() {
                            Ok(())
                        } else {
                            Err(std::io::ErrorKind::UnexpectedEof.into())
                        });
                    }
                    this.pending_record.extend_from_slice(&tmp[..n]);
                    // Loop back to check if we now have a complete record
                }
            }
        }
    }
}

impl<S: AsyncWrite + Unpin> TlsPskStream<S> {
    fn poll_pending_write(&mut self, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        while !self.write_buf.is_empty() {
            match Pin::new(&mut self.inner).poll_write(cx, &self.write_buf) {
                Poll::Ready(Ok(0)) => {
                    return Poll::Ready(Err(std::io::ErrorKind::WriteZero.into()));
                }
                Poll::Ready(Ok(n)) => {
                    self.write_buf.drain(..n);
                }
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Pending => return Poll::Pending,
            }
        }
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin + Send + Sync> AsyncWrite for TlsPskStream<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let this = self.get_mut();
        if data.is_empty() {
            return Poll::Ready(Ok(0));
        }
        std::task::ready!(this.poll_pending_write(cx))?;

        let chunk = &data[..data.len().min(TLS_MAX_PLAINTEXT)];
        let next_sequence = this
            .write_seq
            .checked_add(1)
            .ok_or_else(|| std::io::Error::from(std::io::ErrorKind::InvalidData))?;
        let encrypted = encrypt_record(&this.keys, this.write_seq, CT_APPLICATION_DATA, chunk);
        this.write_buf = make_record(CT_APPLICATION_DATA, &encrypted);
        this.write_seq = next_sequence;
        // The stream has taken ownership of this chunk. The caller must not submit it
        // again if the underlying transport needs another poll to accept the record.
        match this.poll_pending_write(cx) {
            Poll::Ready(Err(error)) => Poll::Ready(Err(error)),
            Poll::Ready(Ok(())) | Poll::Pending => Poll::Ready(Ok(chunk.len())),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        std::task::ready!(this.poll_pending_write(cx))?;
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        std::task::ready!(this.poll_pending_write(cx))?;
        Pin::new(&mut this.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_and_cleartext_handshake_messages_are_bounded() {
        let header = [CT_HANDSHAKE, 3, 3, 0x40, 0x00];
        assert_eq!(record_body_len(&header, false).unwrap(), TLS_MAX_PLAINTEXT);
        assert!(record_body_len(&[CT_HANDSHAKE, 3, 3, 0x40, 1], false).is_err());
        assert!(record_body_len(&[CT_HANDSHAKE, 3, 3, 0x48, 1], true).is_err());
        assert!(record_body_len(&[CT_HANDSHAKE, 3, 3, 0, 0], false).is_err());
        assert!(server_hello(&[0x03, 0x03]).is_none());
        let mut hello = [0; 38];
        hello[..2].copy_from_slice(&TLS_12);
        hello[35..37].copy_from_slice(&[0x00, 0xaf]);
        assert!(server_hello(&hello).is_some());
        hello[34] = 33;
        assert!(server_hello(&hello).is_none());
    }

    #[tokio::test]
    async fn server_flight_accepts_fragmented_messages_within_the_record_limit() {
        let mut hello = [0; 38];
        hello[..2].copy_from_slice(&TLS_12);
        hello[2..34].copy_from_slice(&[3; 32]);
        hello[35..37].copy_from_slice(&[0x00, 0xaf]);
        let mut expected = make_handshake(HS_SERVER_HELLO, &hello);
        expected.extend_from_slice(&make_handshake(HS_SERVER_HELLO_DONE, &[]));
        let mut records = make_record(CT_HANDSHAKE, &expected[..9]);
        records.extend_from_slice(&make_record(CT_HANDSHAKE, &expected[9..]));
        let mut transcript = Vec::new();
        let (random, suite) = read_server_flight(&mut records.as_slice(), &mut transcript)
            .await
            .unwrap();
        assert_eq!(random, [3; 32]);
        assert!(matches!(suite, CipherSuite::Aes256CbcSha384));
        assert_eq!(transcript, expected);
    }

    #[derive(Default)]
    struct PendingWriter {
        paused: bool,
        bytes: Vec<u8>,
    }

    impl AsyncRead for PendingWriter {
        fn poll_read(
            self: Pin<&mut Self>,
            _: &mut Context<'_>,
            _: &mut ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    impl AsyncWrite for PendingWriter {
        fn poll_write(
            mut self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            if !self.paused {
                self.paused = true;
                cx.waker().wake_by_ref();
                return Poll::Pending;
            }
            self.bytes.extend_from_slice(buf);
            Poll::Ready(Ok(buf.len()))
        }

        fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }

        fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn buffered_write_survives_backpressure_without_resubmitting_the_chunk() {
        let suite = CipherSuite::Aes256CbcSha384;
        let mut stream = TlsPskStream {
            inner: PendingWriter::default(),
            keys: derive_key_block(&[4; 48], &[5; 32], &[6; 32], suite),
            write_seq: 0,
            read_seq: 0,
            read_buf: Vec::new(),
            pending_record: Vec::new(),
            pending_record_total: 0,
            write_buf: Vec::new(),
            peer_closed: false,
        };
        stream.write_all(b"synthetic-input").await.unwrap();
        stream.shutdown().await.unwrap();

        let mut bytes = stream.inner.bytes.as_slice();
        let (content_type, body) = read_record(&mut bytes, true).await.unwrap();
        assert!(bytes.is_empty());
        assert_eq!(content_type, CT_APPLICATION_DATA);
        assert_eq!(
            decrypt_record(&stream.keys, false, 0, content_type, &body).unwrap(),
            b"synthetic-input"
        );
    }

    #[test]
    fn server_finished_requires_the_exact_transcript() {
        for suite in [CipherSuite::Aes128CbcSha, CipherSuite::Aes256CbcSha384] {
            let master = [1; 48];
            let transcript = b"synthetic-transcript";
            let proof = finished_verify_data(&master, b"server finished", transcript, suite);
            let finished = make_handshake(HS_FINISHED, &proof);
            assert!(validate_server_finished(&finished, &master, transcript, suite).is_ok());
            assert!(
                validate_server_finished(&finished, &master, b"unrelated-transcript", suite)
                    .is_err()
            );
        }
    }

    #[test]
    fn server_finished_requires_the_exact_message() {
        let suite = CipherSuite::Aes256CbcSha384;
        let master = [2; 48];
        let transcript = b"synthetic-transcript";
        let proof = finished_verify_data(&master, b"server finished", transcript, suite);
        let wrong_message = make_handshake(HS_SERVER_HELLO_DONE, &proof);
        assert!(validate_server_finished(&wrong_message, &master, transcript, suite).is_err());
    }
}
