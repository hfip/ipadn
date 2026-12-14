//! Client-side pairing with another device on the network (Apple TV).
//!
//! The Apple TV advertises `_remotepairing-manual-pairing._tcp` while its
//! Settings › Remotes and Devices › Remote App and Devices screen is open.
//! iPadn connects to that service as a RemotePairing client; the TV shows a
//! PIN, the user types it into iPadn, and pair-setup yields the same remote
//! pairing file a computer would create. Afterwards the device is reached
//! over `_remotepairing._tcp` (matched by the pairing file's `alt_irk`
//! authTag) and the existing install path opens the tunnel to it.
//!
//! The PIN is requested through the event callback (`EVENT_PIN_NEEDED`) and
//! supplied from another thread with [`submit_pin`], so the caller can show
//! its PIN entry UI only once the TV is actually displaying a code.

use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine as _;
use idevice::remote_pairing::{PeerDevice, RemotePairingClient, RpPairingFile, RpPairingSocket};
use serde::Deserialize;
use serde_json::{Value as Json, json};
use tokio::sync::{Notify, oneshot};

use crate::pairing::Events;
use crate::{Failure, fail, failure};

pub const EVENT_CONNECTED: i32 = 0;
pub const EVENT_PIN_NEEDED: i32 = 1;

/// How long iPadn waits for the user to read the PIN off the TV and type it.
const PAIRING_TIMEOUT: Duration = Duration::from_secs(300);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(12);

#[derive(Deserialize)]
pub struct PairRemoteRequest {
    /// Address of the device, from Bonjour discovery.
    pub host: String,
    /// Port of `_remotepairing-manual-pairing._tcp`, from discovery.
    pub port: u16,
    /// The name this app presents as the pairing host, e.g. "iPadn".
    #[serde(default)]
    pub hostname: Option<String>,
}

#[derive(Deserialize)]
pub struct AuthTagRequest {
    /// Path of the remote pairing (RPPairing) file for the device.
    pub pairing_file: String,
    /// `identifier` TXT value of a `_remotepairing._tcp` advertisement.
    pub identifier: String,
    /// `authTag` TXT value of the same advertisement.
    pub auth_tag: String,
}

/// The pairing in progress, so another thread can supply the PIN or stop it.
struct InProgress {
    pin: Option<oneshot::Sender<String>>,
    stop: Arc<Notify>,
}

static CURRENT: Mutex<Option<InProgress>> = Mutex::new(None);

/// The PIN the TV shows is exactly six digits. idevice slices the first
/// six bytes for SRP, so anything shorter would panic inside the library;
/// invalid input is rejected here and never reaches it.
fn is_valid_pin(pin: &str) -> bool {
    pin.len() == 6 && pin.bytes().all(|byte| byte.is_ascii_digit())
}

/// Hands the PIN the user typed to the pairing waiting for it.
/// Returns false when no pairing is waiting (already cancelled or finished)
/// or the PIN is not six digits; a rejected PIN keeps the pairing waiting
/// so the user can correct it.
pub fn submit_pin(pin: String) -> bool {
    if !is_valid_pin(&pin) {
        return false;
    }
    let sender = CURRENT
        .lock()
        .ok()
        .and_then(|mut current| current.as_mut().and_then(|state| state.pin.take()));
    match sender {
        Some(sender) => sender.send(pin).is_ok(),
        None => false,
    }
}

pub fn cancel() {
    if let Some(stop) = CURRENT
        .lock()
        .ok()
        .and_then(|current| current.as_ref().map(|state| state.stop.clone()))
    {
        // Stores a permit when nothing waits yet, so an early cancel is kept.
        stop.notify_one();
    }
}

/// A stable, non-reversible key for telling paired devices apart without
/// storing or logging the device UDID itself. FNV-1a: deduplication only,
/// never a security decision.
fn peer_key(remotepairing_udid: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in remotepairing_udid.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{hash:016x}")
}

