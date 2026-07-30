//! x86-64 instruction **length** decoding, and just enough classification to
//! answer the two questions the debugger keeps having to guess at.
//!
//! WHY A LEAF MODULE WITH NO IMPORTS. Both consumers need it and they are on
//! opposite sides of the layering: `core/Debugger.zig` (is this instruction a
//! `call`?) and `symbols/Unwind.zig` (are we inside an epilogue?). A decoder living
//! in either would make one of them import the other's layer, so it lives above
//! both and depends on nothing but `std`.
//!
//! WHY LENGTH AND NOT A DISASSEMBLER. Everything blocked on "we cannot decode
//! instructions" is blocked on *length* and a handful of opcode identities, not on
//! printing operands:
//!
//!   - the `.pdata` epilogue gap: Windows recognises an epilogue by walking forward
//!     from rip over `add rsp,N` / `lea rsp,[..]` / `pop reg` / `ret` / `jmp`, which
//!     needs lengths and those five identities;
//!   - `Debugger.stepLine`: telling a `call` from a `push` is one opcode test once
//!     the instruction can be found at all.
//!
//! Mnemonics and operands are a separate, larger job (a `disas` command), and
//! nothing above is waiting on them.
//!
//! THE RULE. An instruction this file cannot measure returns **null**, never a
//! guessed length. A wrong length is not a wrong answer about one instruction: the
//! caller walks forward, so every instruction after it is decoded from the middle of
//! the previous one. That is the same failure mode as a mis-measured DWARF form (see
//! `DwarfInfo`), and it produces an epilogue "recognised" in the middle of ordinary
//! code — which would unwind a frame that is not being torn down.

const std = @import("std");

/// The architectural maximum. Not a buffer size chosen for comfort: the decoder
/// refuses anything longer, and so does the CPU.
pub const max_length = 15;

/// What the callers need to know about an instruction, beyond how long it is.
///
/// Deliberately coarse. These are exactly the identities the two consumers test for;
/// anything else is `.other`, because a category nobody reads is a category nobody
/// keeps correct.
pub const Kind = enum {
    /// `call rel32`, `call r/m64`. The one `stepLine` needs.
    call,
    /// `ret`, `ret imm16`.
    ret,
    /// Any `jmp`, near or short, direct or indirect. An epilogue can end in one
    /// (a tail call), and so can the middle of a function.
    jmp,
    /// A conditional branch. Told apart from `jmp` because an epilogue never
    /// contains one, and that is the cheapest way to know a forward walk has left
    /// the epilogue.
    jcc,
    push,
    pop,
    /// `add rsp, imm` / `sub rsp, imm`, which is how a frame is torn down or set up.
    /// The register is checked, so `add rax, 8` is `.other`.
    rsp_adjust,
    /// `lea rsp, [reg + disp]`, one of the ways a frame is restored.
    lea_rsp,
    /// `mov rsp, reg`. **The one Zig actually emits** — `objdump` of `main.add`
    /// shows `mov %rbp,%rsp` / `pop %rbp` / `ret`, not a `lea`. Worth its own kind
    /// rather than folded into `lea_rsp`, because the source is a whole register
    /// value and not a register plus a displacement.
    rsp_from_reg,
    /// `int3`. Worth its own kind because the debugger plants them, and a forward
    /// walk that meets one is looking at its own breakpoint rather than at the
    /// program's code.
    int3,
    /// `nop`, including the multi-byte forms used for alignment. Padding between
    /// functions is made of these.
    nop,
    other,
};

/// Operand width, in bytes. The value is the width, so it doubles as the size.
pub const Size = enum(u8) {
    byte = 1,
    word = 2,
    dword = 4,
    qword = 8,
    /// An XMM register or a 16-byte memory operand. The register *file* is a
    /// different one — `reg = 3` at this size is xmm3, not rbx — which is fine
    /// here because the size is part of the operand and the name lookup keys on
    /// both.
    xmm = 16,
    /// The 256-bit form, which VEX.L selects.
    ymm = 32,
};

/// One operand, as far as printing it needs.
///
/// Only what a listing shows. There is no attempt to model what an instruction
/// *does* with an operand — a disassembler that also knew that would be an emulator,
/// and nothing here wants one.
pub const Operand = union(enum) {
    none,
    reg: struct { reg: u4, size: Size },
    mem: Mem,
    imm: i64,
    /// A branch target, already turned into an absolute address. Resolved here
    /// rather than printed as `+0x1f` because the useful question at a `call` is
    /// *what* is being called, and the caller can look an address up in the symbol
    /// tables — a displacement it would have to add up by hand cannot.
    target: u64,

    pub const Mem = struct {
        base: ?u4 = null,
        index: ?u4 = null,
        scale: u8 = 1,
        disp: i32 = 0,
        size: Size = .qword,
        /// `[rip + disp]`. Kept as its own flag rather than as `base = rip`, because
        /// rip is not in the register file and printing it as one would put a
        /// general-purpose register's name on it.
        rip_relative: bool = false,
        /// The absolute address a rip-relative operand resolves to. Needs the
        /// instruction's own address *and length*, which is why it is filled in at
        /// the end of the decode and not where the ModRM is read.
        rip_target: u64 = 0,
    };
};

pub const Insn = struct {
    length: u8,
    kind: Kind,
    /// The instruction's name, or **null when it can be measured but not named**.
    ///
    /// The two are separate answers on purpose. Length is what the unwinder and the
    /// stepper need and it is known for far more opcodes than this file bothers to
    /// name; a listing can print the bytes of an instruction it cannot name and stay
    /// correctly aligned, which is strictly more useful than refusing the whole line.
    /// Naming one wrongly is the thing that must not happen.
    mnemonic: ?[]const u8 = null,
    ops: [2]Operand = .{ .none, .none },
    /// A third operand, which only VEX-encoded instructions have: `vaddsd
    /// xmm0, xmm1, xmm2` names two sources. A separate field rather than
    /// `[3]Operand` because every legacy instruction has at most two and the
    /// construction sites say so in their shape.
    op3: Operand = .none,
    /// VEX-encoded. The mnemonic tables are shared with the legacy forms, so
    /// the printer adds the `v` — `vmulsd`, not `mulsd` — from this flag.
    vex: bool = false,
    /// For `rsp_adjust`: the signed amount rsp moves. Zero for everything else.
    ///
    /// Signed so `sub rsp, 8` and `add rsp, -8` are the same fact, which is what an
    /// epilogue walker wants — it is undoing stack motion, not matching mnemonics.
    rsp_delta: i64 = 0,
    /// The register the instruction names, in the **encoding order** — which is
    /// `rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8..r15`, the same order
    /// `Unwind.Reg` uses, so it indexes a register file directly with no
    /// translation table to get backwards.
    ///
    /// Set for `.pop` (which register is restored), `.rsp_from_reg` and `.lea_rsp`
    /// (the source). Null on `.lea_rsp` means the addressing form is not a simple
    /// `[base + disp]` — a SIB or a rip-relative one — and there is nothing a
    /// caller could simulate from it.
    reg: ?u4 = null,
    /// For `.lea_rsp`: the displacement added to `reg`.
    disp: i32 = 0,
};

/// Decode the instruction at the start of `bytes`, or null when it cannot be
/// measured.
///
/// `bytes` may be shorter than the instruction, in which case the answer is null:
/// "there is not enough here to know" and "this is not an instruction" lead to the
/// same caution, and distinguishing them would let a caller act on a partial read.
pub fn decode(bytes: []const u8) ?Insn {
    return decodeAt(bytes, 0);
}

/// Decode, knowing where the instruction lives.
///
/// The address is only needed to resolve the two things measured *from the end of the
/// instruction*: a branch displacement and a rip-relative operand. Both are relative
/// to the next instruction, not to this one's start, which is the classic off-by-one
/// in a disassembler — and it produces a target that is a few bytes into the right
/// neighbourhood, so it looks plausible.
pub fn decodeAt(bytes: []const u8, address: u64) ?Insn {
    var d: Decoder = .{ .bytes = bytes, .address = address };
    return d.run() catch null;
}

/// Just the length. The common case, and it reads better at the call sites that do
/// not care what the instruction is.
pub fn length(bytes: []const u8) ?u8 {
    const insn = decode(bytes) orelse return null;
    return insn.length;
}

/// The eight arithmetic families, in the order the opcode's `op >> 3` field counts
/// them. That is also the order ModRM.reg selects them in the group-1 opcodes
/// (0x80/0x81/0x83), so one table serves both — and out of order it would print
/// `sub` for an `add`, a listing that reads perfectly and lies.
const arithmetic_names = [8][]const u8{
    "add", "or", "adc", "sbb", "and", "sub", "xor", "cmp",
};

/// Condition-code suffixes, in encoding order. `jcc`, `setcc` and `cmovcc` share it.
///
/// The synonyms are the ones a compiler's own listing shows — `ne` rather than `nz`,
/// `ge` rather than `nl` — so this file's output can be compared against `objdump` by
/// eye without translating in your head, which is how its correctness gets checked.
const condition_names = [16][]const u8{
    "o", "no", "b",  "ae", "e", "ne", "be", "a",
    "s", "ns", "p",  "np", "l", "ge", "le", "g",
};

/// Group 3 (`0xf6`/`0xf7`), selected by ModRM.reg.
const group3_names = [8][]const u8{
    "test", "test", "not", "neg", "mul", "imul", "div", "idiv",
};

/// The shift group (`0xc0`/`0xc1`/`0xd0`-`0xd3`), selected by ModRM.reg. Slot 6 is
/// unassigned, and named as such rather than guessed at.
const shift_names = [8][]const u8{
    "rol", "ror", "rcl", "rcr", "shl", "shr", "?", "sar",
};

/// `jo`, `jne`, `jge`… Built at comptime so the strings are static and nothing has to
/// concatenate at run time — a disassembler that allocated to name an instruction
/// would need an allocator on a path that has none.
const jump_names = blk: {
    var names: [16][]const u8 = undefined;
    for (condition_names, 0..) |suffix, i| names[i] = "j" ++ suffix;
    break :blk names;
};

fn jumpName(cc: u4) []const u8 {
    return jump_names[cc];
}

/// The same for a given prefix: `setne`, `cmovge`.
fn conditionalName(comptime prefix: []const u8, cc: u4) []const u8 {
    const names = comptime blk: {
        var built: [16][]const u8 = undefined;
        for (condition_names, 0..) |suffix, i| built[i] = prefix ++ suffix;
        break :blk built;
    };
    return names[cc];
}

const Error = error{
    /// Not enough bytes, or a form this decoder does not measure.
    Undecodable,
};

/// Operand-size state, which is what decides how wide an immediate is.
const OperandSize = enum { word, dword, qword };

