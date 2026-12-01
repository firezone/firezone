use std::{
    collections::VecDeque,
    io,
    sync::{Arc, Mutex, PoisonError},
};

use anyhow::ErrorExt as _;
use rustls::SignatureScheme;
use x509_credential::{DeviceKey as _, KeyKind, PrivateKey as _, SigningError};

use super::{Connect, Refused, TpmKey, Transport};

#[test]
fn create_saves_the_key_that_the_tpm_made() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let file = dir.path().join("device-key.tpm");
    let script = Script::replying([
        handle(PRIMARY),
        created(&[0xAA], &public_area()),
        flushed(),
        handle(PRIMARY),
        handle(KEY),
        flushed(),
        signed(),
    ]);

    let _key = TpmKey::create_with(Box::new(script), &file).expect("the key is created");

    let saved = std::fs::read(&file).expect("the key is saved");
    assert_eq!(saved, [hex("0001 AA 0058"), public_area()].concat());
}

#[test]
fn create_proves_the_key_before_saving_it() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let file = dir.path().join("device-key.tpm");
    let script = Script::replying([
        handle(PRIMARY),
        created(&[0xAA], &public_area()),
        flushed(),
        handle(PRIMARY),
        handle(KEY),
        flushed(),
        signed(),
    ]);

    let _key = TpmKey::create_with(Box::new(script.clone()), &file).expect("the key is created");

    assert_eq!(
        script.commands(),
        [
            (CREATE_PRIMARY, OWNER),
            (CREATE, PRIMARY),
            (FLUSH, PRIMARY),
            (CREATE_PRIMARY, OWNER),
            (LOAD, PRIMARY),
            (FLUSH, PRIMARY),
            (SIGN, KEY),
        ]
    );
}

#[test]
fn create_flushes_the_primary_key_when_create_fails() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let file = dir.path().join("device-key.tpm");
    let script = Script::replying([handle(PRIMARY), failed(TPM_RC_VALUE), flushed()]);

    let result = TpmKey::create_with(Box::new(script.clone()), &file);

    assert!(result.is_err());
    assert_eq!(
        script.commands(),
        [(CREATE_PRIMARY, OWNER), (CREATE, PRIMARY), (FLUSH, PRIMARY)]
    );
}

#[test]
fn create_saves_nothing_when_the_key_cannot_sign() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let file = dir.path().join("device-key.tpm");
    let script = Script::replying([
        handle(PRIMARY),
        created(&[0xAA], &public_area()),
        flushed(),
        handle(PRIMARY),
        handle(KEY),
        flushed(),
        failed(TPM_RC_VALUE),
    ]);

    let result = TpmKey::create_with(Box::new(script), &file);

    assert!(result.is_err());
    assert!(!file.exists());
}

#[test]
fn load_reports_a_refusal_when_load_rejects_the_key() {
    let file = saved_key();
    let script = Script::replying([handle(PRIMARY), failed(TPM_RC_INTEGRITY), flushed()]);

    let error = TpmKey::load_with(Box::new(script), file.path()).expect_err("the TPM refuses");

    assert!(error.any_is::<Refused>());
}

#[test]
fn load_flushes_the_primary_key_when_load_fails() {
    let file = saved_key();
    let script = Script::replying([handle(PRIMARY), failed(TPM_RC_INTEGRITY), flushed()]);

    let _ = TpmKey::load_with(Box::new(script.clone()), file.path());

    assert_eq!(
        script.commands(),
        [(CREATE_PRIMARY, OWNER), (LOAD, PRIMARY), (FLUSH, PRIMARY)]
    );
}

#[test]
fn load_reports_no_refusal_for_a_warning() {
    let file = saved_key();
    let script = Script::replying([handle(PRIMARY), failed(TPM_RC_RETRY), flushed()]);

    let error = TpmKey::load_with(Box::new(script), file.path()).expect_err("the TPM is busy");

    assert!(!error.any_is::<Refused>());
}

#[test]
fn load_reports_no_refusal_when_the_owner_hierarchy_needs_a_password() {
    let file = saved_key();
    let script = Script::replying([failed(TPM_RC_AUTH_FAIL)]);

    let error =
        TpmKey::load_with(Box::new(script), file.path()).expect_err("the owner has a password");

    assert!(!error.any_is::<Refused>());
}

#[test]
fn load_reports_no_refusal_when_the_tpm_cannot_be_reached() {
    let file = saved_key();
    let script = Script::replying([Reply::Fail(io::ErrorKind::BrokenPipe)]);

    let error = TpmKey::load_with(Box::new(script), file.path()).expect_err("the TPM is gone");

    assert!(!error.any_is::<Refused>());
}

