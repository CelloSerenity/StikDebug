mod ffi;

use pktkit::ovpn::{PeerConfig, Server, ServerConfig};
use purecrypto::{
    ec::BoxedEcdsaPrivateKey,
    rng::{OsRng, RngCore},
    tls::{ClientAuth, Config, ProtocolVersion, RootCertStore, SigningKey},
};
use rcgen::{
    BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, KeyPair, KeyUsagePurpose,
};
use serde::{Deserialize, Serialize};
use std::{
    io,
    net::{Ipv4Addr, SocketAddr, UdpSocket},
    sync::{
        Arc, OnceLock, Weak,
        atomic::{AtomicU64, Ordering},
    },
};
use time::{Duration, OffsetDateTime};

pub const DEFAULT_PORT: u16 = 51820;
const TARGET: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 1);
const CLIENT: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 10);
const GATEWAY: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 9);
const SERVER_NAME: &str = "StikLoopback";

/// Store this JSON in the host app's protected storage. It contains private keys.
#[derive(Serialize, Deserialize)]
pub struct Identity {
    ca: Vec<u8>,
    server_cert: Vec<u8>,
    server_key: Vec<u8>,
    client_cert: Vec<u8>,
    client_pem: String,
    client_key_pem: String,
    ca_pem: String,
}

impl Identity {
    pub fn generate() -> Result<Self, rcgen::Error> {
        use rcgen::Issuer;

        let mut root = certificate_params("StikLoopback Local CA");
        root.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        root.key_usages = vec![KeyUsagePurpose::KeyCertSign];
        let ca_key = KeyPair::generate()?;
        let ca_cert = root.self_signed(&ca_key)?;
        let ca = Issuer::new(root, ca_key);

        let mut server = certificate_params(SERVER_NAME);
        server.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        server.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        let server_key = KeyPair::generate()?;
        let server_cert = server.signed_by(&server_key, &ca)?;

        let mut client = certificate_params("StikLoopback Client");
        client.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
        client.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        let client_key = KeyPair::generate()?;
        let client_cert = client.signed_by(&client_key, &ca)?;

        Ok(Self {
            ca: ca_cert.der().to_vec(),
            server_cert: server_cert.der().to_vec(),
            server_key: server_key.serialize_der(),
            client_cert: client_cert.der().to_vec(),
            client_pem: client_cert.pem(),
            client_key_pem: client_key.serialize_pem(),
            ca_pem: ca_cert.pem(),
        })
    }

    pub fn profile(&self, port: u16) -> String {
        format!(
            "client\ndev tun\nproto udp\nremote 127.0.0.1 {port}\nnobind\nroute-nopull\nroute {TARGET} 255.255.255.255\nremote-cert-tls server\nverify-x509-name {SERVER_NAME} name\n<ca>\n{}</ca>\n<cert>\n{}</cert>\n<key>\n{}</key>\n",
            self.ca_pem, self.client_pem, self.client_key_pem,
        )
    }
}

fn certificate_params(name: &str) -> CertificateParams {
    let now = OffsetDateTime::now_utc();
    let mut params = CertificateParams::default();
    params.not_before = now - Duration::hours(1);
    params.not_after = now + Duration::days(365);
    params
        .distinguished_name
        .push(rcgen::DnType::CommonName, name);
    params
}

pub struct LoopbackServer {
    server: Arc<Server>,
    reflected_packets: Arc<AtomicU64>,
}

impl LoopbackServer {
    pub fn start(identity: &Identity, port: u16) -> io::Result<Self> {
        Self::start_with_certificates(
            &identity.ca,
            &identity.server_cert,
            &identity.server_key,
            &identity.client_cert,
            port,
        )
    }

    /// Runs the local reflector for the publicly distributed StikLoopback profile.
    pub fn start_shared() -> io::Result<Self> {
        Self::start_with_certificates(
            include_bytes!("shared/ca.der"),
            include_bytes!("shared/server.der"),
            include_bytes!("shared/server-key.pk8"),
            include_bytes!("shared/client.der"),
            DEFAULT_PORT,
        )
    }