const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,
    /// Where this instruction begins in the debuggee. Zero when the caller only
    /// wants a length, in which case the targets it produces are meaningless — and
    /// harmless, because nothing reads them.
    address: u64 = 0,

    /// 0x66. Also a mandatory prefix for whole SSE opcode families, which is why it
    /// is recorded rather than acted on immediately.
    operand_size_override: bool = false,
    /// 0x67. Changes an address-size, not an operand-size — and it changes the
    /// *displacement* rules in 16-bit modes only, which 64-bit code never uses.
    address_size_override: bool = false,
    rex_w: bool = false,
    /// REX.R and REX.B: the high bit of the ModRM `reg` and `rm` fields.
    ///
    /// FOUND EXTENDING THIS FILE, and it was already wrong in the committed version:
    /// the tests for "is this rsp" were `rm == 4` and `reg == 4` with no regard for
    /// these bits. With REX.B set, `rm == 4` is **r12**, not rsp — so `add r12, 8`
    /// was reported as a stack adjustment and `lea r12, [..]` as a frame restore.
    /// Narrow, and exactly the plausible-and-wrong kind: an epilogue walker would
    /// have undone a frame on the strength of an instruction that touches no stack.
    rex_r: bool = false,
    rex_b: bool = false,
    /// REX.X, the high bit of a SIB *index*. Needed only for printing — no length
    /// depends on it — which is why it went untracked until there was a listing.
    rex_x: bool = false,
    /// Any of 0xf2 / 0xf3. Recorded because they select SSE opcodes, and because
    /// 0xf3 is also `rep`.
    repeat_prefix: ?u8 = null,
    /// EVEX rather than plain VEX, which matters for one thing only: a one-byte
    /// displacement is *compressed* (scaled by the operand size), and printing
    /// it unscaled shows `[rbp - 0x8]` for a `[rbp - 0x40]`.
    evex: bool = false,
    /// The name (never the length) is withheld: some feature of the encoding —
    /// a mask, a zmm register, a compressed displacement — cannot be printed
    /// truthfully by this listing, and half the truth reads as all of it.
    suppress_name: bool = false,
    /// A VEX prefix was decoded. Its fields land in the REX flags and the
    /// prefix state above — VEX *is* those prefixes, compressed — plus the two
    /// below, which have no legacy equivalent.
    vex: bool = false,
    /// VEX.vvvv as encoded — **ones-complemented**, so 15 is how "unused" is
    /// spelled and the register itself is `~vex_vvvv`. Stored raw rather than
    /// decoded because the two questions need different forms: "is this a
    /// valid no-vvvv encoding" tests the raw bits against 15, while xmm0 as a
    /// real operand *also* decodes from 15 — whether vvvv is an operand at all
    /// is the opcode's property, never the value's.
    vex_vvvv: u4 = 15,
    /// VEX.L: 256-bit ymm operands rather than 128-bit xmm.
    vex_l: bool = false,

    fn remaining(self: Decoder) usize {
        return self.bytes.len - self.pos;
    }

    fn peek(self: Decoder) Error!u8 {
        if (self.pos >= self.bytes.len) return error.Undecodable;
        return self.bytes[self.pos];
    }

    fn next(self: *Decoder) Error!u8 {
        const byte = try self.peek();
        self.pos += 1;
        return byte;
    }

    fn skip(self: *Decoder, n: usize) Error!void {
        if (n > self.remaining()) return error.Undecodable;
        self.pos += n;
    }

    /// A signed immediate of `n` bytes, for the one case where the value matters.
    fn signedImmediate(self: *Decoder, n: usize) Error!i64 {
        if (n > self.remaining()) return error.Undecodable;
        const raw = self.bytes[self.pos..][0..n];
        self.pos += n;
        return switch (n) {
            1 => @as(i8, @bitCast(raw[0])),
            2 => std.mem.readInt(i16, raw[0..2], .little),
            4 => std.mem.readInt(i32, raw[0..4], .little),
            8 => std.mem.readInt(i64, raw[0..8], .little),
            else => error.Undecodable,
        };
    }

    fn operandSize(self: Decoder) OperandSize {
        // REX.W wins over 0x66, which is the whole reason both are tracked rather
        // than collapsed into one flag.
        if (self.rex_w) return .qword;
        if (self.operand_size_override) return .word;
        return .dword;
    }

    /// Width of an immediate that follows the operand size, where a 64-bit operand
    /// still takes a 32-bit immediate (sign-extended). Getting *that* backwards adds
    /// four bytes to the length of every `add rsp, imm32` in a prologue.
    fn immediateWidth(self: Decoder) usize {
        return switch (self.operandSize()) {
            .word => 2,
            .dword, .qword => 4,
        };
    }

    fn run(self: *Decoder) Error!Insn {
        try self.prefixes();
        const first = try self.next();
        const decoded = try self.opcode(first);
        if (self.pos > max_length) return error.Undecodable;
        const total: u8 = @intCast(self.pos);

        // Both relative forms are measured from the byte *after* the instruction, so
        // neither can be resolved until the length is final. Doing it where the
        // displacement is read is the classic off-by-one here, and it lands a few
        // bytes into the right neighbourhood — plausible, and wrong.
        const after = self.address +% total;
        var ops = decoded.ops;
        var op3 = decoded.op3;
        var all = [_]*Operand{ &ops[0], &ops[1], &op3 };
        for (&all) |operand| switch (operand.*) {
            .target => |relative| operand.* = .{ .target = after +% relative },
            .mem => |*memory| if (memory.rip_relative) {
                memory.rip_target = after +% @as(u64, @bitCast(@as(i64, memory.disp)));
            },
            else => {},
        };

        return .{
            .length = total,
            .kind = decoded.kind,
            .rsp_delta = decoded.rsp_delta,
            .reg = decoded.reg,
            .disp = decoded.disp,
            .mnemonic = if (self.suppress_name) null else decoded.mnemonic,
            .ops = if (self.suppress_name) .{ .none, .none } else ops,
            .op3 = if (self.suppress_name) .none else op3,
            .vex = self.vex,
        };
    }

    /// Legacy prefixes, then REX. Order matters only in that REX must be **last**:
    /// a REX byte followed by another prefix is not a REX byte at all, it is
    /// ignored, and treating it as one would drop REX.W and halve an immediate.
    fn prefixes(self: *Decoder) Error!void {
        while (true) {
            const byte = try self.peek();
            switch (byte) {
                0x66 => self.operand_size_override = true,
                0x67 => self.address_size_override = true,
                0xf2, 0xf3 => self.repeat_prefix = byte,
                // Segment overrides and lock. They change no length.
                0x2e, 0x36, 0x3e, 0x26, 0x64, 0x65, 0xf0 => {},
                0x40...0x4f => {
                    // REX. Consumed here, and the loop *stops*: anything after it is
                    // the opcode.
                    self.rex_w = byte & 0x8 != 0;
                    self.rex_r = byte & 0x4 != 0;
                    self.rex_x = byte & 0x2 != 0;
                    self.rex_b = byte & 0x1 != 0;
                    self.pos += 1;
                    return;
                },
                else => return,
            }
            self.pos += 1;
            // A pathological run of prefixes is not a real instruction, and it must
            // not run off the end of the buffer either.
            if (self.pos > max_length) return error.Undecodable;
        }
    }

    const Decoded = struct {
        kind: Kind,
        rsp_delta: i64 = 0,
        reg: ?u4 = null,
        disp: i32 = 0,
        mnemonic: ?[]const u8 = null,
        ops: [2]Operand = .{ .none, .none },
        op3: Operand = .none,
    };

    /// The operand size a general-purpose instruction is working at.
    fn size(self: Decoder) Size {
        return switch (self.operandSize()) {
            .word => .word,
            .dword => .dword,
            .qword => .qword,
        };
    }

    fn regOp(self: Decoder, field: u3, high: bool, width: Size) Operand {
        return .{ .reg = .{ .reg = self.wideRegister(field, high), .size = width } };
    }

    /// The `r/m` half of a ModRM as an operand: a register when `mod == 3`, memory
    /// otherwise.
    fn rmOp(self: Decoder, rm: ModRm, width: Size) Operand {
        if (rm.mod == 3) return self.regOp(rm.rm, self.rex_b, width);
        return .{ .mem = .{
            .base = rm.printed_base,
            .index = rm.index,
            .scale = rm.scale,
            .disp = rm.disp,
            .size = width,
            .rip_relative = rm.rip_relative,
        } };
    }

    /// A relative branch displacement, stored as the *offset* for `run` to turn into
    /// an absolute address once the length is known.
    fn relativeOp(displacement: i64) Operand {
        return .{ .target = @bitCast(displacement) };
    }

    /// A three-bit register field widened by its REX bit.
    fn wideRegister(self: Decoder, field: u3, high: bool) u4 {
        _ = self;
        return @as(u4, field) | (@as(u4, @intFromBool(high)) << 3);
    }

    /// Is this field naming rsp?
    ///
    /// Only when its REX bit is clear: with it set the same three bits name r12.
    /// `high` is REX.R for a `reg` field and REX.B for an `rm` one — REX.X extends a
    /// SIB *index* and never these, which is the pairing to get right.
    fn isRsp(self: Decoder, field: u3, high: bool) bool {
        _ = self;
        return field == 4 and !high;
    }

    fn opcode(self: *Decoder, op: u8) Error!Decoded {
        switch (op) {
            // ---- the identities the callers ask about ----

            // `call rel32`.
            0xe8 => {
                const rel = try self.signedImmediate(4);
                return .{ .kind = .call, .mnemonic = "call", .ops = .{ relativeOp(rel), .none } };
            },
            // `jmp rel32`, `jmp rel8`.
            0xe9 => {
                const rel = try self.signedImmediate(4);
                return .{ .kind = .jmp, .mnemonic = "jmp", .ops = .{ relativeOp(rel), .none } };
            },
            0xeb => {
                const rel = try self.signedImmediate(1);
                return .{ .kind = .jmp, .mnemonic = "jmp", .ops = .{ relativeOp(rel), .none } };
            },
            // `jcc rel8`.
            0x70...0x7f => {
                const rel = try self.signedImmediate(1);
                return .{
                    .kind = .jcc,
                    .mnemonic = jumpName(@truncate(op)),
                    .ops = .{ relativeOp(rel), .none },
                };
            },
            // `ret`, `ret imm16`.
            0xc3 => return .{ .kind = .ret, .mnemonic = "ret" },
            0xc2 => {
                const value = try self.signedImmediate(2);
                return .{ .kind = .ret, .mnemonic = "ret", .ops = .{ .{ .imm = value }, .none } };
            },
            0xc9 => return .{ .kind = .other, .mnemonic = "leave" },
            0xcc => return .{ .kind = .int3, .mnemonic = "int3" },
            0x90 => return .{ .kind = .nop, .mnemonic = "nop" },
            0x98 => return .{ .kind = .other, .mnemonic = if (self.rex_w) "cdqe" else "cwde" },
            0x99 => return .{ .kind = .other, .mnemonic = if (self.rex_w) "cqo" else "cdq" },

            // `push r64` / `pop r64`, the register in the low three bits — extended
            // to four by REX.B, which is what makes `pop r12` different from
            // `pop rsp`.
            0x50...0x57, 0x58...0x5f => {
                const popping = op >= 0x58;
                const register = self.wideRegister(@truncate(op - (if (popping) @as(u8, 0x58) else 0x50)), self.rex_b);
                return .{
                    .kind = if (popping) .pop else .push,
                    .reg = register,
                    .mnemonic = if (popping) "pop" else "push",
                    // Always 64-bit: there is no 32-bit push in long mode, and
                    // printing `eax` here would name a register the instruction does
                    // not touch the whole of.
                    .ops = .{ .{ .reg = .{ .reg = register, .size = .qword } }, .none },
                };
            },
            // `push imm8` / `push imm32`.
            0x6a => {
                const value = try self.signedImmediate(1);
                return .{ .kind = .push, .mnemonic = "push", .ops = .{ .{ .imm = value }, .none } };
            },
            0x68 => {
                const value = try self.signedImmediate(self.immediateWidth());
                return .{ .kind = .push, .mnemonic = "push", .ops = .{ .{ .imm = value }, .none } };
            },

            // `lea r64, m`. Only `lea rsp, [..]` is interesting, and only the
            // *destination* register decides that — which is in ModRM.reg, not in
            // the memory operand.
            0x8d => {
                const rm = try self.modrm();
                const width = self.size();
                // Named either way: an ordinary `lea` is still an `lea` in a listing.
                // Only the *kind* is about rsp.
                if (!self.isRsp(rm.reg, self.rex_r) or !self.rex_w) return .{
                    .kind = .other,
                    .mnemonic = "lea",
                    .ops = .{ self.regOp(rm.reg, self.rex_r, width), self.rmOp(rm, width) },
                };
                // `[base + disp]` is the only form a caller can simulate. A SIB or a
                // rip-relative operand leaves `reg` null, and refusing to simulate is
                // the point: `lea rsp, [rax + rbx*8]` moves the stack somewhere no
                // single register plus constant describes.
                return .{
                    .kind = .lea_rsp,
                    .reg = rm.base,
                    .disp = rm.disp,
                    .mnemonic = "lea",
                    .ops = .{ self.regOp(rm.reg, self.rex_r, .qword), self.rmOp(rm, .qword) },
                };
            },

            // `mov r/m64, r64`. Only `mov rsp, reg` matters, and it is the epilogue
            // Zig actually emits — see the note on `Kind.rsp_from_reg`. The
            // destination is the *rm* field here and the source is *reg*, which is
            // the opposite of how the mnemonic reads.
            0x89 => {
                const rm = try self.modrm();
                const width = self.size();
                const ops: [2]Operand = .{
                    self.rmOp(rm, width),
                    self.regOp(rm.reg, self.rex_r, width),
                };
                const to_rsp = rm.mod == 3 and self.isRsp(rm.rm, self.rex_b) and self.rex_w;
                if (!to_rsp) return .{ .kind = .other, .mnemonic = "mov", .ops = ops };
                return .{
                    .kind = .rsp_from_reg,
                    .reg = self.wideRegister(rm.reg, self.rex_r),
                    .mnemonic = "mov",
                    .ops = ops,
                };
            },

            // Group 1 with an immediate: `add`/`or`/`adc`/`sbb`/`and`/`sub`/`xor`/
            // `cmp` on r/m. ModRM.reg selects which, and reg 0 is add, 5 is sub.
            0x81, 0x83 => {
                const rm = try self.modrm();
                const width: usize = if (op == 0x83) 1 else self.immediateWidth();
                const value = try self.signedImmediate(width);
                // Only a *register* rsp destination is a stack adjustment. `add
                // [rsp], 8` writes memory and moves nothing.
                const targets_rsp = rm.mod == 3 and self.isRsp(rm.rm, self.rex_b) and self.rex_w;
                // ModRM.reg selects the family here, using the same table and the same
                // order as the one-byte arithmetic opcodes above.
                const name = arithmetic_names[rm.reg];
                // Both 0x81 and 0x83 operate at the operand size; only the immediate's
                // *width* differs between them, and that is already accounted for.
                const ops: [2]Operand = .{ self.rmOp(rm, self.size()), .{ .imm = value } };
                if (!targets_rsp) return .{ .kind = .other, .mnemonic = name, .ops = ops };
                return switch (rm.reg) {
                    0 => .{ .kind = .rsp_adjust, .rsp_delta = value, .mnemonic = name, .ops = ops },
                    5 => .{ .kind = .rsp_adjust, .rsp_delta = -value, .mnemonic = name, .ops = ops },
                    else => .{ .kind = .other, .mnemonic = name, .ops = ops },
                };
            },

            // Group 5: `inc`/`dec`/`call`/`jmp`/`push` on r/m. ModRM.reg is the
            // selector, and this is where an indirect `call [rip+disp]` lives —
            // which is most calls in position-independent code, so getting it into
            // `.other` would make `stepLine` blind to exactly the common case.
            0xff => {
                const rm = try self.modrm();
                const width = self.size();
                // An indirect `call`/`jmp` is always through a 64-bit operand in long
                // mode, whatever the operand size says — printing `dword [rip+..]` for
                // one would name half of what is read.
                const branch = self.rmOp(rm, .qword);
                const wide = self.rmOp(rm, width);
                return switch (rm.reg) {
                    0 => .{ .kind = .other, .mnemonic = "inc", .ops = .{ wide, .none } },
                    1 => .{ .kind = .other, .mnemonic = "dec", .ops = .{ wide, .none } },
                    2, 3 => .{ .kind = .call, .mnemonic = "call", .ops = .{ branch, .none } },
                    4, 5 => .{ .kind = .jmp, .mnemonic = "jmp", .ops = .{ branch, .none } },
                    6 => .{ .kind = .push, .mnemonic = "push", .ops = .{ branch, .none } },
                    else => .{ .kind = .other },
                };
            },

            // ---- the arithmetic families, which share one shape ----

            // `add`/`or`/`adc`/`sbb`/`and`/`sub`/`xor`/`cmp`. Eight families of six
            // opcodes, and the low three bits say which of the six forms — so this is
            // one case computing a name rather than forty-eight hand-written ones,
            // and the *encoding* is the thing being relied on instead of a table
            // somebody has to keep aligned.
            0x00...0x05,
            0x08...0x0d,
            0x10...0x15,
            0x18...0x1d,
            0x20...0x25,
            0x28...0x2d,
            0x30...0x35,
            0x38...0x3d,
            => {
                const name = arithmetic_names[@as(u3, @truncate(op >> 3))];
                switch (op & 7) {
                    // r/m, r — the byte form and then the wide one.
                    0, 1 => {
                        const width: Size = if (op & 7 == 0) .byte else self.size();
                        const rm = try self.modrm();
                        return .{ .kind = .other, .mnemonic = name, .ops = .{
                            self.rmOp(rm, width),
                            self.regOp(rm.reg, self.rex_r, width),
                        } };
                    },
                    // r, r/m — the same two operands the other way round.
                    2, 3 => {
                        const width: Size = if (op & 7 == 2) .byte else self.size();
                        const rm = try self.modrm();
                        return .{ .kind = .other, .mnemonic = name, .ops = .{
                            self.regOp(rm.reg, self.rex_r, width),
                            self.rmOp(rm, width),
                        } };
                    },
                    // The accumulator forms, with no ModRM at all.
                    4 => {
                        const value = try self.signedImmediate(1);
                        return .{ .kind = .other, .mnemonic = name, .ops = .{
                            .{ .reg = .{ .reg = 0, .size = .byte } },
                            .{ .imm = value },
                        } };
                    },
                    else => {
                        const width = self.size();
                        const value = try self.signedImmediate(self.immediateWidth());
                        return .{ .kind = .other, .mnemonic = name, .ops = .{
                            .{ .reg = .{ .reg = 0, .size = width } },
                            .{ .imm = value },
                        } };
                    },
                }
            },

            // ---- everything else, measured and named where it is worth naming ----

            // `test r/m, r`.
            0x84, 0x85 => {
                const width: Size = if (op == 0x84) .byte else self.size();
                const rm = try self.modrm();
                return .{ .kind = .other, .mnemonic = "test", .ops = .{
                    self.rmOp(rm, width),
                    self.regOp(rm.reg, self.rex_r, width),
                } };
            },
            // `mov` in its four register/memory forms. 0x89 is handled above, where
            // `mov rsp, reg` is picked out of it.
            0x88, 0x8a, 0x8b => {
                const width: Size = if (op == 0x88 or op == 0x8a) .byte else self.size();
                const rm = try self.modrm();
                const to_reg = op == 0x8a or op == 0x8b;
                return .{ .kind = .other, .mnemonic = "mov", .ops = if (to_reg) .{
                    self.regOp(rm.reg, self.rex_r, width),
                    self.rmOp(rm, width),
                } else .{
                    self.rmOp(rm, width),
                    self.regOp(rm.reg, self.rex_r, width),
                } };
            },
            // `movsxd r64, r/m32`: the sign-extending load that makes an `i32` index
            // usable as a 64-bit offset, so it is everywhere in array code.
            0x63 => {
                const rm = try self.modrm();
                return .{ .kind = .other, .mnemonic = "movsxd", .ops = .{
                    self.regOp(rm.reg, self.rex_r, .qword),
                    self.rmOp(rm, .dword),
                } };
            },
            0x8c, 0x8f => {
                _ = try self.modrm();
                return .{ .kind = .other };
            },

            // EVEX (AVX-512). In 64-bit mode 0x62 is never BOUND — measuring
            // it as one (two bytes) is how this listing once decoded a `dec`
            // and a `jnp` out of the middle of a `vcvtusi2sd`. Four prefix
            // bytes, then the standard opcode/ModRM rules; the compressed
            // disp8 changes what a displacement *means* but never its size,
            // so the length is exact even where the name is withheld.
            0x62 => {
                const p0 = try self.next();
                const p1 = try self.next();
                const p2 = try self.next();
                // Fixed bits: P1 bit 2 must be set, P0 bits 2..3 clear.
                if (p1 & 0x04 == 0 or p0 & 0x0c != 0) return error.Undecodable;
                const map: u2 = @truncate(p0);
                self.vex = true;
                self.evex = true;
                self.rex_r = (p0 & 0x80) == 0;
                self.rex_x = (p0 & 0x40) == 0;
                self.rex_b = (p0 & 0x20) == 0;
                self.rex_w = (p1 & 0x80) != 0;
                self.vex_vvvv = @truncate((p1 >> 3) & 0xf);
                self.applyVexPp(@truncate(p1));
                self.vex_l = (p2 & 0x20) != 0;
                // Anything the two-operand printer cannot spell suppresses the
                // *name*, never the length: an opmask (aaa), zeroing (z),
                // embedded broadcast (b), a 512-bit width (L'), or the upper
                // sixteen registers (R̄'/V̄' clear means the extension bit is
                // set). Printing `vmulsd xmm1, ...` for a masked zmm17
                // operation would be a correct-looking lie.
                if (p2 & 0xc7 != 0 // z, L', aaa
                    or p2 & 0x10 != 0 // b
                    or p0 & 0x10 == 0 // R'
                    or p2 & 0x08 == 0) // V'
                    self.suppress_name = true;
                return switch (map) {
                    1 => self.twoByte(),
                    2 => {
                        _ = try self.next();
                        _ = try self.modrm();
                        return .{ .kind = .other };
                    },
                    3 => {
                        _ = try self.next();
                        _ = try self.modrm();
                        try self.skip(1);
                        return .{ .kind = .other };
                    },
                    else => error.Undecodable,
                };
            },

            0xa8 => {
                try self.skip(1);
                return .{ .kind = .other };
            },
            0xa9 => {
                try self.skip(self.immediateWidth());
                return .{ .kind = .other };
            },

            // `mov r/m8, imm8` and `mov r/m, imm32`.
            0xc6, 0xc7 => {
                const width: Size = if (op == 0xc6) .byte else self.size();
                const rm = try self.modrm();
                const value = try self.signedImmediate(if (op == 0xc6) 1 else self.immediateWidth());
                return .{ .kind = .other, .mnemonic = "mov", .ops = .{
                    self.rmOp(rm, width),
                    .{ .imm = value },
                } };
            },
            // Group 1's byte form: the same eight families, an 8-bit operand.
            0x80 => {
                const rm = try self.modrm();
                const value = try self.signedImmediate(1);
                return .{ .kind = .other, .mnemonic = arithmetic_names[rm.reg], .ops = .{
                    self.rmOp(rm, .byte),
                    .{ .imm = value },
                } };
            },
            // The shift group with an imm8 count.
            0xc0, 0xc1 => {
                const width: Size = if (op == 0xc0) .byte else self.size();
                const rm = try self.modrm();
                const value = try self.signedImmediate(1);
                return .{ .kind = .other, .mnemonic = shift_names[rm.reg], .ops = .{
                    self.rmOp(rm, width),
                    .{ .imm = value },
                } };
            },
            // `imul r, r/m, imm`. Three operands, and only two fit — the immediate is
            // dropped rather than shown in the wrong slot.
            0x6b, 0x69 => {
                const rm = try self.modrm();
                const width = self.size();
                try self.skip(if (op == 0x6b) 1 else self.immediateWidth());
                return .{ .kind = .other, .mnemonic = "imul", .ops = .{
                    self.regOp(rm.reg, self.rex_r, width),
                    self.rmOp(rm, width),
                } };
            },
            // Shift by 1 and by cl. The count operand is implicit in the encoding, so
            // the mnemonic alone is the whole truth for the `,1` form.
            0xd0...0xd3 => {
                const width: Size = if (op == 0xd0 or op == 0xd2) .byte else self.size();
                const rm = try self.modrm();
                return .{ .kind = .other, .mnemonic = shift_names[rm.reg], .ops = .{
                    self.rmOp(rm, width),
                    if (op <= 0xd1) .{ .imm = 1 } else .{ .reg = .{ .reg = 1, .size = .byte } },
                } };
            },
            // Groups 3, 4 and 5's neighbours: `test`/`not`/`neg`/`mul`/`div`, where
            // reg 0 and 1 carry an immediate and the rest do not.
            0xf6, 0xf7 => {
                const width: Size = if (op == 0xf6) .byte else self.size();
                const rm = try self.modrm();
                // Slots 0 and 1 are `test r/m, imm`; the rest take no immediate, and
                // reading one for them would consume the next instruction's first byte.
                const value: ?i64 = if (rm.reg <= 1)
                    try self.signedImmediate(if (op == 0xf6) 1 else self.immediateWidth())
                else
                    null;
                return .{ .kind = .other, .mnemonic = group3_names[rm.reg], .ops = .{
                    self.rmOp(rm, width),
                    if (value) |v| .{ .imm = v } else .none,
                } };
            },
            0xfe => {
                const rm = try self.modrm();
                return .{
                    .kind = .other,
                    .mnemonic = if (rm.reg == 0) "inc" else if (rm.reg == 1) "dec" else null,
                    .ops = .{ self.rmOp(rm, .byte), .none },
                };
            },

            // `mov r8, imm8`, and `mov r64, imm64` — the one place a 64-bit
            // immediate really is eight bytes wide.
            0xb0...0xb7 => {
                const register = self.wideRegister(@truncate(op - 0xb0), self.rex_b);
                const value = try self.signedImmediate(1);
                return .{ .kind = .other, .mnemonic = "mov", .ops = .{
                    .{ .reg = .{ .reg = register, .size = .byte } },
                    .{ .imm = value },
                } };
            },
            0xb8...0xbf => {
                const register = self.wideRegister(@truncate(op - 0xb8), self.rex_b);
                const width = self.size();
                const value = try self.signedImmediate(if (self.rex_w) 8 else self.immediateWidth());
                return .{ .kind = .other, .mnemonic = "mov", .ops = .{
                    .{ .reg = .{ .reg = register, .size = width } },
                    .{ .imm = value },
                } };
            },

            // `xchg eax, r` / `nop` variants and the one-byte no-operand opcodes.
            // 0x98 and 0x99 are named above, so the range is split around them.
            0x91...0x97, 0x9a...0x9f, 0xa4...0xa7, 0xaa...0xaf, 0xf5, 0xf8...0xfd, 0xcb => {
                return .{ .kind = .other };
            },
            // `mov moffs`: an 8-byte absolute address, and the only opcodes where
            // the address-size prefix would change the length.
            0xa0...0xa3 => {
                try self.skip(8);
                return .{ .kind = .other };
            },
            // `loop`/`loopne`/`jcxz` and `in`/`out` with an imm8.
            0xe0...0xe7 => {
                try self.skip(1);
                return .{ .kind = .other };
            },
            0xec...0xef => return .{ .kind = .other },
            // `int imm8`, `int1`, `into`, `iret`.
            0xcd => {
                try self.skip(1);
                return .{ .kind = .other };
            },
            0xce, 0xcf, 0xf1 => return .{ .kind = .other },

            0x0f => return self.twoByte(),

            // VEX. In 64-bit mode 0xc4/0xc5 are unambiguously prefixes (their
            // legacy meanings, LES/LDS, do not exist here). A VEX prefix *is*
            // the REX bits, the mandatory prefix and the 0x0f escape(s) folded
            // into one or two bytes — so decoding it means filling the same
            // state and dispatching into the same tables. The bit worth
            // staring at: R/X/B arrive **inverted**.
            0xc5 => {
                const b = try self.next();
                self.vex = true;
                self.rex_r = (b & 0x80) == 0;
                self.vex_l = (b & 0x04) != 0;
                self.vex_vvvv = @truncate((b >> 3) & 0xf);
                self.applyVexPp(@truncate(b));
                return self.twoByte();
            },
            0xc4 => {
                const b1 = try self.next();
                const map: u5 = @truncate(b1);
                const b2 = try self.next();
                self.vex = true;
                self.rex_r = (b1 & 0x80) == 0;
                self.rex_x = (b1 & 0x40) == 0;
                self.rex_b = (b1 & 0x20) == 0;
                self.rex_w = (b2 & 0x80) != 0;
                self.vex_l = (b2 & 0x04) != 0;
                self.vex_vvvv = @truncate((b2 >> 3) & 0xf);
                self.applyVexPp(@truncate(b2));
                return switch (map) {
                    1 => self.twoByte(),
                    // The 0x0f38/0x0f3a maps: measured (opcode + ModRM, and
                    // 0x3a's carries an imm8), named for nothing yet.
                    2 => {
                        _ = try self.next();
                        _ = try self.modrm();
                        return .{ .kind = .other };
                    },
                    3 => {
                        _ = try self.next();
                        _ = try self.modrm();
                        try self.skip(1);
                        return .{ .kind = .other };
                    },
                    else => error.Undecodable,
                };
            },

            // 0x06/0x07/0x0e/etc are invalid in 64-bit mode. Refused rather
            // than measured as if they were something: a wrong length
            // desynchronises the walk.
            else => return error.Undecodable,
        }
    }

    /// Which of the four mandatory-prefix columns this instruction selects:
    /// none, 0x66, 0xf2, 0xf3. The repeat prefixes win over 0x66 — `f2 66` and
    /// `66 f2` both mean the F2 row — because that is how the hardware breaks
    /// the tie, and naming by the loser prints `mulpd` for a `mulsd`.
    fn ssePrefix(self: Decoder) u2 {
        if (self.repeat_prefix) |p| return if (p == 0xf2) 2 else 3;
        if (self.operand_size_override) return 1;
        return 0;
    }

    /// Set the mandatory-prefix state from a VEX `pp` field, which encodes the
    /// same three prefixes in two bits.
    /// The order is the trap: `10` is F3 and `11` is F2 — *not* numeric
    /// order — and getting it backwards renames every scalar double operation
    /// to its float cousin. Caught by the `vcvtsi2sd` bytes read out of the
    /// release testee.
    fn applyVexPp(self: *Decoder, pp: u2) void {
        switch (pp) {
            0 => {},
            1 => self.operand_size_override = true,
            2 => self.repeat_prefix = 0xf3,
            3 => self.repeat_prefix = 0xf2,
        }
    }

    fn xmmOp(self: Decoder, field: u3, high: bool) Operand {
        const width: Size = if (self.vex_l) .ymm else .xmm;
        return .{ .reg = .{ .reg = self.wideRegister(field, high), .size = width } };
    }

    /// The VEX.vvvv register as an operand — the third one a legacy encoding
    /// does not have. The field is ones-complemented, hence the `~`; reading
    /// it uninverted swaps in the wrong register with total confidence.
    fn vvvvOp(self: Decoder) Operand {
        const width: Size = if (self.vex_l) .ymm else .xmm;
        return .{ .reg = .{ .reg = ~self.vex_vvvv, .size = width } };
    }

    /// The r/m half when the register interpretation is an XMM register:
    /// register-direct at mod 3, memory of `width` bytes otherwise.
    fn xmmRmOp(self: Decoder, rm: ModRm, width: Size) Operand {
        if (rm.mod == 3) return self.xmmOp(rm.rm, self.rex_b);
        return self.rmOp(rm, width);
    }

    /// One 0x0f-escape SSE opcode: a name per mandatory prefix, and how its
    /// operands read. Nulls are combinations this table does not vouch for —
    /// they fall through to the length-only buckets and print `(unknown)`,
    /// which is the file's standing rule: measured is one answer, named is a
    /// stronger one.
    const SseOp = struct {
        /// Indexed by `ssePrefix()`: none, 0x66, 0xf2, 0xf3.
        names: [4]?[]const u8,
        /// `store` swaps the operands (`movaps [mem], xmm1`); `load_i8` carries
        /// a trailing imm8 that is *dropped from the listing* — two operand
        /// slots is what `Insn` has, the same trade `imul r, r/m, imm` already
        /// makes. The length stays exact either way.
        form: enum { load, store, load_i8 } = .load,
        /// Memory-operand width per prefix column. The default matches the
        /// ps/pd/sd/ss families: packed forms read 16 bytes, `sd` 8, `ss` 4.
        /// Entries whose scalar forms are packed anyway (pshuf*, cvtdq2ps...)
        /// override it, because `qword ptr` on a 16-byte read is a lie in
        /// print.
        mem: [4]u8 = .{ 16, 16, 8, 4 },
        /// Whether the VEX form takes a second source in vvvv. This is the
        /// opcode's property, not the encoding's: xmm0 in vvvv and "vvvv
        /// unused" are the same fifteen bits, and only the instruction knows
        /// which. `.yes` are the two-source operations (arithmetic, unpacks,
        /// compares); `.no` are the moves and unary converts, where a set
        /// vvvv is an invalid encoding this table will not put a name on.
        /// The scalar families whose usage varies by prefix (sqrt, cvt, the
        /// movsd register form) are refined in `sseNamed` by opcode.
        vvvv: enum { no, yes } = .no,
        /// VEX forms this table cannot express honestly — movlps/movhps grow
        /// a third operand only in memory forms — are left unnamed under VEX
        /// rather than described with the wrong shape.
        vex_unnamed: bool = false,
    };

    fn sseTable(op: u8) ?SseOp {
        return switch (op) {
            0x10 => .{ .names = .{ "movups", "movupd", "movsd", "movss" } },
            0x11 => .{ .names = .{ "movups", "movupd", "movsd", "movss" }, .form = .store },
            // movddup reads 8 bytes, movsldup all 16.
            0x12 => .{ .names = .{ "movlps", "movlpd", "movddup", "movsldup" }, .mem = .{ 8, 8, 8, 16 }, .vex_unnamed = true },
            0x13 => .{ .names = .{ "movlps", "movlpd", null, null }, .form = .store, .mem = .{ 8, 8, 8, 8 }, .vex_unnamed = true },
            0x14 => .{ .names = .{ "unpcklps", "unpcklpd", null, null } , .vvvv = .yes },
            0x15 => .{ .names = .{ "unpckhps", "unpckhpd", null, null } , .vvvv = .yes },
            0x16 => .{ .names = .{ "movhps", "movhpd", null, "movshdup" }, .mem = .{ 8, 8, 8, 16 }, .vex_unnamed = true },
            0x17 => .{ .names = .{ "movhps", "movhpd", null, null }, .form = .store, .mem = .{ 8, 8, 8, 8 }, .vex_unnamed = true },
            0x28 => .{ .names = .{ "movaps", "movapd", null, null } },
            0x29 => .{ .names = .{ "movaps", "movapd", null, null }, .form = .store },
            // Scalar compares read only the scalar: ucomiss is 4 bytes.
            0x2e => .{ .names = .{ "ucomiss", "ucomisd", null, null }, .mem = .{ 4, 8, 8, 4 } },
            0x2f => .{ .names = .{ "comiss", "comisd", null, null }, .mem = .{ 4, 8, 8, 4 } },
            0x51 => .{ .names = .{ "sqrtps", "sqrtpd", "sqrtsd", "sqrtss" } },
            0x52 => .{ .names = .{ "rsqrtps", null, null, "rsqrtss" } },
            0x53 => .{ .names = .{ "rcpps", null, null, "rcpss" } },
            0x54 => .{ .names = .{ "andps", "andpd", null, null } , .vvvv = .yes },
            0x55 => .{ .names = .{ "andnps", "andnpd", null, null } , .vvvv = .yes },
            0x56 => .{ .names = .{ "orps", "orpd", null, null } , .vvvv = .yes },
            0x57 => .{ .names = .{ "xorps", "xorpd", null, null } , .vvvv = .yes },
            0x58 => .{ .names = .{ "addps", "addpd", "addsd", "addss" } , .vvvv = .yes },
            0x59 => .{ .names = .{ "mulps", "mulpd", "mulsd", "mulss" } , .vvvv = .yes },
            // cvtps2pd widens: it reads 8 bytes, not 16.
            0x5a => .{ .names = .{ "cvtps2pd", "cvtpd2ps", "cvtsd2ss", "cvtss2sd" }, .mem = .{ 8, 16, 8, 4 } },
            0x5b => .{ .names = .{ "cvtdq2ps", "cvtps2dq", null, "cvttps2dq" }, .mem = .{ 16, 16, 16, 16 } },
            0x5c => .{ .names = .{ "subps", "subpd", "subsd", "subss" } , .vvvv = .yes },
            0x5d => .{ .names = .{ "minps", "minpd", "minsd", "minss" } , .vvvv = .yes },
            0x5e => .{ .names = .{ "divps", "divpd", "divsd", "divss" } , .vvvv = .yes },
            0x5f => .{ .names = .{ "maxps", "maxpd", "maxsd", "maxss" } , .vvvv = .yes },
            // The 66-prefixed integer families. Without 0x66 these are their MMX
            // ancestors, which no compiler emits here — left unnamed, not renamed.
            0x60 => .{ .names = .{ null, "punpcklbw", null, null } , .vvvv = .yes },
            0x61 => .{ .names = .{ null, "punpcklwd", null, null } , .vvvv = .yes },
            0x62 => .{ .names = .{ null, "punpckldq", null, null } , .vvvv = .yes },
            0x63 => .{ .names = .{ null, "packsswb", null, null } , .vvvv = .yes },
            0x64 => .{ .names = .{ null, "pcmpgtb", null, null } , .vvvv = .yes },
            0x65 => .{ .names = .{ null, "pcmpgtw", null, null } , .vvvv = .yes },
            0x66 => .{ .names = .{ null, "pcmpgtd", null, null } , .vvvv = .yes },
            0x67 => .{ .names = .{ null, "packuswb", null, null } , .vvvv = .yes },
            0x68 => .{ .names = .{ null, "punpckhbw", null, null } , .vvvv = .yes },
            0x69 => .{ .names = .{ null, "punpckhwd", null, null } , .vvvv = .yes },
            0x6a => .{ .names = .{ null, "punpckhdq", null, null } , .vvvv = .yes },
            0x6b => .{ .names = .{ null, "packssdw", null, null } , .vvvv = .yes },
            0x6c => .{ .names = .{ null, "punpcklqdq", null, null } , .vvvv = .yes },
            0x6d => .{ .names = .{ null, "punpckhqdq", null, null } , .vvvv = .yes },
            0x6f => .{ .names = .{ null, "movdqa", null, "movdqu" }, .mem = .{ 16, 16, 16, 16 } },
            0x70 => .{ .names = .{ null, "pshufd", "pshuflw", "pshufhw" }, .form = .load_i8, .mem = .{ 16, 16, 16, 16 } },
            0x74 => .{ .names = .{ null, "pcmpeqb", null, null } , .vvvv = .yes },
            0x75 => .{ .names = .{ null, "pcmpeqw", null, null } , .vvvv = .yes },
            0x76 => .{ .names = .{ null, "pcmpeqd", null, null } , .vvvv = .yes },
            0x7f => .{ .names = .{ null, "movdqa", null, "movdqu" }, .form = .store, .mem = .{ 16, 16, 16, 16 } },
            0xc2 => .{ .names = .{ "cmpps", "cmppd", "cmpsd", "cmpss" }, .form = .load_i8, .vvvv = .yes },
            0xc6 => .{ .names = .{ "shufps", "shufpd", null, null }, .form = .load_i8, .vvvv = .yes },
            0xd1 => .{ .names = .{ null, "psrlw", null, null } , .vvvv = .yes },
            0xd2 => .{ .names = .{ null, "psrld", null, null } , .vvvv = .yes },
            0xd3 => .{ .names = .{ null, "psrlq", null, null } , .vvvv = .yes },
            0xd4 => .{ .names = .{ null, "paddq", null, null } , .vvvv = .yes },
            0xd5 => .{ .names = .{ null, "pmullw", null, null } , .vvvv = .yes },
            0xd8 => .{ .names = .{ null, "psubusb", null, null } , .vvvv = .yes },
            0xd9 => .{ .names = .{ null, "psubusw", null, null } , .vvvv = .yes },
            0xda => .{ .names = .{ null, "pminub", null, null } , .vvvv = .yes },
            0xdb => .{ .names = .{ null, "pand", null, null } , .vvvv = .yes },
            0xdc => .{ .names = .{ null, "paddusb", null, null } , .vvvv = .yes },
            0xdd => .{ .names = .{ null, "paddusw", null, null } , .vvvv = .yes },
            0xde => .{ .names = .{ null, "pmaxub", null, null } , .vvvv = .yes },
            0xdf => .{ .names = .{ null, "pandn", null, null } , .vvvv = .yes },
            0xe0 => .{ .names = .{ null, "pavgb", null, null } , .vvvv = .yes },
            0xe1 => .{ .names = .{ null, "psraw", null, null } , .vvvv = .yes },
            0xe2 => .{ .names = .{ null, "psrad", null, null } , .vvvv = .yes },
            0xe3 => .{ .names = .{ null, "pavgw", null, null } , .vvvv = .yes },
            0xe4 => .{ .names = .{ null, "pmulhuw", null, null } , .vvvv = .yes },
            0xe5 => .{ .names = .{ null, "pmulhw", null, null } , .vvvv = .yes },
            0xe6 => .{ .names = .{ null, "cvttpd2dq", "cvtpd2dq", "cvtdq2pd" }, .mem = .{ 16, 16, 16, 8 } },
            0xe8 => .{ .names = .{ null, "psubsb", null, null } , .vvvv = .yes },
            0xe9 => .{ .names = .{ null, "psubsw", null, null } , .vvvv = .yes },
            0xea => .{ .names = .{ null, "pminsw", null, null } , .vvvv = .yes },
            0xeb => .{ .names = .{ null, "por", null, null } , .vvvv = .yes },
            0xec => .{ .names = .{ null, "paddsb", null, null } , .vvvv = .yes },
            0xed => .{ .names = .{ null, "paddsw", null, null } , .vvvv = .yes },
            0xee => .{ .names = .{ null, "pmaxsw", null, null } , .vvvv = .yes },
            0xef => .{ .names = .{ null, "pxor", null, null } , .vvvv = .yes },
            0xf1 => .{ .names = .{ null, "psllw", null, null } , .vvvv = .yes },
            0xf2 => .{ .names = .{ null, "pslld", null, null } , .vvvv = .yes },
            0xf3 => .{ .names = .{ null, "psllq", null, null } , .vvvv = .yes },
            0xf4 => .{ .names = .{ null, "pmuludq", null, null } , .vvvv = .yes },
            0xf5 => .{ .names = .{ null, "pmaddwd", null, null } , .vvvv = .yes },
            0xf6 => .{ .names = .{ null, "psadbw", null, null } , .vvvv = .yes },
            0xf8 => .{ .names = .{ null, "psubb", null, null } , .vvvv = .yes },
            0xf9 => .{ .names = .{ null, "psubw", null, null } , .vvvv = .yes },
            0xfa => .{ .names = .{ null, "psubd", null, null } , .vvvv = .yes },
            0xfb => .{ .names = .{ null, "psubq", null, null } , .vvvv = .yes },
            0xfc => .{ .names = .{ null, "paddb", null, null } , .vvvv = .yes },
            0xfd => .{ .names = .{ null, "paddw", null, null } , .vvvv = .yes },
            0xfe => .{ .names = .{ null, "paddd", null, null } , .vvvv = .yes },
            else => null,
        };
    }

    fn sizeFromWidth(width: u8) Size {
        return switch (width) {
            4 => .dword,
            8 => .qword,
            else => .xmm,
        };
    }

    /// Name an SSE instruction from the table, or null to fall through to the
    /// length-only buckets. Consumes nothing on the null path — the buckets
    /// re-read the ModRM themselves, and a half-consumed instruction here would
    /// desynchronise them. Under VEX there is no bucket to fall to, so an
    /// unnamed combination consumes its operands here and returns unnamed.
    fn sseNamed(self: *Decoder, op: u8) Error!?Decoded {
        const entry = sseTable(op) orelse return null;
        const pp = self.ssePrefix();
        var name = entry.names[pp];
        // VEX.L widens the packed forms to ymm. A *scalar* form with L set is
        // a combination this table does not vouch for — the hardware ignores
        // the bit, compilers never set it, and naming it would put ymm names
        // on an 8-byte operation.
        if (self.vex_l and entry.mem[pp] != 16) name = null;
        if (self.vex and entry.vex_unnamed) name = null;
        if (name == null and !self.vex) return null;
        const rm = try self.modrm();
        if (entry.form == .load_i8) try self.skip(1);
        const n = name orelse return .{ .kind = .other };
        const width: Size = if (self.vex_l) .ymm else sizeFromWidth(entry.mem[pp]);
        const reg = self.xmmOp(rm.reg, self.rex_r);
        const rm_op = self.xmmRmOp(rm, width);

        // Does the VEX form carry a second source in vvvv? Mostly the table
        // knows; the scalar families flip by prefix: vsqrtsd/vcvtsd2ss merge
        // through vvvv where their packed forms are unary, and vmovsd is
        // three-operand only between registers.
        var uses_vvvv = entry.vvvv == .yes;
        if (op == 0x51 or op == 0x5a) uses_vvvv = pp >= 2;
        if (op == 0x52 or op == 0x53) uses_vvvv = pp == 3;
        if ((op == 0x10 or op == 0x11) and pp >= 2 and rm.mod == 3) uses_vvvv = true;

        switch (entry.form) {
            .load, .load_i8 => {
                if (self.vex and uses_vvvv)
                    return .{ .kind = .other, .mnemonic = n, .ops = .{ reg, self.vvvvOp() }, .op3 = rm_op };
                // No third operand — then the encoding must say so: a set
                // vvvv on a unary form is invalid, and not one to name.
                if (self.vex and self.vex_vvvv != 15) return .{ .kind = .other };
                return .{ .kind = .other, .mnemonic = n, .ops = .{ reg, rm_op } };
            },
            .store => {
                // The register form of a scalar-move store is really the
                // three-operand merge again, with the roles shuffled; not a
                // shape two slots and a direction can describe honestly.
                if (self.vex and uses_vvvv) return .{ .kind = .other };
                if (self.vex and self.vex_vvvv != 15) return .{ .kind = .other };
                return .{ .kind = .other, .mnemonic = n, .ops = .{ rm_op, reg } };
            },
        }
    }

    /// The VEX-only leftovers after the shared table: the special SSE forms,
    /// `vzeroupper`, and nothing else. Refusal is the default on purpose — a
    /// VEX opcode this file does not know is refused like any other unknown
    /// encoding, because its length is not derivable from the legacy buckets.
    fn vexRest(self: *Decoder, op: u8) Error!Decoded {
        return switch (op) {
            0x2a, 0x2c, 0x2d, 0x50, 0x6e, 0x7e, 0xd6, 0x71...0x73 => self.sseSpecial(op),
            0x77 => .{
                .kind = .other,
                // Printed with the `v` the flag adds: vzeroupper / vzeroall.
                .mnemonic = if (self.vex_l) "zeroall" else "zeroupper",
            },
            // EVEX-only unsigned converts. 0x7b is `vcvtusi2sd/ss` — the shape
            // of 0x2a with an unsigned source, and how `@floatFromInt` of a
            // usize reads on an AVX-512 machine. 0x7a's family is measured
            // and left unnamed.
            0x7a, 0x7b => {
                if (!self.evex) return error.Undecodable;
                const rm = try self.modrm();
                if (op == 0x7b and !self.vex_l) {
                    const name: ?[]const u8 = switch (self.ssePrefix()) {
                        2 => "cvtusi2sd",
                        3 => "cvtusi2ss",
                        else => null,
                    };
                    if (name != null)
                        return .{ .kind = .other, .mnemonic = name, .ops = .{
                            self.xmmOp(rm.reg, self.rex_r), self.vvvvOp(),
                        }, .op3 = self.rmOp(rm, if (self.rex_w) .qword else .dword) };
                }
                return .{ .kind = .other };
            },
            else => error.Undecodable,
        };
    }

    /// The SSE forms the shared table cannot express: a GPR on one side, a
    /// name selected by ModRM.reg, or a direction that flips with the prefix.
    /// Reached from both the legacy path and `vexRest`; always consumes its
    /// operand bytes, so an unnamed answer is still measured.
    fn sseSpecial(self: *Decoder, op: u8) Error!Decoded {
        switch (op) {
            // cvtsi2ss/cvtsi2sd: the source is a *general* register or memory,
            // at the width REX.W says — the mem width follows the integer, not
            // the float.
            0x2a => {
                const rm = try self.modrm();
                const name: ?[]const u8 = switch (self.ssePrefix()) {
                    2 => "cvtsi2sd",
                    3 => "cvtsi2ss",
                    else => null,
                };
                if (name == null or self.vex_l) return .{ .kind = .other };
                const src = self.rmOp(rm, if (self.rex_w) .qword else .dword);
                // VEX carries the merge source in vvvv; the legacy form has two
                // operands.
                if (self.vex and self.vex_vvvv != 15)
                    return .{ .kind = .other, .mnemonic = name, .ops = .{
                        self.xmmOp(rm.reg, self.rex_r), self.vvvvOp(),
                    }, .op3 = src };
                return .{ .kind = .other, .mnemonic = name, .ops = .{
                    self.xmmOp(rm.reg, self.rex_r),
                    src,
                } };
            },
            // cvt(t)ss2si / cvt(t)sd2si: the destination is a GPR. This is how
            // every `@intFromFloat` reads back.
            0x2c, 0x2d => {
                const rm = try self.modrm();
                const name: ?[]const u8 = switch (self.ssePrefix()) {
                    2 => if (op == 0x2c) "cvttsd2si" else "cvtsd2si",
                    3 => if (op == 0x2c) "cvttss2si" else "cvtss2si",
                    else => null,
                };
                if (name == null or self.vex_l or self.vex_vvvv != 15) return .{ .kind = .other };
                return .{ .kind = .other, .mnemonic = name, .ops = .{
                    self.regOp(rm.reg, self.rex_r, if (self.rex_w) .qword else .dword),
                    self.xmmRmOp(rm, if (self.ssePrefix() == 2) .qword else .dword),
                } };
            },
            // movmskps/movmskpd: sign bits into a GPR. Register-direct only.
            0x50 => {
                const rm = try self.modrm();
                const name: ?[]const u8 = switch (self.ssePrefix()) {
                    0 => "movmskps",
                    1 => "movmskpd",
                    else => null,
                };
                if (name == null or rm.mod != 3 or self.vex_vvvv != 15) return .{ .kind = .other };
                return .{ .kind = .other, .mnemonic = name, .ops = .{
                    self.regOp(rm.reg, self.rex_r, .dword),
                    self.xmmOp(rm.rm, self.rex_b),
                } };
            },
            // movd/movq between a GPR (or memory) and an XMM register. The
            // name follows REX.W, and 0x6e and 0x7e point opposite ways —
            // except F3 0x7e, which is an XMM-to-XMM 64-bit load.
            0x6e => {
                const rm = try self.modrm();
                if (self.ssePrefix() != 1 or self.vex_l or self.vex_vvvv != 15)
                    return .{ .kind = .other };
                // Width by REX.W alone: the 0x66 here is the mandatory prefix
                // selecting the instruction, not an operand-size override, and
                // reading it as one prints `ax` where the operand is `eax`.
                const gpr: Size = if (self.rex_w) .qword else .dword;
                return .{ .kind = .other, .mnemonic = if (self.rex_w) "movq" else "movd", .ops = .{
                    self.xmmOp(rm.reg, self.rex_r),
                    self.rmOp(rm, gpr),
                } };
            },
            0x7e => {
                const rm = try self.modrm();
                if (self.vex_l or self.vex_vvvv != 15) return .{ .kind = .other };
                const gpr: Size = if (self.rex_w) .qword else .dword;
                return switch (self.ssePrefix()) {
                    1 => .{ .kind = .other, .mnemonic = if (self.rex_w) "movq" else "movd", .ops = .{
                        self.rmOp(rm, gpr),
                        self.xmmOp(rm.reg, self.rex_r),
                    } },
                    3 => .{ .kind = .other, .mnemonic = "movq", .ops = .{
                        self.xmmOp(rm.reg, self.rex_r),
                        self.xmmRmOp(rm, .qword),
                    } },
                    else => .{ .kind = .other },
                };
            },
            // movq store: the low quadword out to memory or another register.
            0xd6 => {
                const rm = try self.modrm();
                if (self.ssePrefix() != 1 or self.vex_l or self.vex_vvvv != 15)
                    return .{ .kind = .other };
                return .{ .kind = .other, .mnemonic = "movq", .ops = .{
                    self.xmmRmOp(rm, .qword),
                    self.xmmOp(rm.reg, self.rex_r),
                } };
            },
            // The immediate-count shift groups, selected by ModRM.reg — the
            // register operand lives in the *rm* field, unusually. Under VEX
            // the *destination* is vvvv, so the shifted register appears twice
            // in print: `vpsrlq xmm1, xmm2, 8` shifts xmm2 into xmm1.
            0x71, 0x72, 0x73 => {
                const rm = try self.modrm();
                const count = try self.signedImmediate(1);
                const name: ?[]const u8 = if (self.ssePrefix() != 1 or rm.mod != 3) null else switch (op) {
                    0x71 => switch (rm.reg) {
                        2 => "psrlw",
                        4 => "psraw",
                        6 => "psllw",
                        else => null,
                    },
                    0x72 => switch (rm.reg) {
                        2 => "psrld",
                        4 => "psrad",
                        6 => "pslld",
                        else => null,
                    },
                    else => switch (rm.reg) {
                        2 => "psrlq",
                        3 => "psrldq",
                        6 => "psllq",
                        7 => "pslldq",
                        else => null,
                    },
                };
                if (name == null) return .{ .kind = .other };
                if (self.vex)
                    return .{ .kind = .other, .mnemonic = name, .ops = .{
                        self.vvvvOp(), self.xmmOp(rm.rm, self.rex_b),
                    }, .op3 = .{ .imm = count } };
                return .{ .kind = .other, .mnemonic = name, .ops = .{
                    self.xmmOp(rm.rm, self.rex_b),
                    .{ .imm = count },
                } };
            },
            else => unreachable, // callers dispatch only the opcodes above
        }
    }

    /// The 0x0f escape. Only what a compiler emits: the rest is refused.
    fn twoByte(self: *Decoder) Error!Decoded {
        const op = try self.next();
        if (try self.sseNamed(op)) |decoded| return decoded;
        // Everything below the table is legacy-only, except the handful of
        // special SSE forms `vexRest` shares. Falling through with `vex` set
        // would measure a VEX instruction with legacy rules — and worse, name
        // garbage: VEX map 1 does not contain `jcc` or `movzx`.
        if (self.vex) return self.vexRest(op);
        switch (op) {
            // `jcc rel32`, the long form. Every loop and every `if` in optimized
            // code, and four bytes longer than the short form it resembles.
            0x80...0x8f => {
                const rel = try self.signedImmediate(4);
                return .{
                    .kind = .jcc,
                    .mnemonic = jumpName(@truncate(op)),
                    .ops = .{ relativeOp(rel), .none },
                };
            },
            // `setcc r/m8` and `cmovcc r, r/m`: the branchless forms, and both are
            // everywhere in optimized code.
            0x90...0x9f => {
                const rm = try self.modrm();
                return .{
                    .kind = .other,
                    .mnemonic = conditionalName("set", @truncate(op)),
                    .ops = .{ self.rmOp(rm, .byte), .none },
                };
            },
            0x40...0x4f => {
                const rm = try self.modrm();
                const width = self.size();
                return .{
                    .kind = .other,
                    .mnemonic = conditionalName("cmov", @truncate(op)),
                    .ops = .{ self.regOp(rm.reg, self.rex_r, width), self.rmOp(rm, width) },
                };
            },
            // `movzx`/`movsx`: the source is narrower than the destination, which is
            // the whole point of them, so the two operands have different sizes.
            0xb6, 0xb7, 0xbe, 0xbf => {
                const rm = try self.modrm();
                const from: Size = if (op == 0xb6 or op == 0xbe) .byte else .word;
                return .{
                    .kind = .other,
                    .mnemonic = if (op <= 0xb7) "movzx" else "movsx",
                    .ops = .{ self.regOp(rm.reg, self.rex_r, self.size()), self.rmOp(rm, from) },
                };
            },
            0xaf => {
                const rm = try self.modrm();
                const width = self.size();
                return .{ .kind = .other, .mnemonic = "imul", .ops = .{
                    self.regOp(rm.reg, self.rex_r, width),
                    self.rmOp(rm, width),
                } };
            },
            // The special SSE forms: GPR crossings, movq, the shift groups.
            // Shared with `vexRest`, which is why they live in one function.
            0x2a, 0x2c, 0x2d, 0x50, 0x6e, 0x7e, 0xd6, 0x71...0x73 => return self.sseSpecial(op),
            // The multi-byte alignment nop (`66 0f 1f ...`). Named, and its
            // operand suppressed on purpose: `nop word ptr [rax + rax]` is
            // noise about an instruction whose whole point is doing nothing.
            // Kind stays `.other` so the epilogue walker's treatment of `.nop`
            // (the one-byte 0x90) is not widened as a side effect of a listing.
            0x1f => {
                _ = try self.modrm();
                return .{ .kind = .other, .mnemonic = "nop" };
            },
            // The `bt` family and the SSE moves — ModRM with no immediate, and named
            // above only where naming them was worth it. `setcc`, `cmovcc`,
            // `movzx`/`movsx` and `imul` are handled there, so they are absent here.
            // The SSE ranges that remain are the prefix combinations `sseNamed`
            // declined to name: measured, listed as `(unknown)`.
            0xa3,
            0xab,
            0xb0,
            0xb1,
            0xb3,
            0xbb,
            0xbc,
            0xbd,
            0x10...0x17,
            0x28, 0x29, 0x2b, 0x2e, 0x2f,
            0x51...0x5f,
            0x60...0x6d, 0x6f,
            0x74...0x76,
            0xd0...0xd5, 0xd7...0xdf,
            0xe0...0xef,
            0xf0...0xfe,
            0x00,
            0x01,
            0x02,
            0x03,
            0x0d,
            0x18...0x1e,
            => {
                _ = try self.modrm();
                return .{ .kind = .other };
            },
            // The same families with an imm8: `pshufd`, `cmpps`, `palignr`.
            0x70, 0xc2, 0xc4, 0xc5, 0xc6, 0xba => {
                _ = try self.modrm();
                try self.skip(1);
                return .{ .kind = .other };
            },
            0xc0, 0xc1, 0xc3, 0xc7, 0xb8 => {
                _ = try self.modrm();
                return .{ .kind = .other };
            },
            // `bswap`, and the no-operand ones: `cpuid`, `rdtsc`, `syscall`,
            // `ud2`, the `nop` hints.
            0xc8...0xcf, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0b, 0x30...0x37, 0x0e, 0x77, 0xa2, 0xa0, 0xa1, 0xa8, 0xa9 => {
                return .{ .kind = .other };
            },
            // 0x38 and 0x3a are three-byte escapes; 0x3a's operand carries an imm8
            // and 0x38's does not, and there is no way to know without the tables.
            0x38 => {
                _ = try self.next();
                _ = try self.modrm();
                return .{ .kind = .other };
            },
            0x3a => {
                _ = try self.next();
                _ = try self.modrm();
                try self.skip(1);
                return .{ .kind = .other };
            },
            else => return error.Undecodable,
        }
    }

    const ModRm = struct {
        mod: u2,
        reg: u3,
        rm: u3,
        /// The base register of a `[base + disp]` memory operand, widened by REX.B.
        ///
        /// Null for every other addressing form: a register-direct operand, a SIB, or
        /// a rip-relative one. A caller that wants to *simulate* the address needs
        /// exactly this form and nothing else, and null is how it finds out rather
        /// than being handed a base that means something different.
        base: ?u4 = null,
        disp: i32 = 0,
        /// A SIB index register and its scale. `index` is null when there is none —
        /// including the encoding where index 4 with REX.X clear means "no index",
        /// which is how `[rsp + disp]` is spelled at all.
        index: ?u4 = null,
        scale: u8 = 1,
        rip_relative: bool = false,
        /// The base as a *listing* shows it, which is not always `base`: with a SIB
        /// byte there is a real base register to print even though there is no simple
        /// one to simulate.
        printed_base: ?u4 = null,
    };

    /// ModRM, plus the SIB byte and displacement it implies.
    ///
    /// The two encodings worth staring at, because both are silent when wrong:
    ///
    ///   - `mod == 0` with `rm == 5` is **not** "no displacement". It is
    ///     `[rip + disp32]`, which is how every global and every indirect call
    ///     reaches its target in position-independent code. Read as no
    ///     displacement, it makes the instruction four bytes shorter than it is.
    ///   - `rm == 4` means a SIB byte follows, and a SIB with `base == 5` and
    ///     `mod == 0` carries its own disp32.
    fn modrm(self: *Decoder) Error!ModRm {
        const byte = try self.next();
        const mod: u2 = @truncate(byte >> 6);
        const reg: u3 = @truncate(byte >> 3);
        const rm: u3 = @truncate(byte);

        // An EVEX one-byte displacement is compressed — the stored byte is in
        // units of the operand width, and printing it unscaled is a lie about
        // the address. The length is one byte regardless, so only the *name*
        // goes; the listing stays aligned.
        if (self.evex and mod == 1) self.suppress_name = true;

        if (mod == 3) return .{ .mod = mod, .reg = reg, .rm = rm }; // register direct

        var displacement: usize = switch (mod) {
            0 => if (rm == 5) 4 else 0, // rip-relative
            1 => 1,
            2 => 4,
            3 => unreachable,
        };

        const rip_relative = rm == 5 and mod == 0;
        // A SIB byte, and with it any hope of a *simple* base register: an index and
        // a scale are not something a caller can add to one register. The base is
        // still recorded for printing — `simple_base` is what the epilogue walker
        // reads, `printed_base` is what a listing shows.
        var simple_base: ?u4 = if (rip_relative) null else self.wideRegister(rm, self.rex_b);
        var printed_base = simple_base;
        var index: ?u4 = null;
        var scale: u8 = 1;
        if (rm == 4) {
            simple_base = null;
            const sib = try self.next();
            const base: u3 = @truncate(sib);
            const index_field: u3 = @truncate(sib >> 3);
            scale = @as(u8, 1) << @truncate(sib >> 6);
            // Index 4 with REX.X clear means "no index register" — which is the only
            // way `[rsp + disp]` can be encoded at all, since rsp is index 4. Read as
            // a real index it would print `[rsp + rsp*1]`.
            if (!(index_field == 4 and !self.rex_x)) index = self.wideRegister(index_field, self.rex_x);
            // A SIB base of 5 with mod 0 means "no base register, disp32".
            if (mod == 0 and base == 5) {
                displacement = 4;
                printed_base = null;
            } else {
                printed_base = self.wideRegister(base, self.rex_b);
            }
        }

        const disp_at = self.pos;
        try self.skip(displacement);
        const disp: i32 = switch (displacement) {
            0 => 0,
            1 => @as(i8, @bitCast(self.bytes[disp_at])),
            4 => std.mem.readInt(i32, self.bytes[disp_at..][0..4], .little),
            else => 0,
        };
        return .{
            .mod = mod,
            .reg = reg,
            .rm = rm,
            .base = simple_base,
            .disp = disp,
            .index = index,
            .scale = scale,
            .rip_relative = rip_relative,
            .printed_base = printed_base,
        };
    }
};

