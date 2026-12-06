//! Upstream bnb-chain/bsc `core/vm/contracts_lightclient_test.go` vectors for
//! `iavlMerkleProofValidatePlato` (`TestIcs23ProofPlato` positive; the legacy IAVL,
//! Moran exploit and absence inputs, all undecodable by `Ics23ProofRuntime`), plus
//! tampered, re-ordered and truncated proofs and synthetic `keyVerifier` proofs.

const std = @import("std");
const mod = @import("mod.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// `TestIcs23ProofPlato` proof (`ics23:iavl` + `ics23:simple`).
const plato_proof_hex =
    "0a300a0a69637332333a6961766c120477696e641a1c0a1a0a0477696e641205626c6f77731a0b0801180120012a030002040a9d010a" ++
    "0c69637332333a73696d706c6512036962631a87010a84010a036962631220141acb8632cfb808f293f2649cb9aabaca74fc18640900" ++
    "ffd0d48e2994b2a1521a090801180120012a0100222708011201011a205f0ba08283de309300409486e978a3ea59d82bccc838b07c7d" ++
    "39bd87c16a5034222708011201011a20455b81ef5591150bd24d3e57a769f65518b16de93487f0fab02271b3d69e2852";

/// `TestMerkleProofValidateMoran` exploit input 1 (tx 0x05356fd0...).
const moran1_hex =
    "000000000000000000000000000000000000000000000000000000000000050869626300000000000000000000000000000000000000" ++
    "00000000000000000000000000000000000000000000000000000000000000000000000000000000000e00000100380200000000010d" ++
    "d9ac00000000000000000000000000000000000000000000000000000000000000930000000000000000000000000000000000000000" ++
    "00000000000000000000000000f870a0424e420000000000000000000000000000000000000000000000000000000000940000000000" ++
    "0000000000000000000000000000008ad3c21bcecceda100000094489a8756c18c0b8b24ec2a2b9ff3d4d447f79bec94489a8756c18c" ++
    "0b8b24ec2a2b9ff3d4d447f79bec846553f10072cda827a83531ca0fd7ac917a6b65649719aab0836722caafe0603147a523180a8d02" ++
    "0a066961766c3a76120e00000100380200000000010dd9ac1af201f0010aed010a2b0802100318b091c73422200c10f902d266c238a4" ++
    "ca9e26fa9bc36483cd3ebee4e263012f5e7f40c22ee4d20a4d0801100218b091c7342220e4fd47bffd1c06e67edad92b2bf9ca636319" ++
    "78676288a2aa99f95c459436ef632a20121a1f9c4eca726c725796c5375fc4158986ced08e498dc8268ef94d8ed1891612001a370a0e" ++
    "0000010038020000000000000002122011056c6919f02d966991c10721684a8d1542e44003f9ffb47032c18995d4ac7f18b091c7341a" ++
    "340a0e00000100380200000000010dd9ac12202c3a561458f8527b002b5ec3cab2d308662798d6245d4588a4e6a80ebdfe30ac18010a" ++
    "d4050a0a6d756c746973746f726512036962631ac005be050abb050a110a066f7261636c6512070a0508b891c7340a0f0a046d61696e" ++
    "12070a0508b891c7340a350a08736c617368696e6712290a2708b891c7341220c8ccf341e6e695e7e1cb0ce4bf347eea0cc16947d8b4" ++
    "e934ec400b57c59d6f860a380a0b61746f6d69635f7377617012290a2708b891c734122042d4ecc9468f71a70288a95d46564bfcaf2c" ++
    "9f811051dcc5593dbef152976b010a110a0662726964676512070a0508b891c7340a300a0364657812290a2708b891c73412201773be" ++
    "443c27f61075cecdc050ce22eb4990c54679089e90afdc4e0e88182a230a2f0a02736312290a2708b891c7341220df7a0484b7244f76" ++
    "861b1642cfb7a61d923794bd2e076c8dbd05fc4ee29f3a670a330a06746f6b656e7312290a2708b891c734122064958c2f76fec1fa5d" ++
    "1828296e51264c259fa264f499724795a740f48fc4731b0a320a057374616b6512290a2708b891c734122015d2c302143bdf029d58fe" ++
    "381cc3b54cedf77ecb8834dfc5dc3e1555d68f19ab0a330a06706172616d7312290a2708b891c734122050abddcb7c115123a5a42476" ++
    "13ab39e6ba935a3d4f4b9123c4fedfa0895c040a0a300a0361636312290a2708b891c734122079fb5aecc4a9b87e56231103affa5e51" ++
    "5a1bdf3d0366490a73e087980b7f1f260a0e0a0376616c12070a0508b891c7340a300a0369626312290a2708b891c7341220e0915953" ++
    "0585455058cf1785f411ea44230f39334e6e0f6a3c54dbf069df2b620a300a03676f7612290a2708b891c7341220db85ddd37470983b" ++
    "14186e975a175dfb0bf301b43de685ced0aef18d28b4e0420a320a05706169727312290a2708b891c7341220a78b556bc9e73d86b4c6" ++
    "3ceaf146db71b12ac80e4c10dd0ce6eb09c99b0c7cfe0a360a0974696d655f6c6f636b12290a2708b891c73412204775dbe01d41cab0" ++
    "18c21ba5c2af94720e4d7119baf693670e70a40ba2a52143";

/// `TestMerkleProofValidateMoran` exploit input 2 (tx 0xebf83628...).
const moran2_hex =
    "000000000000000000000000000000000000000000000000000000000000050869626300000000000000000000000000000000000000" ++
    "00000000000000000000000000000000000000000000000000000000000000000000000000000000000e00000100380200000000010d" ++
    "d85c00000000000000000000000000000000000000000000000000000000000000930000000000000000000000000000000000000000" ++
    "00000000000000000000000000f870a0424e420000000000000000000000000000000000000000000000000000000000940000000000" ++
    "0000000000000000000000000000008ad3c21bcecceda100000094489a8756c18c0b8b24ec2a2b9ff3d4d447f79bec94489a8756c18c" ++
    "0b8b24ec2a2b9ff3d4d447f79bec846553f10072cda827a83531ca0fd7ac917a6b65649719aab0836722caafe0603147a523180a8d02" ++
    "0a066961766c3a76120e00000100380200000000010dd85c1af201f0010aed010a2b0802100318b091c73422200c10f902d266c238a4" ++
    "ca9e26fa9bc36483cd3ebee4e263012f5e7f40c22ee4d20a4d0801100218b091c7342220e4fd47bffd1c06e67edad92b2bf9ca636319" ++
    "78676288a2aa99f95c459436ef632a20da657c1ffb86c684eb3e265361ef0fa4f9dfa670b45f9f91c5eb6ad84b21a4d112001a370a0e" ++
    "0000010038020000000000000002122011056c6919f02d966991c10721684a8d1542e44003f9ffb47032c18995d4ac7f18b091c7341a" ++
    "340a0e00000100380200000000010dd85c12202c3a561458f8527b002b5ec3cab2d308662798d6245d4588a4e6a80ebdfe30ac18010a" ++
    "d4050a0a6d756c746973746f726512036962631ac005be050abb050a110a066f7261636c6512070a0508b891c7340a0f0a046d61696e" ++
    "12070a0508b891c7340a350a08736c617368696e6712290a2708b891c7341220c8ccf341e6e695e7e1cb0ce4bf347eea0cc16947d8b4" ++
    "e934ec400b57c59d6f860a380a0b61746f6d69635f7377617012290a2708b891c734122042d4ecc9468f71a70288a95d46564bfcaf2c" ++
    "9f811051dcc5593dbef152976b010a110a0662726964676512070a0508b891c7340a300a0364657812290a2708b891c73412201773be" ++
    "443c27f61075cecdc050ce22eb4990c54679089e90afdc4e0e88182a230a2f0a02736312290a2708b891c7341220df7a0484b7244f76" ++
    "861b1642cfb7a61d923794bd2e076c8dbd05fc4ee29f3a670a330a06746f6b656e7312290a2708b891c734122064958c2f76fec1fa5d" ++
    "1828296e51264c259fa264f499724795a740f48fc4731b0a320a057374616b6512290a2708b891c734122015d2c302143bdf029d58fe" ++
    "381cc3b54cedf77ecb8834dfc5dc3e1555d68f19ab0a330a06706172616d7312290a2708b891c734122050abddcb7c115123a5a42476" ++
    "13ab39e6ba935a3d4f4b9123c4fedfa0895c040a0a300a0361636312290a2708b891c734122079fb5aecc4a9b87e56231103affa5e51" ++
    "5a1bdf3d0366490a73e087980b7f1f260a0e0a0376616c12070a0508b891c7340a300a0369626312290a2708b891c7341220e0915953" ++
    "0585455058cf1785f411ea44230f39334e6e0f6a3c54dbf069df2b620a300a03676f7612290a2708b891c7341220db85ddd37470983b" ++
    "14186e975a175dfb0bf301b43de685ced0aef18d28b4e0420a320a05706169727312290a2708b891c7341220a78b556bc9e73d86b4c6" ++
    "3ceaf146db71b12ac80e4c10dd0ce6eb09c99b0c7cfe0a360a0974696d655f6c6f636b12290a2708b891c73412204775dbe01d41cab0" ++
    "18c21ba5c2af94720e4d7119baf693670e70a40ba2a52143";

/// `TestAbsenceMerkleProofValidateMoran` input (contains an `iavl:a` absence op).
const absence_hex =
    "000000000000000000000000000000000000000000000000000000000000073061636300000000000000000000000000000000000000" ++
    "00000000000000000000000000000000000000000000000000000000000000000000000000000000001c6163636f756e743a8a4e2eb0" ++
    "18bdf98a8f53ec755740ffc728637a1d000000000000000000000000000000000000000000000000000000000000007b4bdc4c270a75" ++
    "0a148a4e2eb018bdf98a8f53ec755740ffc728637a1d12110a0941544348412d3733301080f69bf321120b0a03424e4210e8baeb8d44" ++
    "120f0a075050432d303041108094ebdc031a26eb5ae98721031c199c92e5b0080967da99be27cf2da53317441b4a663e6d9c6caf02be" ++
    "1fdbdc20d7962b28152c69c314b4de5c8035253c8bc0771d9ca17b1b23a57c0c6d068b57579791cae20add070a066961766c3a61121c" ++
    "6163636f756e743a8a4e2eb018bdf98a8f53ec755740ffc728637a1d1ab407b2070aaf070a2d081810cdfd2b188096a82222209f223f" ++
    "804e2d94ac51c4321b0687397012e6d95eb9783b03bc790da631004c7c0a2d081710adb31a18f395a8222a20d2a38865de82383ccce0" ++
    "140513b65cec1bf2ae6cd7dfeb22eb6faadb4e26b26f0a2d081510b2990b18f395a82222208a02bbd5a695dfc772627ac8744aa9cf30" ++
    "ae26575bdce8c96a9a0d0999175b430a2d081410e6ff0418f395a8222a20d39619c779be909e67f23499fb74eb2c19afd7f21523401d" ++
    "4ccf7e917db5cd600a2d081210e3fe0118f395a8222a20a10cc73843f889d9e03a463eb135e928bb980e19734344cba0fbf4e8a4c525" ++
    "8b0a2c081010dd6518f395a8222a2007fd15843a2fd3f58d021b0e072a6c70742d7a3d993a922445e3491e1c14ee8e0a2c080f10cc2a" ++
    "18eda6a7222a20088942d7b30abd021d8e9505cc41313fad87c8c10a799f3b51018b7b2cfe4ad90a2c080d10b70d18eda6a7222a2091" ++
    "a37bc44d0c61e3752ddc59eb390355ab65e8a9fb453be4f0acec537f1ca14f0a2c080c10890818eda6a72222201cfc317855a06667c4" ++
    "5812fe36efe33af05671dfe0d9b56b02662011af2e79e30a2c080b10ac0318c4b0ee212220aeb454a4b3243b6269a2fd8841dca9a951" ++
    "c53b30f1e27da91063dae7224402c70a2c080910e40118c4b0ee212a20441340a4de6498f861b97b3f3ad9603af055e5af51a0d96fff" ++
    "2ae28e3c5c6c9a0a2c0808108d0118c4b0ee212220ae32ea4b9ab7b53571da320e2815fd8b2c278124961cca4a1849a799842424450a" ++
    "2b0807104d18c4b0ee212220e2804c9b7f045ec0b4ab20920a937b82fda8b7a9ddd12b21637335b915cfda550a2b0806102418a5f4c7" ++
    "192a20ec85f22addedfc82c771af5b4c77544b7c1d7c5bbac33f2712dfba1045ebdbd00a2b0805101118a5f4c7192a2071ade34dcc44" ++
    "7a0ba8adc603080633d15c06f3525830c86ebce35eca0a4921fc0a2b0804100c18a5f4c7192a205190bce93993e65b266a3417ed511d" ++
    "f8897a812cb4b62569e5afcfbec10b69cd0a2b0803100618a5f4c7192220b76c6884f1d412ac10bfb3987fb7d26f0330b2a85539509e" ++
    "bc5c6bdec2f95d520a2b0802100418a5f4c71922206a285b4a4f9d1c687bbafa1f3649b6a6e32b1a85dd0402421210683e846cf0020a" ++
    "2b0801100218a5f4c7192220033b3f7c6dcb258b6e55545e7a4f51539447cd595eb8a2e373ba0015502da1051a450a1c6163636f756e" ++
    "743a8a4e2eb018bdf98a8f53ec755740ffc728637a1d12201a272295e94cf1d8090bdb019dde48e9dab026ad2c3e43aaa7e61cc954a9" ++
    "245d18a5f4c7190ab6040a0a6d756c746973746f726512036163631aa204a0040a9d040a300a0364657812290a27088496a822122038" ++
    "fc49f49648fec62acc434151a51eaa378c1b20a730a749548e36f1529422500a300a03676f7612290a27088496a8221220a78ce489bd" ++
    "f08b9ee869c184876e1623dc38b3e64a5cf1a0005f97976c64deac0a380a0b61746f6d69635f7377617012290a27088496a822122054" ++
    "4c2fa38f61e10a39ec00b3e724d5834761268bb455cdbf5843bcf1531f8fbc0a300a0376616c12290a27088496a82212201f71082c9f" ++
    "6f45fb456b2c00b41e50d2f662f2dfec3cb6965f19d214bf02f3980a0f0a046d61696e12070a05088496a8220a320a057374616b6512" ++
    "290a27088496a82212200dd467343c718f240e50b4feac42970fc8c1c69a018be955f9c27913ac1f8b3c0a300a0361636312290a2708" ++
    "8496a8221220270c19ccc9c40c5176b3dfbd8af734c97a307e0dbd8df9e286dcd5d709f973ed0a330a06746f6b656e7312290a270884" ++
    "96a8221220c4f96eedf50c83964de9df013afec2e545012d92528b643a5166c828774187b60a320a05706169727312290a27088496a8" ++
    "221220351c55cfda84596ecd22ebc77013662aba97f81f19d9ef3d150213bb07c823060a360a0974696d655f6c6f636b12290a270884" ++
    "96a8221220e7adf5bd30ce022decf0e9341bf05c464ed70cdbc97423bd2bab8f3571e5179b0a330a06706172616d7312290a27088496" ++
    "a822122042a9dfc356ca435db131eb41fb1975c8482f2434537918665e530b0b4633b5f9";

/// `TestTmHeaderValidateAndMerkleProofValidate` legacy proof (`iavl:v` + `multistore`).
const legacy_proof_hex =
    "0add070a066961766c3a76121c6163636f756e743a8a4e2eb018bdf98a8f53ec755740ffc728637a1d1ab407b2070aaf070a2d081810" ++
    "cdfd2b188096a82222209f223f804e2d94ac51c4321b0687397012e6d95eb9783b03bc790da631004c7c0a2d081710adb31a18f395a8" ++
    "222a20d2a38865de82383ccce0140513b65cec1bf2ae6cd7dfeb22eb6faadb4e26b26f0a2d081510b2990b18f395a82222208a02bbd5" ++
    "a695dfc772627ac8744aa9cf30ae26575bdce8c96a9a0d0999175b430a2d081410e6ff0418f395a8222a20d39619c779be909e67f234" ++
    "99fb74eb2c19afd7f21523401d4ccf7e917db5cd600a2d081210e3fe0118f395a8222a20a10cc73843f889d9e03a463eb135e928bb98" ++
    "0e19734344cba0fbf4e8a4c5258b0a2c081010dd6518f395a8222a2007fd15843a2fd3f58d021b0e072a6c70742d7a3d993a922445e3" ++
    "491e1c14ee8e0a2c080f10cc2a18eda6a7222a20088942d7b30abd021d8e9505cc41313fad87c8c10a799f3b51018b7b2cfe4ad90a2c" ++
    "080d10b70d18eda6a7222a2091a37bc44d0c61e3752ddc59eb390355ab65e8a9fb453be4f0acec537f1ca14f0a2c080c10890818eda6" ++
    "a72222201cfc317855a06667c45812fe36efe33af05671dfe0d9b56b02662011af2e79e30a2c080b10ac0318c4b0ee212220aeb454a4" ++
    "b3243b6269a2fd8841dca9a951c53b30f1e27da91063dae7224402c70a2c080910e40118c4b0ee212a20441340a4de6498f861b97b3f" ++
    "3ad9603af055e5af51a0d96fff2ae28e3c5c6c9a0a2c0808108d0118c4b0ee212220ae32ea4b9ab7b53571da320e2815fd8b2c278124" ++
    "961cca4a1849a799842424450a2b0807104d18c4b0ee212220e2804c9b7f045ec0b4ab20920a937b82fda8b7a9ddd12b21637335b915" ++
    "cfda550a2b0806102418a5f4c7192a20ec85f22addedfc82c771af5b4c77544b7c1d7c5bbac33f2712dfba1045ebdbd00a2b08051011" ++
    "18a5f4c7192a2071ade34dcc447a0ba8adc603080633d15c06f3525830c86ebce35eca0a4921fc0a2b0804100c18a5f4c7192a205190" ++
    "bce93993e65b266a3417ed511df8897a812cb4b62569e5afcfbec10b69cd0a2b0803100618a5f4c7192220b76c6884f1d412ac10bfb3" ++
    "987fb7d26f0330b2a85539509ebc5c6bdec2f95d520a2b0802100418a5f4c71922206a285b4a4f9d1c687bbafa1f3649b6a6e32b1a85" ++
    "dd0402421210683e846cf0020a2b0801100218a5f4c7192220033b3f7c6dcb258b6e55545e7a4f51539447cd595eb8a2e373ba001550" ++
    "2da1051a450a1c6163636f756e743a8a4e2eb018bdf98a8f53ec755740ffc728637a1d12201a272295e94cf1d8090bdb019dde48e9da" ++
    "b026ad2c3e43aaa7e61cc954a9245d18a5f4c7190ab6040a0a6d756c746973746f726512036163631aa204a0040a9d040a300a036465" ++
    "7812290a27088496a822122038fc49f49648fec62acc434151a51eaa378c1b20a730a749548e36f1529422500a300a03676f7612290a" ++
    "27088496a8221220a78ce489bdf08b9ee869c184876e1623dc38b3e64a5cf1a0005f97976c64deac0a380a0b61746f6d69635f737761" ++
    "7012290a27088496a8221220544c2fa38f61e10a39ec00b3e724d5834761268bb455cdbf5843bcf1531f8fbc0a300a0376616c12290a" ++
    "27088496a82212201f71082c9f6f45fb456b2c00b41e50d2f662f2dfec3cb6965f19d214bf02f3980a0f0a046d61696e12070a050884" ++
    "96a8220a320a057374616b6512290a27088496a82212200dd467343c718f240e50b4feac42970fc8c1c69a018be955f9c27913ac1f8b" ++
    "3c0a300a0361636312290a27088496a8221220270c19ccc9c40c5176b3dfbd8af734c97a307e0dbd8df9e286dcd5d709f973ed0a330a" ++
    "06746f6b656e7312290a27088496a8221220c4f96eedf50c83964de9df013afec2e545012d92528b643a5166c828774187b60a320a05" ++
    "706169727312290a27088496a8221220351c55cfda84596ecd22ebc77013662aba97f81f19d9ef3d150213bb07c823060a360a097469" ++
    "6d655f6c6f636b12290a27088496a8221220e7adf5bd30ce022decf0e9341bf05c464ed70cdbc97423bd2bab8f3571e5179b0a330a06" ++
    "706172616d7312290a27088496a822122042a9dfc356ca435db131eb41fb1975c8482f2434537918665e530b0b4633b5f9";

const legacy_key_hex =
    "6163636f756e743a8a4e2eb018bdf98a8f53ec755740ffc728637a1d";

const legacy_value_hex =
    "4bdc4c270a750a148a4e2eb018bdf98a8f53ec755740ffc728637a1d12110a0941544348412d3733301080f69bf321120b0a03424e42" ++
    "10e8baeb8d44120f0a075050432d303041108094ebdc031a26eb5ae98721031c199c92e5b0080967da99be27cf2da53317441b4a663e" ++
    "6d9c6caf02be1fdbdc20d7962b2815";

const plato_app_hex = "ae6d1123fc362b3297bfb19c9f9fabbcbd1e2555b923dead261905b8a2ff6db6";
const legacy_app_hex = "2c69c314b4de5c8035253c8bc0771d9ca17b1b23a57c0c6d068b57579791cae2";

fn hexAlloc(gpa: std.mem.Allocator, hex: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

/// `| 32-byte length | store | key len | key | value len | value | app hash | proof |`.
fn frame(
    gpa: std.mem.Allocator,
    store: []const u8,
    key: []const u8,
    value: []const u8,
    app: []const u8,
    proof: []const u8,
) ![]u8 {
    const payload = 32 + 32 + key.len + 32 + value.len + 32 + proof.len;
    const out = try gpa.alloc(u8, 32 + payload);
    @memset(out, 0);
    std.mem.writeInt(u64, out[24..32], payload, .big);
    var at: usize = 32;
    @memcpy(out[at..][0..store.len], store);
    at += 32;
    std.mem.writeInt(u64, out[at + 24 ..][0..8], key.len, .big);
    at += 32;
    @memcpy(out[at..][0..key.len], key);
    at += key.len;
    std.mem.writeInt(u64, out[at + 24 ..][0..8], value.len, .big);
    at += 32;
    @memcpy(out[at..][0..value.len], value);
    at += value.len;
    @memcpy(out[at..][0..32], app);
    @memcpy(out[at + 32 ..], proof);
    return out;
}

fn expectValid(gpa: std.mem.Allocator, input: []const u8) !void {
    const result = try mod.iavlMerkleProofValidatePlato(gpa, input, 3000);
    try std.testing.expectEqual(@as(u64, 3000), result.gas_used);
    try std.testing.expectEqualSlices(u8, &(@as([31]u8, @splat(0)) ++ [_]u8{1}), result.output);
}

fn expectInvalid(gpa: std.mem.Allocator, input: []const u8) !void {
    try std.testing.expectError(error.InvalidInput, mod.iavlMerkleProofValidatePlato(gpa, input, 3000));
}

test "iavlMerkleProofValidatePlato: upstream ICS23 vector" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const proof = try hexAlloc(gpa, plato_proof_hex);
    const app = try hexAlloc(gpa, plato_app_hex);
    try expectValid(gpa, try frame(gpa, "ibc", "wind", "blows", app, proof));
    // Unknown trailing fields (varint field 2, empty group field 2) are skipped like gogo.
    const extra = try std.mem.concat(gpa, u8, &.{ proof, &.{ 0x10, 0x01, 0x13, 0x14 } });
    try expectValid(gpa, try frame(gpa, "ibc", "wind", "blows", app, extra));
    const input = try frame(gpa, "ibc", "wind", "blows", app, proof);
    const result = try mod.iavlMerkleProofValidatePlato(std.testing.allocator, input, 3000);
    result.deinit(std.testing.allocator);
}

test "iavlMerkleProofValidatePlato: legacy, exploit and absence inputs fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try expectInvalid(gpa, try hexAlloc(gpa, moran1_hex));
    try expectInvalid(gpa, try hexAlloc(gpa, moran2_hex));
    try expectInvalid(gpa, try hexAlloc(gpa, absence_hex));
    const key = try hexAlloc(gpa, legacy_key_hex);
    const value = try hexAlloc(gpa, legacy_value_hex);
    const app = try hexAlloc(gpa, legacy_app_hex);
    const proof = try hexAlloc(gpa, legacy_proof_hex);
    try expectInvalid(gpa, try frame(gpa, "acc", key, value, app, proof));
}