pub async fn pair_remote(request: PairRemoteRequest, events: Events) -> Result<Json, Failure> {
    let ip: IpAddr = request.host.parse().map_err(fail("request"))?;
    let address = SocketAddr::new(ip, request.port);
    let hostname = request.hostname.as_deref().unwrap_or("iPadn");

    let (pin_sender, pin_receiver) = oneshot::channel::<String>();
    let stop = Arc::new(Notify::new());
    {
        let mut current = CURRENT.lock().map_err(fail("pairing"))?;
        if current.is_some() {
            return Err(failure("pairing", "another pairing is in progress"));
        }
        *current = Some(InProgress {
            pin: Some(pin_sender),
            stop: stop.clone(),
        });
    }
    // Whatever happens below, the slot must be freed for the next attempt.
    struct ClearOnDrop;
    impl Drop for ClearOnDrop {
        fn drop(&mut self) {
            if let Ok(mut current) = CURRENT.lock() {
                *current = None;
            }
        }
    }
    let _clear = ClearOnDrop;

    let pin_receiver = Arc::new(tokio::sync::Mutex::new(Some(pin_receiver)));
    let work = async {
        let stream = tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(address))
            .await
            .map_err(|_| failure("connect", "timed out"))?
            .map_err(fail("connect"))?;
        events.send(EVENT_CONNECTED, "");
        let mut pairing = RpPairingFile::generate(hostname);
        let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), hostname);
        client
            .connect(&mut pairing, || {
                let pin_receiver = pin_receiver.clone();
                async move {
                    events.send(EVENT_PIN_NEEDED, "");
                    let receiver = pin_receiver.lock().await.take();
                    match receiver {
                        Some(receiver) => match receiver.await {
                            Ok(pin) if is_valid_pin(&pin) => pin,
                            // Cancelled or invalid: park here and let the
                            // outer select drop the whole pairing. Returning
                            // a short PIN would panic inside idevice.
                            _ => std::future::pending().await,
                        },
                        None => std::future::pending().await,
                    }
                }
            })
            .await
            .map_err(fail("pairing"))?;
        let peer = client.paired_peer_device().map_err(fail("pairing"))?;
        Ok::<_, Failure>(json!({
            "ok": true,
            "device_name": peer.name,
            "device_model": peer.model,
            "peer_key": peer_key(&peer.remotepairing_udid),
            "pairing_file": base64::engine::general_purpose::STANDARD.encode(pairing.to_bytes()),
        }))
    };
    tokio::select! {
        biased;
        _ = stop.notified() => Err(failure("cancelled", "cancelled")),
        _ = tokio::time::sleep(PAIRING_TIMEOUT) => Err(failure("timeout", "timed out")),
        result = work => result,
    }
}

/// Whether a `_remotepairing._tcp` advertisement belongs to the device this
/// pairing file was made with. The authTag is a hint for picking the right
/// endpoint; trust is still established by pair-verify afterwards.
pub async fn auth_tag_matches(request: AuthTagRequest) -> Result<Json, Failure> {
    let pairing = RpPairingFile::read_from_file(&request.pairing_file)
        .await
        .map_err(fail("pairing_file"))?;
    let matches = pairing.alt_irk().is_some_and(|alt_irk| {
        PeerDevice::validate_auth_tag(alt_irk, &request.identifier, &request.auth_tag)
    });
    Ok(json!({ "ok": true, "matches": matches }))
}

#[cfg(test)]
mod tests {
    use super::{is_valid_pin, peer_key};

    #[test]
    fn peer_key_is_stable_and_distinct() {
        assert_eq!(peer_key("device-a"), peer_key("device-a"));
        assert_ne!(peer_key("device-a"), peer_key("device-b"));
        assert_eq!(peer_key("device-a").len(), 16);
    }

    #[test]
    fn pin_must_be_six_digits() {
        assert!(is_valid_pin("123456"));
        assert!(!is_valid_pin(""));
        assert!(!is_valid_pin("12345"));
        assert!(!is_valid_pin("1234567"));
        assert!(!is_valid_pin("12345a"));
    }
}
