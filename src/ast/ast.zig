const std = @import("std");

pub const TypeExpr = union(enum) {
    name: []const u8,
    /// Applied generics: `Box<i64>` / `id` type args live on Call separately.
    named_app: NamedApp,
    pointer: *TypeExpr,
    pointer_const: *TypeExpr,
    optional: *TypeExpr,
    /// Fixed array `[N]T` (elements stored as 8-byte slots for now).
    array: ArrayType,
    /// View `[]T` / `[]const T` → `{ ptr, len }` (bytes-first; not jogc slice).
    slice_view: SliceView,
    /// Product type `(T, U, …)` — lowered as synthetic `__TupN` struct.
    tuple: []*TypeExpr,
    iface_fn: *IfaceFnType,
    bad,
};

pub const SliceView = struct {
    elem: *TypeExpr,
    is_const: bool,
};

pub const NamedApp = struct {
    name: []const u8,
    args: []*TypeExpr,
};

pub const ArrayType = struct {
    len: u64,
    elem: *TypeExpr,
};

pub const IfaceFnType = struct {
    params: []Param,
    ret: ?*TypeExpr,
};

pub const Param = struct {
    name: []const u8,
    ty: *TypeExpr,
    /// True for `...T: name` — local type is `[]T` (Grammar pack).
    is_pack: bool = false,
    /// Optional default: `name: T = expr` (Grammar param). Evaluated at the call site.
    default: ?*Expr = null,
};

/// `@name` / `@name(args)` on a declaration (built-in or user `@Annotation`).
pub const Attr = struct {
    name: []const u8,
    args: []*Expr = &.{},
    arg_names: []const ?[]const u8 = &.{},
    line: u32 = 1,
    col: u32 = 1,
};

/// One piece of a `quote { … }` body: raw source text or a `${expr}` splice.
pub const QuotePart = union(enum) {
    text: []const u8,
    splice: *Expr,
};

pub const Quote = struct {
    parts: []QuotePart,
};

pub const ContextParam = struct {
    name: ?[]const u8,
    ty: *TypeExpr,
};

pub const Decl = union(enum) {
    type_alias: TypeAlias,
    struct_decl: StructDecl,
    enum_decl: EnumDecl,
    interface_fn: InterfaceFn,
    interface_struct: InterfaceStruct,
    fn_decl: FnDecl,
    method: MethodDecl,
    extern_block: ExternBlock,
    expect_fn: ExternFn,
    actual_fn: FnDecl,
    import_decl: ImportDecl,
    require_decl: RequireDecl,
    /// Package-level `val` / `var` (compile-time const or mutable global).
    global_decl: GlobalDecl,
};

pub const GlobalDecl = struct {
    mutable: bool,
    name: []const u8,
    ty: ?*TypeExpr,
    init: ?*Expr,
    /// `@threadLocal var` — one storage slot per OS worker (M:N), not per coroutine.
    thread_local: bool = false,
    line: u32 = 1,
    col: u32 = 1,
    attrs: []Attr = &.{},
};

pub const ImportDecl = struct {
    path: []const u8,
    alias: ?[]const u8 = null,
};

pub const RequireDecl = struct {
    /// Module name as in `require foo` / `require "path"`.
    name: []const u8,
};

pub const EnumDecl = struct {
    name: []const u8,
    variants: []EnumVariant,
    line: u32 = 1,
    col: u32 = 1,
    /// User / retained annotations on this enum.
    attrs: []Attr = &.{},
};

pub const EnumVariant = struct {
    name: []const u8,
    value: ?i64 = null,
    /// Payload fields (`Circle(r: f64)`). Empty for tag-only variants.
    /// Grammar: a variant has either a payload or an explicit tag value, never both.
    fields: []Field = &.{},
};

pub const ExternBlock = struct {
    /// C ABI SysV (linux x64) for now.
    fns: []ExternFn,
    /// From `@link("name")` — host `-lname` at link time.
    link_lib: ?[]const u8 = null,
};

pub const ExternFn = struct {
    name: []const u8,
    params: []Param,
    ret: ?*TypeExpr,
    /// `with (…)` contexts — only on `expect fn` (extern blocks leave this empty).
    contexts: []ContextParam = &.{},
};

