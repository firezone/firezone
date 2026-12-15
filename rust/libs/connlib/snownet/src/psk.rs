//! Preshared keys and ICE credentials that two devices derive from their own key pairs.
//!
//! Each device has an X25519 key pair next to its WireGuard key. The preshared key is
//! HKDF-SHA256 over the X25519 shared secret, bound to both WireGuard and both PSK public keys,
//! and the ICE credentials are derived from the preshared key. Both sides order the keys by
//! WireGuard public key, so they arrive at the same values whichever side asked.
//!
//! This is version 1 of the derivation. Released binaries depend on it staying exactly as it is;
//! a change needs a new version.

use std::{cmp::Ordering, ops::Range};

use aws_lc_rs::hkdf;
use zeroize::Zeroizing;

use crate::Credentials;

const PSK_SALT: &[u8] = b"firezone-wg-psk-dh-v1";
const ICE_SALT: &[u8] = b"firezone-ice-v1";

/// A device's public key for deriving preshared keys with its peers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PskPublicKey(pub [u8; 32]);

/// The secrets for a connection to a peer.
pub enum Secrets {
    /// The preshared key and both ICE credentials, handed out by the portal.
    Portal {
        preshared_key: sanstun::StaticSecret,
        local: Credentials,
        remote: Credentials,
    },
    /// The peer's PSK public key, from which both sides derive the rest.
    DeviceV1 { peer_psk_public_key: PskPublicKey },
}

/// How a connection's preshared key and ICE credentials were made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PskMode {
    /// Handed out by the portal.
    Portal,
    /// Derived by both devices, with version 1 of the derivation.
    DeviceV1,
}

impl From<PskMode> for otel_attributes::Value {
    fn from(value: PskMode) -> Self {
        Self::from(match value {
            PskMode::Portal => "portal",
            PskMode::DeviceV1 => "device_v1",
        })
    }
}

#[derive(Debug, thiserror::Error)]
pub enum PskError {
    #[error("the shared secret is all zeros")]
    NonContributory,
    #[error("both sides have the same WireGuard key")]
    SameKey,
}

/// The preshared key and ICE credentials derived for a connection to a peer.
pub(crate) struct Derived {
    pub(crate) preshared_key: sanstun::StaticSecret,
    pub(crate) local: Credentials,
    pub(crate) remote: Credentials,
}

/// Derives the preshared key and the ICE credentials for a peer.
pub(crate) fn derive(
    own_secret: &x25519_dalek::StaticSecret,
    own_wg: sanstun::PublicKey,
    peer_wg: sanstun::PublicKey,
    peer_psk_public_key: PskPublicKey,
) -> Result<Derived, PskError> {
    let own_is_lower = match own_wg.as_bytes().cmp(peer_wg.as_bytes()) {
        Ordering::Less => true,
        Ordering::Greater => false,
        Ordering::Equal => return Err(PskError::SameKey),
    };

    let shared = own_secret.diffie_hellman(&x25519_dalek::PublicKey::from(peer_psk_public_key.0));
    if !shared.was_contributory() {
        return Err(PskError::NonContributory);
    }

    let own_dh = x25519_dalek::PublicKey::from(own_secret).to_bytes();
    let peer_dh = peer_psk_public_key.0;

    let (lower_wg, higher_wg, lower_dh, higher_dh) = if own_is_lower {
        (own_wg.as_bytes(), peer_wg.as_bytes(), &own_dh, &peer_dh)
    } else {
        (peer_wg.as_bytes(), own_wg.as_bytes(), &peer_dh, &own_dh)
    };

    let psk = hkdf_sha256(
        PSK_SALT,
        shared.as_bytes(),
        &[lower_wg, higher_wg, lower_dh, higher_dh],
    );
    let ice = hkdf_sha256(ICE_SALT, &psk[..], &[lower_wg, higher_wg]);
    let text = Zeroizing::new(
        data_encoding::BASE32_NOPAD
            .encode(&ice[..])
            .to_ascii_lowercase(),
    );

    let lower = credentials(&text, 0..4, 4..26);
    let higher = credentials(&text, 26..30, 30..52);

    let (local, remote) = if own_is_lower {
        (lower, higher)
    } else {
        (higher, lower)
    };

    Ok(Derived {
        preshared_key: sanstun::StaticSecret::from(psk),
        local,
        remote,
    })
}

fn hkdf_sha256(salt: &[u8], ikm: &[u8], info: &[&[u8]]) -> Zeroizing<[u8; 32]> {
    let mut out = Zeroizing::new([0u8; 32]);

    hkdf::Salt::new(hkdf::HKDF_SHA256, salt)
        .extract(ikm)
        .expand(info, hkdf::HKDF_SHA256)
        .and_then(|okm| okm.fill(&mut out[..]))
        .expect("32 bytes are within HKDF-SHA256's output limit");

    out
}

