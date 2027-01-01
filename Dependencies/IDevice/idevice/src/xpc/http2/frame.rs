// Jackson Coxson

use crate::IdeviceError;
use crate::xpc::errors::XpcError;

/// Fixed HTTP/2 frame header size: 3-byte length, 1-byte type, 1-byte flags,
/// 4-byte stream id.
const FRAME_HEADER_LEN: usize = 9;
// Our SETTINGS never raises HTTP/2's default maximum frame payload.
pub(super) const MAX_FRAME_SIZE: usize = 16_384;

pub trait HttpFrame {
    fn serialize(&self) -> Vec<u8>;
}

#[derive(Debug)]
#[allow(dead_code)] // we don't care about frames from the device
pub enum Frame {
    Settings(SettingsFrame),
    WindowUpdate(WindowUpdateFrame),
    Headers(HeadersFrame),
    Data(DataFrame),
    RstStream(RstStreamFrame),
}

impl Frame {
    /// Parse a single frame from the front of `buf`.
    ///
    /// Returns `Ok(None)` when `buf` does not yet hold a complete frame (the
    /// caller should read more bytes and retry). On success returns the frame
    /// and how many bytes it consumed, so the caller can drain exactly that much
    /// — this keeps frame reassembly cancellation-safe: a partially-received
    /// frame stays buffered until it is whole. RST_STREAM and GOAWAY surface as
    /// errors (they consume no bytes; the connection is finished either way).
    pub fn parse(buf: &[u8]) -> Result<Option<(Self, usize)>, IdeviceError> {
        if buf.len() < FRAME_HEADER_LEN {
            return Ok(None);
        }
        let frame_len = u32::from_be_bytes([0x00, buf[0], buf[1], buf[2]]) as usize;
        let frame_type = buf[3];
        let flags = buf[4];
        let stream_id = u32::from_be_bytes([buf[5] & 0x7f, buf[6], buf[7], buf[8]]);
        let valid_header = match frame_type {
            0 | 1 => stream_id != 0,
            3 => stream_id != 0 && frame_len == 4,
            4 => stream_id == 0 && frame_len % 6 == 0 && (flags & 1 == 0 || frame_len == 0),
            7 => stream_id == 0 && frame_len >= 8,
            8 => frame_len == 4,
            _ => true,
        };
        if !valid_header || frame_len > MAX_FRAME_SIZE {
            return Err(IdeviceError::UnexpectedResponse(
                "invalid HTTP/2 frame header".into(),
            ));
        }

        let total = FRAME_HEADER_LEN + frame_len;
        if buf.len() < total {
            return Ok(None);
        }
        let body = &buf[FRAME_HEADER_LEN..total];

        let frame = match frame_type {
            0x00 => Self::Data(DataFrame {
                stream_id,
                payload: body.to_vec(),
                end_stream: flags & 0x01 != 0,
            }),
            0x01 => Self::Headers(HeadersFrame { stream_id }),
            0x03 => Self::RstStream(RstStreamFrame { stream_id }),
            0x04 => {
                // settings: a sequence of (u16 identifier, u32 value) entries
                let mut settings = Vec::new();
                let mut i = 0;
                while i + 6 <= body.len() {
                    let setting_type = u16::from_be_bytes([body[i], body[i + 1]]);
                    let value =
                        u32::from_be_bytes([body[i + 2], body[i + 3], body[i + 4], body[i + 5]]);
                    settings.push(match setting_type {
                        0x03 => Setting::MaxConcurrentStreams(value),
                        0x04 if value <= i32::MAX as u32 => Setting::InitialWindowSize(value),
                        _ => return Err(XpcError::UnknownHttpSetting(setting_type).into()),
                    });
                    i += 6;
                }
                Self::Settings(SettingsFrame {
                    settings,
                    stream_id,
                    flags,
                })
            }
            // The optional debug field is arbitrary peer data.
            0x07 => return Err(XpcError::HttpGoAway("peer closed connection".into()).into()),
            0x08 => {
                let window = u32::from_be_bytes([body[0] & 0x7f, body[1], body[2], body[3]]);
                if window == 0 {
                    return Err(IdeviceError::UnexpectedResponse(
                        "invalid HTTP/2 window increment".into(),
                    ));
                }
                Self::WindowUpdate(WindowUpdateFrame {
                    increment_size: window,
                    stream_id,
                })
            }
            _ => return Err(XpcError::UnknownFrame(frame_type).into()),
        };

        Ok(Some((frame, total)))
    }
}

#[derive(Debug, Clone)]
pub struct SettingsFrame {
    pub settings: Vec<Setting>,
    pub stream_id: u32,
    pub flags: u8,
}

