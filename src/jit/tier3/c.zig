//! The subset of the LLVM 23 C API (`llvm-c/*.h`) the Tier 3 backend calls.
//!
//! Declared by hand so that the backend needs no C translation step and no
//! LLVM header at build time: only the libraries named by `-Dllvm-prefix`.
//! Nothing here is referenced unless the build sets `-Dllvm-jit=true`.

pub const Bool = c_int;

pub const ContextRef = *opaque {};
pub const ModuleRef = *opaque {};
pub const TypeRef = *opaque {};
pub const ValueRef = *opaque {};
pub const BasicBlockRef = *opaque {};
pub const BuilderRef = *opaque {};
pub const MetadataRef = *opaque {};
pub const AttributeRef = *opaque {};
pub const ErrorRef = *opaque {};
pub const MemoryBufferRef = *opaque {};
pub const TargetRef = *opaque {};
pub const TargetMachineRef = *opaque {};
pub const TargetDataRef = *opaque {};
pub const PassBuilderOptionsRef = *opaque {};

pub const OrcLLJITBuilderRef = *opaque {};
pub const OrcLLJITRef = *opaque {};
pub const OrcJITDylibRef = *opaque {};
pub const OrcResourceTrackerRef = *opaque {};
pub const OrcThreadSafeContextRef = *opaque {};
pub const OrcThreadSafeModuleRef = *opaque {};
pub const OrcJITTargetMachineBuilderRef = *opaque {};
pub const OrcObjectTransformLayerRef = *opaque {};
pub const OrcSymbolStringPoolEntryRef = *opaque {};
pub const OrcMaterializationUnitRef = *opaque {};
pub const OrcExecutionSessionRef = *opaque {};
pub const OrcExecutorAddress = u64;

pub const IntPredicate = enum(c_int) {
    eq = 32,
    ne = 33,
    ugt = 34,
    uge = 35,
    ult = 36,
    ule = 37,
    sgt = 38,
    sge = 39,
    slt = 40,
    sle = 41,
};

pub const Linkage = enum(c_int) { external = 0, internal = 8, private = 9 };
pub const CallConv = enum(c_uint) { c = 0, fast = 8, preserve_most = 14, preserve_all = 15 };
pub const UnnamedAddr = enum(c_int) { none = 0, local = 1, global = 2 };
pub const VerifierFailureAction = enum(c_int) { abort_process = 0, print_message = 1, return_status = 2 };
pub const CodeGenOptLevel = enum(c_int) { none = 0, less = 1, default = 2, aggressive = 3 };
pub const RelocMode = enum(c_int) { default = 0, static = 1, pic = 2 };
pub const CodeModel = enum(c_int) {
    default = 0,
    jit_default = 1,
    tiny = 2,
    small = 3,
    kernel = 4,
    medium = 5,
    large = 6,
};

pub const attribute_function_index: c_uint = ~@as(c_uint, 0);
pub const attribute_return_index: c_uint = 0;

pub const JITSymbolFlags = extern struct { generic_flags: u8, target_flags: u8 };
pub const JITEvaluatedSymbol = extern struct { address: OrcExecutorAddress, flags: JITSymbolFlags };
pub const OrcCSymbolMapPair = extern struct { name: OrcSymbolStringPoolEntryRef, sym: JITEvaluatedSymbol };
pub const jit_symbol_generic_flags_exported: u8 = 1 << 0;
pub const jit_symbol_generic_flags_callable: u8 = 1 << 2;

pub const OrcObjectTransformFn = *const fn (ctx: ?*anyopaque, obj_in_out: *MemoryBufferRef) callconv(.c) ?ErrorRef;
pub const OrcErrorReporterFn = *const fn (ctx: ?*anyopaque, err: ErrorRef) callconv(.c) void;

// Core: contexts, modules, types.
pub extern fn LLVMContextCreate() ContextRef;
pub extern fn LLVMContextDispose(ctx: ContextRef) void;
pub extern fn LLVMModuleCreateWithNameInContext(name: [*:0]const u8, ctx: ContextRef) ModuleRef;
pub extern fn LLVMDisposeModule(module: ModuleRef) void;
pub extern fn LLVMSetTarget(module: ModuleRef, triple: [*:0]const u8) void;
pub extern fn LLVMSetModuleDataLayout(module: ModuleRef, layout: TargetDataRef) void;
pub extern fn LLVMPrintModuleToString(module: ModuleRef) [*:0]u8;
pub extern fn LLVMPrintModuleToFile(module: ModuleRef, filename: [*:0]const u8, error_message: *?[*:0]u8) Bool;
pub extern fn LLVMDisposeMessage(message: [*:0]u8) void;

