//! Batch 3 helpers: trusted networks, the Bluetooth multiplexing
//! codec, and shared constants for the photo and shared-input
//! plugins. Everything here is additive: the Wi-Fi transport and
//! the existing packet types are untouched, and Bluetooth stays
//! off unless the user switches it on.
//!
//! Bluetooth wire format, as KDE Connect implements it (desktop
//! core/backends/bluetooth, Android backends/bluetooth): an RFCOMM
//! stream to the service UUID below carries multiplexed channels.
//! Every frame is a 19-byte header (1 byte message type, 2 bytes
//! big-endian payload length excluding the header, 16 bytes channel
//! UUID) followed by the payload. Message types: 0 protocol
//! version, 1 open channel, 2 close channel, 3 read, 4 write. The
//! default channel exists implicitly and carries the identity
//! packet first, exactly like the LAN transport; payload channels
//! are opened on demand with fresh UUIDs named in the payload
//! transfer info. Only version 1 of the multiplexing protocol is
//! spoken (lowest and highest supported are both 1).

use serde::{Deserialize, Serialize};
use std::path::Path;

/// RFCOMM service UUID KDE Connect registers with BlueZ / Android.
pub const BLUETOOTH_SERVICE_UUID: &str = "185f3df4-3268-4e3f-9fca-d4d5059915bd";
/// Implicit main channel of the multiplexing protocol.
pub const BLUETOOTH_DEFAULT_CHANNEL: &str = "a0d0aaf4-1072-4d81-aa35-902a954b1266";

pub const MUX_PROTOCOL_VERSION: u8 = 0;
pub const MUX_OPEN_CHANNEL: u8 = 1;
pub const MUX_CLOSE_CHANNEL: u8 = 2;
pub const MUX_READ: u8 = 3;
pub const MUX_WRITE: u8 = 4;

/// Largest payload one multiplex frame may carry (length is u16).
pub const MUX_MAX_PAYLOAD: usize = 0xffff;

/// User switches for batch 3, stored in batch3.json in the state
/// directory. Defaults keep every new behaviour off or inert:
/// trusted networks disabled (all networks allowed) and Bluetooth
/// disabled (no profile is registered, no socket is opened).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Batch3Config {
    #[serde(default, rename = "trustedNetworksEnabled")]
    pub trusted_enabled: bool,
    #[serde(default, rename = "trustedSsids")]
    pub trusted_ssids: Vec<String>,
    #[serde(default, rename = "bluetoothEnabled")]
    pub bluetooth_enabled: bool,
}

impl Batch3Config {
    pub fn load(dir: &Path) -> Self {
        std::fs::read_to_string(dir.join("batch3.json"))
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, dir: &Path) {
        if let Ok(text) = serde_json::to_string_pretty(self) {
            let _ = std::fs::write(dir.join("batch3.json"), format!("{}\n", text));
        }
    }

    /// Whether connecting/advertising is allowed on the network
    /// the machine is currently on. With trusted networks off
    /// everything is allowed. With it on, only a listed SSID is
    /// allowed: an unknown SSID (wired, hotspot with no name, or
    /// detection failure) is not trusted, matching the stock
    /// Android behaviour of staying silent off trusted Wi-Fi.
    pub fn network_allowed(&self, current_ssid: Option<&str>) -> bool {
        ssid_allowed(self.trusted_enabled, &self.trusted_ssids, current_ssid)
    }
}

pub fn ssid_allowed(enabled: bool, trusted: &[String], current: Option<&str>) -> bool {
    if !enabled {
        return true;
    }
    match current {
        Some(ssid) => trusted.iter().any(|t| t == ssid),
        None => false,
    }
}

/// Parse `nmcli -t -f ACTIVE,SSID dev wifi` output: the active
/// row reads `yes:<ssid>` (colons inside an SSID are escaped as
/// `\:` by nmcli terse mode).
pub fn parse_nmcli_ssid(output: &str) -> Option<String> {
    for line in output.lines() {
        if let Some(rest) = line.strip_prefix("yes:") {
            let ssid = rest.replace("\\:", ":").trim().to_string();
            if !ssid.is_empty() {
                return Some(ssid);
            }
        }
    }
    None
}

/// Current Wi-Fi SSID, best effort: NetworkManager first, then
/// iwgetid. None on wired-only machines or when neither tool can
/// answer. Callers cache this; it spawns a process.
pub fn current_ssid() -> Option<String> {
    if let Ok(out) = std::process::Command::new("nmcli")
        .args(["-t", "-f", "ACTIVE,SSID", "dev", "wifi"])
        .output()
    {
        if out.status.success() {
            if let Some(ssid) = parse_nmcli_ssid(&String::from_utf8_lossy(&out.stdout)) {
                return Some(ssid);
            }
        }
    }
    if let Ok(out) = std::process::Command::new("iwgetid").arg("-r").output() {
        if out.status.success() {
            let ssid = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !ssid.is_empty() {
                return Some(ssid);
            }
        }
    }
    None
}