test "iavlMerkleProofValidatePlato: tampered inputs and op lists fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const proof = try hexAlloc(gpa, plato_proof_hex);
    const app = try hexAlloc(gpa, plato_app_hex);
    try expectInvalid(gpa, try frame(gpa, "ibc", "wind", "blowz", app, proof));
    try expectInvalid(gpa, try frame(gpa, "ibc", "wine", "blows", app, proof));
    try expectInvalid(gpa, try frame(gpa, "ibd", "wind", "blows", app, proof));
    try expectInvalid(gpa, try frame(gpa, "ibc", "wind", "", app, proof));
    var bad_app = app[0..32].*;
    bad_app[31] ^= 1;
    try expectInvalid(gpa, try frame(gpa, "ibc", "wind", "blows", &bad_app, proof));
    // Flip a byte of the simple op's last inner-node sibling hash.
    const bad_proof = try gpa.dupe(u8, proof);
    bad_proof[bad_proof.len - 1] ^= 0x01;
    try expectInvalid(gpa, try frame(gpa, "ibc", "wind", "blows", app, bad_proof));
    // Op lists: [iavl], [iavl, iavl, simple], [iavl, simple, simple], [simple, iavl].
    const op1 = proof[0..50];
    const op2 = proof[50..];
    try std.testing.expectEqual(@as(u8, 0x0a), op2[0]);
    const lists = [_][]const []const u8{
        &.{op1}, &.{ op1, op1, op2 }, &.{ op1, op2, op2 }, &.{ op2, op1 }, &.{ op2, op2 },
    };
    for (lists) |parts| {
        try expectInvalid(gpa, try frame(gpa, "ibc", "wind", "blows", app, try std.mem.concat(gpa, u8, parts)));
    }
}

