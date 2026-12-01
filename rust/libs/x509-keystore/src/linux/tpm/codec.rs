//! Marshals the TPM 2.0 commands that the device key needs and parses their responses, without IO.
//!
//! The reference is the TPM 2.0 Library specification, Part 2 for the structures and Part 3 for
//! the commands.

/// The largest response we accept. `TPM2_Create` returns the biggest one, well below this.
pub(crate) const MAX_RESPONSE: usize = 4096;

/// A command to the TPM.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Request<'a> {
    /// `TPM2_CreatePrimary` of the owner hierarchy's storage key, with the template of TCG's SRK guidance.
    CreatePrimary,
    /// `TPM2_Create` of an unrestricted ECDSA P-256 signing key under `parent`.
    Create {
        parent: u32,
    },
    /// `TPM2_Load` of a key created under `parent`.
    Load {
        parent: u32,
        private: &'a [u8],
        public: &'a [u8],
    },
    /// `TPM2_Sign` of a SHA-256 digest.
    Sign {
        key: u32,
        digest: &'a [u8],
    },
    FlushContext {
        handle: u32,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CommandCode {
    CreatePrimary,
    Create,
    Load,
    Sign,
    FlushContext,
}

#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub(crate) enum Error {
    #[error("The TPM answered {command:?} with response code {code:#x}")]
    Response { command: CommandCode, code: u32 },
    #[error("{0}")]
    Malformed(&'static str),
}

/// What kind of failure a response code reports.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Fault {
    /// An error about one of the command's handles, sessions or parameters.
    Argument,
    /// A request to try again later, e.g. `TPM_RC_RETRY`.
    Warning,
    /// An error about the state of the TPM, e.g. `TPM_RC_INITIALIZE` or `TPM_RC_FAILURE`.
    State,
    /// A code from a layer above the TPM, such as a resource manager.
    OtherLayer,
}

impl Request<'_> {
    pub(crate) fn code(&self) -> CommandCode {
        match self {
            Request::CreatePrimary => CommandCode::CreatePrimary,
            Request::Create { .. } => CommandCode::Create,
            Request::Load { .. } => CommandCode::Load,
            Request::Sign { .. } => CommandCode::Sign,
            Request::FlushContext { .. } => CommandCode::FlushContext,
        }
    }

    pub(crate) fn encode(&self) -> Vec<u8> {
        let command = match *self {
            Request::CreatePrimary => Marshal::with_password_session(self.code(), TPM_RH_OWNER)
                .creation_parameters(&storage_primary_template()),
            Request::Create { parent } => Marshal::with_password_session(self.code(), parent)
                .creation_parameters(&signing_key_template()),
            Request::Load {
                parent,
                private,
                public,
            } => Marshal::with_password_session(self.code(), parent)
                .tpm2b(private)
                .tpm2b(public),
            Request::Sign { key, digest } => Marshal::with_password_session(self.code(), key)
                .tpm2b(digest)
                .u16(TPM_ALG_ECDSA)
                .u16(TPM_ALG_SHA256)
                // A null ticket: only restricted keys need proof that the TPM computed the digest.
                .u16(TPM_ST_HASHCHECK)
                .u32(TPM_RH_NULL)
                .tpm2b(&[]),
            Request::FlushContext { handle } => {
                Marshal::new(TPM_ST_NO_SESSIONS, self.code()).u32(handle)
            }
        };

        command.finish()
    }

    /// Checks the header of the response to this request and returns what follows it.
    pub(crate) fn response<'r>(&self, response: &'r [u8]) -> Result<&'r [u8], Error> {
        if response.len() > MAX_RESPONSE {
            return Err(Error::Malformed("The TPM response is too long"));
        }

        let mut reader = Reader(response);
        let tag = reader.u16()?;
        let size = reader.u32()?;
        let code = reader.u32()?;

        if size as usize != response.len() {
            return Err(Error::Malformed("The TPM response has the wrong size"));
        }
        if code != 0 {
            return Err(Error::Response {
                command: self.code(),
                code,
            });
        }
        if tag != self.response_tag() {
            return Err(Error::Malformed("The TPM response has the wrong tag"));
        }

        Ok(reader.0)
    }

    fn response_tag(&self) -> u16 {
        match self {
            Request::CreatePrimary => TPM_ST_SESSIONS,
            Request::Create { .. } => TPM_ST_SESSIONS,
            Request::Load { .. } => TPM_ST_SESSIONS,
            Request::Sign { .. } => TPM_ST_SESSIONS,
            Request::FlushContext { .. } => TPM_ST_NO_SESSIONS,
        }
    }
}

