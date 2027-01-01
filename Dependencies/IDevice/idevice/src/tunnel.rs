// Jackson Coxson
//! CDTunnel protocol for establishing IPv6 tunnels to iOS devices.
//!
//! This module is transport-agnostic: the CDTunnel handshake and packet I/O
//! work over any [`ReadWrite`] stream, whether that's a direct USB socket
//! (via CoreDeviceProxy), a TLS-PSK encrypted TCP connection (via remoted),
//! or anything else.

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tracing::debug;

use crate::{IdeviceError, ReadWrite};

const CDTUNNEL_MAGIC: &[u8] = b"CDTunnel";
const IPV6_HEADER_SIZE: usize = 40;
const DEFAULT_MTU: u16 = 16000;

/// Result of the CDTunnel handshake containing network configuration.
#[derive(Debug, Clone)]
pub struct TunnelInfo {
    /// IPv6 address assigned to the host side of the tunnel
    pub client_address: String,
    /// Subnet mask for the tunnel (may be empty if not provided)
    pub netmask: String,
    /// IPv6 address of the device side of the tunnel
    pub server_address: String,
    /// Negotiated MTU for the tunnel
    pub mtu: u16,
    /// RSD port on the device (accessible through the tunnel)
    pub server_rsd_port: u16,
}

impl TunnelInfo {
    /// Both transports must validate the same wire fields before publishing a tunnel.
    pub(crate) fn from_response(bytes: &[u8]) -> Result<Self, IdeviceError> {
        #[derive(serde::Deserialize)]
        struct Parameters {
            address: std::net::Ipv6Addr,
            #[serde(default)]
            netmask: String,
            mtu: u16,
        }

        #[derive(serde::Deserialize)]
        struct Response {
            #[serde(rename = "clientParameters")]
            client: Parameters,
            #[serde(rename = "serverAddress")]
            server: std::net::Ipv6Addr,
            #[serde(rename = "serverRSDPort")]
            port: std::num::NonZeroU16,
        }

        let reply: Response = serde_json::from_slice(bytes)
            .map_err(|_| IdeviceError::UnexpectedResponse("invalid CDTunnel parameters".into()))?;
        // The adapter derives its MSS by subtracting the IPv6 and TCP headers.
        if usize::from(reply.client.mtu) <= IPV6_HEADER_SIZE + 20 {
            return Err(IdeviceError::UnexpectedResponse(
                "invalid CDTunnel MTU".into(),
            ));
        }
        Ok(Self {
            client_address: reply.client.address.to_string(),
            netmask: reply.client.netmask,
            server_address: reply.server.to_string(),
            mtu: reply.client.mtu,
            server_rsd_port: reply.port.get(),
        })
    }
}

/// A CDTunnel connection that carries raw IPv6 packets.
///
/// After handshake, call `send_packet` / `recv_packet` to exchange
/// raw IPv6 packets with the device. These can be fed into jktcp or
/// a TUN device.
#[derive(Debug)]
pub struct CdTunnel<R: ReadWrite> {
    pub(crate) inner: R,
    pub info: TunnelInfo,
}

impl<R: ReadWrite> CdTunnel<R> {
    /// Perform the CDTunnel handshake on an already-connected (and optionally
    /// TLS-wrapped) stream. Returns a tunnel ready for packet I/O.
    pub async fn handshake(mut stream: R) -> Result<Self, IdeviceError> {
        let request = serde_json::json!({
            "type": "clientHandshakeRequest",
            "mtu": DEFAULT_MTU
        });
        let body = serde_json::to_vec(&request)?;

        stream.write_all(CDTUNNEL_MAGIC).await?;
        stream.write_all(&(body.len() as u16).to_be_bytes()).await?;
        stream.write_all(&body).await?;
        stream.flush().await?;

        debug!("Sent CDTunnel handshake request");

        let mut magic_buf = vec![0u8; CDTUNNEL_MAGIC.len()];
        stream.read_exact(&mut magic_buf).await?;
        if magic_buf != CDTUNNEL_MAGIC {
            return Err(IdeviceError::UnexpectedResponse(
                "invalid CDTunnel magic in handshake response".into(),
            ));
        }

        let mut len_buf = [0u8; 2];
        stream.read_exact(&mut len_buf).await?;
        let response_len = u16::from_be_bytes(len_buf) as usize;

        let mut response_buf = vec![0u8; response_len];
        stream.read_exact(&mut response_buf).await?;

        let info = TunnelInfo::from_response(&response_buf)?;
        debug!("CDTunnel established");

        Ok(Self {
            inner: stream,
            info,
        })
    }