test "iavlMerkleProofValidatePlato: every truncation of the proof fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const proof = try hexAlloc(gpa, plato_proof_hex);
    const app = try hexAlloc(gpa, plato_app_hex);
    const good = try frame(gpa, "ibc", "wind", "blows", app, proof);
    var cut: usize = 1;
    while (cut < proof.len) : (cut += 1) {
        try expectInvalid(gpa, try frame(gpa, "ibc", "wind", "blows", app, proof[0..cut]));
    }
    var len: usize = 0;
    while (len < good.len) : (len += 1) try expectInvalid(gpa, good[0..len]);
}

/// `tag || len || bytes` for a short length-delimited protobuf field.
fn field(gpa: std.mem.Allocator, tag: u8, bytes: []const u8) ![]u8 {
    const len: u8 = @intCast(bytes.len);
    return std.mem.concat(gpa, u8, &.{ &[_]u8{ tag, len }, bytes });
}

const Synthetic = struct { proof: []u8, app: [32]u8 };

/// Build `[ics23:iavl, ics23:simple]` for one key/value under one store, as a proof
/// generator would, and return the app hash it commits to.
fn syntheticProof(gpa: std.mem.Allocator, store: []const u8, key: []const u8, value: []const u8) !Synthetic {
    var value_hash: [32]u8 = undefined;
    Sha256.hash(value, &value_hash, .{});
    var h = Sha256.init(.{});
    h.update(&[_]u8{ 0x00, 0x02, 0x04, @intCast(key.len) });
    h.update(key);
    h.update(&.{0x20});
    h.update(&value_hash);
    const store_root = h.finalResult();
    var store_hash: [32]u8 = undefined;
    Sha256.hash(&store_root, &store_hash, .{});
    h = Sha256.init(.{});
    h.update(&[_]u8{ 0x00, @intCast(store.len) });
    h.update(store);
    h.update(&.{0x20});
    h.update(&store_hash);
    const leaf_iavl = [_]u8{ 0x1a, 0x0b, 0x08, 0x01, 0x18, 0x01, 0x20, 0x01, 0x2a, 0x03, 0x00, 0x02, 0x04 };
    const leaf_tm = [_]u8{ 0x1a, 0x09, 0x08, 0x01, 0x18, 0x01, 0x20, 0x01, 0x2a, 0x01, 0x00 };
    const exist1 = try std.mem.concat(gpa, u8, &.{
        try field(gpa, 0x0a, key),
        try field(gpa, 0x12, value),
        &leaf_iavl,
    });
    const exist2 = try std.mem.concat(gpa, u8, &.{
        try field(gpa, 0x0a, store),
        try field(gpa, 0x12, &store_root),
        &leaf_tm,
    });
    const op1 = try std.mem.concat(gpa, u8, &.{
        try field(gpa, 0x0a, "ics23:iavl"),
        try field(gpa, 0x12, key),
        try field(gpa, 0x1a, try field(gpa, 0x0a, exist1)),
    });
    const op2 = try std.mem.concat(gpa, u8, &.{
        try field(gpa, 0x0a, "ics23:simple"),
        try field(gpa, 0x12, store),
        try field(gpa, 0x1a, try field(gpa, 0x0a, exist2)),
    });
    const proof = try std.mem.concat(gpa, u8, &.{ try field(gpa, 0x0a, op1), try field(gpa, 0x0a, op2) });
    return .{ .proof = proof, .app = h.finalResult() };
}

test "iavlMerkleProofValidatePlato: keyVerifier rejects x: keys and store names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const ok = try syntheticProof(gpa, "ibc", "k:x", "v");
    try expectValid(gpa, try frame(gpa, "ibc", "k:x", "v", &ok.app, ok.proof));
    const bad_key = try syntheticProof(gpa, "ibc", "x:k", "v");
    try expectInvalid(gpa, try frame(gpa, "ibc", "x:k", "v", &bad_key.app, bad_key.proof));
    const bad_store = try syntheticProof(gpa, "x:s", "key", "v");
    try expectInvalid(gpa, try frame(gpa, "x:s", "key", "v", &bad_store.app, bad_store.proof));
    const fine_store = try syntheticProof(gpa, "s:x", "key", "v");
    try expectValid(gpa, try frame(gpa, "s:x", "key", "v", &fine_store.app, fine_store.proof));
}