pub const TypeAlias = struct {
    name: []const u8,
    ty: *TypeExpr,
};

pub const Field = struct {
    name: []const u8,
    ty: *TypeExpr,
    /// `private name: T` — readable/writable only as `self.name` in methods.
    is_private: bool = false,
    /// Bare type name in a struct body (`Entity`) — stored under that type's
    /// name; fields/methods are promoted onto the outer type.
    is_embedded: bool = false,
};

pub const StructDecl = struct {
    name: []const u8,
    line: u32 = 1,
    col: u32 = 1,
    /// Generic params e.g. `struct Box<T>`.
    type_params: [][]const u8 = &.{},
    fields: []Field,
    /// `@packed` — request dense layout (byte-packed when fields are byte-sized).
    packed_attr: bool = false,
    /// `object Name { … }` — struct body + one static singleton (JOG-96).
    is_object: bool = false,
    /// User annotations on this struct (not including `@packed` / `@opaque`).
    attrs: []Attr = &.{},
};

pub const InterfaceFn = struct {
    name: []const u8,
    params: []Param,
    ret: ?*TypeExpr,
};

pub const InterfaceStruct = struct {
    name: []const u8,
    methods: []MethodSig,
};

pub const MethodSig = struct {
    pointer_recv: bool,
    name: []const u8,
    params: []Param,
    contexts: []ContextParam,
    ret: ?*TypeExpr,
};

pub const FnDecl = struct {
    name: []const u8,
    /// Generic params e.g. `fn id<T>(…)`.
    type_params: [][]const u8 = &.{},
    /// Optional constraints parallel to type_params (`T: Iface`).
    type_constraints: []?[]const u8 = &.{},
    params: []Param,
    contexts: []ContextParam,
    ret: ?*TypeExpr,
    body: ?*Block,
    /// C-callable export (SysV). Jog callers still use the Jog path; export adds .globl for C.
    exported: bool = false,
    /// `@test` — test entry; not linked as main.
    is_test: bool = false,
    /// `@fuzz` — fuzz target; corpus under `testdata/fuzz/<name>/`.
    is_fuzz: bool = false,
    /// `private` — file-local (enforced when multi-file).
    is_private: bool = false,
    /// Name token location (for `jog symbols` / LSP).
    line: u32 = 1,
    col: u32 = 1,
    /// `@Annotation` — this function defines a user annotation (JOG-228).
    is_annotation: bool = false,
    /// `@Annotation(repeatable: true)` — may appear more than once on one decl.
    annotation_repeatable: bool = false,
    /// User annotations applied to this function (e.g. `@Route("/x")`).
    attrs: []Attr = &.{},
};

pub const MethodDecl = struct {
    pointer_recv: bool,
    type_name: []const u8,
    /// From receiver `List<T>` / method-level generics (Grammar receiver typeParams).
    type_params: [][]const u8 = &.{},
    name: []const u8,
    params: []Param,
    contexts: []ContextParam,
    ret: ?*TypeExpr,
    body: ?*Block,
};

pub const Block = struct {
    stmts: []Stmt,
};

pub const Stmt = union(enum) {
    var_decl: VarDecl,
    destructure: Destructure,
    assign: Assign,
    expr: *Expr,
    return_stmt: ?*Expr,
    if_stmt: IfStmt,
    while_stmt: WhileStmt,
    for_in_stmt: ForInStmt,
    break_stmt,
    continue_stmt,
    with_stmt: WithStmt,
    defer_stmt: DeferStmt,
    errdefer_stmt: DeferStmt,
};

pub const DeferStmt = union(enum) {
    expr: *Expr,
    block: *Block,
};

pub const WhileStmt = struct {
    cond: *Expr,
    body: *Block,
};

/// `for x in iter { }` — iter is range `a..b` or array.
pub const ForInStmt = struct {
    name: []const u8,
    iter: *Expr,
    body: *Block,
};

pub const VarDecl = struct {
    mutable: bool,
    name: []const u8,
    ty: ?*TypeExpr,
    init: ?*Expr,
    line: u32 = 1,
    col: u32 = 1,
};

/// `val (a, b) = expr` — bind tuple fields by index.
pub const Destructure = struct {
    mutable: bool,
    names: [][]const u8,
    init: *Expr,
};

