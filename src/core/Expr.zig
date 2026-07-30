//! A small, read-only expression evaluator over the debuggee's memory.
//!
//! Before this, `print` was a name lookup: you could see `nested`, but not
//! `nested.point.x`, `array[2]`, `slice.len` or `maybe.?`. Every one of those is
//! something you reach for within a minute of using a debugger.
//!
//! DELIBERATELY READ-ONLY. No calling functions in the debuggee, no assignment.
//! Both are legitimate features and both can change the program's behaviour
//! while you are trying to understand it — a debugger that alters what it
//! observes is worse than one that observes less.
//!
//! Knows nothing about the OS, the symbol format or the debugger: memory comes
//! in through a function pointer and identifiers are resolved by a callback, so
//! the whole thing is testable against a byte array and a literal type table.
//!
//! Zig's lowering is what makes the postfix forms work at all: a slice is a
//! struct with `ptr` and `len`, an optional is `{ payload, some }`, so `.len`
//! and `.ptr` need no special case and `.?` only needs to read one flag.

const std = @import("std");
const Symbols = @import("../symbols/Symbols.zig");
const Types = Symbols.Types;
const Value = @import("Value.zig");

pub const Error = error{
    // Lexing and parsing
    UnexpectedCharacter,
    UnexpectedToken,
    UnexpectedEnd,
    TrailingTokens,
    ExpressionTooDeep,
    NumberOutOfRange,
    // Name resolution
    UnknownIdentifier,
    /// The name exists — it is a local of this very function — but no location
    /// range covers the current instruction. A different answer from
    /// `UnknownIdentifier` on purpose: "there is no such variable" sends the user
    /// hunting for a typo, when the truth is "move to a line where the compiler
    /// kept it alive".
    NotAvailableHere,
    /// Same fact with a direction: the pc is *before* the variable's first
    /// location range — the assignment is below — or *past* its last one — the
    /// last use is above. Someone stepping past an assignment reads a bare
    /// "not available" as "the debugger lost it"; these say which way to move.
    NotYetAvailableHere,
    NoLongerAvailableHere,
    // Types
    UnknownType,
    NotAStruct,
    NoSuchField,
    NotIndexable,
    NotAPointer,
    NotAnOptional,
    /// A tagged union's variant was named, but it is not the active one.
    InactiveVariant,
    NotANumber,
    NoAddress,
    // Runtime
    IndexOutOfBounds,
    NullDereference,
    OptionalIsNull,
    DivisionByZero,
    ArithmeticOverflow,
    ReadFailed,
};

/// What an identifier resolves to. Two cases because not everything nameable
/// has a type we can render: a function has an address and nothing else.
pub const Symbol = union(enum) {
    /// A variable: an address plus a CodeView type index.
    storage: struct { address: u64, type_index: u32 },
    /// Something we can only name by address, such as a function.
    address: u64,
    /// A variable with **no storage**: the compiler put it in a register.
    ///
    /// It is a finished value rather than an lvalue, and that is the whole content
    /// of this variant: `.*`, `&`, field access and assignment all need an address,
    /// so they correctly refuse it, while arithmetic and comparison — which is what
    /// a breakpoint condition is made of — work on it like any other number.
    ///
    /// Before this, the resolver had nothing to return for such a variable and fell
    /// through to globals and function names, so `print i` in an optimized build
    /// answered `UnknownIdentifier`: "there is no such variable", about a variable
    /// sitting in a register the debugger had already recovered.
    computed: Result,
    /// The name is a local of the current function, but no location range covers
    /// this instruction. Its own variant rather than `null` so the evaluator can
    /// answer `NotAvailableHere` instead of `UnknownIdentifier` — and so the
    /// resolver stops there instead of falling through to a *global* of the same
    /// name, which the out-of-range local shadows. The payload carries which
    /// side of the ranges the pc is on, when that is knowable.
    unavailable: Unavailable,

    pub const Unavailable = enum { not_yet, no_longer, gap };
};

