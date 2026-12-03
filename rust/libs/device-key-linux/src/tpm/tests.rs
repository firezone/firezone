use std::{
    collections::VecDeque,
    io,
    sync::{Arc, Mutex, PoisonError},
};

use anyhow::ErrorExt as _;

use tpm2_protocol::{
    TpmUnmarshal as _, TpmWriter,
    basic::TpmHandle,
    constant::TPM_MAX_COMMAND_SIZE,
    data::{
        Tpm2bEccParameter, Tpm2bPrivate, Tpm2bPublic, TpmAlgId, TpmRc, TpmRcBase, TpmRh, TpmSt,
        TpmsAuthResponse, TpmsSignatureEcc, TpmtPublic, TpmtSignature, TpmtTkCreation,
        TpmuSignature,
    },
    frame::{
        TpmCreatePrimaryResponse, TpmCreateResponse, TpmFrame, TpmLoadResponse, TpmSignResponse,
        tpm_marshal_response,
    },
};

use super::{Connect, Refused, TpmKey, Transport};

#[test]
fn the_blob_holds_the_key_that_the_tpm_made() {
    let script = Script::replying([
        primary(),
        created(&[0xAA], &public_area()),
        flushed(),
        primary(),
        loaded(KEY),
        flushed(),
        signed(),
    ]);

    let key = TpmKey::create_with(Box::new(script)).expect("the key is created");

    assert_eq!(key.blob, blob());
}

#[test]
fn create_proves_the_key_before_saving_it() {
    let script = Script::replying([
        primary(),
        created(&[0xAA], &public_area()),
        flushed(),
        primary(),
        loaded(KEY),
        flushed(),
        signed(),
    ]);

    let _key = TpmKey::create_with(Box::new(script.clone())).expect("the key is created");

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
    let script = Script::replying([primary(), failed(TPM_RC_VALUE), flushed()]);

    let result = TpmKey::create_with(Box::new(script.clone()));

    assert!(result.is_err());
    assert_eq!(
        script.commands(),
        [(CREATE_PRIMARY, OWNER), (CREATE, PRIMARY), (FLUSH, PRIMARY)]
    );
}

#[test]
fn create_fails_when_the_key_cannot_sign() {
    let script = Script::replying([
        primary(),
        created(&[0xAA], &public_area()),
        flushed(),
        primary(),
        loaded(KEY),
        flushed(),
        failed(TPM_RC_VALUE),
    ]);

    let result = TpmKey::create_with(Box::new(script));

    assert!(result.is_err());
}

#[test]
fn load_reports_a_refusal_when_load_rejects_the_key() {
    let script = Script::replying([primary(), failed(TPM_RC_INTEGRITY), flushed()]);

    let error = TpmKey::load_with(Box::new(script), &blob()).expect_err("the TPM refuses");

    assert!(error.any_is::<Refused>());
}

#[test]
fn load_flushes_the_primary_key_when_load_fails() {
    let script = Script::replying([primary(), failed(TPM_RC_INTEGRITY), flushed()]);

    let _ = TpmKey::load_with(Box::new(script.clone()), &blob());

    assert_eq!(
        script.commands(),
        [(CREATE_PRIMARY, OWNER), (LOAD, PRIMARY), (FLUSH, PRIMARY)]
    );
}

#[test]
fn load_reports_no_refusal_for_a_warning() {
    let script = Script::replying([primary(), failed(TPM_RC_RETRY), flushed()]);

    let error = TpmKey::load_with(Box::new(script), &blob()).expect_err("the TPM is busy");

    assert!(!error.any_is::<Refused>());
}

#[test]
fn load_reports_no_refusal_when_the_owner_hierarchy_needs_a_password() {
    let script = Script::replying([failed(TPM_RC_AUTH_FAIL)]);

    let error = TpmKey::load_with(Box::new(script), &blob()).expect_err("the owner has a password");

    assert!(!error.any_is::<Refused>());
}

#[test]
fn load_reports_no_refusal_when_the_tpm_cannot_be_reached() {
    let script = Script::replying([Reply::Fail(io::ErrorKind::BrokenPipe)]);

    let error = TpmKey::load_with(Box::new(script), &blob()).expect_err("the TPM is gone");

    assert!(!error.any_is::<Refused>());
}

