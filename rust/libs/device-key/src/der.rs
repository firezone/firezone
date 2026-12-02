//! The DER encoding of a raw ECDSA P-256 signature.

use anyhow::{Context as _, Result};

/// Wraps the fixed-width `r || s` that a key store returns into the DER sequence that TLS and
/// X.509 expect.
pub(crate) fn ecdsa_signature(raw: &[u8]) -> Result<Vec<u8>> {
    anyhow::ensure!(
        raw.len() == 64,
        "The key store returned a {}-byte ECDSA signature",
        raw.len()
    );

    let (r, s) = raw.split_at(32);
    let r = integer(r);
    let s = integer(s);
    let length = u8::try_from(r.len() + s.len()).context("The signature is too long")?;

    let mut output = vec![0x30, length];
    output.extend(r);
    output.extend(s);

    Ok(output)
}

/// Encodes an unsigned big-endian value as a DER `INTEGER` of at most 33 bytes.
fn integer(value: &[u8]) -> Vec<u8> {
    let first_nonzero = value
        .iter()
        .position(|byte| *byte != 0)
        .unwrap_or(value.len().saturating_sub(1));
    let value = &value[first_nonzero..];
    let needs_padding = value.first().is_some_and(|byte| byte & 0x80 != 0);

    let mut output = vec![0x02, (value.len() + usize::from(needs_padding)) as u8];
    if needs_padding {
        output.push(0);
    }
    output.extend(value);

    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_r_and_s_as_integers() {
        let signature = ecdsa_signature(&[[1; 32], [2; 32]].concat()).expect("a valid signature");

        assert_eq!(
            signature,
            [
                vec![0x30, 0x44, 0x02, 0x20],
                vec![1; 32],
                vec![0x02, 0x20],
                vec![2; 32]
            ]
            .concat()
        );
    }

    #[test]
    fn pads_a_value_with_the_high_bit_set() {
        let signature =
            ecdsa_signature(&[[0x80; 32], [1; 32]].concat()).expect("a valid signature");

        assert_eq!(
            signature,
            [
                vec![0x30, 0x45, 0x02, 0x21, 0x00],
                vec![0x80; 32],
                vec![0x02, 0x20],
                vec![1; 32]
            ]
            .concat()
        );
    }

    #[test]
    fn strips_leading_zeros() {
        let mut r = [0; 32];
        r[31] = 7;

        let signature = ecdsa_signature(&[r, [1; 32]].concat()).expect("a valid signature");

        assert_eq!(
            signature,
            [vec![0x30, 0x25, 0x02, 0x01, 0x07, 0x02, 0x20], vec![1; 32]].concat()
        );
    }

    #[test]
    fn refuses_a_signature_of_another_length() {
        let result = ecdsa_signature(&[1; 63]);

        assert!(result.is_err());
    }
}