// ---------------------------------------------------------------------------
// Printing
//
// Intel syntax: destination first, `[base + index*scale + disp]` for memory. Chosen
// over AT&T because this is a debugger for Zig on x86-64 and the Intel form is what
// the ISA manual, the Windows documentation and Zig's own inline assembly use — so a
// listing here reads the same way as everything a user would compare it against.
// ---------------------------------------------------------------------------

const register_names = [4][16][]const u8{
    // byte
    .{ "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil", "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b" },
    // word
    .{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di", "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w" },
    // dword
    .{ "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi", "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d" },
    // qword
    .{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" },
};

/// The name of one register at one width.
///
/// `spl`/`bpl`/`sil`/`dil` are the REX-only spellings, and they are what the low byte
/// of those four registers is called *when a REX prefix is present* — which it must be
/// for the encoding to reach them at all. The legacy names `ah`/`ch`/`dh`/`bh` occupy
/// the same encoding slots without REX, and this file only ever gets here from a
/// decode that already knows which, so the REX-only names are the correct ones.
const xmm_names = [16][]const u8{
    "xmm0", "xmm1", "xmm2",  "xmm3",  "xmm4",  "xmm5",  "xmm6",  "xmm7",
    "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15",
};

const ymm_names = [16][]const u8{
    "ymm0", "ymm1", "ymm2",  "ymm3",  "ymm4",  "ymm5",  "ymm6",  "ymm7",
    "ymm8", "ymm9", "ymm10", "ymm11", "ymm12", "ymm13", "ymm14", "ymm15",
};

pub fn registerName(reg: u4, size: Size) []const u8 {
    const row: usize = switch (size) {
        .byte => 0,
        .word => 1,
        .dword => 2,
        .qword => 3,
        .xmm => return xmm_names[reg],
        .ymm => return ymm_names[reg],
    };
    return register_names[row][reg];
}

fn sizeName(size: Size) []const u8 {
    return switch (size) {
        .byte => "byte",
        .word => "word",
        .dword => "dword",
        .qword => "qword",
        .xmm => "xmmword",
        .ymm => "ymmword",
    };
}

/// How a caller turns an address into a name. Optional: with none, targets print as
/// bare addresses, which is what a listing of a module with no symbols shows.
pub const Symbolizer = struct {
    ctx: *anyopaque,
    /// Returns a borrowed name for `address`, or null. Borrowed because the only
    /// caller writes it out immediately, and an owned string here would put an
    /// allocator on a path that does not need one.
    nameFn: *const fn (ctx: *anyopaque, address: u64) ?[]const u8,

    fn name(self: Symbolizer, address: u64) ?[]const u8 {
        return self.nameFn(self.ctx, address);
    }
};

/// Write one operand.
fn writeOperand(writer: *std.Io.Writer, operand: Operand, symbols: ?Symbolizer) !void {
    switch (operand) {
        .none => {},
        .reg => |r| try writer.writeAll(registerName(r.reg, r.size)),
        .imm => |value| {
            // Small values in decimal, everything else in hex: a shift count of 3 is
            // clearer than 0x3, and an address-sized constant is unreadable in
            // decimal. Negative values keep their sign rather than being shown as the
            // enormous unsigned equivalent.
            if (value >= -9 and value <= 9) {
                try writer.print("{d}", .{value});
            } else if (value < 0) {
                try writer.print("-0x{x}", .{@as(u64, @intCast(-value))});
            } else {
                try writer.print("0x{x}", .{value});
            }
        },
        .target => |address| {
            try writer.print("0x{x}", .{address});
            // The name is the point of resolving the target at all: at a `call`, what
            // is being called is the question, and an address is not the answer.
            if (symbols) |s| if (s.name(address)) |named| try writer.print(" <{s}>", .{named});
        },
        .mem => |m| {
            try writer.print("{s} ptr [", .{sizeName(m.size)});
            if (m.rip_relative) {
                // Shown as the address it resolves to rather than as `rip+0x1f`: the
                // second makes a reader add two numbers to learn what a global is.
                try writer.print("0x{x}", .{m.rip_target});
                if (symbols) |s| if (s.name(m.rip_target)) |named| try writer.print(" <{s}>", .{named});
                return writer.writeAll("]");
            }
            var wrote_something = false;
            if (m.base) |base| {
                try writer.writeAll(registerName(base, .qword));
                wrote_something = true;
            }
            if (m.index) |index| {
                if (wrote_something) try writer.writeAll(" + ");
                try writer.print("{s}*{d}", .{ registerName(index, .qword), m.scale });
                wrote_something = true;
            }
            if (m.disp != 0 or !wrote_something) {
                if (wrote_something) {
                    if (m.disp < 0) {
                        try writer.print(" - 0x{x}", .{@as(u64, @intCast(-@as(i64, m.disp)))});
                    } else {
                        try writer.print(" + 0x{x}", .{m.disp});
                    }
                } else {
                    try writer.print("0x{x}", .{@as(u64, @bitCast(@as(i64, m.disp)))});
                }
            }
            try writer.writeAll("]");
        },
    }
}

/// Write the mnemonic and operands of one instruction.
///
/// An instruction with no mnemonic prints `(unknown)`. That is deliberately not a
/// refusal to print the line: the length is known, so the *listing* stays aligned and
/// every instruction after it is still right. Naming it wrongly is the thing that
/// would poison the whole page.
pub fn writeInsn(writer: *std.Io.Writer, insn: Insn, symbols: ?Symbolizer) !void {
    const mnemonic = insn.mnemonic orelse return writer.writeAll("(unknown)");
    // The VEX names are the legacy names with a `v` in front, and that is
    // literally how they are produced — the tables are shared, the flag adds
    // the letter.
    if (insn.vex) try writer.writeAll("v");
    try writer.writeAll(mnemonic);
    if (insn.ops[0] == .none) return;
    try writer.writeAll(" ");
    try writeOperand(writer, insn.ops[0], symbols);
    if (insn.ops[1] == .none) return;
    try writer.writeAll(", ");
    try writeOperand(writer, insn.ops[1], symbols);
    if (insn.op3 == .none) return;
    try writer.writeAll(", ");
    try writeOperand(writer, insn.op3, symbols);
}

// ---------------------------------------------------------------------------
// Tests
//
// Byte sequences taken from what the compiler actually emits, plus the encodings
// that are silent when misread. A length that is wrong by one desynchronises every
// instruction after it, so these are pinned exactly and never by range.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectInsn(expected_length: u8, expected_kind: Kind, bytes: []const u8) !void {
    const insn = decode(bytes) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(expected_length, insn.length);
    try testing.expectEqual(expected_kind, insn.kind);
}

test "decode: the identities stepLine and the epilogue walker ask about" {
    // `call rel32`, five bytes. The one `stepLine` has been inferring from the
    // stack pointer.
    try expectInsn(5, .call, &[_]u8{ 0xe8, 0x00, 0x00, 0x00, 0x00 });
    // `call [rip+disp32]` — six bytes, and most calls in position-independent code.
    // A ModRM that read mod=0/rm=5 as "no displacement" would call this two bytes.
    try expectInsn(6, .call, &[_]u8{ 0xff, 0x15, 0x00, 0x10, 0x00, 0x00 });
    // `call rax`: register direct, two bytes.
    try expectInsn(2, .call, &[_]u8{ 0xff, 0xd0 });

    // `push rbp` and `pop rbp`, the pair that `next` was mistaking for a call.
    try expectInsn(1, .push, &[_]u8{0x55});
    try expectInsn(1, .pop, &[_]u8{0x5d});
    // With REX.B, for r8-r15. Still one byte of opcode, two with the prefix.
    try expectInsn(2, .push, &[_]u8{ 0x41, 0x54 });

    try expectInsn(1, .ret, &[_]u8{0xc3});
    try expectInsn(3, .ret, &[_]u8{ 0xc2, 0x08, 0x00 });
    try expectInsn(1, .int3, &[_]u8{0xcc});
    try expectInsn(1, .nop, &[_]u8{0x90});

    // `jmp rel32` and `jmp rel8` — a tail call ends an epilogue.
    try expectInsn(5, .jmp, &[_]u8{ 0xe9, 0x00, 0x00, 0x00, 0x00 });
    try expectInsn(2, .jmp, &[_]u8{ 0xeb, 0x10 });
    try expectInsn(2, .jmp, &[_]u8{ 0xff, 0xe0 }); // jmp rax

    // A conditional branch is told apart from `jmp`, which is how a forward walk
    // knows it has left an epilogue. The long form is six bytes, not two, and the
    // two forms look alike.
    try expectInsn(2, .jcc, &[_]u8{ 0x74, 0x10 });
    try expectInsn(6, .jcc, &[_]u8{ 0x0f, 0x84, 0x00, 0x00, 0x00, 0x00 });
}

test "decode: rsp adjustments carry a signed delta, and only when rsp is the target" {
    // `sub rsp, 0x28` — the everyday prologue, four bytes with the imm8 form.
    const sub = decode(&[_]u8{ 0x48, 0x83, 0xec, 0x28 }).?;
    try testing.expectEqual(@as(u8, 4), sub.length);
    try testing.expectEqual(Kind.rsp_adjust, sub.kind);
    try testing.expectEqual(@as(i64, -0x28), sub.rsp_delta);

    // `add rsp, 0x28` — the epilogue. Same shape, opposite sign.
    const add = decode(&[_]u8{ 0x48, 0x83, 0xc4, 0x28 }).?;
    try testing.expectEqual(Kind.rsp_adjust, add.kind);
    try testing.expectEqual(@as(i64, 0x28), add.rsp_delta);

    // `sub rsp, 0x400` — the imm32 form, seven bytes. Reading it as imm8 would
    // measure it four bytes short.
    const big = decode(&[_]u8{ 0x48, 0x81, 0xec, 0x00, 0x04, 0x00, 0x00 }).?;
    try testing.expectEqual(@as(u8, 7), big.length);
    try testing.expectEqual(@as(i64, -0x400), big.rsp_delta);

    // A negative immediate: `add rsp, -8` moves the stack the same way `sub rsp, 8`
    // does, which is why the delta is signed rather than a mnemonic.
    const negative = decode(&[_]u8{ 0x48, 0x83, 0xc4, 0xf8 }).?;
    try testing.expectEqual(@as(i64, -8), negative.rsp_delta);

    // Not rsp: `add rax, 8` moves no stack, and an epilogue walker that took it for
    // one would unwind a frame that is still standing.
    try expectInsn(4, .other, &[_]u8{ 0x48, 0x83, 0xc0, 0x08 });
    // `and rsp, -16` — stack alignment. It touches rsp and it is not an
    // adjustment by a known amount; reporting a delta would be inventing one.
    try expectInsn(4, .other, &[_]u8{ 0x48, 0x83, 0xe4, 0xf0 });
    // `add [rsp], 8` writes memory. mod != 3, so it is not a register target.
    try expectInsn(5, .other, &[_]u8{ 0x48, 0x83, 0x04, 0x24, 0x08 });

    // `lea rsp, [rbp-0x20]` — the other way a frame is restored.
    try expectInsn(4, .lea_rsp, &[_]u8{ 0x48, 0x8d, 0x65, 0xe0 });
    // `lea rax, [rbp-0x20]` is not.
    try expectInsn(4, .other, &[_]u8{ 0x48, 0x8d, 0x45, 0xe0 });
}

test "decode: REX.B and REX.R decide whether a field means rsp or r12" {
    // THE LATENT BUG THIS TEST EXISTS FOR. The rsp checks were `rm == 4` and
    // `reg == 4` with no regard for the REX bit, and with that bit set the same three
    // bits name r12. So each of these was reported as a stack operation on the
    // strength of an instruction that touches no stack — and an epilogue walker acts
    // on exactly that.

    // `add rsp, 8` (REX.W only) is a stack adjustment...
    try expectInsn(4, .rsp_adjust, &[_]u8{ 0x48, 0x83, 0xc4, 0x08 });
    // ...and `add r12, 8` (REX.W|REX.B) is not.
    try expectInsn(4, .other, &[_]u8{ 0x49, 0x83, 0xc4, 0x08 });

    // `lea rsp, [rbp-0x20]` versus `lea r12, [rbp-0x20]`: REX.R is what tells the
    // destinations apart.
    try expectInsn(4, .lea_rsp, &[_]u8{ 0x48, 0x8d, 0x65, 0xe0 });
    try expectInsn(4, .other, &[_]u8{ 0x4c, 0x8d, 0x65, 0xe0 });

    // `mov rsp, rbp` versus `mov r12, rbp`.
    try expectInsn(3, .rsp_from_reg, &[_]u8{ 0x48, 0x89, 0xec });
    try expectInsn(3, .other, &[_]u8{ 0x49, 0x89, 0xec });

    // `pop rsp` is register 4; `pop r12` is register 12. Same opcode byte, and the
    // difference is one prefix bit.
    try testing.expectEqual(@as(?u4, 4), decode(&[_]u8{0x5c}).?.reg);
    try testing.expectEqual(@as(?u4, 12), decode(&[_]u8{ 0x41, 0x5c }).?.reg);
    try testing.expectEqual(@as(?u4, 0), decode(&[_]u8{0x58}).?.reg);
    try testing.expectEqual(@as(?u4, 15), decode(&[_]u8{ 0x41, 0x5f }).?.reg);
}

test "decode: lea rsp reports a base and displacement, or refuses to" {
    // `lea rsp, [rbp-0x20]`: base rbp (5), displacement -0x20. Both are needed to
    // simulate it, and either one missing makes the whole thing unusable.
    const simple = decode(&[_]u8{ 0x48, 0x8d, 0x65, 0xe0 }).?;
    try testing.expectEqual(@as(?u4, 5), simple.reg);
    try testing.expectEqual(@as(i32, -0x20), simple.disp);

    // A four-byte displacement, and a positive one.
    const wide = decode(&[_]u8{ 0x48, 0x8d, 0xa5, 0x00, 0x01, 0x00, 0x00 }).?;
    try testing.expectEqual(@as(?u4, 5), wide.reg);
    try testing.expectEqual(@as(i32, 0x100), wide.disp);

    // `lea rsp, [r13+0x10]` — the base is widened by REX.B, so this is r13 and not
    // rbp. Same three bits.
    const extended = decode(&[_]u8{ 0x49, 0x8d, 0x65, 0x10 }).?;
    try testing.expectEqual(@as(?u4, 13), extended.reg);

    // A SIB form: `lea rsp, [rax+rbx*8]`. Still an `lea` into rsp, and there is no
    // single base-plus-constant that describes it — so the base is null and a caller
    // must refuse rather than pick one of the two registers.
    const sib = decode(&[_]u8{ 0x48, 0x8d, 0x24, 0xd8 }).?;
    try testing.expectEqual(Kind.lea_rsp, sib.kind);
    try testing.expectEqual(@as(?u4, null), sib.reg);

    // A rip-relative one, which is the other form with no usable base.
    const rip = decode(&[_]u8{ 0x48, 0x8d, 0x25, 0x00, 0x00, 0x00, 0x00 }).?;
    try testing.expectEqual(Kind.lea_rsp, rip.kind);
    try testing.expectEqual(@as(?u4, null), rip.reg);
}

test "decode: the addressing modes that are silent when misread" {
    // mod=0, rm=5 is `[rip+disp32]`, NOT "no displacement". Seven bytes:
    // `mov rax, [rip+0]`.
    try expectInsn(7, .other, &[_]u8{ 0x48, 0x8b, 0x05, 0x00, 0x00, 0x00, 0x00 });
    // rm=4 pulls in a SIB byte: `mov rax, [rsp]` is four bytes.
    try expectInsn(4, .other, &[_]u8{ 0x48, 0x8b, 0x04, 0x24 });
    // SIB with base=5 and mod=0 carries its own disp32: `mov rax, [rax*4 + 0]`.
    try expectInsn(8, .other, &[_]u8{ 0x48, 0x8b, 0x04, 0x85, 0x00, 0x00, 0x00, 0x00 });
    // mod=1 is a one-byte displacement, mod=2 a four-byte one.
    try expectInsn(4, .other, &[_]u8{ 0x48, 0x8b, 0x45, 0x10 });
    try expectInsn(7, .other, &[_]u8{ 0x48, 0x8b, 0x85, 0x10, 0x00, 0x00, 0x00 });
    // mod=3 has no displacement and no SIB, even with rm=4: `mov rax, rsp`.
    try expectInsn(3, .other, &[_]u8{ 0x48, 0x8b, 0xc4 });
}

test "decode: immediate widths follow the operand size, and REX.W wins over 0x66" {
    // `mov eax, imm32`: five bytes.
    try expectInsn(5, .other, &[_]u8{ 0xb8, 0x00, 0x00, 0x00, 0x00 });
    // `mov rax, imm64`: ten. The one place a 64-bit operand takes a 64-bit
    // immediate, and reading it as imm32 leaves four bytes of the constant to be
    // decoded as the next instruction.
    try expectInsn(10, .other, &[_]u8{ 0x48, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0 });
    // `mov ax, imm16` with the 0x66 prefix: four bytes.
    try expectInsn(4, .other, &[_]u8{ 0x66, 0xb8, 0x00, 0x00 });

    // A 64-bit operand still takes a 32-bit immediate everywhere else: `mov
    // qword [rax], imm32` is seven bytes, not eleven.
    try expectInsn(7, .other, &[_]u8{ 0x48, 0xc7, 0x00, 0x00, 0x00, 0x00, 0x00 });

    // REX.W with 0x66 present: REX wins, so the immediate is four bytes and not
    // two. Both prefixes appear together in real code, and the wrong precedence is
    // a two-byte error.
    try expectInsn(8, .other, &[_]u8{ 0x66, 0x48, 0xc7, 0x00, 0x00, 0x00, 0x00, 0x00 });
}

test "decode: refuses rather than guessing, and never runs past the buffer" {
    // Truncated: a `call rel32` with three of its four displacement bytes. "Not
    // enough here to know" and "not an instruction" get the same caution, because
    // acting on a partial read is what a forward walk must never do.
    try testing.expect(decode(&[_]u8{ 0xe8, 0x00, 0x00, 0x00 }) == null);
    try testing.expect(decode(&[_]u8{0x48}) == null); // a REX prefix and nothing else
    try testing.expect(decode(&.{}) == null);
    // A ModRM that promises a displacement the buffer does not have.
    try testing.expect(decode(&[_]u8{ 0x48, 0x8b, 0x85, 0x10 }) == null);

    // VEX is decoded now (see the VEX test), but a map-1 opcode outside the SSE
    // tables is still refused — its length is not derivable from the legacy
    // buckets, and a wrong length desynchronises the walk.
    try testing.expect(decode(&[_]u8{ 0xc5, 0xf8, 0xa2 }) == null);
    // A truncated VEX prefix: not enough bytes to even know the map.
    try testing.expect(decode(&[_]u8{0xc4}) == null);
    try testing.expect(decode(&[_]u8{ 0xc4, 0xe2 }) == null);

    // Opcodes that do not exist in 64-bit mode. Guessing a length for one is how a
    // walk over data "recognises" an epilogue.
    try testing.expect(decode(&[_]u8{0x06}) == null);
    try testing.expect(decode(&[_]u8{0x27}) == null);
    // A two-byte escape into something undefined.
    try testing.expect(decode(&[_]u8{ 0x0f, 0xff }) == null);

    // Nothing but prefixes, to the architectural limit and past it. A run like this
    // is not an instruction, and the loop must stop rather than read off the end.
    try testing.expect(decode(&([_]u8{0x66} ** 20)) == null);
    try testing.expect(decode(&([_]u8{0x66} ** 8)) == null);
}

test "decode: walks a real function end to end, landing on every boundary" {
    // The bytes of `main.add` from the Linux testee, and the *only* test here that
    // can catch a decoder that is self-consistently wrong: a length table can agree
    // with every hand-written expectation above and still drift over real code.
    //
    // Checked as a walk rather than as a list, because that is how both callers use
    // it. If any length is wrong the walk lands mid-instruction and every step after
    // it is decoded from the middle of the previous one — so this test fails at the
    // *end*, on the total, no matter which instruction was misread.
    //
    // Taken from `objdump -d`, which is the authority. It includes the shapes that
    // matter and that no synthetic case would have thought of: `seto` (a two-byte
    // 0x0f opcode with a ModRM and a SIB), `jne rel32` next to `jmp rel32`, and the
    // `mov %eax,0x10(%rsp)` form where rm == 4 pulls in a SIB byte.
    const add_bytes = [_]u8{
        0x55, // push %rbp
        0x48, 0x89, 0xe5, // mov %rsp,%rbp
        0x48, 0x83, 0xec, 0x20, // sub $0x20,%rsp
        0x89, 0x44, 0x24, 0x10, // mov %eax,0x10(%rsp)
        0x89, 0x54, 0x24, 0x14, // mov %edx,0x14(%rsp)
        0x01, 0xd0, // add %edx,%eax
        0x89, 0x04, 0x24, // mov %eax,(%rsp)
        0x0f, 0x90, 0x44, 0x24, 0x04, // seto 0x4(%rsp)
        0x8a, 0x54, 0x24, 0x04, // mov 0x4(%rsp),%dl
        0x89, 0x44, 0x24, 0x08, // mov %eax,0x8(%rsp)
        0x0f, 0x90, 0x44, 0x24, 0x0c, // seto 0xc(%rsp)
        0x80, 0xfa, 0x01, // cmp $0x1,%dl
        0x0f, 0x85, 0x05, 0x00, 0x00, 0x00, // jne
        0xe8, 0xcb, 0x4f, 0xe2, 0xff, // call
        0x8b, 0x44, 0x24, 0x08, // mov 0x8(%rsp),%eax
        0xe9, 0x00, 0x00, 0x00, 0x00, // jmp
        0x89, 0x44, 0x24, 0x18, // mov %eax,0x18(%rsp)
        0x48, 0x89, 0xec, // mov %rbp,%rsp
        0x5d, // pop %rbp
        0xc3, // ret
    };
    // The lengths objdump reports, in order.
    const expected = [_]u8{ 1, 3, 4, 4, 4, 2, 3, 5, 4, 4, 5, 3, 6, 5, 4, 5, 4, 3, 1, 1 };

    var offset: usize = 0;
    for (expected, 0..) |want, i| {
        const insn = decode(add_bytes[offset..]) orelse {
            std.debug.print("undecodable at instruction {d}, offset 0x{x}\n", .{ i, offset });
            return error.TestUnexpectedResult;
        };
        if (insn.length != want) {
            std.debug.print(
                "instruction {d} at offset 0x{x}: want {d} bytes, got {d}\n",
                .{ i, offset, want, insn.length },
            );
            return error.TestExpectedEqual;
        }
        offset += insn.length;
    }
    // Landed exactly on the end of the function. One byte off anywhere above and
    // this is the assertion that says so.
    try testing.expectEqual(add_bytes.len, offset);

    // And the identities along the way, which is what the callers act on.
    try testing.expectEqual(Kind.push, decode(add_bytes[0..]).?.kind);
    try testing.expectEqual(Kind.rsp_adjust, decode(add_bytes[4..]).?.kind);
    try testing.expectEqual(@as(i64, -0x20), decode(add_bytes[4..]).?.rsp_delta);
    // The epilogue Zig emits, and the reason `rsp_from_reg` exists: `mov %rbp,%rsp`
    // is not an `rsp_adjust` — rsp is *replaced* by a whole register value, so there
    // is no delta to report, and reporting one would be inventing a number.
    const restore = decode(add_bytes[66..]).?;
    try testing.expectEqual(Kind.rsp_from_reg, restore.kind);
    // rbp is 5 in the encoding order. The source is ModRM.reg while the destination
    // is ModRM.rm, which is the opposite of how `mov %rbp,%rsp` reads.
    try testing.expectEqual(@as(?u4, 5), restore.reg);
    try testing.expectEqual(@as(i64, 0), restore.rsp_delta);

    const pop_rbp = decode(add_bytes[69..]).?;
    try testing.expectEqual(Kind.pop, pop_rbp.kind);
    try testing.expectEqual(@as(?u4, 5), pop_rbp.reg);
    try testing.expectEqual(Kind.ret, decode(add_bytes[70..]).?.kind);
}

fn expectText(expected: []const u8, address: u64, bytes: []const u8) !void {
    const insn = decodeAt(bytes, address) orelse return error.TestUnexpectedResult;
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeInsn(&writer, insn, null);
    try testing.expectEqualStrings(expected, writer.buffered());
}

test "writeInsn: the same function objdump printed, in Intel syntax" {
    // The instructions of `main.add`, each checked against the AT&T listing in the
    // length test above — which is the point of doing both against one function: the
    // lengths are validated by a walk, and the *names* are validated by having a real
    // disassembler's output for the same bytes to compare against.
    try expectText("push rbp", 0, &[_]u8{0x55});
    try expectText("mov rbp, rsp", 0, &[_]u8{ 0x48, 0x89, 0xe5 });
    try expectText("sub rsp, 0x20", 0, &[_]u8{ 0x48, 0x83, 0xec, 0x20 });
    // objdump: `mov %eax,0x10(%rsp)`. rm == 4 pulls in a SIB whose index field is 4
    // with REX.X clear, which means *no index* — printing it as one would give
    // `[rsp + rsp*1]`.
    try expectText("mov dword ptr [rsp + 0x10], eax", 0, &[_]u8{ 0x89, 0x44, 0x24, 0x10 });
    try expectText("add eax, edx", 0, &[_]u8{ 0x01, 0xd0 });
    // A displacement of zero prints as no displacement at all, like objdump's `(%rsp)`.
    try expectText("mov dword ptr [rsp], eax", 0, &[_]u8{ 0x89, 0x04, 0x24 });
    try expectText("seto byte ptr [rsp + 0x4]", 0, &[_]u8{ 0x0f, 0x90, 0x44, 0x24, 0x04 });
    try expectText("mov dl, byte ptr [rsp + 0x4]", 0, &[_]u8{ 0x8a, 0x54, 0x24, 0x04 });
    try expectText("cmp dl, 1", 0, &[_]u8{ 0x80, 0xfa, 0x01 });
    try expectText("mov rsp, rbp", 0, &[_]u8{ 0x48, 0x89, 0xec });
    try expectText("pop rbp", 0, &[_]u8{0x5d});
    try expectText("ret", 0, &[_]u8{0xc3});
}

test "writeInsn: a branch target is an address, not a displacement" {
    // objdump printed `jne 1200a85` for these bytes at 0x1200a7a — an absolute
    // address, because that is the useful form. The displacement is measured from the
    // byte *after* the instruction, so 0x1200a7a + 6 + 5 = 0x1200a85. Computing it
    // from the instruction's start instead lands six bytes early, which is a plausible
    // address a few instructions off.
    try expectText(
        "jne 0x1200a85",
        0x1200a7a,
        &[_]u8{ 0x0f, 0x85, 0x05, 0x00, 0x00, 0x00 },
    );
    // objdump: `call 1025a50` from 0x1200a80. A negative displacement, which is where
    // the sign extension of the rel32 shows up: unsigned, this lands at 0x3202a50.
    try expectText(
        "call 0x1025a50",
        0x1200a80,
        &[_]u8{ 0xe8, 0xcb, 0x4f, 0xe2, 0xff },
    );
    // A short backward jump.
    try expectText("jmp 0x1000", 0x1010, &[_]u8{ 0xeb, 0xee });

    // rip-relative memory: also resolved, for the same reason. 0x2000 + 7 + 0x10.
    try expectText(
        "mov rax, qword ptr [0x2017]",
        0x2000,
        &[_]u8{ 0x48, 0x8b, 0x05, 0x10, 0x00, 0x00, 0x00 },
    );
}

test "writeInsn: operand shapes that are easy to print wrong" {
    // A SIB with a real index and a scale.
    try expectText(
        "mov rax, qword ptr [rax + rbx*8]",
        0,
        &[_]u8{ 0x48, 0x8b, 0x04, 0xd8 },
    );
    // A negative displacement keeps its sign instead of becoming an enormous positive
    // one, which is what a u64 cast would show.
    try expectText("lea rax, qword ptr [rbp - 0x20]", 0, &[_]u8{ 0x48, 0x8d, 0x45, 0xe0 });
    // The widths of `movzx`/`movsx` differ between the two operands — that is what they
    // are for, and printing one size for both hides the conversion.
    try expectText("movzx eax, byte ptr [rcx]", 0, &[_]u8{ 0x0f, 0xb6, 0x01 });
    try expectText("movsx rax, word ptr [rcx]", 0, &[_]u8{ 0x48, 0x0f, 0xbf, 0x01 });
    try expectText("movsxd rax, dword ptr [rcx]", 0, &[_]u8{ 0x48, 0x63, 0x01 });
    // The REX-only low-byte names, which exist because the legacy `ah`/`ch` spellings
    // occupy the same slots without a REX prefix.
    try expectText("mov spl, 1", 0, &[_]u8{ 0x40, 0xb4, 0x01 });
    // A 64-bit immediate, the one place it really is eight bytes.
    try expectText("mov rax, 0x123456789", 0, &[_]u8{ 0x48, 0xb8, 0x89, 0x67, 0x45, 0x23, 0x01, 0, 0, 0 });
    // Shifts: by 1 and by cl, where the count is implicit in the opcode.
    try expectText("shl eax, 1", 0, &[_]u8{ 0xd1, 0xe0 });
    try expectText("sar eax, cl", 0, &[_]u8{ 0xd3, 0xf8 });
    try expectText("shl rax, 3", 0, &[_]u8{ 0x48, 0xc1, 0xe0, 0x03 });
    // Group 3, where slots 0 and 1 take an immediate and the rest do not.
    try expectText("test eax, 0x100", 0, &[_]u8{ 0xf7, 0xc0, 0x00, 0x01, 0x00, 0x00 });
    try expectText("neg rax", 0, &[_]u8{ 0x48, 0xf7, 0xd8 });
    // An indirect call is always through a 64-bit operand in long mode.
    try expectText("call qword ptr [0x1006]", 0x1000, &[_]u8{ 0xff, 0x15, 0x00, 0x00, 0x00, 0x00 });
    try expectText("cmove eax, ecx", 0, &[_]u8{ 0x0f, 0x44, 0xc1 });
}

test "writeInsn: an instruction it cannot name says so, and stays one line" {
    // A measured-but-unnamed instruction. The listing must still be able to advance,
    // which is why length and name are separate answers — the alternative is a page
    // that goes wrong from the first unnamed instruction onwards. `prefetcht0` is
    // measured (a plain ModRM) and deliberately unnamed.
    const insn = decode(&[_]u8{ 0x0f, 0x18, 0x09 }).?; // prefetcht0 [rcx]
    try testing.expectEqual(@as(u8, 3), insn.length);
    try testing.expect(insn.mnemonic == null);
    try expectText("(unknown)", 0, &[_]u8{ 0x0f, 0x18, 0x09 });
}

test "writeInsn: SSE names follow the mandatory prefix" {
    // The same opcode byte, four different instructions. Naming by opcode alone
    // prints `movups` for a `movsd` — a listing that reads fine and lies about
    // both the width and the semantics.
    try expectText("movups xmm0, xmmword ptr [rcx]", 0, &[_]u8{ 0x0f, 0x10, 0x01 });
    try expectText("movupd xmm0, xmmword ptr [rcx]", 0, &[_]u8{ 0x66, 0x0f, 0x10, 0x01 });
    try expectText("movsd xmm0, qword ptr [rsp + 0x38]", 0, &[_]u8{ 0xf2, 0x0f, 0x10, 0x44, 0x24, 0x38 });
    try expectText("movss xmm1, dword ptr [rcx]", 0, &[_]u8{ 0xf3, 0x0f, 0x10, 0x09 });
    // Both 0x66 and 0xf2 present: the repeat prefix wins, as in hardware.
    try expectText("movsd xmm0, xmm1", 0, &[_]u8{ 0x66, 0xf2, 0x0f, 0x10, 0xc1 });

    // Register-direct, stores, and the REX.R/REX.B extensions into xmm8..15.
    try expectText("movaps xmm1, xmm0", 0, &[_]u8{ 0x0f, 0x28, 0xc8 });
    try expectText("movaps xmmword ptr [rcx], xmm1", 0, &[_]u8{ 0x0f, 0x29, 0x09 });
    try expectText("xorps xmm0, xmm0", 0, &[_]u8{ 0x0f, 0x57, 0xc0 });
    try expectText("pxor xmm0, xmm0", 0, &[_]u8{ 0x66, 0x0f, 0xef, 0xc0 });
    try expectText("divsd xmm0, xmm1", 0, &[_]u8{ 0xf2, 0x0f, 0x5e, 0xc1 });
    try expectText("addss xmm10, xmm3", 0, &[_]u8{ 0xf3, 0x44, 0x0f, 0x58, 0xd3 });
    try expectText("movdqu xmm0, xmmword ptr [rsp]", 0, &[_]u8{ 0xf3, 0x0f, 0x6f, 0x04, 0x24 });
    try expectText("movdqa xmmword ptr [rcx], xmm0", 0, &[_]u8{ 0x66, 0x0f, 0x7f, 0x01 });
    try expectText("ucomisd xmm0, xmm1", 0, &[_]u8{ 0x66, 0x0f, 0x2e, 0xc1 });

    // The GPR crossings, where one side is not an XMM register at all.
    try expectText("cvtsi2sd xmm0, rdi", 0, &[_]u8{ 0xf2, 0x48, 0x0f, 0x2a, 0xc7 });
    try expectText("cvttsd2si eax, xmm1", 0, &[_]u8{ 0xf2, 0x0f, 0x2c, 0xc1 });
    try expectText("movq rax, xmm0", 0, &[_]u8{ 0x66, 0x48, 0x0f, 0x7e, 0xc0 });
    try expectText("movd xmm0, eax", 0, &[_]u8{ 0x66, 0x0f, 0x6e, 0xc0 });
    try expectText("movq qword ptr [rsp + 0x20], xmm9", 0, &[_]u8{ 0x66, 0x44, 0x0f, 0xd6, 0x4c, 0x24, 0x20 });
    try expectText("movmskps eax, xmm3", 0, &[_]u8{ 0x0f, 0x50, 0xc3 });

    // The shift groups name by ModRM.reg; the register is in the *rm* field.
    try expectText("psrldq xmm0, 8", 0, &[_]u8{ 0x66, 0x0f, 0x73, 0xd8, 0x08 });
    try expectText("psllq xmm2, 0x20", 0, &[_]u8{ 0x66, 0x0f, 0x73, 0xf2, 0x20 });
    // An unassigned slot in the group is measured, never named.
    {
        const insn = decode(&[_]u8{ 0x66, 0x0f, 0x73, 0xc8, 0x08 }).?; // reg=1: unassigned
        try testing.expectEqual(@as(u8, 5), insn.length);
        try testing.expect(insn.mnemonic == null);
    }

    // pshufd carries an imm8 the listing drops (two operand slots, same trade
    // as imul) — but the *length* must include it, or the walk desynchronises.
    {
        const insn = decode(&[_]u8{ 0x66, 0x0f, 0x70, 0xc8, 0x4e }).?;
        try testing.expectEqual(@as(u8, 5), insn.length);
        try testing.expectEqualStrings("pshufd", insn.mnemonic.?);
    }
    try expectText("pshufd xmm1, xmm0", 0, &[_]u8{ 0x66, 0x0f, 0x70, 0xc8, 0x4e });

    // The alignment nop that shows up between every pair of functions —
    // named, operand suppressed, and the byte after it still lines up.
    {
        const insn = decode(&[_]u8{ 0x66, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 }).?;
        try testing.expectEqual(@as(u8, 9), insn.length);
        try testing.expectEqualStrings("nop", insn.mnemonic.?);
    }

    // An MMX ancestor (no 0x66): measured, not renamed to its SSE homonym.
    {
        const insn = decode(&[_]u8{ 0x0f, 0x60, 0xc1 }).?; // punpcklbw mm0, mm1
        try testing.expectEqual(@as(u8, 3), insn.length);
        try testing.expect(insn.mnemonic == null);
    }
}

test "writeInsn: VEX shares the tables, adds the v and the third operand" {
    // The two encodings that stopped the listing dead in the release testee's
    // `main` — these exact bytes, read out of the binary. VEX R/X/B arrive
    // inverted, so `c4 c1` (B̄=0) reaches r8..r15 and xmm8..15.
    try expectText("vcvtsi2sd xmm0, xmm5, r15", 0, &[_]u8{ 0xc4, 0xc1, 0xd3, 0x2a, 0xc7 });
    // 0x1000 + 8 bytes of instruction + 0x6ee2a of displacement: the rip
    // resolution has to run over op3 too, or a VEX memory source prints the
    // raw displacement as an absolute address.
    try expectText("vmulsd xmm6, xmm0, qword ptr [0x6fe32]", 0x1000, &[_]u8{ 0xc5, 0xfb, 0x59, 0x35, 0x2a, 0xee, 0x06, 0x00 });

    // The two-byte form, and L=1 widening the packed families to ymm.
    try expectText("vmovups xmm0, xmmword ptr [rcx]", 0, &[_]u8{ 0xc5, 0xf8, 0x10, 0x01 });
    try expectText("vmovdqu ymm0, ymmword ptr [rax]", 0, &[_]u8{ 0xc5, 0xfe, 0x6f, 0x00 });
    try expectText("vmovdqu ymmword ptr [rax], ymm0", 0, &[_]u8{ 0xc5, 0xfe, 0x7f, 0x00 });
    // Three-operand arithmetic: dst, vvvv, src — vvvv is bitwise-inverted in
    // the prefix, and reading it uninverted swaps in the wrong register.
    try expectText("vaddsd xmm0, xmm1, xmm2", 0, &[_]u8{ 0xc5, 0xf3, 0x58, 0xc2 });
    try expectText("vxorps ymm1, ymm2, ymm3", 0, &[_]u8{ 0xc5, 0xec, 0x57, 0xcb });
    // A VEX shift: the destination is vvvv, the shifted register is in rm.
    try expectText("vpsrlq xmm1, xmm2, 8", 0, &[_]u8{ 0xc5, 0xf1, 0x73, 0xd2, 0x08 });
    // vzeroupper, which sits between vector code and every call boundary.
    try expectText("vzeroupper", 0, &[_]u8{ 0xc5, 0xf8, 0x77 });

    // A scalar with L set is not named — the bit is ignored by hardware and
    // never emitted; naming it would put ymm names on an 8-byte operation.
    {
        const insn = decode(&[_]u8{ 0xc5, 0xff, 0x58, 0xc2 }).?; // vaddsd with L=1
        try testing.expectEqual(@as(u8, 4), insn.length);
        try testing.expect(insn.mnemonic == null);
    }

    // The 0x0f38/0x0f3a maps: measured (0x3a carries an imm8), named for
    // nothing yet — a listing stays aligned across a vpbroadcastb.
    {
        const insn = decode(&[_]u8{ 0xc4, 0xe2, 0x7d, 0x18, 0x00 }).?; // vbroadcastss
        try testing.expectEqual(@as(u8, 5), insn.length);
        try testing.expect(insn.mnemonic == null);
    }
    {
        const insn = decode(&[_]u8{ 0xc4, 0xe3, 0x7d, 0x19, 0xc1, 0x01 }).?; // vextractf128
        try testing.expectEqual(@as(u8, 6), insn.length);
        try testing.expect(insn.mnemonic == null);
    }
}

test "decode: EVEX is measured exactly, and named only when print can be honest" {
    // The bytes at main.zig:90 of the debug testee on an AVX-512 machine.
    // Before the 0x62 arm existed these were measured as BOUND (two bytes) and
    // the listing then read `dec` and `jnp` out of the middle of the convert —
    // the exact desynchronisation the file's header rule exists to prevent.
    try expectText("vcvtusi2sd xmm0, xmm0, rcx", 0, &[_]u8{ 0x62, 0xf1, 0xff, 0x08, 0x7b, 0xc1 });
    try testing.expectEqual(@as(u8, 6), decode(&[_]u8{ 0x62, 0xf1, 0xff, 0x08, 0x7b, 0xc1 }).?.length);

    // A compressed disp8: the stored byte is scaled by the operand width, and
    // an unscaled print shows the wrong address. The name goes, the length
    // stays — seven bytes, and the next line is still the next instruction.
    {
        const insn = decode(&[_]u8{ 0x62, 0xf1, 0xff, 0x08, 0x11, 0x45, 0xf8 }).?;
        try testing.expectEqual(@as(u8, 7), insn.length);
        try testing.expect(insn.mnemonic == null);
    }
    // An opmask (aaa != 0): a `{k1}` this printer cannot spell. Unnamed.
    {
        const insn = decode(&[_]u8{ 0x62, 0xf1, 0xff, 0x09, 0x7b, 0xc1 }).?;
        try testing.expectEqual(@as(u8, 6), insn.length);
        try testing.expect(insn.mnemonic == null);
    }
    // Truncated prefixes and a violated fixed bit are refusals, not guesses.
    try testing.expect(decode(&[_]u8{ 0x62, 0xf1 }) == null);
    try testing.expect(decode(&[_]u8{ 0x62, 0xf1, 0xfb, 0x08, 0x7b, 0xc1 }) == null);
}

test "decode: length never exceeds the architectural maximum" {
    // The longest legal shapes, to pin that the limit is not being computed as a
    // side effect of the buffer size.
    const longest = decode(&[_]u8{ 0x48, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0 }).?;
    try testing.expect(longest.length <= max_length);

    // A 15-byte-legal monster: prefixes, REX, opcode, ModRM, SIB, disp32, imm32.
    // `add qword [rax*4 + 0x11223344], 0x55667788` with a segment override.
    const monster = [_]u8{ 0x64, 0x48, 0x81, 0x04, 0x85, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55 };
    const decoded = decode(&monster).?;
    try testing.expectEqual(@as(u8, 13), decoded.length);
    try testing.expect(decoded.length <= max_length);
}
