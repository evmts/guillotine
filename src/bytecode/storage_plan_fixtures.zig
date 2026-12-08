//! Runtime bytecode used by the storage-plan tests, compiled with
//! `solc 0.8.30 --optimize --bin-runtime` from the sources quoted below.
//!
//! ```solidity
//! contract Probe {
//!     uint256 public total;                                      // slot 0
//!     mapping(address => uint256) balances;                      // slot 1
//!     uint256 cursor;                                            // slot 2
//!     uint256[] a;                                               // slot 3
//!     uint256[] b;                                               // slot 4
//!     mapping(address => mapping(address => uint256)) allowance; // slot 5
//!     uint256 marker;                                            // slot 6
//!     function balanceOf(address who) external view returns (uint256) { return balances[who]; }
//!     function mine() external view returns (uint256) { return balances[msg.sender]; }
//!     function transfer(address to, uint256 amount) external {
//!         balances[msg.sender] -= amount;
//!         balances[to] += amount;
//!     }
//!     function pair() external view returns (uint256) { uint256 i = cursor; return a[i] + b[i]; }
//!     function allowed(address owner, address spender) external view returns (uint256) {
//!         return allowance[owner][spender];
//!     }
//!     function setCursor(uint256 index) external { cursor = index; }
//!     function setMarker(uint256 value) external { marker = value; }
//!     function failMarker(uint256 value) external { marker = value; revert(); }
//!     function seed(uint256 index, uint256 x, uint256 y) external {
//!         cursor = index;
//!         while (a.length <= index) { a.push(0); b.push(0); }
//!         a[index] = x;
//!         b[index] = y;
//!         total += 1;
//!     }
//! }
//!
//! contract Forwarder {
//!     bytes32 constant SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
//!     constructor(address impl) { assembly { sstore(SLOT, impl) } }
//!     fallback() external payable {
//!         assembly {
//!             calldatacopy(0, 0, calldatasize())
//!             let ok := delegatecall(gas(), sload(SLOT), 0, calldatasize(), 0, 0)
//!             returndatacopy(0, 0, returndatasize())
//!             switch ok
//!             case 0 { revert(0, returndatasize()) }
//!             default { return(0, returndatasize()) }
//!         }
//!     }
//! }
//! ```

pub const selector_allowed: u32 = 0x5c658165;
pub const selector_balance_of: u32 = 0x70a08231;
pub const selector_mine: u32 = 0x99f4b251;
pub const selector_pair: u32 = 0xa8aa1b31;
pub const selector_seed: u32 = 0x23e74df2;
pub const selector_set_cursor: u32 = 0x86ec47bf;
pub const selector_set_marker: u32 = 0x67b3b766;
pub const selector_fail_marker: u32 = 0x74b4f04e;
pub const selector_total: u32 = 0x2ddbd13a;
pub const selector_transfer: u32 = 0xa9059cbb;

/// EIP-1967 implementation slot read by `Forwarder`.
pub const forwarder_slot: u256 = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

pub const probe_hex =
    "608060405234801561000f575f5ffd5b506004361061009b575f3560e01c806374b4f04e1161006357806374b4f04e146101" ++
    "1c57806386ec47bf1461012f57806399f4b25114610142578063a8aa1b3114610156578063a9059cbb1461015e575f5ffd5b" ++
    "806323e74df21461009f5780632ddbd13a146100b45780635c658165146100ce57806367b3b766146100e157806370a08231" ++
    "146100f4575b5f5ffd5b6100b26100ad36600461031c565b610171565b005b6100bc5f5481565b6040519081526020016040" ++
    "5180910390f35b6100bc6100dc366004610360565b610244565b6100b26100ef366004610391565b600655565b6100bc6101" ++
    "023660046103a8565b6001600160a01b03165f9081526001602052604090205490565b6100b261012a366004610391565b61" ++
    "0270565b6100b261013d366004610391565b600255565b335f908152600160205260409020546100bc565b6100bc61027a56" ++
    "5b6100b261016c3660046103c8565b6102c9565b60028390555b60035483106101e9576003805460018181019092555f7fc2" ++
    "575a0e9e593c00f959f8c92f12db2869c3395a3b0502d05e2516446f71f85b90910181905560048054928301815581527f8a" ++
    "35acfbc15ff81a39ae7d344fd709f28e8600b4aa8c65c6b64bfe7fe36bd19b90910155610177565b81600384815481106101" ++
    "fd576101fd6103f0565b905f5260205f200181905550806004848154811061021d5761021d6103f0565b905f5260205f2001" ++
    "8190555060015f5f82825461023a9190610418565b9091555050505050565b6001600160a01b038083165f90815260056020" ++
    "9081526040808320938516835292905220545b92915050565b8060068190555f5ffd5b5f5f60025490506004818154811061" ++
    "0294576102946103f0565b905f5260205f200154600382815481106102b0576102b06103f0565b905f5260205f2001546102" ++
    "c39190610418565b91505090565b335f90815260016020526040812080548392906102e790849061042b565b909155505060" ++
    "01600160a01b0382165f9081526001602052604081208054839290610313908490610418565b90915550505050565b5f5f5f" ++
    "6060848603121561032e575f5ffd5b505081359360208301359350604090920135919050565b80356001600160a01b038116" ++
    "811461035b575f5ffd5b919050565b5f5f60408385031215610371575f5ffd5b61037a83610345565b915061038860208401" ++
    "610345565b90509250929050565b5f602082840312156103a1575f5ffd5b5035919050565b5f602082840312156103b8575f" ++
    "5ffd5b6103c182610345565b9392505050565b5f5f604083850312156103d9575f5ffd5b6103e283610345565b9460209390" ++
    "93013593505050565b634e487b7160e01b5f52603260045260245ffd5b634e487b7160e01b5f52601160045260245ffd5b80" ++
    "82018082111561026a5761026a610404565b8181038181111561026a5761026a61040456fea264697066735822122088203c" ++
    "e06fe2152f4e57b4047bce822ff5cbb6e00663dcfceb884c2c313f30cf64736f6c634300081e0033";

pub const forwarder_hex =
    "6080604052365f5f375f5f365f7f360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc545af43d" ++
    "5f5f3e808015603e573d5ff35b3d5ffdfea26469706673582212205d815a4e491a63a273000362382d6106a9dce05ba9ca8e" ++
    "c87c36127b34bea51c64736f6c634300081e0033";