pub const Context = struct {
    types: *const Types,
    read: *const fn (ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void,
    read_ctx: *anyopaque,
    /// Resolves a bare identifier. The *caller* owns the policy (locals first,
    /// then globals, then functions); this file only asks.
    lookup: *const fn (ctx: *anyopaque, name: []const u8) ?Symbol,
    lookup_ctx: *anyopaque,

    fn readMemory(self: Context, address: u64, buffer: []u8) Error!void {
        self.read(self.read_ctx, address, buffer) catch return error.ReadFailed;
    }
};

/// The outcome of evaluating an expression.
///
/// An `lvalue` still lives in the debuggee, so it can be handed to
/// `Value.format` and rendered as Zig — which is the whole reason the value
/// renderer's advantage extends to expressions for free. A computed number has
/// no debug-info type and is printed as a number.
///
/// Storage in the debuggee: an address plus the type that says how to read it.
/// Named rather than anonymous so it can be passed between the helpers below.
pub const Lvalue = struct { address: u64, type_index: u32 };

pub const Result = union(enum) {
    lvalue: Lvalue,
    integer: i128,
    float: f64,
    boolean: bool,
};

// ---------------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------------

const Token = union(enum) {
    identifier: []const u8,
    integer: i128,
    float: f64,
    plus,
    minus,
    star,
    slash,
    percent,
    lparen,
    rparen,
    lbracket,
    rbracket,
    dot,
    question,
    bang,
    ampersand,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
};

const Lexer = struct {
    source: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *Lexer) void {
        while (self.pos < self.source.len and
            (self.source[self.pos] == ' ' or self.source[self.pos] == '\t')) self.pos += 1;
    }

    fn next(self: *Lexer) Error!?Token {
        self.skipSpace();
        if (self.pos >= self.source.len) return null;
        const c = self.source[self.pos];

        if (isIdentStart(c)) {
            const start = self.pos;
            while (self.pos < self.source.len and isIdentPart(self.source[self.pos])) self.pos += 1;
            return .{ .identifier = self.source[start..self.pos] };
        }
        if (std.ascii.isDigit(c)) return try self.number();

        self.pos += 1;
        return switch (c) {
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            '.' => .dot,
            '?' => .question,
            '&' => .ampersand,
            '!' => if (self.take('=')) .ne else .bang,
            '=' => if (self.take('=')) .eq else error.UnexpectedCharacter,
            '<' => if (self.take('=')) .le else .lt,
            '>' => if (self.take('=')) .ge else .gt,
            else => error.UnexpectedCharacter,
        };
    }

    fn take(self: *Lexer, c: u8) bool {
        if (self.pos < self.source.len and self.source[self.pos] == c) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    /// Decimal, hex, binary and octal, with `_` separators — the same spellings
    /// Zig source uses, because that is what a user will type from memory.
    /// A float only exists if there is a `.` followed by a digit: `x.0` would
    /// otherwise be a field access on a struct named by a number.
    fn number(self: *Lexer) Error!Token {
        const start = self.pos;
        var radix: u8 = 10;
        if (self.source[self.pos] == '0' and self.pos + 1 < self.source.len) {
            radix = switch (self.source[self.pos + 1]) {
                'x', 'X' => 16,
                'b', 'B' => 2,
                'o', 'O' => 8,
                else => 10,
            };
            if (radix != 10) self.pos += 2;
        }
        const digits_start = self.pos;
        while (self.pos < self.source.len and
            (isRadixDigit(self.source[self.pos], radix) or self.source[self.pos] == '_')) self.pos += 1;

        // A fractional part, decimal only.
        if (radix == 10 and self.pos + 1 < self.source.len and
            self.source[self.pos] == '.' and std.ascii.isDigit(self.source[self.pos + 1]))
        {
            self.pos += 1;
            while (self.pos < self.source.len and
                (std.ascii.isDigit(self.source[self.pos]) or self.source[self.pos] == '_')) self.pos += 1;
            const text = self.source[start..self.pos];
            return .{ .float = std.fmt.parseFloat(f64, text) catch return error.NumberOutOfRange };
        }

        const text = self.source[digits_start..self.pos];
        if (text.len == 0) return error.UnexpectedCharacter;
        // i128 so that a u64 written out in full still lands intact; the value
        // itself is range-checked, never truncated.
        return .{
            .integer = std.fmt.parseInt(i128, text, radix) catch return error.NumberOutOfRange,
        };
    }
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentPart(c: u8) bool {
    // `.` is not part of an identifier here: field access is a postfix operator,
    // so `a.b` must lex as three tokens even though a PDB contains symbol names
    // with dots in them.
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isRadixDigit(c: u8, radix: u8) bool {
    return switch (radix) {
        2 => c == '0' or c == '1',
        8 => c >= '0' and c <= '7',
        16 => std.ascii.isHex(c),
        else => std.ascii.isDigit(c),
    };
}

// ---------------------------------------------------------------------------
// Parser + evaluator
//
// Evaluated as it parses. There is no tree: the grammar is small, everything is
// left-associative, and a tree would need an allocator for no benefit.
// ---------------------------------------------------------------------------

const max_depth: u32 = 32;

const Parser = struct {
    lexer: Lexer,
    ctx: Context,
    /// One token of lookahead, refilled by `advance`.
    current: ?Token,
    depth: u32 = 0,

    fn advance(self: *Parser) Error!void {
        self.current = try self.lexer.next();
    }

    /// Returns an error rather than swallowing one: a lexing failure after a
    /// consumed token would otherwise surface as a confusing `TrailingTokens`
    /// instead of naming the character that is wrong.
    fn accept(self: *Parser, comptime tag: std.meta.Tag(Token)) Error!bool {
        const token = self.current orelse return false;
        if (token != tag) return false;
        try self.advance();
        return true;
    }

    fn expect(self: *Parser, comptime tag: std.meta.Tag(Token)) Error!void {
        const token = self.current orelse return error.UnexpectedEnd;
        if (token != tag) return error.UnexpectedToken;
        try self.advance();
    }

    // comparison := additive (( == | != | < | <= | > | >= ) additive)?
    //
    // Non-associative on purpose: `a < b < c` is a bug in every language that
    // allows it, and rejecting it is friendlier than evaluating `(a<b) < c`.
    fn comparison(self: *Parser) Error!Result {
        const left = try self.additive();
        const op: std.meta.Tag(Token) = if (self.current) |token| switch (token) {
            .eq, .ne, .lt, .le, .gt, .ge => token,
            else => return left,
        } else return left;
        try self.advance();
        const right = try self.additive();
        return self.compare(op, left, right);
    }

    fn compare(self: *Parser, op: std.meta.Tag(Token), left: Result, right: Result) Error!Result {
        // Floats and integers compare through f64 when either side is a float,
        // which is the only way `ratio > 0.5` can work at all.
        if (self.isFloat(left) or self.isFloat(right)) {
            const a = try self.asFloat(left);
            const b = try self.asFloat(right);
            return .{ .boolean = switch (op) {
                .eq => a == b,
                .ne => a != b,
                .lt => a < b,
                .le => a <= b,
                .gt => a > b,
                .ge => a >= b,
                else => unreachable,
            } };
        }
        const a = try self.asInteger(left);
        const b = try self.asInteger(right);
        return .{ .boolean = switch (op) {
            .eq => a == b,
            .ne => a != b,
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
            else => unreachable,
        } };
    }

    // additive := multiplicative (( + | - ) multiplicative)*
    fn additive(self: *Parser) Error!Result {
        var left = try self.multiplicative();
        while (true) {
            const op: std.meta.Tag(Token) = if (self.current) |token| switch (token) {
                .plus, .minus => token,
                else => return left,
            } else return left;
            try self.advance();
            const right = try self.multiplicative();
            left = try self.arithmetic(op, left, right);
        }
    }

    // multiplicative := unary (( * | / | % ) unary)*
    fn multiplicative(self: *Parser) Error!Result {
        var left = try self.unary();
        while (true) {
            const op: std.meta.Tag(Token) = if (self.current) |token| switch (token) {
                .star, .slash, .percent => token,
                else => return left,
            } else return left;
            try self.advance();
            const right = try self.unary();
            left = try self.arithmetic(op, left, right);
        }
    }

    fn arithmetic(self: *Parser, op: std.meta.Tag(Token), left: Result, right: Result) Error!Result {
        if (self.isFloat(left) or self.isFloat(right)) {
            const a = try self.asFloat(left);
            const b = try self.asFloat(right);
            return switch (op) {
                .plus => .{ .float = a + b },
                .minus => .{ .float = a - b },
                .star => .{ .float = a * b },
                // No DivisionByZero here: IEEE division by zero is infinity,
                // not a fault, and reporting inf is the truthful answer.
                .slash => .{ .float = a / b },
                .percent => .{ .float = @rem(a, b) },
                else => unreachable,
            };
        }
        const a = try self.asInteger(left);
        const b = try self.asInteger(right);
        // Checked, not wrapping: the arithmetic here is a *question about* the
        // program, and a silently wrapped answer would be a lie. i128 means it
        // takes deliberate effort to reach, but `maxInt(i64) * maxInt(i64)` is
        // one keystroke away.
        return switch (op) {
            .plus => .{ .integer = std.math.add(i128, a, b) catch return error.ArithmeticOverflow },
            .minus => .{ .integer = std.math.sub(i128, a, b) catch return error.ArithmeticOverflow },
            .star => .{ .integer = std.math.mul(i128, a, b) catch return error.ArithmeticOverflow },
            .slash => blk: {
                if (b == 0) return error.DivisionByZero;
                // minInt / -1 overflows, and @divTrunc would panic on it.
                break :blk .{
                    .integer = std.math.divTrunc(i128, a, b) catch return error.ArithmeticOverflow,
                };
            },
            .percent => blk: {
                if (b == 0) return error.DivisionByZero;
                break :blk .{ .integer = @rem(a, b) };
            },
            else => unreachable,
        };
    }

    // unary := ( - | ! | * | & )? postfix
    fn unary(self: *Parser) Error!Result {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return error.ExpressionTooDeep;

        if (try self.accept(.minus)) {
            const operand = try self.unary();
            if (self.isFloat(operand)) return .{ .float = -(try self.asFloat(operand)) };
            const n = try self.asInteger(operand);
            return .{ .integer = std.math.negate(n) catch return error.ArithmeticOverflow };
        }
        if (try self.accept(.bang)) {
            const operand = try self.unary();
            return .{ .boolean = (try self.asInteger(operand)) == 0 };
        }
        if (try self.accept(.star)) {
            const operand = try self.unary();
            return self.dereference(operand);
        }
        if (try self.accept(.ampersand)) {
            // Binds to the postfix expression, so `&p.y` is the address of the
            // field and not of the struct.
            return .{ .integer = @intCast(try self.addressOf(try self.postfix())) };
        }
        return self.postfix();
    }

    // postfix := primary ( "." ident | "." "*" | "." "?" | "[" expr "]" )*
    fn postfix(self: *Parser) Error!Result {
        var value = try self.primary();
        while (true) {
            if (try self.accept(.dot)) {
                if (try self.accept(.star)) {
                    value = try self.dereference(value);
                    continue;
                }
                if (try self.accept(.question)) {
                    value = try self.unwrapOptional(value);
                    continue;
                }
                const token = self.current orelse return error.UnexpectedEnd;
                const name = switch (token) {
                    .identifier => |text| text,
                    else => return error.UnexpectedToken,
                };
                try self.advance();
                value = try self.field(value, name);
                continue;
            }
            if (try self.accept(.lbracket)) {
                const at = try self.comparison();
                try self.expect(.rbracket);
                value = try self.index(value, try self.asInteger(at));
                continue;
            }
            return value;
        }
    }

    fn primary(self: *Parser) Error!Result {
        const token = self.current orelse return error.UnexpectedEnd;
        switch (token) {
            .integer => |n| {
                try self.advance();
                return .{ .integer = n };
            },
            .float => |f| {
                try self.advance();
                return .{ .float = f };
            },
            .lparen => {
                try self.advance();
                const inner = try self.comparison();
                try self.expect(.rparen);
                return inner;
            },
            .identifier => |name| {
                try self.advance();
                const symbol = self.ctx.lookup(self.ctx.lookup_ctx, name) orelse
                    return error.UnknownIdentifier;
                return switch (symbol) {
                    .storage => |s| .{ .lvalue = .{ .address = s.address, .type_index = s.type_index } },
                    .address => |a| .{ .integer = @intCast(a) },
                    .computed => |value| value,
                    .unavailable => |side| switch (side) {
                        .not_yet => error.NotYetAvailableHere,
                        .no_longer => error.NoLongerAvailableHere,
                        .gap => error.NotAvailableHere,
                    },
                };
            },
            else => return error.UnexpectedToken,
        }
    }

    // -----------------------------------------------------------------------
    // Operations on typed storage
    // -----------------------------------------------------------------------

    fn resolve(self: *Parser, type_index: u32) Error!Types.Type {
        return self.ctx.types.resolve(type_index) orelse error.UnknownType;
    }

    fn addressOf(self: *Parser, value: Result) Error!u64 {
        _ = self;
        return switch (value) {
            .lvalue => |l| l.address,
            // A temporary has no storage. Making up an address of a register or
            // of our own stack would be worse than saying no.
            else => error.NoAddress,
        };
    }

    /// Field access, with one convenience: a single pointer is followed
    /// automatically. Zig's calling convention passes many aggregates by
    /// reference, so a parameter written `?Point` arrives as `*?Point` and
    /// requiring `.*` there would be a papercut on almost every struct
    /// parameter. Optionals are unwrapped implicitly for the same reason
    /// `maybe.x` reads better than `maybe.?.x`.
    fn field(self: *Parser, value: Result, name: []const u8) Error!Result {
        var current = value;
        var hops: u32 = 0;
        while (hops < 4) : (hops += 1) {
            const lvalue = switch (current) {
                .lvalue => |l| l,
                else => return error.NotAStruct,
            };
            const ty = try self.resolve(lvalue.type_index);
            switch (ty.kind) {
                .structure => |s| {
                    // `.len` and `.ptr` need no special case: a slice *is* a
                    // struct with those members after Zig's lowering.
                    for (s.members) |member| {
                        if (!std.mem.eql(u8, member.name, name)) continue;
                        return .{ .lvalue = .{
                            .address = lvalue.address + member.offset,
                            .type_index = member.type_index,
                        } };
                    }
                    // A tagged union: `shape.circle` names a variant, which
                    // lives inside the payload union rather than in this
                    // struct. Zig numbers tags from 0 in declaration order,
                    // the same order the union members appear in.
                    if (findMember(s.members, "tag")) |tag_member| {
                        if (findMember(s.members, "payload")) |payload_member| {
                            if (try self.unionVariant(
                                lvalue,
                                tag_member,
                                payload_member,
                                name,
                            )) |variant| return variant;
                        }
                    }
                    // An optional or an error union: look through the payload
                    // rather than reporting a missing field that the programmer
                    // never wrote.
                    if (findMember(s.members, "some") != null or
                        findMember(s.members, "error") != null)
                    {
                        current = try self.unwrapOptional(current);
                        continue;
                    }
                    return error.NoSuchField;
                },
                .pointer => {
                    current = try self.dereference(current);
                    continue;
                },
                .array => |a| {
                    // `arr.len` is a comptime constant in Zig and there is no
                    // member to read; compute it the same way.
                    if (!std.mem.eql(u8, name, "len")) return error.NotAStruct;
                    const child = try self.resolve(a.child);
                    const child_size = child.size(self.ctx.types);
                    if (child_size == 0) return error.UnknownType;
                    return .{ .integer = a.size / child_size };
                },
                else => return error.NotAStruct,
            }
        }
        return error.NotAStruct;
    }

    /// Storage of a named variant of a tagged union, or null if `name` is not a
    /// variant at all (so the caller can carry on looking).
    ///
    /// Reading an inactive variant is refused. The bytes are there and would
    /// render as a perfectly plausible value of the wrong type — exactly the
    /// kind of answer that sends someone after the wrong bug.
    fn unionVariant(
        self: *Parser,
        lvalue: Lvalue,
        tag_member: Types.Member,
        payload_member: Types.Member,
        name: []const u8,
    ) Error!?Result {
        const payload_type = self.ctx.types.resolve(payload_member.type_index) orelse return null;
        if (payload_type.kind != .structure or !payload_type.kind.structure.is_union) return null;

        for (payload_type.kind.structure.members, 0..) |variant, i| {
            if (!std.mem.eql(u8, variant.name, name)) continue;
            const tag_type = self.ctx.types.resolve(tag_member.type_index);
            const size: u8 = if (tag_type) |t|
                @intCast(@min(@max(t.size(self.ctx.types), 1), 8))
            else
                1;
            var buf: [8]u8 = undefined;
            try self.ctx.readMemory(lvalue.address + tag_member.offset, buf[0..size]);
            if (Value.readUnsigned128(buf[0..size]) != i) return error.InactiveVariant;
            return .{ .lvalue = .{
                .address = lvalue.address + payload_member.offset + variant.offset,
                .type_index = variant.type_index,
            } };
        }
        return null;
    }

    fn index(self: *Parser, value: Result, at: i128) Error!Result {
        if (at < 0) return error.IndexOutOfBounds;
        var current = value;
        var hops: u32 = 0;
        // A `*[4]i32` or a `*[]u8` must be followed before indexing: striding by
        // the size of the *array* instead of the element is a wrong address that
        // still reads successfully, which is the worst kind.
        while (hops < 4) : (hops += 1) {
            const l = switch (current) {
                .lvalue => |l| l,
                else => return error.NotIndexable,
            };
            const t = try self.resolve(l.type_index);
            const child_index = switch (t.kind) {
                .pointer => |p| p.child,
                else => break,
            };
            const child = try self.resolve(child_index);
            switch (child.kind) {
                .array, .structure => current = try self.dereferencePointer(l),
                else => break, // a many-pointer: handled below
            }
        }

        const lvalue = switch (current) {
            .lvalue => |l| l,
            else => return error.NotIndexable,
        };
        const ty = try self.resolve(lvalue.type_index);
        switch (ty.kind) {
            .array => |a| {
                const child = try self.resolve(a.child);
                const child_size = child.size(self.ctx.types);
                if (child_size == 0) return error.UnknownType;
                const count = a.size / child_size;
                if (at >= count) return error.IndexOutOfBounds;
                return .{ .lvalue = .{
                    .address = lvalue.address + @as(u64, @intCast(at)) * child_size,
                    .type_index = a.child,
                } };
            },
            .structure => |s| {
                // A slice: bounds-check against its own `len`. Skipping that
                // check is how a debugger prints a page of unrelated memory and
                // lets you believe it is your data.
                const ptr_member = findMember(s.members, "ptr") orelse return error.NotIndexable;
                const len_member = findMember(s.members, "len") orelse return error.NotIndexable;
                const base = try self.readAddress(lvalue.address + ptr_member.offset);
                const len = try self.readAddress(lvalue.address + len_member.offset);
                if (base == 0) return error.NullDereference;
                if (at >= len) return error.IndexOutOfBounds;

                const pointer = try self.resolve(ptr_member.type_index);
                const child_index = switch (pointer.kind) {
                    .pointer => |p| p.child,
                    else => return error.NotIndexable,
                };
                const child = try self.resolve(child_index);
                const child_size = child.size(self.ctx.types);
                if (child_size == 0) return error.UnknownType;
                return .{ .lvalue = .{
                    .address = base + @as(u64, @intCast(at)) * child_size,
                    .type_index = child_index,
                } };
            },
            .pointer => |p| {
                // A many-pointer carries no length, so there is nothing to
                // check against. Documented rather than pretended: `many[9999]`
                // will happily read whatever is there.
                const child = try self.resolve(p.child);
                const child_size = child.size(self.ctx.types);
                if (child_size == 0) return error.UnknownType;
                const base = try self.readAddress(lvalue.address);
                if (base == 0) return error.NullDereference;
                return .{ .lvalue = .{
                    .address = base + @as(u64, @intCast(at)) * child_size,
                    .type_index = p.child,
                } };
            },
            else => return error.NotIndexable,
        }
    }

    fn dereference(self: *Parser, value: Result) Error!Result {
        const lvalue = switch (value) {
            .lvalue => |l| l,
            // Dereferencing a plain number would need a type we do not have.
            else => return error.NotAPointer,
        };
        const ty = try self.resolve(lvalue.type_index);
        switch (ty.kind) {
            .pointer => return self.dereferencePointer(lvalue),
            // `x.*` on an optional is what a user types for "the payload".
            .structure => return self.unwrapOptional(value),
            else => return error.NotAPointer,
        }
    }

    fn dereferencePointer(self: *Parser, lvalue: Lvalue) Error!Result {
        const ty = try self.resolve(lvalue.type_index);
        const child = switch (ty.kind) {
            .pointer => |p| p.child,
            else => return error.NotAPointer,
        };
        const target = try self.readAddress(lvalue.address);
        if (target == 0) return error.NullDereference;
        return .{ .lvalue = .{ .address = target, .type_index = child } };
    }

    /// `.?` on an optional, and the payload of an error union — Zig lowers both
    /// to a struct with a `payload` member plus a discriminator.
    fn unwrapOptional(self: *Parser, value: Result) Error!Result {
        var current = value;
        // Through a pointer, for the same reason field access looks through
        // one: an `?Point` parameter arrives as `*?Point`, so `maybe.?` — the
        // spelling a Zig programmer reaches for first — has a pointer on the
        // left far more often than not.
        var hops: u32 = 0;
        while (hops < 4) : (hops += 1) {
            const l = switch (current) {
                .lvalue => |l| l,
                else => return error.NotAnOptional,
            };
            const t = try self.resolve(l.type_index);
            if (t.kind != .pointer) break;
            current = try self.dereferencePointer(l);
        }

        const lvalue = switch (current) {
            .lvalue => |l| l,
            else => return error.NotAnOptional,
        };
        const ty = try self.resolve(lvalue.type_index);
        const s = switch (ty.kind) {
            .structure => |s| s,
            else => return error.NotAnOptional,
        };
        const payload = findMember(s.members, "payload") orelse return error.NotAnOptional;

        if (findMember(s.members, "some")) |flag| {
            var byte: [1]u8 = undefined;
            try self.ctx.readMemory(lvalue.address + flag.offset, &byte);
            // Refusing beats returning the stale payload bytes: those look like
            // a real value and would send the reader after the wrong bug.
            if (byte[0] == 0) return error.OptionalIsNull;
        } else if (findMember(s.members, "error")) |err_member| {
            const err_type = self.ctx.types.resolve(err_member.type_index);
            const size: u8 = if (err_type) |t| @intCast(@min(@max(t.size(self.ctx.types), 1), 8)) else 2;
            var buf: [8]u8 = undefined;
            try self.ctx.readMemory(lvalue.address + err_member.offset, buf[0..size]);
            if (Value.readUnsigned128(buf[0..size]) != 0) return error.OptionalIsNull;
        } else return error.NotAnOptional;

        return .{ .lvalue = .{
            .address = lvalue.address + payload.offset,
            .type_index = payload.type_index,
        } };
    }

    fn readAddress(self: *Parser, at: u64) Error!u64 {
        var buf: [8]u8 = undefined;
        try self.ctx.readMemory(at, &buf);
        return std.mem.readInt(u64, &buf, .little);
    }

    // -----------------------------------------------------------------------
    // Coercions
    // -----------------------------------------------------------------------

    fn isFloat(self: *Parser, value: Result) bool {
        return switch (value) {
            .float => true,
            .lvalue => |l| if (self.ctx.types.resolve(l.type_index)) |ty|
                ty.kind == .float
            else
                false,
            else => false,
        };
    }

    fn asFloat(self: *Parser, value: Result) Error!f64 {
        switch (value) {
            .float => |f| return f,
            .integer => |n| return @floatFromInt(n),
            .boolean => |b| return if (b) 1 else 0,
            .lvalue => |l| {
                const ty = try self.resolve(l.type_index);
                switch (ty.kind) {
                    .float => |f| {
                        var buf: [8]u8 = undefined;
                        const size = @min(f.size, buf.len);
                        try self.ctx.readMemory(l.address, buf[0..size]);
                        return switch (size) {
                            4 => @as(f32, @bitCast(std.mem.readInt(u32, buf[0..4], .little))),
                            8 => @bitCast(std.mem.readInt(u64, buf[0..8], .little)),
                            // f16 and f80/f128 exist in Zig; reading them as
                            // f64 would produce a plausible wrong number.
                            else => error.NotANumber,
                        };
                    },
                    else => return @floatFromInt(try self.asInteger(value)),
                }
            },
        }
    }

    /// Read a value as an integer for arithmetic. Only the kinds that *are*
    /// numbers: a struct or an array has no numeric value, and inventing one
    /// (its address, its first field) would be a guess dressed as an answer.
    fn asInteger(self: *Parser, value: Result) Error!i128 {
        switch (value) {
            .integer => |n| return n,
            .boolean => |b| return if (b) 1 else 0,
            .float => |f| {
                // Truncation here would be silent; a float in an integer
                // context is a question we cannot answer exactly.
                if (f != @trunc(f)) return error.NotANumber;
                return @intFromFloat(f);
            },
            .lvalue => |l| {
                const ty = try self.resolve(l.type_index);
                switch (ty.kind) {
                    .integer => |i| {
                        if (i.size > 16) return error.NotANumber;
                        var buf: [16]u8 = undefined;
                        try self.ctx.readMemory(l.address, buf[0..i.size]);
                        return if (i.signed)
                            Value.readSigned128(buf[0..i.size])
                        else
                            @intCast(Value.readUnsigned128(buf[0..i.size]));
                    },
                    .boolean => |b| {
                        var buf: [8]u8 = undefined;
                        const size = @min(b.size, buf.len);
                        try self.ctx.readMemory(l.address, buf[0..size]);
                        for (buf[0..size]) |byte| {
                            if (byte != 0) return 1;
                        }
                        return 0;
                    },
                    .enumeration => |e| {
                        const underlying = self.ctx.types.resolve(e.underlying);
                        const size: u8 = if (underlying) |u|
                            @intCast(@min(@max(u.size(self.ctx.types), 1), 8))
                        else
                            4;
                        var buf: [8]u8 = undefined;
                        try self.ctx.readMemory(l.address, buf[0..size]);
                        return @intCast(Value.readUnsigned128(buf[0..size]));
                    },
                    // A pointer's numeric value is its address, which is what
                    // `ptr == 0` and pointer comparisons need.
                    .pointer => return @intCast(try self.readAddress(l.address)),
                    .float => {
                        const f = try self.asFloat(value);
                        if (f != @trunc(f)) return error.NotANumber;
                        return @intFromFloat(f);
                    },
                    else => return error.NotANumber,
                }
            },
        }
    }
};

fn findMember(members: []const Types.Member, name: []const u8) ?Types.Member {
    for (members) |m| {
        if (std.mem.eql(u8, m.name, name)) return m;
    }
    return null;
}

/// Evaluate `source`. Errors are named precisely so the caller can say *why*
/// rather than "cannot evaluate".
pub fn evaluate(ctx: Context, source: []const u8) Error!Result {
    var parser: Parser = .{ .lexer = .{ .source = source }, .ctx = ctx, .current = null };
    try parser.advance();
    if (parser.current == null) return error.UnexpectedEnd;
    const result = try parser.comparison();
    // Anything left over means we misread the expression. Silently ignoring the
    // tail would answer a different question than the one that was asked.
    if (parser.current != null) return error.TrailingTokens;
    return result;
}

// ---------------------------------------------------------------------------
// Tests
//
// Everything below runs against a literal type table and a byte array, with no
// process and no .pdb — the same approach that made `Value.format` testable.
// ---------------------------------------------------------------------------

const testing = std.testing;

const t_u8: u32 = 0x20;
const t_i32: u32 = 0x74;
const t_u64: u32 = 0x23;
const t_bool: u32 = 0x30;
const t_f64: u32 = 0x41;
const t_ptr_u8: u32 = 0x620;
const t_ptr_i32: u32 = 0x674;

const t_point: u32 = 0x1000;
const t_slice_i32: u32 = 0x1001;
const t_opt_point: u32 = 0x1002;
const t_array_i32: u32 = 0x1003;
const t_nested: u32 = 0x1004;
const t_ptr_point: u32 = 0x1005;
const t_slice_u8: u32 = 0x1006;
const t_color: u32 = 0x1007;
const t_err_union: u32 = 0x1008;
const t_err_set: u32 = 0x1009;
const t_ptr_opt_point: u32 = 0x100a;
const t_ptr_array: u32 = 0x100b;
const t_ptr_slice: u32 = 0x100c;
const t_shape: u32 = 0x100d;
const t_shape_payload: u32 = 0x100e;
const t_shape_tag: u32 = 0x100f;

fn testTypes(gpa: std.mem.Allocator) !Types {
    return Types.fromEntries(gpa, &.{
        .{ t_point, .{ .name = "Point", .kind = .{ .structure = .{ .size = 8, .members = &.{
            .{ .name = "x", .offset = 0, .type_index = t_i32 },
            .{ .name = "y", .offset = 4, .type_index = t_i32 },
        } } } } },
        .{ t_slice_i32, .{ .name = "[]i32", .kind = .{ .structure = .{ .size = 16, .members = &.{
            .{ .name = "ptr", .offset = 0, .type_index = t_ptr_i32 },
            .{ .name = "len", .offset = 8, .type_index = t_u64 },
        } } } } },
        .{ t_slice_u8, .{ .name = "[]const u8", .kind = .{ .structure = .{ .size = 16, .members = &.{
            .{ .name = "ptr", .offset = 0, .type_index = t_ptr_u8 },
            .{ .name = "len", .offset = 8, .type_index = t_u64 },
        } } } } },
        .{ t_opt_point, .{ .name = "?Point", .kind = .{ .structure = .{ .size = 12, .members = &.{
            .{ .name = "payload", .offset = 0, .type_index = t_point },
            .{ .name = "some", .offset = 8, .type_index = t_bool },
        } } } } },
        .{ t_array_i32, .{ .name = "[4]i32", .kind = .{ .array = .{ .child = t_i32, .size = 16 } } } },
        .{ t_nested, .{ .name = "Nested", .kind = .{ .structure = .{ .size = 24, .members = &.{
            .{ .name = "point", .offset = 0, .type_index = t_point },
            .{ .name = "label", .offset = 8, .type_index = t_slice_u8 },
        } } } } },
        .{ t_ptr_point, .{ .name = "*Point", .kind = .{ .pointer = .{ .child = t_point, .size = 8 } } } },
        .{ t_ptr_opt_point, .{ .name = "*?Point", .kind = .{ .pointer = .{ .child = t_opt_point, .size = 8 } } } },
        .{ t_color, .{ .name = "Color", .kind = .{ .enumeration = .{ .underlying = t_u8, .members = &.{
            .{ .name = "red", .value = 0 },
            .{ .name = "green", .value = 1 },
        } } } } },
        .{ t_err_union, .{ .name = "E!i32", .kind = .{ .structure = .{ .size = 8, .members = &.{
            .{ .name = "error", .offset = 0, .type_index = t_err_set },
            .{ .name = "payload", .offset = 4, .type_index = t_i32 },
        } } } } },
        .{ t_err_set, .{ .name = "error{Bad}", .kind = .{ .enumeration = .{ .underlying = t_u8, .members = &.{
            .{ .name = "Bad", .value = 7 },
        } } } } },
        // A tagged union the way Zig lowers it: { payload: union, tag: E }.
        .{ t_shape, .{ .name = "Shape", .kind = .{ .structure = .{ .size = 12, .members = &.{
            .{ .name = "payload", .offset = 0, .type_index = t_shape_payload },
            .{ .name = "tag", .offset = 8, .type_index = t_shape_tag },
        } } } } },
        .{ t_shape_payload, .{ .name = "", .kind = .{ .structure = .{
            .size = 8,
            .is_union = true,
            .members = &.{
                .{ .name = "square", .offset = 0, .type_index = t_i32 },
                .{ .name = "point", .offset = 0, .type_index = t_point },
            },
        } } } },
        .{ t_shape_tag, .{ .name = "ShapeTag", .kind = .{ .enumeration = .{ .underlying = t_u8, .members = &.{
            .{ .name = "square", .value = 0 },
            .{ .name = "point", .value = 1 },
        } } } } },
        .{ t_ptr_array, .{ .name = "*[4]i32", .kind = .{ .pointer = .{ .child = t_array_i32, .size = 8 } } } },
        .{ t_ptr_slice, .{ .name = "*[]i32", .kind = .{ .pointer = .{ .child = t_slice_i32, .size = 8 } } } },
        // No entry for t_f64: 0x41 is T_REAL64, a builtin that `simpleType`
        // already knows, and `forTesting` rejects indices below 0x1000.
    });
}

const fake_base: u64 = 0x4000_0000;

const Fake = struct {
    bytes: []const u8,
    names: []const struct { []const u8, Symbol },

    fn read(ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (address < fake_base) return error.Unmapped;
        const offset = address - fake_base;
        if (offset + buffer.len > self.bytes.len) return error.Unmapped;
        @memcpy(buffer, self.bytes[@intCast(offset)..][0..buffer.len]);
    }

    fn lookup(ctx: *anyopaque, name: []const u8) ?Symbol {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        for (self.names) |entry| {
            if (std.mem.eql(u8, entry[0], name)) return entry[1];
        }
        return null;
    }

    fn context(self: *Fake, types: *const Types) Context {
        return .{
            .types = types,
            .read = Fake.read,
            .read_ctx = self,
            .lookup = Fake.lookup,
            .lookup_ctx = self,
        };
    }
};

fn storage(offset: u64, type_index: u32) Symbol {
    return .{ .storage = .{ .address = fake_base + offset, .type_index = type_index } };
}

/// The fake address space used by most tests below.
///
///   0x00  Point { x = 7, y = -2 }
///   0x08  [4]i32 { 10, 20, 30, 40 }
///   0x18  []i32 { ptr = base+0x08, len = 3 }
///   0x28  ?Point { payload = { 5, 6 }, some = 1 }
///   0x38  ?Point { payload = { 9, 9 }, some = 0 }
///   0x48  *Point -> base+0x00
///   0x50  f64 0.5
///   0x58  Color green (1)
///   0x59  bool true
///   0x60  E!i32 { error = 0, payload = 42 }
///   0x68  E!i32 { error = 7, payload = 99 }
///   0x70  *?Point -> base+0x28
///   0x80  *[4]i32 -> base+0x08
///   0x88  *[]i32  -> base+0x18
fn fakeBytes() [0xa0]u8 {
    var bytes: [0xa0]u8 = @splat(0);
    const w = struct {
        fn i32At(b: *[0xa0]u8, at: usize, v: i32) void {
            std.mem.writeInt(i32, b[at..][0..4], v, .little);
        }
        fn u64At(b: *[0xa0]u8, at: usize, v: u64) void {
            std.mem.writeInt(u64, b[at..][0..8], v, .little);
        }
    };
    w.i32At(&bytes, 0x00, 7);
    w.i32At(&bytes, 0x04, -2);
    w.i32At(&bytes, 0x08, 10);
    w.i32At(&bytes, 0x0c, 20);
    w.i32At(&bytes, 0x10, 30);
    w.i32At(&bytes, 0x14, 40);
    w.u64At(&bytes, 0x18, fake_base + 0x08);
    w.u64At(&bytes, 0x20, 3);
    w.i32At(&bytes, 0x28, 5);
    w.i32At(&bytes, 0x2c, 6);
    bytes[0x30] = 1;
    w.i32At(&bytes, 0x38, 9);
    w.i32At(&bytes, 0x3c, 9);
    bytes[0x40] = 0;
    w.u64At(&bytes, 0x48, fake_base + 0x00);
    w.u64At(&bytes, 0x50, @bitCast(@as(f64, 0.5)));
    bytes[0x58] = 1;
    bytes[0x59] = 1;
    w.i32At(&bytes, 0x60, 0);
    w.i32At(&bytes, 0x64, 42);
    bytes[0x68] = 7;
    w.i32At(&bytes, 0x6c, 99);
    w.u64At(&bytes, 0x70, fake_base + 0x28);
    // A non-null pointer to memory that is not mapped. Real debuggees are full
    // of these — an uninitialised slot holds *something* — and reading through
    // one must report failure, not print whatever the read left in the buffer.
    w.u64At(&bytes, 0x78, 0xdead_0000);
    w.u64At(&bytes, 0x80, fake_base + 0x08);
    w.u64At(&bytes, 0x88, fake_base + 0x18);
    // Shape { payload = Point{ 5, 6 }, tag = 1 (point) }. Those same bytes are
    // also a perfectly valid `square`, which is exactly why reading the
    // inactive variant has to fail rather than return 5.
    w.i32At(&bytes, 0x90, 5);
    w.i32At(&bytes, 0x94, 6);
    bytes[0x98] = 1;
    return bytes;
}

fn withFake(comptime body: fn (ctx: Context) anyerror!void) !void {
    const gpa = testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);
    var bytes = fakeBytes();
    var fake: Fake = .{ .bytes = &bytes, .names = &.{
        .{ "p", storage(0x00, t_point) },
        .{ "arr", storage(0x08, t_array_i32) },
        .{ "slice", storage(0x18, t_slice_i32) },
        .{ "maybe", storage(0x28, t_opt_point) },
        .{ "nothing", storage(0x38, t_opt_point) },
        .{ "ptr", storage(0x48, t_ptr_point) },
        .{ "ratio", storage(0x50, t_f64) },
        .{ "color", storage(0x58, t_color) },
        .{ "flag", storage(0x59, t_bool) },
        .{ "ok", storage(0x60, t_err_union) },
        .{ "bad", storage(0x68, t_err_union) },
        .{ "opt_ptr", storage(0x70, t_ptr_opt_point) },
        .{ "wild", storage(0x78, t_ptr_point) },
        .{ "arr_ptr", storage(0x80, t_ptr_array) },
        .{ "slice_ptr", storage(0x88, t_ptr_slice) },
        .{ "shape", storage(0x90, t_shape) },
        .{ "main", .{ .address = 0x1_4000_1000 } },
    } };
    try body(fake.context(&types));
}

/// Evaluate and read the result back as an integer, which is what most of the
/// assertions below want.
fn intOf(ctx: Context, source: []const u8) !i128 {
    var parser: Parser = .{ .lexer = .{ .source = source }, .ctx = ctx, .current = null };
    try parser.advance();
    const result = try parser.comparison();
    if (parser.current != null) return error.TrailingTokens;
    return parser.asInteger(result);
}

test "literals and arithmetic, with the spellings a user actually types" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(@as(i128, 7), try intOf(ctx, "7"));
            try testing.expectEqual(@as(i128, 255), try intOf(ctx, "0xff"));
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "0b101"));
            try testing.expectEqual(@as(i128, 8), try intOf(ctx, "0o10"));
            try testing.expectEqual(@as(i128, 1000), try intOf(ctx, "1_000"));
            try testing.expectEqual(@as(i128, 14), try intOf(ctx, "2 + 3 * 4"));
            try testing.expectEqual(@as(i128, 20), try intOf(ctx, "(2 + 3) * 4"));
            try testing.expectEqual(@as(i128, -5), try intOf(ctx, "-5"));
            try testing.expectEqual(@as(i128, 2), try intOf(ctx, "7 / 3"));
            try testing.expectEqual(@as(i128, 1), try intOf(ctx, "7 % 3"));
            // Truncation towards zero, and a negative left operand: @rem, not
            // @mod, which differ in sign for exactly this case.
            try testing.expectEqual(@as(i128, -2), try intOf(ctx, "-7 / 3"));
            try testing.expectEqual(@as(i128, -1), try intOf(ctx, "-7 % 3"));
        }
    }.body);
}