/// Parse a canonical UUID string into its 16 wire bytes.
pub fn uuid_bytes(uuid: &str) -> Option<[u8; 16]> {
    let hex: String = uuid.chars().filter(|c| *c != '-').collect();
    if hex.len() != 32 {
        return None;
    }
    let mut out = [0u8; 16];
    for i in 0..16 {
        out[i] = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(out)
}

pub fn uuid_string(bytes: &[u8; 16]) -> String {
    let h: Vec<String> = bytes.iter().map(|b| format!("{:02x}", b)).collect();
    format!(
        "{}-{}-{}-{}-{}",
        h[0..4].join(""),
        h[4..6].join(""),
        h[6..8].join(""),
        h[8..10].join(""),
        h[10..16].join("")
    )
}

/// One multiplex frame, header already decoded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MuxFrame {
    pub msg_type: u8,
    pub channel: [u8; 16],
    pub payload: Vec<u8>,
}

/// Encode one frame. Payloads longer than a frame can carry are
/// split by the caller; here they are truncated to the u16 limit
/// only in the sense that encoding refuses them (returns None).
pub fn encode_frame(msg_type: u8, channel: &[u8; 16], payload: &[u8]) -> Option<Vec<u8>> {
    if payload.len() > MUX_MAX_PAYLOAD {
        return None;
    }
    let mut out = Vec::with_capacity(19 + payload.len());
    out.push(msg_type);
    out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    out.extend_from_slice(channel);
    out.extend_from_slice(payload);
    Some(out)
}

/// The protocol-version frame both sides send first: type 0, a
/// 4-byte payload of lowest/highest supported version (1 and 1),
/// empty channel UUID.
pub fn version_frame() -> Vec<u8> {
    encode_frame(MUX_PROTOCOL_VERSION, &[0u8; 16], &[0, 1, 0, 1])
        .expect("version frame always fits")
}

/// Incremental frame parser for a byte stream that may deliver
/// partial headers or several frames at once.
#[derive(Default)]
pub struct MuxParser {
    buf: Vec<u8>,
}

impl MuxParser {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feed bytes; returns every frame completed by them.
    pub fn push(&mut self, data: &[u8]) -> Vec<MuxFrame> {
        self.buf.extend_from_slice(data);
        let mut frames = Vec::new();
        loop {
            if self.buf.len() < 19 {
                break;
            }
            let len = u16::from_be_bytes([self.buf[1], self.buf[2]]) as usize;
            if self.buf.len() < 19 + len {
                break;
            }
            let mut channel = [0u8; 16];
            channel.copy_from_slice(&self.buf[3..19]);
            frames.push(MuxFrame {
                msg_type: self.buf[0],
                channel,
                payload: self.buf[19..19 + len].to_vec(),
            });
            self.buf.drain(..19 + len);
        }
        frames
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trusted_network_gate() {
        let list = vec!["Home".to_string(), "Office".to_string()];
        assert!(ssid_allowed(false, &list, None));
        assert!(ssid_allowed(false, &[], Some("Anywhere")));
        assert!(ssid_allowed(true, &list, Some("Home")));
        assert!(!ssid_allowed(true, &list, Some("Cafe")));
        assert!(!ssid_allowed(true, &list, None));
        assert!(!ssid_allowed(true, &[], Some("Home")));
    }

    #[test]
    fn nmcli_ssid_parse() {
        assert_eq!(
            parse_nmcli_ssid("no:Other\nyes:Home\\:5G\n").as_deref(),
            Some("Home:5G")
        );
        assert_eq!(parse_nmcli_ssid("no:Other\n"), None);
        assert_eq!(parse_nmcli_ssid(""), None);
    }

    #[test]
    fn mux_frame_round_trip_split_and_batched() {
        let channel = uuid_bytes(BLUETOOTH_DEFAULT_CHANNEL).unwrap();
        assert_eq!(uuid_string(&channel), BLUETOOTH_DEFAULT_CHANNEL);
        let a = encode_frame(MUX_WRITE, &channel, b"hello\n").unwrap();
        let b = version_frame();
        let mut parser = MuxParser::new();
        // Split inside the header, then deliver the rest plus a
        // second frame in one chunk.
        assert!(parser.push(&a[..7]).is_empty());
        let mut rest = a[7..].to_vec();
        rest.extend_from_slice(&b);
        let frames = parser.push(&rest);
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0].msg_type, MUX_WRITE);
        assert_eq!(frames[0].channel, channel);
        assert_eq!(frames[0].payload, b"hello\n");
        assert_eq!(frames[1].msg_type, MUX_PROTOCOL_VERSION);
        assert_eq!(frames[1].payload, vec![0, 1, 0, 1]);
        assert!(encode_frame(MUX_WRITE, &channel, &vec![0u8; 0x10000]).is_none());
    }
}