impl CommandCode {
    fn value(self) -> u32 {
        match self {
            CommandCode::CreatePrimary => 0x0000_0131,
            CommandCode::Create => 0x0000_0153,
            CommandCode::Load => 0x0000_0157,
            CommandCode::Sign => 0x0000_015D,
            CommandCode::FlushContext => 0x0000_0165,
        }
    }
}

pub(crate) fn fault(code: u32) -> Fault {
    match code {
        code if code >= 0x1000 => Fault::OtherLayer,
        code if code & FORMAT_ONE != 0 => Fault::Argument,
        code if code & (VERSION_2 | SEVERITY_WARNING) == VERSION_2 | SEVERITY_WARNING => {
            Fault::Warning
        }
        _ => Fault::State,
    }
}

/// Returns the handle of the object that `TPM2_CreatePrimary` or `TPM2_Load` loaded.
pub(crate) fn loaded_handle(response: &[u8]) -> Result<u32, Error> {
    let handle = Reader(response).u32()?;

    Ok(handle)
}

/// Returns the encrypted private part and the public part of the key that `TPM2_Create` made.
pub(crate) fn created_key(response: &[u8]) -> Result<(Vec<u8>, Vec<u8>), Error> {
    let mut parameters = Reader(response).parameters()?;
    let private = parameters.tpm2b()?.to_vec();
    let public = parameters.tpm2b()?.to_vec();

    Ok((private, public))
}

/// Returns the signature of `TPM2_Sign` as the raw `r || s`.
pub(crate) fn signature(response: &[u8]) -> Result<Vec<u8>, Error> {
    let mut parameters = Reader(response).parameters()?;
    if parameters.u16()? != TPM_ALG_ECDSA {
        return Err(Error::Malformed("The TPM signed with another scheme"));
    }
    if parameters.u16()? != TPM_ALG_SHA256 {
        return Err(Error::Malformed("The TPM signed with another hash"));
    }
    let r = left_pad(parameters.tpm2b()?)?;
    let s = left_pad(parameters.tpm2b()?)?;

    Ok([r, s].concat())
}

/// Returns the public point of the `TPMT_PUBLIC` of a P-256 key, as `04 || x || y`.
pub(crate) fn ecc_point(public: &[u8]) -> Result<Vec<u8>, Error> {
    let mut reader = Reader(public);

    if reader.u16()? != TPM_ALG_ECC {
        return Err(Error::Malformed("The device key is not an ECC key"));
    }
    reader.u16()?; // nameAlg
    reader.u32()?; // objectAttributes
    reader.tpm2b()?; // authPolicy
    if reader.u16()? != TPM_ALG_NULL {
        reader.take(4)?; // keyBits and mode
    }
    if reader.u16()? != TPM_ALG_NULL {
        reader.u16()?; // hashAlg
    }
    if reader.u16()? != TPM_ECC_NIST_P256 {
        return Err(Error::Malformed("The device key is not a P-256 key"));
    }
    if reader.u16()? != TPM_ALG_NULL {
        reader.u16()?; // hashAlg
    }
    let x = left_pad(reader.tpm2b()?)?;
    let y = left_pad(reader.tpm2b()?)?;

    Ok([vec![0x04], x, y].concat())
}

/// Returns the file content that holds both parts of a key.
pub(crate) fn key_blob(private: &[u8], public: &[u8]) -> Vec<u8> {
    let mut blob = Vec::new();
    put_tpm2b(&mut blob, private);
    put_tpm2b(&mut blob, public);

    blob
}

/// Returns the private and the public part of a key from its file content.
pub(crate) fn key_parts(blob: &[u8]) -> Result<(Vec<u8>, Vec<u8>), Error> {
    let mut reader = Reader(blob);
    let private = reader.tpm2b()?.to_vec();
    let public = reader.tpm2b()?.to_vec();

    if !reader.0.is_empty() {
        return Err(Error::Malformed(
            "The device key file is longer than the key",
        ));
    }

    Ok((private, public))
}