test "reading variables of every numeric shape" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(@as(i128, 7), try intOf(ctx, "p.x"));
            try testing.expectEqual(@as(i128, -2), try intOf(ctx, "p.y"));
            try testing.expectEqual(@as(i128, 1), try intOf(ctx, "flag"));
            // An enum reads as its underlying value, which is what makes
            // `color == 1` usable as a breakpoint condition later.
            try testing.expectEqual(@as(i128, 1), try intOf(ctx, "color"));
            // A pointer's numeric value is its target address.
            try testing.expectEqual(@as(i128, fake_base), try intOf(ctx, "ptr"));
            // A function is an address and nothing else.
            try testing.expectEqual(@as(i128, 0x1_4000_1000), try intOf(ctx, "main"));
        }
    }.body);
}

test "field access, nested and through pointers" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            // Explicit dereference in both spellings.
            try testing.expectEqual(@as(i128, 7), try intOf(ctx, "ptr.*.x"));
            try testing.expectEqual(@as(i128, 7), try intOf(ctx, "(*ptr).x"));
            // And implicitly: Zig passes aggregates by reference, so requiring
            // `.*` would be a papercut on nearly every struct parameter.
            try testing.expectEqual(@as(i128, -2), try intOf(ctx, "ptr.y"));
            // Two hops: pointer to optional to struct.
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "opt_ptr.x"));
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "opt_ptr.*.?.x"));
            // `.?` looks through the pointer too. Zig passes an `?Point`
            // parameter as `*?Point`, so this is the spelling a programmer
            // reaches for and it has a pointer on the left more often than not.
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "opt_ptr.?.x"));
        }
    }.body);
}