#[derive(Debug, Clone)]
pub enum Setting {
    MaxConcurrentStreams(u32),
    InitialWindowSize(u32),
}

impl Setting {
    fn serialize(&self) -> Vec<u8> {
        match self {
            Setting::MaxConcurrentStreams(m) => {
                let mut res = vec![0x00, 0x03];
                res.extend(m.to_be_bytes());
                res
            }
            Setting::InitialWindowSize(s) => {
                let mut res = vec![0x00, 0x04];
                res.extend(s.to_be_bytes());
                res
            }
        }
    }
}

impl HttpFrame for SettingsFrame {
    fn serialize(&self) -> Vec<u8> {
        let settings = self
            .settings
            .iter()
            .map(|x| x.serialize())
            .collect::<Vec<Vec<u8>>>()
            .concat();
        let settings_len = (settings.len() as u32).to_be_bytes();
        let mut res = vec![
            settings_len[1],
            settings_len[2],
            settings_len[3],
            0x04,
            self.flags,
        ];
        res.extend(self.stream_id.to_be_bytes());
        res.extend(settings);
        res
    }
}

#[derive(Debug, Clone)]
pub struct WindowUpdateFrame {
    pub increment_size: u32,
    pub stream_id: u32,
}

impl HttpFrame for WindowUpdateFrame {
    fn serialize(&self) -> Vec<u8> {
        let mut res = vec![0x00, 0x00, 0x04, 0x08, 0x00]; // size, frame ID, flags
        res.extend(self.stream_id.to_be_bytes());
        res.extend(self.increment_size.to_be_bytes());
        res
    }
}

#[derive(Debug, Clone)]
/// We don't actually care about this frame according to spec. This is just to open new channels.
pub struct HeadersFrame {
    pub stream_id: u32,
}

impl HttpFrame for HeadersFrame {
    fn serialize(&self) -> Vec<u8> {
        let mut res = vec![0x00, 0x00, 0x00, 0x01, 0x04];
        res.extend(self.stream_id.to_be_bytes());
        res
    }
}

#[derive(Debug, Clone)]
pub struct RstStreamFrame {
    pub stream_id: u32,
}

#[derive(Debug, Clone)]
pub struct DataFrame {
    pub stream_id: u32,
    pub payload: Vec<u8>,
    /// Sets END_STREAM, marking this as the last frame we send on the stream.
    pub end_stream: bool,
}

impl HttpFrame for DataFrame {
    fn serialize(&self) -> Vec<u8> {
        let mut res = (self.payload.len() as u32).to_be_bytes().to_vec();
        res.remove(0); // only 3 significant bytes
        res.push(0x00); // frame type
        res.push(if self.end_stream { 0x01 } else { 0x00 }); // flags
        res.extend(self.stream_id.to_be_bytes());
        res.extend(self.payload.clone());
        res
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn t07_data_waits_for_a_complete_frame_with_exact_consumption() {
        let mut peer = vec![0, 64, 0, 0, 1, 0, 0, 0, 1];
        peer.resize(9 + 16384, 0x7f);
        for size in [0, 8, 9, peer.len() - 1] {
            assert!(Frame::parse(&peer[..size]).unwrap().is_none());
        }
        peer.push(0);
        let Some((Frame::Data(data), consumed)) = Frame::parse(&peer).unwrap() else {
            panic!("expected exactly one DATA frame")
        };
        assert_eq!(consumed, 9 + 16384);
        assert_eq!(data.payload, vec![0x7f; 16384]);
        assert!(data.end_stream);
    }

    #[test]
    fn t07_check_advertised_receive_limit_before_waiting_for_body() {
        assert!(Frame::parse(&[0, 64, 1, 0, 0, 0, 0, 0, 1]).is_err());
    }

    #[test]
    fn t07_rejects_malformed_control_frames() {
        for invalid in [
            &[0, 0, 0, 0, 0, 0, 0, 0, 0][..],
            &[0, 0, 1, 4, 0, 0, 0, 0, 0, 1],
            &[0, 0, 0, 3, 0, 0, 0, 0, 1],
            &[0, 0, 4, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        ] {
            assert!(Frame::parse(invalid).is_err());
        }
    }

    #[test]
    fn t07_goaway_debug_data_stays_private() {
        let mut frame = vec![0, 0, 23, 7, 0, 0, 0, 0, 0];
        frame.extend([0; 8]);
        frame.extend(b"fixture-private");
        let failure = Frame::parse(&frame).unwrap_err();
        assert!(!format!("{failure:?}").contains("fixture-private"));
    }
}
