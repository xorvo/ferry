use crate::model::{lock_file, private_dir, state};
use aes_gcm::{
    Aes256Gcm, Nonce,
    aead::{Aead, KeyInit, Payload},
};
use anyhow::{Context, Result, anyhow, bail, ensure};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ed25519_dalek::SigningKey;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use qrcode::{QrCode, render::unicode};
use rand::{Rng, RngCore, rngs::OsRng};
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, PKCS_ECDSA_P256_SHA256};
use rustls::{
    ClientConfig, DigitallySignedStruct, Error as TlsError, ServerConfig, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{verify_tls12_signature, verify_tls13_signature},
    pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime},
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::Cursor,
    sync::{Arc, Mutex},
};
use subtle::ConstantTimeEq;
use tempfile::NamedTempFile;
use x25519_dalek::{PublicKey as X25519Public, StaticSecret as X25519Secret};

type HmacSha256 = Hmac<Sha256>;

#[allow(deprecated)]
fn crypto_provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Identity {
    pub device_id: String,
    pub ed25519_seed_hex: String,
    pub tls_cert_pem: String,
    pub tls_key_pem: String,
    pub cert_fp: String,
}

impl Identity {
    pub fn load_or_create() -> Result<Self> {
        let lock = lock_file("identity.lock")?;
        lock.lock()?;
        let path = state()?.join("identity.json");
        if let Ok(f) = File::open(&path) {
            let id: Self = serde_json::from_reader(f)
                .with_context(|| format!("Invalid {}", path.display()))?;
            ensure!(
                id.device_id.len() == 32 && id.cert_fp.len() == 64,
                "Corrupt identity file"
            );
            return Ok(id);
        }
        let id = Self::generate()?;
        let dir = state()?;
        private_dir(&dir)?;
        let f = NamedTempFile::new_in(&dir)?;
        serde_json::to_writer_pretty(&f, &id)?;
        f.as_file().sync_all()?;
        f.persist(&path)?;
        File::open(dir)?.sync_all()?;
        Ok(id)
    }

    pub fn generate() -> Result<Self> {
        let mut seed = [0u8; 32];
        OsRng.fill_bytes(&mut seed);
        let signing = SigningKey::from_bytes(&seed);
        let pub_bytes = signing.verifying_key().to_bytes();
        let digest = Sha256::digest(pub_bytes);
        let device_id = hex::encode(&digest[..16]);

        let mut params = CertificateParams::new(vec!["localhost".into(), "ferry.local".into()])?;
        let mut dn = DistinguishedName::new();
        dn.push(DnType::CommonName, format!("ferry-{device_id}"));
        params.distinguished_name = dn;
        let key_pair = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256)?;
        let cert = params.self_signed(&key_pair)?;
        let cert_der = cert.der();
        let cert_fp = hex::encode(Sha256::digest(cert_der.as_ref()));

        Ok(Self {
            device_id,
            ed25519_seed_hex: hex::encode(seed),
            tls_cert_pem: cert.pem(),
            tls_key_pem: key_pair.serialize_pem(),
            cert_fp,
        })
    }

    pub fn server_tls_config(&self) -> Result<Arc<ServerConfig>> {
        let mut cert_reader = Cursor::new(self.tls_cert_pem.as_bytes());
        let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut cert_reader)
            .collect::<std::result::Result<Vec<_>, _>>()
            .context("Parse TLS certificate")?;
        let mut key_reader = Cursor::new(self.tls_key_pem.as_bytes());
        let key: PrivateKeyDer<'static> = rustls_pemfile::private_key(&mut key_reader)
            .context("Read TLS private key")?
            .context("Missing TLS private key")?;
        let cfg = ServerConfig::builder_with_provider(crypto_provider())
            .with_safe_default_protocol_versions()?
            .with_no_client_auth()
            .with_single_cert(certs, key)
            .context("Build TLS server config")?;
        Ok(Arc::new(cfg))
    }
}

#[derive(Clone)]
pub struct FleetKey([u8; 32]);

impl FleetKey {
    pub fn generate() -> Self {
        let mut bytes = [0u8; 32];
        OsRng.fill_bytes(&mut bytes);
        Self(bytes)
    }