pub const Assign = struct {
    /// Simple `name = value`, field store (`base.name = value`), index store
    /// (`base[i] = value`), or deref store (`*p = value`).
    name: []const u8,
    value: *Expr,
    field: ?FieldAssign = null,
    index: ?IndexAssign = null,
    /// `*ptr = value` — pointer expression being stored through.
    deref: ?*Expr = null,
    /// Compound `+=` etc.; null means plain `=`.
    compound: ?BinaryOp = null,
};

pub const FieldAssign = struct {
    base: *Expr,
    name: []const u8,
};

pub const IndexAssign = struct {
    base: *Expr,
    index: *Expr,
};

pub const IfStmt = struct {
    cond: *Expr,
    then_block: *Block,
    else_block: ?*Block,
};

pub const WithStmt = struct {
    contexts: []ContextParam,
    values: []*Expr,
    body: *Block,
};

pub const Expr = union(enum) {
    ident: []const u8,
    /// Decimal/hex integer literal. Wider than i64 so values like
    /// `9223372036854775808` (u64 2^63) parse; lowering truncates to
    /// 64-bit bits for `iconst`.
    int: i128,
    float: f64,
    string: []const u8,
    /// `c"…"` — string bytes with trailing NUL for FFI.
    cstring: []const u8,
    null_lit,
    binary: Binary,
    unary: Unary,
    call: Call,
    field: FieldAccess,
    index: IndexAccess,
    /// `a[..]`, `a[i..]`, `a[..j]`, `a[i..j]` — view over array/slice (Grammar postfixOp).
    slice: SliceAccess,
    cast: Cast,
    /// `e as? T` — optional cast (null on failure).
    try_cast: Cast,
    /// `e is T` — type test → bool.
    is_type: IsType,
    optional_call: OptionalCall,
    struct_lit: StructLit,
    /// `Shape.Circle(r: 2.0)` or `.Empty` (type_name filled when the expected type is known).
    enum_lit: EnumLit,
    panic_call: PanicCall,
    when_expr: WhenExpr,
    /// `if cond { … } else { … }` used as a value (Grammar ifExpr).
    /// Branch value is the last expression statement in each block.
    if_expr: IfStmt,
    /// `(a, b, …)` product value.
    tuple: []*Expr,
    /// `a..b` half-open range (start inclusive, end exclusive).
    range: Range,
    /// `[a, b, c]` array literal (fixed len).
    array_lit: ArrayLit,
    /// `"a ${x} b"` interpolation pieces (string/expr alternating).
    interp: Interp,
    /// Postfix `e!!` — force-unwrap optional (Grammar postfixOp).
    force_unwrap: *Expr,
    /// `go { … }` / `go with (…) { … }` — block launch (JOG-222). `go(fn, arg)` stays a normal call.
    go_block: GoBlock,
    /// `go f(x)` / `go expr` — launch evaluating expr in the child (JOG-242).
    go_expr: *Expr,
    /// `scope { … }` / trailing-lambda `scope() { … }` — structured-concurrency block (JOG-222 / JOG-244).
    scope_block: ScopeBlock,
    /// `select { … }` — register cases and wait (JOG-242). Cases are `recv`/`send`/`timeout`/`default` calls.
    select_block: SelectBlock,
    /// Type used as a value prefix: `Chan<i64>.init(…)`.
    type_value: NamedApp,
    /// `(params) [: Ret] -> body` anonymous function (Grammar lambda).
    lambda: Lambda,
    /// `quote { … }` — compile-time code value (`meta.Code`) with `${…}` splices (JOG-228).
    quote: Quote,
};

/// `go with (e1, …)? { stmts }` — body runs on a new stack; captures outer locals by address.
pub const GoBlock = struct {
    with_args: []*Expr = &.{},
    body: *Block,
};

/// `scope { stmts }` / `scope() { stmts }` — enter a child Scope, run body, join children, leave.
pub const ScopeBlock = struct {
    body: *Block,
};

/// `select { stmts }` — body holds case calls with trailing lambdas (JOG-242).
pub const SelectBlock = struct {
    body: *Block,
};

pub const Range = struct {
    start: *Expr,
    end: *Expr,
};

pub const ArrayLit = struct {
    elems: []*Expr,
};