pub extern fn LLVMIntTypeInContext(ctx: ContextRef, bits: c_uint) TypeRef;
pub extern fn LLVMPointerTypeInContext(ctx: ContextRef, address_space: c_uint) TypeRef;
pub extern fn LLVMVoidTypeInContext(ctx: ContextRef) TypeRef;
pub extern fn LLVMFunctionType(ret: TypeRef, params: ?[*]const TypeRef, count: c_uint, is_var_arg: Bool) TypeRef;
pub extern fn LLVMArrayType2(element: TypeRef, count: u64) TypeRef;

// Core: constants and globals.
pub extern fn LLVMConstInt(ty: TypeRef, value: c_ulonglong, sign_extend: Bool) ValueRef;
pub extern fn LLVMConstIntOfArbitraryPrecision(ty: TypeRef, num_words: c_uint, words: [*]const u64) ValueRef;
pub extern fn LLVMConstNull(ty: TypeRef) ValueRef;
pub extern fn LLVMConstAllOnes(ty: TypeRef) ValueRef;
pub extern fn LLVMConstDataArray(element: TypeRef, data: [*]const u8, size_in_bytes: usize) ValueRef;
pub extern fn LLVMIsAConstantInt(value: ValueRef) ?ValueRef;
pub extern fn LLVMConstIntGetZExtValue(value: ValueRef) c_ulonglong;
pub extern fn LLVMAddGlobal(module: ModuleRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMSetInitializer(global: ValueRef, constant: ValueRef) void;
pub extern fn LLVMSetGlobalConstant(global: ValueRef, is_constant: Bool) void;
pub extern fn LLVMSetLinkage(global: ValueRef, linkage: Linkage) void;
pub extern fn LLVMSetUnnamedAddress(global: ValueRef, unnamed: UnnamedAddr) void;
pub extern fn LLVMSetAlignment(value: ValueRef, bytes: c_uint) void;

// Core: functions, blocks, attributes, metadata.
pub extern fn LLVMAddFunction(module: ModuleRef, name: [*:0]const u8, ty: TypeRef) ValueRef;
pub extern fn LLVMSetFunctionCallConv(function: ValueRef, cc: CallConv) void;
pub extern fn LLVMSetInstructionCallConv(instr: ValueRef, cc: CallConv) void;
pub extern fn LLVMGetParam(function: ValueRef, index: c_uint) ValueRef;
pub extern fn LLVMAppendBasicBlockInContext(ctx: ContextRef, function: ValueRef, name: [*:0]const u8) BasicBlockRef;
pub extern fn LLVMGetLastBasicBlock(function: ValueRef) BasicBlockRef;
pub extern fn LLVMMoveBasicBlockAfter(block: BasicBlockRef, move_pos: BasicBlockRef) void;
pub extern fn LLVMGetEnumAttributeKindForName(name: [*]const u8, len: usize) c_uint;
pub extern fn LLVMCreateEnumAttribute(ctx: ContextRef, kind: c_uint, value: u64) AttributeRef;
pub extern fn LLVMCreateStringAttribute(
    ctx: ContextRef,
    key: [*]const u8,
    key_len: c_uint,
    value: [*]const u8,
    value_len: c_uint,
) AttributeRef;
pub extern fn LLVMAddAttributeAtIndex(function: ValueRef, index: c_uint, attribute: AttributeRef) void;
pub extern fn LLVMAddCallSiteAttribute(call: ValueRef, index: c_uint, attribute: AttributeRef) void;
pub extern fn LLVMGetMDKindIDInContext(ctx: ContextRef, name: [*]const u8, len: c_uint) c_uint;
pub extern fn LLVMMDStringInContext2(ctx: ContextRef, str: [*]const u8, len: usize) MetadataRef;
pub extern fn LLVMMDNodeInContext2(ctx: ContextRef, mds: ?[*]const MetadataRef, count: usize) MetadataRef;
pub extern fn LLVMValueAsMetadata(value: ValueRef) MetadataRef;
pub extern fn LLVMMetadataAsValue(ctx: ContextRef, md: MetadataRef) ValueRef;
pub extern fn LLVMSetMetadata(value: ValueRef, kind: c_uint, node: ValueRef) void;
pub extern fn LLVMLookupIntrinsicID(name: [*]const u8, len: usize) c_uint;
pub extern fn LLVMGetIntrinsicDeclaration(
    module: ModuleRef,
    id: c_uint,
    overload_types: ?[*]const TypeRef,
    count: usize,
) ValueRef;

// Core: instruction builder.
pub extern fn LLVMCreateBuilderInContext(ctx: ContextRef) BuilderRef;
pub extern fn LLVMDisposeBuilder(builder: BuilderRef) void;
pub extern fn LLVMPositionBuilderAtEnd(builder: BuilderRef, block: BasicBlockRef) void;
pub extern fn LLVMGetInsertBlock(builder: BuilderRef) BasicBlockRef;
pub extern fn LLVMBuildAdd(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildSub(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildMul(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildUDiv(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildURem(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildSDiv(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildSRem(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildAnd(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildOr(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildXor(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildShl(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildLShr(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildAShr(b: BuilderRef, lhs: ValueRef, rhs: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildNot(b: BuilderRef, value: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildICmp(
    b: BuilderRef,
    op: IntPredicate,
    lhs: ValueRef,
    rhs: ValueRef,
    name: [*:0]const u8,
) ValueRef;
pub extern fn LLVMBuildSelect(
    b: BuilderRef,
    cond: ValueRef,
    then: ValueRef,
    otherwise: ValueRef,
    name: [*:0]const u8,
) ValueRef;
pub extern fn LLVMBuildZExt(b: BuilderRef, value: ValueRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildSExt(b: BuilderRef, value: ValueRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildTrunc(b: BuilderRef, value: ValueRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildPtrToInt(b: BuilderRef, value: ValueRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildLoad2(b: BuilderRef, ty: TypeRef, ptr: ValueRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildStore(b: BuilderRef, value: ValueRef, ptr: ValueRef) ValueRef;
pub extern fn LLVMBuildAlloca(b: BuilderRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMBuildGEP2(
    b: BuilderRef,
    ty: TypeRef,
    ptr: ValueRef,
    indices: [*]const ValueRef,
    count: c_uint,
    name: [*:0]const u8,
) ValueRef;
pub extern fn LLVMBuildInBoundsGEP2(
    b: BuilderRef,
    ty: TypeRef,
    ptr: ValueRef,
    indices: [*]const ValueRef,
    count: c_uint,
    name: [*:0]const u8,
) ValueRef;
pub extern fn LLVMBuildBr(b: BuilderRef, dest: BasicBlockRef) ValueRef;
pub extern fn LLVMBuildCondBr(b: BuilderRef, cond: ValueRef, then: BasicBlockRef, otherwise: BasicBlockRef) ValueRef;
pub extern fn LLVMBuildSwitch(b: BuilderRef, value: ValueRef, otherwise: BasicBlockRef, num_cases: c_uint) ValueRef;
pub extern fn LLVMAddCase(switch_inst: ValueRef, on: ValueRef, dest: BasicBlockRef) void;
pub extern fn LLVMBuildRet(b: BuilderRef, value: ValueRef) ValueRef;
pub extern fn LLVMBuildRetVoid(b: BuilderRef) ValueRef;
pub extern fn LLVMBuildUnreachable(b: BuilderRef) ValueRef;
pub extern fn LLVMBuildCall2(
    b: BuilderRef,
    fn_ty: TypeRef,
    callee: ValueRef,
    args: ?[*]const ValueRef,
    count: c_uint,
    name: [*:0]const u8,
) ValueRef;
pub extern fn LLVMBuildPhi(b: BuilderRef, ty: TypeRef, name: [*:0]const u8) ValueRef;
pub extern fn LLVMAddIncoming(
    phi: ValueRef,
    values: [*]const ValueRef,
    blocks: [*]const BasicBlockRef,
    count: c_uint,
) void;

// Analysis, errors, support.
pub extern fn LLVMVerifyModule(module: ModuleRef, action: VerifierFailureAction, out_message: *?[*:0]u8) Bool;
pub extern fn LLVMGetErrorMessage(err: ErrorRef) [*:0]u8;
pub extern fn LLVMDisposeErrorMessage(message: [*:0]u8) void;
pub extern fn LLVMParseCommandLineOptions(argc: c_int, argv: [*]const [*:0]const u8, overview: ?[*:0]const u8) void;
pub extern fn LLVMGetBufferSize(buffer: MemoryBufferRef) usize;
pub extern fn LLVMShutdown() void;

// Targets. `LLVMInitializeNativeTarget` is a header-only inline function, so
// the per-architecture initializers are declared instead.
pub extern fn LLVMInitializeX86TargetInfo() void;
pub extern fn LLVMInitializeX86Target() void;
pub extern fn LLVMInitializeX86TargetMC() void;
pub extern fn LLVMInitializeX86AsmPrinter() void;
pub extern fn LLVMInitializeAArch64TargetInfo() void;
pub extern fn LLVMInitializeAArch64Target() void;
pub extern fn LLVMInitializeAArch64TargetMC() void;
pub extern fn LLVMInitializeAArch64AsmPrinter() void;

pub extern fn LLVMGetDefaultTargetTriple() [*:0]u8;
pub extern fn LLVMGetHostCPUName() [*:0]u8;
pub extern fn LLVMGetHostCPUFeatures() [*:0]u8;
pub extern fn LLVMGetTargetFromTriple(triple: [*:0]const u8, target: *?TargetRef, error_message: *?[*:0]u8) Bool;
pub extern fn LLVMCreateTargetMachine(
    target: TargetRef,
    triple: [*:0]const u8,
    cpu: [*:0]const u8,
    features: [*:0]const u8,
    level: CodeGenOptLevel,
    reloc: RelocMode,
    code_model: CodeModel,
) ?TargetMachineRef;
pub extern fn LLVMDisposeTargetMachine(machine: TargetMachineRef) void;
pub extern fn LLVMCreateTargetDataLayout(machine: TargetMachineRef) TargetDataRef;
pub extern fn LLVMDisposeTargetData(layout: TargetDataRef) void;

// New pass manager.
pub extern fn LLVMCreatePassBuilderOptions() PassBuilderOptionsRef;
pub extern fn LLVMDisposePassBuilderOptions(options: PassBuilderOptionsRef) void;
pub extern fn LLVMRunPasses(
    module: ModuleRef,
    passes: [*:0]const u8,
    machine: TargetMachineRef,
    options: PassBuilderOptionsRef,
) ?ErrorRef;

// ORC LLJIT.
pub extern fn LLVMOrcCreateLLJITBuilder() OrcLLJITBuilderRef;
pub extern fn LLVMOrcLLJITBuilderSetJITTargetMachineBuilder(
    builder: OrcLLJITBuilderRef,
    jtmb: OrcJITTargetMachineBuilderRef,
) void;
pub extern fn LLVMOrcJITTargetMachineBuilderCreateFromTargetMachine(
    machine: TargetMachineRef,
) OrcJITTargetMachineBuilderRef;
pub extern fn LLVMOrcCreateLLJIT(result: *?OrcLLJITRef, builder: OrcLLJITBuilderRef) ?ErrorRef;
pub extern fn LLVMOrcDisposeLLJIT(jit: OrcLLJITRef) ?ErrorRef;
pub extern fn LLVMOrcLLJITGetMainJITDylib(jit: OrcLLJITRef) OrcJITDylibRef;
pub extern fn LLVMOrcLLJITGetExecutionSession(jit: OrcLLJITRef) OrcExecutionSessionRef;
pub extern fn LLVMOrcExecutionSessionSetErrorReporter(
    session: OrcExecutionSessionRef,
    reporter: OrcErrorReporterFn,
    ctx: ?*anyopaque,
) void;
pub extern fn LLVMOrcLLJITMangleAndIntern(jit: OrcLLJITRef, unmangled_name: [*:0]const u8) OrcSymbolStringPoolEntryRef;
pub extern fn LLVMOrcAbsoluteSymbols(symbols: [*]const OrcCSymbolMapPair, count: usize) OrcMaterializationUnitRef;
pub extern fn LLVMOrcJITDylibDefine(dylib: OrcJITDylibRef, unit: OrcMaterializationUnitRef) ?ErrorRef;
pub extern fn LLVMOrcJITDylibCreateResourceTracker(dylib: OrcJITDylibRef) OrcResourceTrackerRef;
pub extern fn LLVMOrcResourceTrackerRemove(tracker: OrcResourceTrackerRef) ?ErrorRef;
pub extern fn LLVMOrcReleaseResourceTracker(tracker: OrcResourceTrackerRef) void;
pub extern fn LLVMOrcCreateNewThreadSafeContextFromLLVMContext(ctx: ContextRef) OrcThreadSafeContextRef;
pub extern fn LLVMOrcDisposeThreadSafeContext(ctx: OrcThreadSafeContextRef) void;
pub extern fn LLVMOrcCreateNewThreadSafeModule(module: ModuleRef, ctx: OrcThreadSafeContextRef) OrcThreadSafeModuleRef;
pub extern fn LLVMOrcDisposeThreadSafeModule(module: OrcThreadSafeModuleRef) void;
pub extern fn LLVMOrcLLJITAddLLVMIRModuleWithRT(
    jit: OrcLLJITRef,
    tracker: OrcResourceTrackerRef,
    module: OrcThreadSafeModuleRef,
) ?ErrorRef;
pub extern fn LLVMOrcLLJITLookup(jit: OrcLLJITRef, result: *OrcExecutorAddress, name: [*:0]const u8) ?ErrorRef;
pub extern fn LLVMOrcLLJITGetObjTransformLayer(jit: OrcLLJITRef) OrcObjectTransformLayerRef;
pub extern fn LLVMOrcObjectTransformLayerSetTransform(
    layer: OrcObjectTransformLayerRef,
    transform: OrcObjectTransformFn,
    ctx: ?*anyopaque,
) void;