/// Slices the credentials out of the 52 characters of base32 that 32 bytes encode to.
fn credentials(text: &str, username: Range<usize>, password: Range<usize>) -> Credentials {
    Credentials {
        username: text[username].to_owned(),
        password: text[password].to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Computed with Erlang/OTP `:crypto`.
    const A_WG_PUBLIC: &str = "7b4e909bbe7ffe44c465a220037d608ee35897d31ef972f07f74892cb0f73f13";
    const B_WG_PUBLIC: &str = "0faa684ed28867b97f4a6a2dee5df8ce974e76b7018e3f22a1c4cf2678570f20";
    const A_DH_PUBLIC: &str = "7b0d47d93427f8311160781c7c733fd89f88970aef490d8aa0ee19a4cb8a1b14";
    const B_DH_PUBLIC: &str = "ff2ee45601ec1b67310c7790404585ae697331eee1c1f8cf2419731c1fff3e6b";
    const PSK: &str = "65f83a9afe88541111b5405a63bea7c34b780604895eba5bd82561d130cf03c0";

    #[test]
    fn known_answer_from_both_sides() {
        let (a_wg, a_dh) = keys(0x11, 0x33);
        let (b_wg, b_dh) = keys(0x22, 0x44);

        assert_eq!(hex::encode(a_wg.as_bytes()), A_WG_PUBLIC);
        assert_eq!(hex::encode(b_wg.as_bytes()), B_WG_PUBLIC);
        assert_eq!(hex::encode(public(&a_dh).0), A_DH_PUBLIC);
        assert_eq!(hex::encode(public(&b_dh).0), B_DH_PUBLIC);

        let Derived {
            preshared_key: a_psk,
            local: a_local,
            remote: a_remote,
        } = derive(&a_dh, a_wg, b_wg, public(&b_dh)).unwrap();
        let Derived {
            preshared_key: b_psk,
            local: b_local,
            remote: b_remote,
        } = derive(&b_dh, b_wg, a_wg, public(&a_dh)).unwrap();

        assert_eq!(hex::encode(a_psk.as_bytes()), PSK);
        assert_eq!(hex::encode(b_psk.as_bytes()), PSK);

        // B's WireGuard key is lower, so B gets the first set.
        assert_eq!(creds(&b_local), ("pwor", "osskpz7zm7kphu6jd2tpya"));
        assert_eq!(creds(&a_local), ("vegf", "zlsuog26hwujt5crixk5ea"));
        assert_eq!(creds(&a_remote), creds(&b_local));
        assert_eq!(creds(&b_remote), creds(&a_local));
    }

    #[test]
    fn random_pairs_agree() {
        for i in 0..32u8 {
            let (a_wg, a_dh) = keys(i, i.wrapping_add(100));
            let (b_wg, b_dh) = keys(i.wrapping_add(50), i.wrapping_add(150));

            let Derived {
                preshared_key: a_psk,
                local: a_local,
                remote: a_remote,
            } = derive(&a_dh, a_wg, b_wg, public(&b_dh)).unwrap();
            let Derived {
                preshared_key: b_psk,
                local: b_local,
                remote: b_remote,
            } = derive(&b_dh, b_wg, a_wg, public(&a_dh)).unwrap();

            assert_eq!(a_psk.as_bytes(), b_psk.as_bytes());
            assert_eq!(creds(&a_local), creds(&b_remote));
            assert_eq!(creds(&a_remote), creds(&b_local));
            assert_ne!(creds(&a_local), creds(&a_remote));
        }
    }

    #[test]
    fn credentials_have_ice_lengths_and_base32_characters() {
        let (a_wg, a_dh) = keys(0x11, 0x33);
        let (b_wg, b_dh) = keys(0x22, 0x44);

        let Derived { local, remote, .. } = derive(&a_dh, a_wg, b_wg, public(&b_dh)).unwrap();

        for c in [local, remote] {
            assert_eq!(c.username.len(), 4);
            assert_eq!(c.password.len(), 22);
            assert!(
                c.username
                    .chars()
                    .chain(c.password.chars())
                    .all(|c| c.is_ascii_lowercase() || ('2'..='7').contains(&c))
            );
        }
    }

    #[test]
    fn rejects_small_order_peer_keys() {
        // The points of small order on Curve25519 and their non-canonical encodings.
        let small_order = [
            "0000000000000000000000000000000000000000000000000000000000000000",
            "0100000000000000000000000000000000000000000000000000000000000000",
            "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
            "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157",
            "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
            "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
            "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        ];
        let (a_wg, a_dh) = keys(0x11, 0x33);
        let (b_wg, _) = keys(0x22, 0x44);

        for point in small_order {
            let key = PskPublicKey(hex::decode(point).unwrap().try_into().unwrap());

            assert!(
                matches!(
                    derive(&a_dh, a_wg, b_wg, key),
                    Err(PskError::NonContributory)
                ),
                "{point}"
            );
        }
    }

    #[test]
    fn rejects_the_same_wireguard_key() {
        let (a_wg, a_dh) = keys(0x11, 0x33);
        let (_, b_dh) = keys(0x22, 0x44);

        assert!(matches!(
            derive(&a_dh, a_wg, a_wg, public(&b_dh)),
            Err(PskError::SameKey)
        ));
    }

    #[test]
    fn a_third_party_with_only_public_keys_derives_something_else() {
        let (a_wg, a_dh) = keys(0x11, 0x33);
        let (b_wg, b_dh) = keys(0x22, 0x44);
        let (_, c_dh) = keys(0x55, 0x66);

        let Derived {
            preshared_key: ab, ..
        } = derive(&a_dh, a_wg, b_wg, public(&b_dh)).unwrap();
        // C claims B's WireGuard key, but only has its own DH secret.
        let Derived {
            preshared_key: cb, ..
        } = derive(&c_dh, b_wg, a_wg, public(&a_dh)).unwrap();

        assert_ne!(ab.as_bytes(), cb.as_bytes());
    }

    fn keys(wg: u8, dh: u8) -> (sanstun::PublicKey, x25519_dalek::StaticSecret) {
        let wg = sanstun::StaticSecret::from(Zeroizing::new([wg; 32]));

        (
            sanstun::PublicKey::from(&wg),
            x25519_dalek::StaticSecret::from([dh; 32]),
        )
    }

    fn public(secret: &x25519_dalek::StaticSecret) -> PskPublicKey {
        PskPublicKey(x25519_dalek::PublicKey::from(secret).to_bytes())
    }

    fn creds(c: &Credentials) -> (&str, &str) {
        (&c.username, &c.password)
    }
}