const TPM_ST_NO_SESSIONS: u16 = 0x8001;
const TPM_ST_SESSIONS: u16 = 0x8002;
const TPM_ST_HASHCHECK: u16 = 0x8024;

const TPM_RH_OWNER: u32 = 0x4000_0001;
const TPM_RH_NULL: u32 = 0x4000_0007;
const TPM_RS_PW: u32 = 0x4000_0009;

const TPM_ALG_AES: u16 = 0x0006;
const TPM_ALG_SHA256: u16 = 0x000B;
const TPM_ALG_NULL: u16 = 0x0010;
const TPM_ALG_ECDSA: u16 = 0x0018;
const TPM_ALG_ECC: u16 = 0x0023;
const TPM_ALG_CFB: u16 = 0x0043;
const TPM_ECC_NIST_P256: u16 = 0x0003;

const FIXED_TPM: u32 = 1 << 1;
const FIXED_PARENT: u32 = 1 << 4;
const SENSITIVE_DATA_ORIGIN: u32 = 1 << 5;
const USER_WITH_AUTH: u32 = 1 << 6;
const NO_DA: u32 = 1 << 10;
const RESTRICTED: u32 = 1 << 16;
const DECRYPT: u32 = 1 << 17;
const SIGN: u32 = 1 << 18;

const FORMAT_ONE: u32 = 1 << 7;
const VERSION_2: u32 = 1 << 8;
const SEVERITY_WARNING: u32 = 1 << 11;

fn storage_primary_template() -> Vec<u8> {
    Marshal::default()
        .u16(TPM_ALG_ECC)
        .u16(TPM_ALG_SHA256)
        .u32(
            FIXED_TPM
                | FIXED_PARENT
                | SENSITIVE_DATA_ORIGIN
                | USER_WITH_AUTH
                | NO_DA
                | RESTRICTED
                | DECRYPT,
        )
        .tpm2b(&[])
        .u16(TPM_ALG_AES)
        .u16(128)
        .u16(TPM_ALG_CFB)
        .u16(TPM_ALG_NULL)
        .u16(TPM_ECC_NIST_P256)
        .u16(TPM_ALG_NULL)
        .tpm2b(&[0; 32])
        .tpm2b(&[0; 32])
        .0
}

fn signing_key_template() -> Vec<u8> {
    Marshal::default()
        .u16(TPM_ALG_ECC)
        .u16(TPM_ALG_SHA256)
        .u32(FIXED_TPM | FIXED_PARENT | SENSITIVE_DATA_ORIGIN | USER_WITH_AUTH | NO_DA | SIGN)
        .tpm2b(&[])
        .u16(TPM_ALG_NULL)
        .u16(TPM_ALG_ECDSA)
        .u16(TPM_ALG_SHA256)
        .u16(TPM_ECC_NIST_P256)
        .u16(TPM_ALG_NULL)
        .tpm2b(&[])
        .tpm2b(&[])
        .0
}

/// A command being marshalled: tag, size (filled in by [`Marshal::finish`]) and command code.
#[derive(Default)]
struct Marshal(Vec<u8>);

impl Marshal {
    fn new(tag: u16, code: CommandCode) -> Self {
        Self::default().u16(tag).u32(0).u32(code.value())
    }

    /// Starts a command on one handle that is authorized with its empty password.
    fn with_password_session(code: CommandCode, handle: u32) -> Self {
        Self::new(TPM_ST_SESSIONS, code)
            .u32(handle)
            .u32(9) // authorizationSize
            .u32(TPM_RS_PW)
            .tpm2b(&[]) // nonce
            .u8(0) // sessionAttributes
            .tpm2b(&[]) // password
    }

    /// Adds the parameters `TPM2_CreatePrimary` and `TPM2_Create` share: no password or data, the template, no outside info and no PCRs.
    fn creation_parameters(self, template: &[u8]) -> Self {
        self.tpm2b(&[0, 0, 0, 0]).tpm2b(template).tpm2b(&[]).u32(0)
    }