    fn start_with_certificates(
        ca: &[u8],
        server_cert: &[u8],
        server_key: &[u8],
        client_cert: &[u8],
        port: u16,
    ) -> io::Result<Self> {
        let mut roots = RootCertStore::new();
        roots
            .add_der(ca.to_vec())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "Invalid loopback CA"))?;
        let key = BoxedEcdsaPrivateKey::from_pkcs8_der(server_key).map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidData, "Invalid loopback server key")
        })?;
        let tls = Config::builder()
            .versions(ProtocolVersion::TLSv1_2, ProtocolVersion::TLSv1_2)
            .rng(Arc::new(OsRng))
            .identity(vec![server_cert.to_vec()], SigningKey::Ecdsa(key))
            .client_auth(ClientAuth::new(roots, true))
            .build();

        let client_cert = client_cert.to_vec();
        let on_auth = Arc::new(move |auth: &pktkit::ovpn::AuthInfo| {
            if auth.peer_certificates.first() != Some(&client_cert) {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "Unexpected loopback client",
                ));
            }
            Ok(PeerConfig::new(
                CLIENT.into(),
                GATEWAY.into(),
                Ipv4Addr::new(255, 255, 255, 252).into(),
                30,
            ))
        });

        let server_ref = Arc::new(OnceLock::<Weak<Server>>::new());
        let counter = Arc::new(AtomicU64::new(0));
        let on_data = {
            let server_ref = Arc::clone(&server_ref);
            let counter = Arc::clone(&counter);
            Arc::new(move |peer, layer, packet: &[u8]| {
                if layer != 3 {
                    return;
                }
                if let Some(response) = reflect(packet)
                    && let Some(server) = server_ref.get().and_then(Weak::upgrade)
                    && server.send_to_peer(&peer, &response).is_ok()
                {
                    counter.fetch_add(1, Ordering::Relaxed);
                }
            })
        };

        let config = ServerConfig::new(
            Arc::new(tls),
            SocketAddr::from((Ipv4Addr::LOCALHOST, port)),
            on_auth,
            on_data,
        )
        .max_peers(1);
        let server = Server::new(config)?;
        let _ = server_ref.set(Arc::downgrade(&server));
        Ok(Self {
            server,
            reflected_packets: counter,
        })
    }

    pub fn local_address(&self) -> io::Result<SocketAddr> {
        self.server.local_addr()
    }

    pub fn reflected_packets(&self) -> u64 {
        self.reflected_packets.load(Ordering::Relaxed)
    }

    pub fn stop(&self) {
        self.server.close();
    }
}

impl Drop for LoopbackServer {
    fn drop(&mut self) {
        self.stop();
    }
}

pub fn test_round_trip() -> io::Result<()> {
    let socket = UdpSocket::bind((CLIENT, 0))?;
    let peer = SocketAddr::from((TARGET, socket.local_addr()?.port()));
    socket.set_read_timeout(Some(std::time::Duration::from_secs(3)))?;
    let mut challenge = [0u8; 32];
    OsRng.fill_bytes(&mut challenge);
    socket.send_to(&challenge, peer)?;
    let mut reply = [0u8; 64];
    let (length, source) = socket.recv_from(&mut reply)?;
    if source != peer || reply[..length] != challenge {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Unexpected loopback reply",
        ));
    }
    Ok(())
}

fn reflect(packet: &[u8]) -> Option<Vec<u8>> {
    if packet.len() < 20 || packet[0] >> 4 != 4 {
        return None;
    }
    let header_len = usize::from(packet[0] & 15) * 4;
    let total_len = usize::from(u16::from_be_bytes([packet[2], packet[3]]));
    if header_len < 20
        || header_len > packet.len()
        || total_len != packet.len()
        || packet[12..16] != CLIENT.octets()
        || packet[16..20] != TARGET.octets()
    {
        return None;
    }
    // Swapping the IPv4 addresses preserves both IP and transport checksums.
    let mut response = packet.to_vec();
    response[12..16].copy_from_slice(&TARGET.octets());
    response[16..20].copy_from_slice(&CLIENT.octets());
    Some(response)
}
