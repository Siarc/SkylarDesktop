//! TLS setup: the OS trust store by default, or pinned server keys.
//!
//! A pin is the SHA-256 of the server certificate's SubjectPublicKeyInfo
//! (the same value as HPKP's `pin-sha256`):
//!
//! ```text
//! openssl x509 -in server.pem -pubkey -noout | openssl pkey -pubin -outform der \
//!   | openssl dgst -sha256 -binary | base64
//! ```
//!
//! With pins set, the end-entity certificate's key must match one of them;
//! the trust store, names and dates are then not consulted (the pinned key
//! is the trust anchor, so a self-signed server certificate works). The
//! handshake signature is still verified with that key, which proves the
//! server holds the private key. Give two pins (current and next key) to
//! rotate the server key without locking clients out.

use std::sync::{Arc, OnceLock};

use base64::Engine;
use tokio_rustls::rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use tokio_rustls::rustls::crypto::{self, CryptoProvider};
use tokio_rustls::rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use tokio_rustls::rustls::{self, ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};

pub(crate) type Pin = [u8; 32];

/// Parses one pin: base64 (optionally prefixed `sha256/`) or 64 hex digits
/// (colons allowed).
pub(crate) fn parse_pin(text: &str) -> Result<Pin, String> {
    let t = text.trim();
    let t = t.strip_prefix("sha256/").unwrap_or(t);
    let hex: String = t.chars().filter(|c| *c != ':').collect();
    let bytes = if hex.len() == 64 && hex.chars().all(|c| c.is_ascii_hexdigit()) {
        (0..32)
            .map(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).expect("checked hex"))
            .collect::<Vec<u8>>()
    } else {
        base64::engine::general_purpose::STANDARD
            .decode(t)
            .map_err(|_| format!("Invalid certificate pin '{text}': not base64 or hex"))?
    };
    bytes
        .try_into()
        .map_err(|_| format!("Invalid certificate pin '{text}': must be a SHA-256 (32 bytes)"))
}

pub(crate) fn parse_pins(pins: &[String]) -> Result<Vec<Pin>, String> {
    pins.iter().filter(|p| !p.trim().is_empty()).map(|p| parse_pin(p)).collect()
}

/// The pin of a DER certificate.
pub(crate) fn spki_pin(cert: &CertificateDer<'_>) -> Result<Pin, String> {
    let cert = webpki::EndEntityCert::try_from(cert).map_err(|e| format!("unreadable certificate: {e:?}"))?;
    let spki = cert.subject_public_key_info();
    let digest = ring::digest::digest(&ring::digest::SHA256, spki.as_ref());
    Ok(digest.as_ref().try_into().expect("SHA-256 is 32 bytes"))
}

pub(crate) fn pin_to_base64(pin: &Pin) -> String {
    base64::engine::general_purpose::STANDARD.encode(pin)
}

/// ring, as tokio-xmpp is built with (small native footprint for cross-OS
/// builds). rustls deprecates it for lacking post-quantum key exchange;
/// moving both to aws-lc-rs is a separate decision.
#[allow(deprecated)]
fn provider() -> Arc<CryptoProvider> {
    Arc::new(crypto::ring::default_provider())
}

/// Accepts exactly the certificates whose key is pinned.
#[derive(Debug)]
pub(crate) struct PinnedVerifier {
    pins: Vec<Pin>,
    provider: Arc<CryptoProvider>,
}

impl PinnedVerifier {
    pub(crate) fn new(pins: Vec<Pin>) -> Self {
        Self {
            pins,
            provider: provider(),
        }
    }

    fn matches(&self, pin: &Pin) -> bool {
        // Constant time per comparison; the pins are public anyway.
        self.pins
            .iter()
            .any(|p| p.iter().zip(pin).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0)
    }
}

impl ServerCertVerifier for PinnedVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let pin = spki_pin(end_entity).map_err(rustls::Error::General)?;
        if self.matches(&pin) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General(format!(
                "the server certificate key ({}) matches no pinned key",
                pin_to_base64(&pin)
            )))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        crypto::verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

/// The OS trust store, loaded once per process.
fn native_roots() -> Arc<RootCertStore> {
    static ROOTS: OnceLock<Arc<RootCertStore>> = OnceLock::new();
    ROOTS
        .get_or_init(|| {
            let mut store = RootCertStore::empty();
            let loaded = rustls_native_certs::load_native_certs();
            for e in &loaded.errors {
                log::warn!("could not load a system certificate: {e}");
            }
            store.add_parsable_certificates(loaded.certs);
            Arc::new(store)
        })
        .clone()
}

/// The rustls client config: pinned keys when given, else the OS roots.
/// `alpn` is set for direct TLS (XEP-0368: `xmpp-client`).
pub(crate) fn client_config(pins: &[Pin], direct_tls: bool) -> Result<Arc<ClientConfig>, String> {
    let builder = ClientConfig::builder_with_provider(provider())
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("TLS setup failed: {e}"))?;
    let mut config = if pins.is_empty() {
        builder
            .with_root_certificates(native_roots())
            .with_no_client_auth()
    } else {
        builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedVerifier::new(pins.to_vec())))
            .with_no_client_auth()
    };
    if direct_tls {
        config.alpn_protocols = vec![b"xmpp-client".to_vec()];
    }
    Ok(Arc::new(config))
}