test "indexing an array is bounds-checked against the array's length" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(@as(i128, 10), try intOf(ctx, "arr[0]"));
            try testing.expectEqual(@as(i128, 40), try intOf(ctx, "arr[3]"));
            try testing.expectEqual(@as(i128, 4), try intOf(ctx, "arr.len"));
            // The index is an expression, not just a literal.
            try testing.expectEqual(@as(i128, 30), try intOf(ctx, "arr[1 + 1]"));
            try testing.expectError(error.IndexOutOfBounds, intOf(ctx, "arr[4]"));
            // A negative index would read backwards off the front of the array
            // and print whatever is there as if it were an element.
            try testing.expectError(error.IndexOutOfBounds, intOf(ctx, "arr[-1]"));
        }
    }.body);
}

test "indexing a slice is bounds-checked against its own len, not its capacity" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            // The slice points into the middle of a 4-element array with len 3,
            // so element 3 exists in memory and is still out of bounds. Without
            // the check the debugger would print `40` and let the reader believe
            // the slice contains it.
            try testing.expectEqual(@as(i128, 10), try intOf(ctx, "slice[0]"));
            try testing.expectEqual(@as(i128, 30), try intOf(ctx, "slice[2]"));
            try testing.expectEqual(@as(i128, 3), try intOf(ctx, "slice.len"));
            try testing.expectError(error.IndexOutOfBounds, intOf(ctx, "slice[3]"));
        }
    }.body);
}

