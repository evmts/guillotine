//! The C ABI of tools/gpu-evm/ref/api.zig. The layouts must stay identical, the sizes are checked on both sides.

use std::ffi::{c_char, c_void};

/// 256-bit integer, least significant limb first.
pub type Word = [u64; 4];

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Bytes {
    pub ptr: *const u8,
    pub len: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Slot {
    pub key: Word,
    pub value: Word,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Account {
    pub balance: Word,
    pub nonce: u64,
    pub code: Bytes,
    pub slots: *const Slot,
    pub slot_count: usize,
    pub address: [u8; 20],
    pub reserved: [u8; 4],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Access {
    pub keys: *const Word,
    pub key_count: usize,
    pub address: [u8; 20],
    pub reserved: [u8; 4],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Transaction {
    pub value: Word,
    pub max_fee: Word,
    pub priority_fee: Word,
    pub nonce: u64,
    pub gas_limit: u64,
    pub data: Bytes,
    pub accesses: *const Access,
    pub access_count: usize,
    pub from: [u8; 20],
    pub to: [u8; 20],
    pub kind: u32,
    pub creates: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Block {
    pub prevrandao: Word,
    pub base_fee: Word,
    pub blob_base_fee: Word,
    pub number: u64,
    pub timestamp: u64,
    pub gas_limit: u64,
    pub chain_id: u64,
    pub hashes: *const [u8; 32],
    pub hash_count: usize,
    pub coinbase: [u8; 20],
    pub reserved: [u8; 4],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Log {
    pub topics: [Word; 4],
    pub data: Bytes,
    pub address: [u8; 20],
    pub topic_count: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Receipt {
    pub gas_used: u64,
    pub gas_refund: u64,
    pub output: Bytes,
    pub logs: *const Log,
    pub log_count: usize,
    pub status: u32,
    pub has_created: u32,
    pub created: [u8; 20],
    pub reserved: [u8; 4],
}

#[repr(C)]
pub struct Config {
    pub threads: u32,
    pub flags: u32,
}

#[repr(C)]
pub struct Batch {
    pub transactions: *const Transaction,
    pub count: usize,
    pub block: Block,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Stats {
    pub ns: u64,
    pub plan_ns: u64,
    pub install_ns: u64,
    pub gas: u64,
    pub threads: u64,
    pub executions: u64,
    pub reexecutions: u64,
    pub native_frames: u64,
}

#[repr(C)]
pub struct Outcome {
    pub receipts: *const Receipt,
    pub stats: Stats,
}

#[repr(C)]
pub struct State {
    pub accounts: *const Account,
    pub count: usize,
}

/// Null is success, anything else the name of the error.
pub type Failure = *const c_char;

#[repr(C)]
pub struct Engine {
    pub create: unsafe extern "C" fn(*const Config, *mut *mut c_void) -> Failure,
    pub destroy: unsafe extern "C" fn(*mut c_void),
    pub load: unsafe extern "C" fn(*mut c_void, *const Account, usize) -> Failure,
    pub execute: unsafe extern "C" fn(*mut c_void, *const Batch, *mut Outcome) -> Failure,
    pub dump: unsafe extern "C" fn(*mut c_void, *mut State) -> Failure,
}

const _: () = {
    assert!(size_of::<Account>() == 96);
    assert!(size_of::<Access>() == 40);
    assert!(size_of::<Transaction>() == 192);
    assert!(size_of::<Block>() == 168);
    assert!(size_of::<Log>() == 168);
    assert!(size_of::<Receipt>() == 80);
    assert!(size_of::<Batch>() == 184);
    assert!(size_of::<Stats>() == 64);
    assert!(size_of::<Engine>() == 40);
};

impl Bytes {
    pub fn from(bytes: &[u8]) -> Bytes {
        Bytes { ptr: bytes.as_ptr(), len: bytes.len() }
    }
}

/// The items behind a pointer and a count.
///
/// # Safety
/// `ptr` is null or points to `len` items that live as long as the result.
pub unsafe fn items<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if ptr.is_null() || len == 0 {
        return &[];
    }
    std::slice::from_raw_parts(ptr, len)
}