#[test]
fn load_flushes_the_key_when_flushing_the_primary_key_fails() {
    let file = saved_key();
    let script = Script::replying([
        handle(PRIMARY),
        handle(KEY),
        failed(TPM_RC_RETRY),
        flushed(),
    ]);

    let result = TpmKey::load_with(Box::new(script.clone()), file.path());

    assert!(result.is_err());
    assert_eq!(
        script.commands(),
        [
            (CREATE_PRIMARY, OWNER),
            (LOAD, PRIMARY),
            (FLUSH, PRIMARY),
            (FLUSH, KEY)
        ]
    );
}

#[test]
fn load_sends_nothing_for_a_truncated_key_file() {
    let file = tempfile::NamedTempFile::new().expect("a temporary file");
    std::fs::write(file.path(), hex("0001")).expect("the key file is written");
    let script = Script::replying([]);

    let result = TpmKey::load_with(Box::new(script.clone()), file.path());

    assert!(result.is_err());
    assert_eq!(script.commands(), []);
}

#[test]
fn reports_the_public_point_of_the_key() {
    let key = loaded_key(Script::replying(loads(KEY)));

    let point = key.public_point();

    assert_eq!(point, [vec![0x04], vec![1; 32], vec![2; 32]].concat());
}

#[test]
fn reports_a_hardware_key() {
    let key = loaded_key(Script::replying(loads(KEY)));

    let kind = key.kind();

    assert_eq!(kind, KeyKind::Hardware);
}

#[test]
fn signs_the_sha256_digest_of_the_message() {
    let script = Script::replying([loads(KEY), vec![signed()]].concat());
    let key = loaded_key(script.clone());

    key.sign(SignatureScheme::ECDSA_NISTP256_SHA256, b"abc")
        .expect("the key signs");

    let sign = script.sent().pop().expect("a command was sent");
    assert_eq!(
        sign[29..61],
        hex("BA7816BF 8F01CFEA 414140DE 5DAE2223 B00361A3 96177A9C B410FF61 F20015AD")
    );
}

#[test]
fn returns_a_der_encoded_signature() {
    let key = loaded_key(Script::replying([loads(KEY), vec![signed()]].concat()));

    let signature = key
        .sign(SignatureScheme::ECDSA_NISTP256_SHA256, b"abc")
        .expect("the key signs");

    assert_eq!(
        signature,
        [hex("3044 0220"), vec![1; 32], hex("0220"), vec![2; 32]].concat()
    );
}

#[test]
fn refuses_other_signature_schemes() {
    let key = loaded_key(Script::replying(loads(KEY)));

    let result = key.sign(SignatureScheme::ECDSA_NISTP384_SHA384, b"abc");

    assert!(matches!(
        result,
        Err(SigningError::UnsupportedScheme(
            SignatureScheme::ECDSA_NISTP384_SHA384
        ))
    ));
}

#[test]
fn a_failed_signature_loads_the_key_again_for_the_next_one() {
    let script = Script::replying(
        [
            loads(KEY),
            vec![failed(TPM_RC_HANDLE)],
            loads(OTHER_KEY),
            vec![flushed(), signed()],
        ]
        .concat(),
    );
    let key = loaded_key(script.clone());
    let _ = key.sign(SignatureScheme::ECDSA_NISTP256_SHA256, b"abc");

    let result = key.sign(SignatureScheme::ECDSA_NISTP256_SHA256, b"abc");

    assert!(result.is_ok());
    assert_eq!(
        script.commands()[3..],
        [
            (SIGN, KEY),
            (CREATE_PRIMARY, OWNER),
            (LOAD, PRIMARY),
            (FLUSH, PRIMARY),
            (FLUSH, KEY),
            (SIGN, OTHER_KEY)
        ]
    );
}

#[test]
fn dropping_the_key_flushes_it() {
    let script = Script::replying([loads(KEY), vec![flushed()]].concat());
    let key = loaded_key(script.clone());

    drop(key);

    assert_eq!(script.commands().last(), Some(&(FLUSH, KEY)));
}

const PRIMARY: u32 = 0x8000_0000;
const KEY: u32 = 0x8000_0001;
const OTHER_KEY: u32 = 0x8000_0002;
const OWNER: u32 = 0x4000_0001;

const CREATE_PRIMARY: u32 = 0x131;
const CREATE: u32 = 0x153;
const LOAD: u32 = 0x157;
const SIGN: u32 = 0x15D;
const FLUSH: u32 = 0x165;