test "pointers to aggregates are followed before indexing, not strided over" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            // Striding a `*[4]i32` by the size of the array instead of the
            // element gives a wrong address that still reads fine — the failure
            // mode with no symptom.
            try testing.expectEqual(@as(i128, 10), try intOf(ctx, "arr_ptr[0]"));
            try testing.expectEqual(@as(i128, 30), try intOf(ctx, "arr_ptr[2]"));
            try testing.expectError(error.IndexOutOfBounds, intOf(ctx, "arr_ptr[4]"));
            // Through a pointer to a slice, the bounds check still comes from
            // the slice's own len.
            try testing.expectEqual(@as(i128, 20), try intOf(ctx, "slice_ptr[1]"));
            try testing.expectError(error.IndexOutOfBounds, intOf(ctx, "slice_ptr[3]"));
            try testing.expectEqual(@as(i128, 3), try intOf(ctx, "slice_ptr.len"));
        }
    }.body);
}

test "a tagged union's variant is reachable, but only the active one" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            // `shape` holds the `point` variant.
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "shape.point.x"));
            try testing.expectEqual(@as(i128, 6), try intOf(ctx, "shape.point.y"));
            // The same bytes are a valid `square` (5). Returning it would be a
            // plausible answer about a variant that is not there.
            try testing.expectError(error.InactiveVariant, intOf(ctx, "shape.square"));
            // The tag itself is an ordinary member and stays readable.
            try testing.expectEqual(@as(i128, 1), try intOf(ctx, "shape.tag"));
            try testing.expectError(error.NoSuchField, intOf(ctx, "shape.triangle"));
        }
    }.body);
}