    /// Send a raw IPv6 packet to the device through the tunnel.
    pub async fn send_packet(&mut self, packet: &[u8]) -> Result<(), IdeviceError> {
        self.inner.write_all(packet).await?;
        self.inner.flush().await?;
        Ok(())
    }

    /// Receive a raw IPv6 packet from the device through the tunnel.
    /// Returns the complete IPv6 packet (header + payload).
    pub async fn recv_packet(&mut self) -> Result<Vec<u8>, IdeviceError> {
        let mut header = [0u8; IPV6_HEADER_SIZE];
        self.inner.read_exact(&mut header).await?;

        let payload_len = u16::from_be_bytes([header[4], header[5]]) as usize;

        let mut payload = vec![0u8; payload_len];
        self.inner.read_exact(&mut payload).await?;

        let mut packet = Vec::with_capacity(IPV6_HEADER_SIZE + payload_len);
        packet.extend_from_slice(&header);
        packet.extend_from_slice(&payload);

        Ok(packet)
    }

    /// Consume the tunnel and return the underlying stream.
    pub fn into_inner(self) -> R {
        self.inner
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    // No device or credential. The peer sends only a framed, synthetic response.
    async fn handshake(mtu: Value, port: Value) -> Result<TunnelInfo, IdeviceError> {
        let (client, mut peer) = tokio::io::duplex(1024);
        let mut reply = json!({
            "clientParameters": {"address":"fd00::1","mtu":mtu},
            "serverAddress":"fd00::2", "serverRSDPort":port
        });
        if mtu.is_null() {
            reply["clientParameters"]
                .as_object_mut()
                .unwrap()
                .remove("mtu");
        }
        if port.is_null() {
            reply.as_object_mut().unwrap().remove("serverRSDPort");
        }
        let bytes = serde_json::to_vec(&reply).unwrap();
        peer.write_all(b"CDTunnel").await.unwrap();
        peer.write_all(&u16::try_from(bytes.len()).unwrap().to_be_bytes())
            .await
            .unwrap();
        peer.write_all(&bytes).await.unwrap();
        CdTunnel::handshake(client)
            .await
            .map(|connection| connection.info)
    }

    #[tokio::test]
    async fn t07_preserves_exact_negotiated_values() {
        for (mtu, port) in [(1280, 1), (16000, 62078), (65535, 65535)] {
            let info = handshake(json!(mtu), json!(port)).await.unwrap();
            assert_eq!((info.mtu, info.server_rsd_port), (mtu, port));
        }
    }

    #[tokio::test]
    async fn t07_mtu_must_fit_the_tunnel_and_leave_room_for_payload() {
        for invalid in [
            json!(65536),
            json!(60),
            json!(0),
            json!(-1),
            json!("1500"),
            Value::Null,
        ] {
            assert!(handshake(invalid, json!(1)).await.is_err());
        }
    }

    #[tokio::test]
    async fn t07_rsd_port_is_required_nonzero_and_checked_before_conversion() {
        for invalid in [json!(65537), json!(0), json!(-1), json!("1"), Value::Null] {
            assert!(handshake(json!(16000), invalid).await.is_err());
        }
    }
}