    fn u8(mut self, value: u8) -> Self {
        self.0.push(value);
        self
    }

    fn u16(mut self, value: u16) -> Self {
        self.0.extend(value.to_be_bytes());
        self
    }

    fn u32(mut self, value: u32) -> Self {
        self.0.extend(value.to_be_bytes());
        self
    }

    fn tpm2b(mut self, value: &[u8]) -> Self {
        put_tpm2b(&mut self.0, value);
        self
    }

    fn finish(mut self) -> Vec<u8> {
        let size = (self.0.len() as u32).to_be_bytes();
        self.0[2..6].copy_from_slice(&size);

        self.0
    }
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    /// Returns the parameter area of a response with sessions, which its `parameterSize` bounds.
    fn parameters(mut self) -> Result<Reader<'a>, Error> {
        let size = self.u32()? as usize;
        let parameters = self.take(size)?;

        Ok(Reader(parameters))
    }

    fn tpm2b(&mut self) -> Result<&'a [u8], Error> {
        let size = self.u16()? as usize;
        let value = self.take(size)?;

        Ok(value)
    }

    fn u16(&mut self) -> Result<u16, Error> {
        let bytes = self.take(2)?;

        Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
    }

    fn u32(&mut self) -> Result<u32, Error> {
        let bytes = self.take(4)?;

        Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], Error> {
        let Some((head, tail)) = self.0.split_at_checked(n) else {
            return Err(Error::Malformed("The TPM data is too short"));
        };
        self.0 = tail;

        Ok(head)
    }
}

fn put_tpm2b(bytes: &mut Vec<u8>, value: &[u8]) {
    bytes.extend((value.len() as u16).to_be_bytes());
    bytes.extend(value);
}