test "optionals: unwrapping null is an error, never the stale payload" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "maybe.?.x"));
            try testing.expectEqual(@as(i128, 5), try intOf(ctx, "maybe.x"));
            // `nothing` holds { 9, 9 } behind a cleared flag. Returning 9 would
            // be a plausible, wrong answer — the most expensive kind.
            try testing.expectError(error.OptionalIsNull, intOf(ctx, "nothing.?.x"));
            try testing.expectError(error.OptionalIsNull, intOf(ctx, "nothing.x"));
        }
    }.body);
}

test "error unions: the payload is only reachable when there is no error" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(@as(i128, 42), try intOf(ctx, "ok.payload"));
            try testing.expectEqual(@as(i128, 42), try intOf(ctx, "ok.?"));
            // `bad` carries error 7 and a leftover payload of 99.
            try testing.expectError(error.OptionalIsNull, intOf(ctx, "bad.?"));
        }
    }.body);
}

test "floats, and mixing them with integers" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            const half = try evaluate(ctx, "ratio");
            try testing.expect(half == .lvalue);
            // Comparisons are where floats actually get used in a debugger.
            try testing.expectEqual(Result{ .boolean = true }, try evaluate(ctx, "ratio > 0.25"));
            try testing.expectEqual(Result{ .boolean = false }, try evaluate(ctx, "ratio > 2"));
            try testing.expectEqual(Result{ .float = 1.0 }, try evaluate(ctx, "ratio + 0.5"));
            try testing.expectEqual(Result{ .float = 1.5 }, try evaluate(ctx, "ratio * 3"));
            // A float in an integer context is refused rather than truncated.
            try testing.expectError(error.NotANumber, intOf(ctx, "arr[ratio]"));
        }
    }.body);
}