pub const Interp = struct {
    /// Alternating string literal chunks and expression values.
    parts: []InterpPart,
};

pub const InterpPart = union(enum) {
    text: []const u8,
    expr: *Expr,
};

pub const IsType = struct {
    expr: *Expr,
    ty: *TypeExpr,
};

pub const WhenExpr = struct {
    scrutinee: *Expr,
    arms: []WhenArm,
    else_body: ?*Expr,
    /// JOG-002.73: true when parsed as a bare expression statement (value
    /// discarded). checkBlockValue clears it when the block's value is used.
    stmt_pos: bool = false,
};

pub const WhenArm = struct {
    pattern: []const u8,
    /// Positional payload binds: `Circle(r)` → `["r"]`. `_` is kept as `"_"`.
    bindings: [][]const u8 = &.{},
    body: *Expr,
};

/// Enum variant construction: `Shape.Circle(r: 2.0)` or `.Empty`.
pub const EnumLit = struct {
    /// Enum type name; null for `.Variant` until check fills it from context.
    type_name: ?[]const u8 = null,
    variant: []const u8,
    fields: []StructLitField = &.{},
};

pub const IndexAccess = struct {
    base: *Expr,
    index: *Expr,
};

/// Half-open slice of `base`. Missing `start` means 0; missing `end` means length of base.
pub const SliceAccess = struct {
    base: *Expr,
    start: ?*Expr = null,
    end: ?*Expr = null,
};

pub const PanicCall = struct {
    message: *Expr,
};

pub const Binary = struct {
    op: BinaryOp,
    left: *Expr,
    right: *Expr,
};

pub const BinaryOp = enum {
    eq,
    neq,
    add,
    sub,
    mul,
    div,
    rem,
    lt,
    gt,
    lte,
    gte,
    and_op,
    or_op,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    coalesce, // ?:
};

pub const Unary = struct {
    op: UnaryOp,
    expr: *Expr,
};

pub const UnaryOp = enum { neg, not, bit_not, addr, deref };

pub const Call = struct {
    callee: *Expr,
    args: []*Expr,
    /// Parallel to `args`: set when the corresponding arg used `name: expr`.
    /// Empty means every argument is positional. When non-empty, `len == args.len`.
    arg_names: []const ?[]const u8 = &.{},
    /// Call-site contexts: `f(args) with (e1, e2)`.
    with_args: []*Expr = &.{},
    /// Explicit generic args: `id<i64>(x)`.
    type_args: []*TypeExpr = &.{},
};

/// Anonymous function: `(x: i64) -> { x * 2 }` / `() -> 1` / trailing `{ i -> … }`.
pub const Lambda = struct {
    params: []Param,
    ret: ?*TypeExpr = null,
    /// Expression body (`-> expr`) when set; otherwise `block` is the body.
    expr_body: ?*Expr = null,
    block: ?*Block = null,
    /// Trailing `{ body }` with one implied parameter named `it`.
    implicit_it: bool = false,
};

pub const FieldAccess = struct {
    base: *Expr,
    name: []const u8,
};

pub const Cast = struct {
    expr: *Expr,
    ty: *TypeExpr,
};

pub const OptionalCall = struct {
    base: *Expr,
    name: []const u8,
    args: []*Expr,
};

pub const StructLit = struct {
    type_name: []const u8,
    /// `Box<i64>(…)` concrete args; empty for non-generic.
    type_args: []*TypeExpr = &.{},
    fields: []StructLitField,
};

pub const StructLitField = struct {
    name: []const u8,
    value: *Expr,
};

/// 1-based source location (LSP / `--diag=json` contract).
pub const Span = struct {
    line: u32 = 1,
    col: u32 = 1,
};

pub const File = struct {
    decls: []Decl,
    arena: std.heap.ArenaAllocator,
    /// Expression node → span. Key is `@intFromPtr(*Expr)`. Arena-backed.
    expr_spans: std.AutoHashMapUnmanaged(usize, Span) = .{},

    pub fn deinit(self: *File) void {
        self.arena.deinit();
    }

    pub fn spanOf(self: *const File, e: *const Expr) Span {
        return self.expr_spans.get(@intFromPtr(e)) orelse .{};
    }
};