#[test]
fn load_flushes_the_key_when_flushing_the_primary_key_fails() {
    let script = Script::replying([primary(), loaded(KEY), failed(TPM_RC_RETRY), flushed()]);

    let result = TpmKey::load_with(Box::new(script.clone()), &blob());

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
fn load_sends_nothing_for_a_truncated_blob() {
    let script = Script::replying([]);

    let result = TpmKey::load_with(Box::new(script.clone()), &hex("0001"));

    assert!(result.is_err());
    assert_eq!(script.commands(), []);
}

#[test]
fn reports_the_public_point_of_the_key() {
    let key = loaded_key(Script::replying(loads(KEY)));

    let point = key.public_key.as_bytes();

    assert_eq!(
        point.to_vec(),
        [vec![0x04], vec![1; 32], vec![2; 32]].concat()
    );
}

#[test]
fn signs_the_sha256_digest_of_the_message() {
    let script = Script::replying([loads(KEY), vec![signed()]].concat());
    let key = loaded_key(script.clone());

    key.sign_message(b"abc").expect("the key signs");

    let sign = script.sent().pop().expect("a command was sent");
    assert_eq!(
        sign[29..61],
        hex("BA7816BF 8F01CFEA 414140DE 5DAE2223 B00361A3 96177A9C B410FF61 F20015AD")
    );
}

#[test]
fn returns_a_der_encoded_signature() {
    let key = loaded_key(Script::replying([loads(KEY), vec![signed()]].concat()));

    let signature = key.sign_message(b"abc").expect("the key signs");

    assert_eq!(
        signature,
        [hex("3044 0220"), vec![1; 32], hex("0220"), vec![2; 32]].concat()
    );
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
    let _ = key.sign_message(b"abc");

    let result = key.sign_message(b"abc");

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
fn a_failed_signature_reports_a_refusal_when_the_key_no_longer_loads() {
    let script = Script::replying(
        [
            loads(KEY),
            vec![
                failed(TPM_RC_HANDLE),
                primary(),
                failed(TPM_RC_INTEGRITY),
                flushed(),
            ],
        ]
        .concat(),
    );
    let key = loaded_key(script);

    let error = key
        .sign_message(b"abc")
        .expect_err("the TPM refuses the key");

    assert!(error.any_is::<Refused>());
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
    TpmKey::load_with(Box::new(script), &blob()).expect("the key loads")
}

fn blob() -> Vec<u8> {
    [hex("0001 AA 0058"), public_area()].concat()
}

/// The replies to loading a key: `TPM2_CreatePrimary`, `TPM2_Load` and flushing the primary key.
fn loads(key: u32) -> Vec<Reply> {
    vec![primary(), loaded(key), flushed()]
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

fn primary() -> Reply {
    respond(&TpmCreatePrimaryResponse {
        handles: [TpmHandle::new(PRIMARY)],
        out_public: Tpm2bPublic {
            inner: tpmt_public(&public_area()),
        },
        creation_data: Default::default(),
        creation_hash: Default::default(),
        creation_ticket: creation_ticket(),
        name: Default::default(),
    })
}

fn loaded(handle: u32) -> Reply {
    respond(&TpmLoadResponse {
        handles: [TpmHandle::new(handle)],
        name: Default::default(),
    })
}

fn created(private: &[u8], public: &[u8]) -> Reply {
    respond(&TpmCreateResponse {
        handles: [],
        out_private: Tpm2bPrivate::try_from(private).expect("a short private part"),
        out_public: Tpm2bPublic {
            inner: tpmt_public(public),
        },
        creation_data: Default::default(),
        creation_hash: Default::default(),
        creation_ticket: creation_ticket(),
    })
}

fn signed() -> Reply {
    respond(&TpmSignResponse {
        handles: [],
        signature: TpmtSignature {
            sig_alg: TpmAlgId::Ecdsa,
            signature: TpmuSignature::Ecdsa(TpmsSignatureEcc {
                hash: TpmAlgId::Sha256,
                signature_r: Tpm2bEccParameter::try_from(&[1; 32][..]).expect("32 bytes"),
                signature_s: Tpm2bEccParameter::try_from(&[2; 32][..]).expect("32 bytes"),
            }),
        },
    })
}

fn flushed() -> Reply {
    Reply::Response(hex("8001 0000000A 00000000"))
}

fn failed(code: u32) -> Reply {
    Reply::Response([hex("8001 0000000A"), code.to_be_bytes().to_vec()].concat())
}

/// A successful response with an empty password session.
fn respond(response: &impl TpmFrame) -> Reply {
    let mut bytes = vec![0; TPM_MAX_COMMAND_SIZE];
    let mut writer = TpmWriter::new(&mut bytes);
    tpm_marshal_response(
        response,
        TpmRc::Fmt0(TpmRcBase::Success),
        &[TpmsAuthResponse::default()],
        &mut writer,
    )
    .expect("the response marshals");
    let len = writer.len();
    bytes.truncate(len);

    Reply::Response(bytes)
}

fn tpmt_public(bytes: &[u8]) -> TpmtPublic {
    let (public, _) = TpmtPublic::unmarshal(bytes).expect("a valid public area");

    public
}

fn creation_ticket() -> TpmtTkCreation {
    TpmtTkCreation {
        tag: TpmSt::Creation,
        hierarchy: TpmRh::Owner,
        digest: Default::default(),
    }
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