/// Test helper: reads a server's pin over direct TLS (trust on first use;
/// never for the app).
#[cfg(test)]
pub(crate) mod tests_support {
    use super::*;
    use std::sync::Mutex;

    #[derive(Debug)]
    struct Recorder {
        pin: Mutex<Option<Pin>>,
        inner: PinnedVerifier,
    }

    impl ServerCertVerifier for Recorder {
        fn verify_server_cert(
            &self,
            end_entity: &CertificateDer<'_>,
            _: &[CertificateDer<'_>],
            _: &ServerName<'_>,
            _: &[u8],
            _: UnixTime,
        ) -> Result<ServerCertVerified, rustls::Error> {
            *self.pin.lock().unwrap() = Some(spki_pin(end_entity).map_err(rustls::Error::General)?);
            Ok(ServerCertVerified::assertion())
        }
        fn verify_tls12_signature(
            &self,
            m: &[u8],
            c: &CertificateDer<'_>,
            d: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            self.inner.verify_tls12_signature(m, c, d)
        }
        fn verify_tls13_signature(
            &self,
            m: &[u8],
            c: &CertificateDer<'_>,
            d: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            self.inner.verify_tls13_signature(m, c, d)
        }
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            self.inner.supported_verify_schemes()
        }
    }

    pub(crate) async fn fetch_pin(host: &str, port: u16, name: &str) -> String {
        let recorder = Arc::new(Recorder {
            pin: Mutex::new(None),
            inner: PinnedVerifier::new(vec![]),
        });
        let config = ClientConfig::builder_with_provider(provider())
            .with_safe_default_protocol_versions()
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(recorder.clone())
            .with_no_client_auth();
        let tcp = tokio::net::TcpStream::connect((host, port)).await.expect("TLS port reachable");
        let _tls = tokio_rustls::TlsConnector::from(Arc::new(config))
            .connect(ServerName::try_from(name.to_owned()).unwrap(), tcp)
            .await
            .expect("TLS handshake");
        let pin = recorder.pin.lock().unwrap().expect("certificate seen");
        pin_to_base64(&pin)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_base64_and_hex_pins() {
        let b64 = "H3K41lmTIoPOlM9IQgRDs9avGnIdRuOi4oLo2OabmBI=";
        let hex = "1f72b8d659932283ce94cf48420443b3d6af1a721d46e3a2e282e8d8e69b9812";
        let a = parse_pin(b64).unwrap();
        assert_eq!(a, parse_pin(hex).unwrap());
        assert_eq!(a, parse_pin(&format!("sha256/{b64}")).unwrap());
        assert_eq!(a, parse_pin(&hex.to_uppercase()).unwrap());
        let colons: Vec<String> = (0..32).map(|i| hex[2 * i..2 * i + 2].to_owned()).collect();
        assert_eq!(a, parse_pin(&colons.join(":")).unwrap());
        assert_eq!(pin_to_base64(&a), b64);
    }

    #[test]
    fn rejects_bad_pins() {
        assert!(parse_pin("nope!").is_err());
        assert!(parse_pin("AAAA").unwrap_err().contains("32 bytes"));
        assert!(parse_pins(&["".into(), "  ".into()]).unwrap().is_empty());
        assert!(parse_pins(&["x".into()]).is_err());
    }

    #[test]
    fn verifier_accepts_only_pinned_keys() {
        let cert = CertificateDer::from(include_bytes!("../tests/fixtures/self_signed.der").to_vec());
        let pin = spki_pin(&cert).unwrap();
        let name = ServerName::try_from("localhost").unwrap();
        let ok = PinnedVerifier::new(vec![[0u8; 32], pin]);
        assert!(ok.verify_server_cert(&cert, &[], &name, &[], UnixTime::now()).is_ok());
        let wrong = PinnedVerifier::new(vec![[7u8; 32]]);
        let err = wrong.verify_server_cert(&cert, &[], &name, &[], UnixTime::now()).unwrap_err();
        assert!(err.to_string().contains("matches no pinned key"));
    }

    #[test]
    fn pin_matches_openssl() {
        // Computed with the openssl pipeline in the module docs.
        let cert = CertificateDer::from(include_bytes!("../tests/fixtures/self_signed.der").to_vec());
        let expected = include_str!("../tests/fixtures/self_signed.pin").trim();
        assert_eq!(pin_to_base64(&spki_pin(&cert).unwrap()), expected);
    }

    #[test]
    fn configs_build() {
        assert!(client_config(&[], false).is_ok());
        let c = client_config(&[[1u8; 32]], true).unwrap();
        assert_eq!(c.alpn_protocols, vec![b"xmpp-client".to_vec()]);
    }
}