    pub fn from_bytes(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    pub fn to_hex(&self) -> String {
        hex::encode(self.0)
    }

    pub fn from_hex(s: &str) -> Result<Self> {
        let raw = hex::decode(s.trim()).context("Invalid fleet key hex")?;
        ensure!(raw.len() == 32, "Fleet key must be 32 bytes");
        let mut bytes = [0u8; 32];
        bytes.copy_from_slice(&raw);
        Ok(Self(bytes))
    }

    pub fn fleet_id(&self) -> String {
        let mut h = Sha256::new();
        h.update(b"ferry-fleet-id-v2");
        h.update(self.0);
        let d = h.finalize();
        hex::encode(&d[..16])
    }

    pub fn fleet_id_prefix(&self) -> String {
        self.fleet_id()[..16].to_owned()
    }

    pub fn to_token(&self) -> String {
        format!("ferry://join?v=2&k={}", URL_SAFE_NO_PAD.encode(self.0))
    }

    pub fn from_token(input: &str) -> Result<Self> {
        let trimmed = input.trim();
        let encoded = if let Some(rest) = trimmed.strip_prefix("ferry://join?") {
            let mut key_part = None;
            for pair in rest.split('&') {
                if let Some((k, v)) = pair.split_once('=') {
                    if k == "v" {
                        ensure!(v == "2", "Unsupported Ferry fleet token version: {v}");
                    } else if k == "k" {
                        key_part = Some(v);
                    }
                }
            }
            key_part.context("Missing 'k' parameter in Ferry token")?
        } else {
            trimmed
        };
        let raw = URL_SAFE_NO_PAD
            .decode(encoded)
            .context("Invalid Ferry join token")?;
        ensure!(raw.len() == 32, "Invalid Ferry fleet key length");
        let mut bytes = [0u8; 32];
        bytes.copy_from_slice(&raw);
        Ok(Self(bytes))
    }

    pub fn render_qr(&self) -> Result<String> {
        let code = QrCode::new(self.to_token().as_bytes())?;
        Ok(code
            .render::<unicode::Dense1x2>()
            .dark_color(unicode::Dense1x2::Light)
            .light_color(unicode::Dense1x2::Dark)
            .quiet_zone(true)
            .build())
    }

    pub fn server_proof(&self, server_cert_fp: &str, device_id: &str, nonce: &str) -> String {
        let mut mac = <HmacSha256 as Mac>::new_from_slice(&self.0).expect("HMAC key size");
        mac.update(format!("ferry-v2-server|{server_cert_fp}|{device_id}|{nonce}").as_bytes());
        hex::encode(mac.finalize().into_bytes())
    }

    pub fn verify_server_proof(
        &self,
        server_cert_fp: &str,
        device_id: &str,
        nonce: &str,
        proof_hex: &str,
    ) -> bool {
        let expected = self.server_proof(server_cert_fp, device_id, nonce);
        ct_eq_hex(&expected, proof_hex)
    }

    pub fn client_auth(
        &self,
        server_cert_fp: &str,
        method: &str,
        path: &str,
        device_id: &str,
        timestamp: u64,
        nonce: &str,
    ) -> String {
        let mut mac = <HmacSha256 as Mac>::new_from_slice(&self.0).expect("HMAC key size");
        mac.update(
            format!(
                "ferry-v2-client|{server_cert_fp}|{method}|{path}|{device_id}|{timestamp}|{nonce}"
            )
            .as_bytes(),
        );
        hex::encode(mac.finalize().into_bytes())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn verify_client_auth(
        &self,
        server_cert_fp: &str,
        method: &str,
        path: &str,
        device_id: &str,
        timestamp: u64,
        nonce: &str,
        auth_hex: &str,
    ) -> bool {
        let expected = self.client_auth(server_cert_fp, method, path, device_id, timestamp, nonce);
        ct_eq_hex(&expected, auth_hex)
    }
}

pub fn ct_eq_hex(a: &str, b: &str) -> bool {
    let Ok(ab) = hex::decode(a) else {
        return false;
    };
    let Ok(bb) = hex::decode(b) else {
        return false;
    };
    ab.len() == bb.len() && ab.ct_eq(&bb).into()
}

pub fn random_hex(num_bytes: usize) -> String {
    let mut buf = vec![0u8; num_bytes];
    OsRng.fill_bytes(&mut buf);
    hex::encode(buf)
}

pub fn random_pin() -> String {
    let n: u32 = OsRng.gen_range(0..1_000_000);
    format!("{n:06}")
}

pub fn normalize_pin(pin: &str) -> Result<String> {
    let digits: String = pin.chars().filter(|c| c.is_ascii_digit()).collect();
    ensure!(digits.len() == 6, "PIN must be 6 digits");
    Ok(digits)
}

pub fn new_ephemeral_x25519() -> (X25519Secret, [u8; 32]) {
    let secret = X25519Secret::random_from_rng(OsRng);
    let public = X25519Public::from(&secret).to_bytes();
    (secret, public)
}

pub fn derive_join_keys(
    shared_secret: &[u8; 32],
    pin: &str,
    salt: &[u8],
    server_cert_fp: &str,
    session_id: &str,
) -> Result<([u8; 32], [u8; 32])> {
    let pin = normalize_pin(pin)?;
    let mut ikm = Vec::with_capacity(32 + pin.len());
    ikm.extend_from_slice(shared_secret);
    ikm.extend_from_slice(pin.as_bytes());
    let hk = Hkdf::<Sha256>::new(Some(salt), &ikm);
    let mut okm = [0u8; 64];
    let info = format!("ferry-v2-join|{server_cert_fp}|{session_id}");
    hk.expand(info.as_bytes(), &mut okm)
        .map_err(|_| anyhow!("HKDF expansion failed"))?;
    let mut mac_key = [0u8; 32];
    let mut aead_key = [0u8; 32];
    mac_key.copy_from_slice(&okm[..32]);
    aead_key.copy_from_slice(&okm[32..]);
    Ok((mac_key, aead_key))
}

pub fn mac_join(mac_key: &[u8; 32], label: &str) -> String {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(mac_key).expect("HMAC key size");
    mac.update(label.as_bytes());
    hex::encode(mac.finalize().into_bytes())
}

pub fn join_safety_code(client_pub_hex: &str, fleet_id: &str) -> String {
    let mut h = Sha256::new();
    h.update(format!("ferry-v2-join-code|{client_pub_hex}|{fleet_id}").as_bytes());
    let d = h.finalize();
    let n = u32::from_be_bytes([d[0], d[1], d[2], d[3]]) % 10_000;
    format!("{n:04}")
}

pub fn derive_fleet_approve_key(
    shared_secret: &[u8; 32],
    salt: &[u8],
    server_cert_fp: &str,
    request_id: &str,
) -> Result<[u8; 32]> {
    let hk = Hkdf::<Sha256>::new(Some(salt), shared_secret);
    let mut okm = [0u8; 32];
    let info = format!("ferry-v2-fleet-approve|{server_cert_fp}|{request_id}");
    hk.expand(info.as_bytes(), &mut okm)
        .map_err(|_| anyhow!("HKDF expansion failed"))?;
    Ok(okm)
}

pub fn encrypt_fleet_bundle(
    aead_key: &[u8; 32],
    plaintext: &[u8],
    server_cert_fp: &str,
    request_id: &str,
) -> Result<(String, String)> {
    let cipher = Aes256Gcm::new_from_slice(aead_key).map_err(|_| anyhow!("Invalid AEAD key"))?;
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut nonce_bytes);
    let aad = format!("ferry-v2-fleet-bundle|{server_cert_fp}|{request_id}");
    let ct = cipher
        .encrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload {
                msg: plaintext,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| anyhow!("Encryption failed"))?;
    Ok((hex::encode(nonce_bytes), hex::encode(ct)))
}

pub fn decrypt_fleet_bundle(
    aead_key: &[u8; 32],
    nonce_hex: &str,
    ciphertext_hex: &str,
    server_cert_fp: &str,
    request_id: &str,
) -> Result<Vec<u8>> {
    let nonce_bytes = hex::decode(nonce_hex).context("Invalid nonce hex")?;
    ensure!(nonce_bytes.len() == 12, "Invalid nonce length");
    let ct = hex::decode(ciphertext_hex).context("Invalid ciphertext hex")?;
    let cipher = Aes256Gcm::new_from_slice(aead_key).map_err(|_| anyhow!("Invalid AEAD key"))?;
    let aad = format!("ferry-v2-fleet-bundle|{server_cert_fp}|{request_id}");
    cipher
        .decrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload {
                msg: &ct,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| anyhow!("Could not decrypt fleet bundle"))
}

pub fn encrypt_fleet_key(
    aead_key: &[u8; 32],
    fleet_key: &FleetKey,
    server_cert_fp: &str,
    session_id: &str,
) -> Result<(String, String)> {
    let cipher = Aes256Gcm::new_from_slice(aead_key).map_err(|_| anyhow!("Invalid AEAD key"))?;
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut nonce_bytes);
    let aad = format!("ferry-v2-fleet|{server_cert_fp}|{session_id}");
    let ct = cipher
        .encrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload {
                msg: fleet_key.as_bytes(),
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| anyhow!("Encryption failed"))?;
    Ok((hex::encode(nonce_bytes), hex::encode(ct)))
}