const TPM_RC_VALUE: u32 = 0x084;
const TPM_RC_HANDLE: u32 = 0x08B;
const TPM_RC_AUTH_FAIL: u32 = 0x98E;
const TPM_RC_INTEGRITY: u32 = 0x1DF;
const TPM_RC_RETRY: u32 = 0x922;

/// What the scripted TPM answers a command with.
#[derive(Clone)]
enum Reply {
    Response(Vec<u8>),
    Fail(io::ErrorKind),
}

/// A TPM that answers each command with the next scripted reply and records the commands.
#[derive(Clone)]
struct Script(Arc<Mutex<State>>);

struct State {
    replies: VecDeque<Reply>,
    sent: Vec<Vec<u8>>,
}

impl Script {
    fn replying(replies: impl IntoIterator<Item = Reply>) -> Self {
        Self(Arc::new(Mutex::new(State {
            replies: replies.into_iter().collect(),
            sent: Vec::new(),
        })))
    }

    fn sent(&self) -> Vec<Vec<u8>> {
        self.state().sent.clone()
    }

    /// Returns the code and the first handle of each command sent.
    fn commands(&self) -> Vec<(u32, u32)> {
        self.sent()
            .iter()
            .map(|command| (be_u32(&command[6..10]), be_u32(&command[10..14])))
            .collect()
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Connect for Script {
    fn connect(&self) -> anyhow::Result<Box<dyn Transport>> {
        Ok(Box::new(self.clone()))
    }
}

impl Transport for Script {
    fn transact(&mut self, command: &[u8]) -> io::Result<Vec<u8>> {
        let mut state = self.state();
        state.sent.push(command.to_vec());

        let Some(reply) = state.replies.pop_front() else {
            return Err(io::ErrorKind::UnexpectedEof.into());
        };

        match reply {
            Reply::Response(response) => Ok(response),
            Reply::Fail(kind) => Err(kind.into()),
        }
    }
}

fn loaded_key(script: Script) -> TpmKey {
    let file = saved_key();

    TpmKey::load_with(Box::new(script), file.path()).expect("the key loads")
}

fn saved_key() -> tempfile::NamedTempFile {
    let file = tempfile::NamedTempFile::new().expect("a temporary file");
    let blob = [hex("0001 AA 0058"), public_area()].concat();
    std::fs::write(file.path(), blob).expect("the key file is written");

    file
}

/// The replies to loading a key: `TPM2_CreatePrimary`, `TPM2_Load` and flushing the primary key.
fn loads(key: u32) -> Vec<Reply> {
    vec![handle(PRIMARY), handle(key), flushed()]
}

/// The `TPMT_PUBLIC` of a P-256 signing key whose point is `x = [1; 32]` and `y = [2; 32]`.
fn public_area() -> Vec<u8> {
    [
        hex("0023 000B 00040472 0000 0010 0018 000B 0003 0010 0020"),
        vec![1; 32],
        hex("0020"),
        vec![2; 32],
    ]
    .concat()
}

fn handle(handle: u32) -> Reply {
    with_sessions([handle.to_be_bytes().to_vec(), hex("00000000")].concat())
}

fn created(private: &[u8], public: &[u8]) -> Reply {
    with_sessions(parameters(&[tpm2b(private), tpm2b(public)].concat()))
}

fn signed() -> Reply {
    with_sessions(parameters(
        &[hex("0018 000B"), tpm2b(&[1; 32]), tpm2b(&[2; 32])].concat(),
    ))
}

fn flushed() -> Reply {
    Reply::Response(hex("8001 0000000A 00000000"))
}

fn failed(code: u32) -> Reply {
    Reply::Response([hex("8001 0000000A"), code.to_be_bytes().to_vec()].concat())
}

/// A successful response with sessions: the header, `body` and an empty password session.
fn with_sessions(body: Vec<u8>) -> Reply {
    let session = hex("0000 01 0000");
    let size = (10 + body.len() + session.len()) as u32;

    Reply::Response(
        [
            hex("8002"),
            size.to_be_bytes().to_vec(),
            hex("00000000"),
            body,
            session,
        ]
        .concat(),
    )
}

fn parameters(parameters: &[u8]) -> Vec<u8> {
    [
        (parameters.len() as u32).to_be_bytes().to_vec(),
        parameters.to_vec(),
    ]
    .concat()
}

fn tpm2b(value: &[u8]) -> Vec<u8> {
    [(value.len() as u16).to_be_bytes().to_vec(), value.to_vec()].concat()
}

fn be_u32(bytes: &[u8]) -> u32 {
    u32::from_be_bytes(bytes.try_into().expect("four bytes"))
}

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