/// Pads a P-256 coordinate or signature half to 32 bytes, as the TPM may drop leading zeros.
fn left_pad(value: &[u8]) -> Result<Vec<u8>, Error> {
    let Some(padding) = 32_usize.checked_sub(value.len()) else {
        return Err(Error::Malformed("A P-256 value is longer than 32 bytes"));
    };

    Ok([vec![0; padding], value.to_vec()].concat())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_create_primary() {
        let expected = [
            hex("8002 00000083 00000131 40000001"),
            hex(PASSWORD_SESSION),
            hex("0004 00000000 005A"),
            hex("0023 000B 00030472 0000 0006 0080 0043 0010 0003 0010 0020"),
            vec![0; 32],
            hex("0020"),
            vec![0; 32],
            hex("0000 00000000"),
        ]
        .concat();

        let encoded = Request::CreatePrimary.encode();

        assert_eq!(encoded, expected);
    }

    #[test]
    fn encodes_create() {
        let expected = [
            hex("8002 00000041 00000153 80000000"),
            hex(PASSWORD_SESSION),
            hex("0004 00000000 0018"),
            hex("0023 000B 00040472 0000 0010 0018 000B 0003 0010 0000 0000"),
            hex("0000 00000000"),
        ]
        .concat();

        let encoded = Request::Create {
            parent: 0x8000_0000,
        }
        .encode();

        assert_eq!(encoded, expected);
    }

    #[test]
    fn encodes_load() {
        let expected = [
            hex("8002 00000022 00000157 80000000"),
            hex(PASSWORD_SESSION),
            hex("0002 AABB 0001 CC"),
        ]
        .concat();

        let encoded = Request::Load {
            parent: 0x8000_0000,
            private: &[0xAA, 0xBB],
            public: &[0xCC],
        }
        .encode();

        assert_eq!(encoded, expected);
    }

    #[test]
    fn encodes_sign() {
        let expected = [
            hex("8002 00000049 0000015D 80000001"),
            hex(PASSWORD_SESSION),
            hex("0020"),
            vec![0x11; 32],
            hex("0018 000B 8024 40000007 0000"),
        ]
        .concat();

        let encoded = Request::Sign {
            key: 0x8000_0001,
            digest: &[0x11; 32],
        }
        .encode();

        assert_eq!(encoded, expected);
    }

    #[test]
    fn encodes_flush_context() {
        let encoded = Request::FlushContext {
            handle: 0x8000_0001,
        }
        .encode();

        assert_eq!(encoded, hex("8001 0000000E 00000165 80000001"));
    }

    #[test]
    fn returns_what_follows_the_response_header() {
        let response = hex("8002 0000000E 00000000 80000001");

        let rest = Request::CreatePrimary.response(&response);

        assert_eq!(rest, Ok(&hex("80000001")[..]));
    }

    #[test]
    fn reports_the_response_code_with_its_command() {
        let response = hex("8001 0000000A 000001DF");

        let rest = Request::Create { parent: 1 }.response(&response);

        assert_eq!(
            rest,
            Err(Error::Response {
                command: CommandCode::Create,
                code: 0x1DF
            })
        );
    }

    #[test]
    fn rejects_a_truncated_response_header() {
        let response = hex("8002 0000");

        let rest = Request::CreatePrimary.response(&response);

        assert_eq!(rest, Err(Error::Malformed("The TPM data is too short")));
    }

    #[test]
    fn rejects_a_response_shorter_than_its_size() {
        let response = hex("8002 0000000E 00000000");

        let rest = Request::CreatePrimary.response(&response);

        assert_eq!(
            rest,
            Err(Error::Malformed("The TPM response has the wrong size"))
        );
    }

    #[test]
    fn rejects_a_response_longer_than_its_size() {
        let response = hex("8002 0000000A 00000000 80000001");

        let rest = Request::CreatePrimary.response(&response);

        assert_eq!(
            rest,
            Err(Error::Malformed("The TPM response has the wrong size"))
        );
    }

    #[test]
    fn rejects_a_session_command_answered_without_sessions() {
        let response = hex("8001 0000000E 00000000 80000001");

        let rest = Request::CreatePrimary.response(&response);

        assert_eq!(
            rest,
            Err(Error::Malformed("The TPM response has the wrong tag"))
        );
    }

    #[test]
    fn rejects_a_flush_answered_with_sessions() {
        let response = hex("8002 0000000A 00000000");

        let rest = Request::FlushContext { handle: 1 }.response(&response);

        assert_eq!(
            rest,
            Err(Error::Malformed("The TPM response has the wrong tag"))
        );
    }

    #[test]
    fn rejects_a_response_longer_than_the_limit() {
        let mut response = [
            hex("8002"),
            4097_u32.to_be_bytes().to_vec(),
            hex("00000000"),
        ]
        .concat();
        response.resize(4097, 0);

        let rest = Request::CreatePrimary.response(&response);

        assert_eq!(rest, Err(Error::Malformed("The TPM response is too long")));
    }

    #[test]
    fn classifies_an_argument_error() {
        assert_eq!(fault(0x1DF), Fault::Argument); // TPM_RC_INTEGRITY of the first parameter
    }

    #[test]
    fn classifies_an_authorization_failure_as_an_argument_error() {
        assert_eq!(fault(0x98E), Fault::Argument); // TPM_RC_AUTH_FAIL of the first session
    }

    #[test]
    fn classifies_a_warning() {
        assert_eq!(fault(0x922), Fault::Warning); // TPM_RC_RETRY
    }

    #[test]
    fn classifies_a_state_error() {
        assert_eq!(fault(0x101), Fault::State); // TPM_RC_FAILURE
    }

    #[test]
    fn classifies_a_code_of_another_layer() {
        assert_eq!(fault(0x0009_0922), Fault::OtherLayer);
    }

    #[test]
    fn reads_a_loaded_handle() {
        let handle = loaded_handle(&hex("80000001 00000000"));

        assert_eq!(handle, Ok(0x8000_0001));
    }

    #[test]
    fn reads_the_created_key_within_its_parameters() {
        let response = hex("00000007 0002 AABB 0001 CC 0000 00 0000");

        let key = created_key(&response);

        assert_eq!(key, Ok((vec![0xAA, 0xBB], vec![0xCC])));
    }

    #[test]
    fn rejects_a_tpm2b_that_runs_past_its_parameters() {
        let response = hex("00000006 0002 AABB 0002 CC 00 0000");

        let key = created_key(&response);

        assert_eq!(key, Err(Error::Malformed("The TPM data is too short")));
    }

    #[test]
    fn rejects_parameters_that_run_past_the_response() {
        let response = hex("000000FF 0002 AABB");

        let key = created_key(&response);

        assert_eq!(key, Err(Error::Malformed("The TPM data is too short")));
    }

    #[test]
    fn pads_a_short_signature_half() {
        let response = [
            hex("00000047 0018 000B 001F"),
            vec![1; 31],
            hex("0020"),
            vec![2; 32],
        ]
        .concat();

        let signature = signature(&response);

        assert_eq!(signature, Ok([vec![0], vec![1; 31], vec![2; 32]].concat()));
    }

    #[test]
    fn rejects_a_signature_of_another_scheme() {
        let response = hex("00000006 0014 000B 0000");

        let signature = signature(&response);

        assert_eq!(
            signature,
            Err(Error::Malformed("The TPM signed with another scheme"))
        );
    }

    #[test]
    fn rejects_a_signature_of_another_hash() {
        let response = hex("00000006 0018 0004 0000");

        let signature = signature(&response);

        assert_eq!(
            signature,
            Err(Error::Malformed("The TPM signed with another hash"))
        );
    }

    #[test]
    fn rejects_an_overlong_signature_half() {
        let response = [hex("00000027 0018 000B 0021"), vec![1; 33], hex("0000")].concat();

        let signature = signature(&response);

        assert_eq!(
            signature,
            Err(Error::Malformed("A P-256 value is longer than 32 bytes"))
        );
    }

    #[test]
    fn reads_the_point_of_a_signing_key() {
        let public = [
            hex("0023 000B 00040472 0000 0010 0018 000B 0003 0010 001F"),
            vec![1; 31],
            hex("0020"),
            vec![2; 32],
        ]
        .concat();

        let point = ecc_point(&public);

        assert_eq!(
            point,
            Ok([vec![0x04, 0x00], vec![1; 31], vec![2; 32]].concat())
        );
    }

    #[test]
    fn reads_the_point_of_a_storage_key() {
        let public = [
            hex("0023 000B 00030472 0000 0006 0080 0043 0010 0003 0010 0020"),
            vec![1; 32],
            hex("0020"),
            vec![2; 32],
        ]
        .concat();

        let point = ecc_point(&public);

        assert_eq!(point, Ok([vec![0x04], vec![1; 32], vec![2; 32]].concat()));
    }

    #[test]
    fn rejects_a_key_that_is_not_ecc() {
        let public = hex("0001 000B 00040472 0000 0010");

        let point = ecc_point(&public);

        assert_eq!(
            point,
            Err(Error::Malformed("The device key is not an ECC key"))
        );
    }

    #[test]
    fn rejects_a_key_on_another_curve() {
        let public = hex("0023 000B 00040472 0000 0010 0018 000B 0004 0010 0000 0000");

        let point = ecc_point(&public);

        assert_eq!(
            point,
            Err(Error::Malformed("The device key is not a P-256 key"))
        );
    }

    #[test]
    fn a_key_blob_round_trips() {
        let blob = key_blob(&[1, 2], &[3]);

        let parts = key_parts(&blob);

        assert_eq!(parts, Ok((vec![1, 2], vec![3])));
    }

    #[test]
    fn rejects_a_truncated_key_blob() {
        let blob = hex("0002 0102 0001");

        let parts = key_parts(&blob);

        assert_eq!(parts, Err(Error::Malformed("The TPM data is too short")));
    }

    #[test]
    fn rejects_a_key_blob_with_trailing_bytes() {
        let blob = hex("0002 0102 0001 03 00");

        let parts = key_parts(&blob);

        assert_eq!(
            parts,
            Err(Error::Malformed(
                "The device key file is longer than the key"
            ))
        );
    }

    const PASSWORD_SESSION: &str = "00000009 40000009 0000 00 0000";

    fn hex(s: &str) -> Vec<u8> {
        let digits = s
            .bytes()
            .filter(|b| !b.is_ascii_whitespace())
            .collect::<Vec<_>>();

        digits
            .chunks(2)
            .map(|pair| {
                let pair = std::str::from_utf8(pair).expect("hex digits are ASCII");

                u8::from_str_radix(pair, 16).expect("valid hex")
            })
            .collect()
    }
}