test "comparisons and boolean negation" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(Result{ .boolean = true }, try evaluate(ctx, "p.x == 7"));
            try testing.expectEqual(Result{ .boolean = false }, try evaluate(ctx, "p.x != 7"));
            try testing.expectEqual(Result{ .boolean = true }, try evaluate(ctx, "p.y < 0"));
            try testing.expectEqual(Result{ .boolean = true }, try evaluate(ctx, "slice.len >= 3"));
            try testing.expectEqual(Result{ .boolean = false }, try evaluate(ctx, "!flag"));
            // Chained comparison is rejected instead of evaluating as
            // `(a < b) < c`, which is never what anybody means.
            try testing.expectError(error.TrailingTokens, evaluate(ctx, "1 < 2 < 3"));
        }
    }.body);
}

test "address-of yields an address, and a temporary has none" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectEqual(@as(i128, fake_base), try intOf(ctx, "&p"));
            try testing.expectEqual(@as(i128, fake_base + 4), try intOf(ctx, "&p.y"));
            try testing.expectError(error.NoAddress, intOf(ctx, "&(1 + 2)"));
        }
    }.body);
}

test "hostile input is rejected, not guessed at" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            try testing.expectError(error.UnexpectedEnd, evaluate(ctx, ""));
            try testing.expectError(error.UnexpectedEnd, evaluate(ctx, "   "));
            try testing.expectError(error.UnexpectedEnd, evaluate(ctx, "1 +"));
            // `*3` parses fine — prefix star is a dereference — and fails on
            // the thing that is actually wrong: a number has no type to follow.
            try testing.expectError(error.NotAPointer, evaluate(ctx, "* 3"));
            try testing.expectError(error.UnexpectedEnd, evaluate(ctx, "(1"));
            try testing.expectError(error.TrailingTokens, evaluate(ctx, "1 2"));
            try testing.expectError(error.UnexpectedCharacter, evaluate(ctx, "1 @ 2"));
            try testing.expectError(error.UnknownIdentifier, evaluate(ctx, "nope"));
            try testing.expectError(error.NoSuchField, evaluate(ctx, "p.z"));
            try testing.expectError(error.NotAStruct, evaluate(ctx, "p.x.y"));
            try testing.expectError(error.NotIndexable, evaluate(ctx, "p[0]"));
            try testing.expectError(error.NotAPointer, evaluate(ctx, "*p.x"));
            try testing.expectError(error.NotANumber, intOf(ctx, "p"));

            // Division and modulo by zero: a debugger must answer, not crash.
            try testing.expectError(error.DivisionByZero, evaluate(ctx, "1 / 0"));
            try testing.expectError(error.DivisionByZero, evaluate(ctx, "1 % 0"));
            try testing.expectError(error.DivisionByZero, evaluate(ctx, "p.x / (3 - 3)"));

            // Overflow is reported, not wrapped: a wrapped answer to a question
            // about the program is a lie.
            try testing.expectError(error.NumberOutOfRange, evaluate(ctx, "170141183460469231731687303715884105728"));
            const max = "170141183460469231731687303715884105727"; // maxInt(i128)
            try testing.expectError(error.ArithmeticOverflow, evaluate(ctx, max ++ " + 1"));
            try testing.expectError(error.ArithmeticOverflow, evaluate(ctx, max ++ " * 2"));

            // Following a pointer into unmapped memory fails instead of
            // printing whatever was already in the read buffer.
            try testing.expectError(error.ReadFailed, intOf(ctx, "wild.x"));
            try testing.expectError(error.ReadFailed, intOf(ctx, "arr[0] + wild.y"));
        }
    }.body);
}

test "deeply nested expressions hit a depth cap instead of the stack" {
    try withFake(struct {
        fn body(ctx: Context) anyerror!void {
            // 200 unary minuses. Without a cap this recurses until the stack
            // gives out, which in a debugger takes the session with it.
            var buffer: [256]u8 = undefined;
            @memset(buffer[0..200], '-');
            buffer[200] = '1';
            try testing.expectError(error.ExpressionTooDeep, evaluate(ctx, buffer[0..201]));
        }
    }.body);
}
