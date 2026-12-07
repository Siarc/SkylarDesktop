//! Byte-for-byte checks against skylar-crypto's v1 interop vectors
//! (generated from comm-sdk's Kotlin/BouncyCastle code). The files in
//! tests/vectors are copied unchanged; never edit them by hand.

use std::collections::HashMap;

use skylar_core::primitives::*;

type Case = HashMap<String, Vec<u8>>;

fn load(name: &str) -> HashMap<String, Case> {
    let path = format!("{}/tests/vectors/v1/{name}", env!("CARGO_MANIFEST_DIR"));
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    let mut cases = HashMap::new();
    let mut current: Option<(String, Case)> = None;
    for line in text.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(section) = line.strip_prefix('[').and_then(|l| l.strip_suffix(']')) {
            if let Some((n, c)) = current.take() {
                cases.insert(n, c);
            }
            current = Some((section.to_string(), Case::new()));
        } else if let Some((k, v)) = line.split_once('=') {
            let bytes = hex::decode(v.trim()).unwrap_or_else(|_| panic!("bad hex for {k}"));
            current.as_mut().expect("value outside a section").1.insert(k.trim().to_string(), bytes);
        }
    }
    if let Some((n, c)) = current {
        cases.insert(n, c);
    }
    cases
}

fn arr<const N: usize>(v: &[u8]) -> [u8; N] {
    v.try_into().expect("wrong length")
}

#[test]
fn hkdf_vectors() {
    let v = load("primitives.txt");
    let c = &v["hkdf.derive_secret"];
    let mut okm = [0u8; 32];
    hkdf_sha256(&[], &c["ikm"], &c["info"], &mut okm).unwrap();
    assert_eq!(okm.as_slice(), c["okm_32"]);

    let c = &v["hkdf.derive_secrets_32_32"];
    let mut okm = [0u8; 64];
    hkdf_sha256(&[], &c["ikm"], &c["info"], &mut okm).unwrap();
    assert_eq!(&okm[..32], c["okm_0"].as_slice());
    assert_eq!(&okm[32..], c["okm_1"].as_slice());

    let c = &v["hkdf.chain"];
    let (mut mk, mut next) = ([0u8; 32], [0u8; 32]);
    hkdf_sha256(&[], &c["ck"], &[0x01], &mut mk).unwrap();
    hkdf_sha256(&[], &c["ck"], &[0x02], &mut next).unwrap();
    assert_eq!(mk.as_slice(), c["mk"]);
    assert_eq!(next.as_slice(), c["ck_next"]);
}

#[test]
fn aes256gcm_vector() {
    let v = load("primitives.txt");
    let c = &v["aes256gcm"];
    let key = arr::<32>(&c["key"]);
    let nonce = arr::<12>(&c["nonce"]);
    let sealed = aes256gcm_seal(&key, &nonce, &c["ad"], &c["plaintext"]).unwrap();
    assert_eq!(sealed, c["ciphertext_and_tag"]);
    let opened = aes256gcm_open(&key, &nonce, &c["ad"], &sealed).unwrap();
    assert_eq!(opened.as_slice(), c["plaintext"]);

    let mut tampered = sealed.clone();
    tampered[0] ^= 1;
    assert!(aes256gcm_open(&key, &nonce, &c["ad"], &tampered).is_err());
}

#[test]
fn x25519_vectors() {
    let v = load("primitives.txt");
    let c = &v["x25519"];
    let alice = arr::<32>(&c["alice_private_unclamped"]);
    let bob = arr::<32>(&c["bob_private_unclamped"]);
    assert_eq!(x25519_public(&alice).as_slice(), c["alice_public"]);
    assert_eq!(x25519_public(&bob).as_slice(), c["bob_public"]);
    assert_eq!(x25519(&alice, &arr(&c["bob_public"])).as_slice(), c["shared"]);

    let c = &v["x25519.low_order"];
    assert_eq!(x25519(&arr(&c["private"]), &arr(&c["public_zero"])).as_slice(), c["shared"]);
}

#[test]
fn ed25519_vector() {
    let v = load("primitives.txt");
    let c = &v["ed25519"];
    let seed = arr::<32>(&c["seed"]);
    let public = ed25519_public(&seed);
    assert_eq!(public.as_slice(), c["public"]);
    let sig = ed25519_sign(&seed, &c["message"]);
    assert_eq!(sig.as_slice(), c["signature"]);
    ed25519_verify(&public, &c["message"], &sig).unwrap();
    let mut bad = sig;
    bad[0] ^= 1;
    assert!(ed25519_verify(&public, &c["message"], &bad).is_err());
}