pub fn decrypt_fleet_key(
    aead_key: &[u8; 32],
    nonce_hex: &str,
    ciphertext_hex: &str,
    server_cert_fp: &str,
    session_id: &str,
) -> Result<FleetKey> {
    let nonce_bytes = hex::decode(nonce_hex).context("Invalid nonce hex")?;
    ensure!(nonce_bytes.len() == 12, "Invalid nonce length");
    let ct = hex::decode(ciphertext_hex).context("Invalid ciphertext hex")?;
    let cipher = Aes256Gcm::new_from_slice(aead_key).map_err(|_| anyhow!("Invalid AEAD key"))?;
    let aad = format!("ferry-v2-fleet|{server_cert_fp}|{session_id}");
    let pt = cipher
        .decrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload {
                msg: &ct,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| anyhow!("Decryption failed — wrong PIN or corrupted response"))?;
    if pt.len() != 32 {
        bail!("Decrypted fleet key has invalid length");
    }
    let mut bytes = [0u8; 32];
    bytes.copy_from_slice(&pt);
    Ok(FleetKey::from_bytes(bytes))
}

#[derive(Debug)]
struct FingerprintCapturingVerifier {
    observed_fp: Arc<Mutex<Option<String>>>,
}

impl ServerCertVerifier for FingerprintCapturingVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, TlsError> {
        let fp = hex::encode(Sha256::digest(end_entity.as_ref()));
        if let Ok(mut guard) = self.observed_fp.lock() {
            *guard = Some(fp);
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(
            message,
            cert,
            dss,
            &crypto_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &crypto_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        crypto_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

pub fn client_tls_config() -> (Arc<ClientConfig>, Arc<Mutex<Option<String>>>) {
    let observed_fp = Arc::new(Mutex::new(None));
    let verifier = Arc::new(FingerprintCapturingVerifier {
        observed_fp: observed_fp.clone(),
    });
    let cfg = ClientConfig::builder_with_provider(crypto_provider())
        .with_safe_default_protocol_versions()
        .expect("default TLS protocol versions")
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    (Arc::new(cfg), observed_fp)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fleet_token_and_auth_roundtrip() {
        let fk = FleetKey::generate();
        let token = fk.to_token();
        assert!(token.starts_with("ferry://join?v=2&k="));
        let parsed = FleetKey::from_token(&token).unwrap();
        assert_eq!(fk.fleet_id(), parsed.fleet_id());

        let proof = fk.server_proof("certfp", "dev1", "nonce1");
        assert!(parsed.verify_server_proof("certfp", "dev1", "nonce1", &proof));
        assert!(!parsed.verify_server_proof("otherfp", "dev1", "nonce1", &proof));

        let auth = fk.client_auth("certfp", "POST", "/v2/offers", "dev2", 12345, "n2");
        assert!(parsed.verify_client_auth(
            "certfp",
            "POST",
            "/v2/offers",
            "dev2",
            12345,
            "n2",
            &auth
        ));
        assert!(!parsed.verify_client_auth(
            "certfp",
            "PUT",
            "/v2/offers",
            "dev2",
            12345,
            "n2",
            &auth
        ));
    }

    #[test]
    fn pin_join_crypto_roundtrip() {
        let fk = FleetKey::generate();
        let (c_priv, c_pub) = new_ephemeral_x25519();
        let (s_priv, s_pub) = new_ephemeral_x25519();
        let c_shared = c_priv.diffie_hellman(&X25519Public::from(s_pub)).to_bytes();
        let s_shared = s_priv.diffie_hellman(&X25519Public::from(c_pub)).to_bytes();
        assert_eq!(c_shared, s_shared);

        let salt = [7u8; 16];
        let (cmac, caead) = derive_join_keys(&c_shared, "482-917", &salt, "fp1", "sess1").unwrap();
        let (smac, saead) = derive_join_keys(&s_shared, "482917", &salt, "fp1", "sess1").unwrap();
        assert_eq!(cmac, smac);
        assert_eq!(caead, saead);

        let (nonce, ct) = encrypt_fleet_key(&saead, &fk, "fp1", "sess1").unwrap();
        let dec = decrypt_fleet_key(&caead, &nonce, &ct, "fp1", "sess1").unwrap();
        assert_eq!(dec.fleet_id(), fk.fleet_id());

        let (_, bad_aead) = derive_join_keys(&c_shared, "000000", &salt, "fp1", "sess1").unwrap();
        assert!(decrypt_fleet_key(&bad_aead, &nonce, &ct, "fp1", "sess1").is_err());
    }
}
