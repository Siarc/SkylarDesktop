//! Post-quantum primitives: ML-KEM-768 (FIPS 203) and ML-DSA-65 (FIPS 204),
//! as thin wrappers over libcrux, the formally verified crates libsignal
//! also uses. All functions take their randomness explicitly, so the protocol
//! layer controls (and documents) every draw.

use libcrux_ml_dsa::ml_dsa_65 as dsa;
use libcrux_ml_kem::mlkem768 as kem;
use zeroize::{Zeroize, Zeroizing};

use crate::error::{Error, Result};

pub const MLKEM_EK_SIZE: usize = 1184;
pub const MLKEM_DK_SIZE: usize = 2400;
pub const MLKEM_CT_SIZE: usize = 1088;
pub const MLDSA_PK_SIZE: usize = 1952;
pub const MLDSA_SK_SIZE: usize = 4032;
pub const MLDSA_SIG_SIZE: usize = 3309;

/// FIPS 203: `dk = dk_pke (1152) ‖ ek (1184) ‖ H(ek) (32) ‖ z (32)`.
const MLKEM_EK_OFFSET: usize = 1152;

/// Overwrites a libcrux key value that exposes no mutable access.
///
/// Only for libcrux's key, key-pair and secret types, which are plain byte
/// arrays (one `[u8; N]` field each, or two such structs), so every byte of
/// the value is initialised data and writing zeros is sound.
fn wipe_bytes_of<T>(value: &mut T) {
    // SAFETY: see above; `T` is a byte-only struct, `value` is a unique
    // reference, and the slice covers exactly its `size_of::<T>()` bytes.
    let bytes = unsafe {
        core::slice::from_raw_parts_mut(value as *mut T as *mut u8, core::mem::size_of::<T>())
    };
    bytes.zeroize();
}

/// ML-KEM-768 key generation from the seeds `d` and `z` (FIPS 203
/// `KeyGen_internal`). Returns `(ek, dk)`.
pub fn mlkem_keygen(d: &[u8; 32], z: &[u8; 32]) -> (Vec<u8>, Zeroizing<Vec<u8>>) {
    let mut seed = Zeroizing::new([0u8; 64]);
    seed[..32].copy_from_slice(d);
    seed[32..].copy_from_slice(z);
    let mut pair = kem::generate_key_pair(*seed);
    let ek = pair.pk().to_vec();
    let dk = Zeroizing::new(pair.sk().to_vec());
    wipe_bytes_of(&mut pair);
    (ek, dk)
}

/// FIPS 203 section 7.2 encapsulation-key check: right length and every
/// coefficient reduced modulo q.
pub fn mlkem_ek_valid(ek: &[u8]) -> bool {
    match <[u8; MLKEM_EK_SIZE]>::try_from(ek) {
        Ok(bytes) => kem::validate_public_key(&kem::MlKem768PublicKey::from(bytes)),
        Err(_) => false,
    }
}

/// Encapsulates to `ek` with the message `m` (FIPS 203 `Encaps_internal`).
/// Returns `(shared secret, ciphertext)`. Refuses an invalid `ek`.
pub fn mlkem_encaps(ek: &[u8], m: &[u8; 32]) -> Result<(Zeroizing<[u8; 32]>, Vec<u8>)> {
    if !mlkem_ek_valid(ek) {
        return Err(Error::Malformed);
    }
    let bytes: [u8; MLKEM_EK_SIZE] = ek.try_into().map_err(|_| Error::InvalidLength)?;
    let (ct, mut ss) = kem::encapsulate(&kem::MlKem768PublicKey::from(bytes), *m);
    let shared = Zeroizing::new(ss);
    ss.zeroize();
    Ok((shared, ct.as_slice().to_vec()))
}

/// Decapsulates `ct` with `dk`. An invalid ciphertext yields ML-KEM's
/// implicit-rejection secret, so the caller's next AEAD check fails.
pub fn mlkem_decaps(dk: &[u8], ct: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
    let mut dk_bytes = Zeroizing::new([0u8; MLKEM_DK_SIZE]);
    if dk.len() != MLKEM_DK_SIZE {
        return Err(Error::InvalidLength);
    }
    dk_bytes.copy_from_slice(dk);
    let ct_bytes: [u8; MLKEM_CT_SIZE] = ct.try_into().map_err(|_| Error::InvalidLength)?;
    let mut private = kem::MlKem768PrivateKey::from(*dk_bytes);
    let mut ss = kem::decapsulate(&private, &kem::MlKem768Ciphertext::from(ct_bytes));
    wipe_bytes_of(&mut private);
    let shared = Zeroizing::new(ss);
    ss.zeroize();
    Ok(shared)
}

/// The encapsulation key stored inside a decapsulation key.
pub fn mlkem_public_of(dk: &[u8]) -> Result<&[u8]> {
    if dk.len() != MLKEM_DK_SIZE {
        return Err(Error::InvalidLength);
    }
    Ok(&dk[MLKEM_EK_OFFSET..MLKEM_EK_OFFSET + MLKEM_EK_SIZE])
}

/// ML-DSA-65 key generation from a 32-byte seed. Returns `(pk, sk)`.
pub fn mldsa_keygen(seed: &[u8; 32]) -> (Vec<u8>, Zeroizing<Vec<u8>>) {
    let mut pair = dsa::generate_key_pair(*seed);
    let pk = pair.verification_key.as_slice().to_vec();
    let sk = Zeroizing::new(pair.signing_key.as_slice().to_vec());
    pair.signing_key.as_ref_mut().zeroize();
    (pk, sk)
}

/// ML-DSA-65 signature with a context string (FIPS 204 pure ML-DSA, hedged
/// with `rnd`; all zeros gives the deterministic variant).
pub fn mldsa_sign(sk: &[u8], context: &[u8], message: &[u8], rnd: &[u8; 32]) -> Result<Vec<u8>> {
    let mut sk_bytes = Zeroizing::new([0u8; MLDSA_SK_SIZE]);
    if sk.len() != MLDSA_SK_SIZE {
        return Err(Error::InvalidLength);
    }
    sk_bytes.copy_from_slice(sk);
    let mut key = dsa::MLDSA65SigningKey::new(*sk_bytes);
    let result = dsa::sign(&key, message, context, *rnd);
    key.as_ref_mut().zeroize();
    result
        .map(|sig| sig.as_slice().to_vec())
        .map_err(|_| Error::InvalidLength)
}

/// Verifies an ML-DSA-65 signature made with [`mldsa_sign`].
pub fn mldsa_verify(pk: &[u8], context: &[u8], message: &[u8], signature: &[u8]) -> Result<()> {
    let pk: [u8; MLDSA_PK_SIZE] = pk.try_into().map_err(|_| Error::BadSignature)?;
    let sig: [u8; MLDSA_SIG_SIZE] = signature.try_into().map_err(|_| Error::BadSignature)?;
    dsa::verify(
        &dsa::MLDSA65VerificationKey::new(pk),
        message,
        context,
        &dsa::MLDSA65Signature::new(sig),
    )
    .map_err(|_| Error::BadSignature)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kem_round_trip() {
        let (ek, dk) = mlkem_keygen(&[1; 32], &[2; 32]);
        assert_eq!(ek.len(), MLKEM_EK_SIZE);
        assert_eq!(dk.len(), MLKEM_DK_SIZE);
        assert_eq!(mlkem_public_of(&dk).unwrap(), &ek[..]);
        let (ss, ct) = mlkem_encaps(&ek, &[3; 32]).unwrap();
        assert_eq!(*mlkem_decaps(&dk, &ct).unwrap(), *ss);
        let mut bad = ct.clone();
        bad[0] ^= 1;
        assert_ne!(*mlkem_decaps(&dk, &bad).unwrap(), *ss, "implicit rejection");
    }

    #[test]
    fn kem_refuses_unreduced_key() {
        let mut ek = vec![0xFF; MLKEM_EK_SIZE];
        assert!(!mlkem_ek_valid(&ek));
        assert!(mlkem_encaps(&ek, &[0; 32]).is_err());
        ek.truncate(10);
        assert!(!mlkem_ek_valid(&ek));
    }

    #[test]
    fn dsa_sign_verify_with_context() {
        let (pk, sk) = mldsa_keygen(&[7; 32]);
        let sig = mldsa_sign(&sk, b"ctx", b"hello", &[0; 32]).unwrap();
        assert_eq!(sig.len(), MLDSA_SIG_SIZE);
        mldsa_verify(&pk, b"ctx", b"hello", &sig).unwrap();
        assert!(mldsa_verify(&pk, b"other", b"hello", &sig).is_err());
        assert!(mldsa_verify(&pk, b"ctx", b"hellO", &sig).is_err());
    }
}
