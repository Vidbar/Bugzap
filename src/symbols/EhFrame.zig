//! Unwinding on ELF: `.eh_frame` in place of `.pdata`/`.xdata`.
//!
//! WHAT THIS IS AND IS NOT. The CFI bytecode interpreter is `std.debug.Dwarf`'s —
//! it is a real virtual machine with a rule stack, and hand-writing a second one
//! would be volunteering for a class of bug that is invisible until a backtrace is
//! quietly wrong. What is here is everything std cannot do for us, because std
//! unwinds *itself* and we unwind another process:
//!
//!   - applying the rules a row describes by reading the debuggee's memory;
//!   - translating between DWARF's register numbering and ours;
//!   - moving addresses between the link-time space the tables speak and the
//!     run-time space the debuggee lives in.
//!
//! THE ONE RULE THAT MATTERS MOST: **an expression rule is refused, not guessed.**
//! `DW_CFA_expression` and friends carry a DWARF program that has to be evaluated
//! against the debuggee; until that is wired up, a frame that needs one cannot be
//! recovered. Stopping the walk there is the honest answer. Treating the rule as
//! "unchanged" would produce a caller frame built from a callee's registers — a
//! backtrace that looks completely ordinary and names functions that are not on
//! the stack, which is this project's most expensive failure mode.

const std = @import("std");
const Unwind = @import("Unwind.zig");

const Self = @This();
const StdUnwind = std.debug.Dwarf.Unwind;
const VirtualMachine = StdUnwind.VirtualMachine;

/// What `load` can refuse with. Separate from `StepError` because a section that
/// cannot be indexed is a property of the image, while a rule that cannot be
/// applied is a property of one frame.
pub const LoadError = error{NoEhFrame} || std.mem.Allocator.Error;

pub const StepError = error{
    /// The row needs a DWARF expression evaluated in the debuggee. See the header.
    UnwindRuleNotSupported,
} || Unwind.ReadError || std.mem.Allocator.Error;

allocator: std.mem.Allocator,
/// Owned copy of the section. The bytes must outlive every lookup, and the file
/// they came from does not.
section: []const u8,
inner: StdUnwind,
/// Where the tables think the image is, and where it actually is. Their
/// difference is the only thing that makes a run-time pc comparable to an FDE.
preferred_base: u64,
actual_base: u64,

/// Take ownership of a copy of `.eh_frame` and index it.
///
/// `section_vaddr` is the address the section is *linked* at, not where it is
/// mapped: every pointer inside `.eh_frame` is encoded relative to it, so a
/// run-time address here would shift every FDE by the load bias and the binary
/// search would miss every function in the image.
pub fn load(
    gpa: std.mem.Allocator,
    section_bytes: []const u8,
    section_vaddr: u64,
    preferred_base: u64,
    actual_base: u64,
) LoadError!Self {
    if (section_bytes.len == 0) return error.NoEhFrame;
    const owned = try gpa.dupe(u8, section_bytes);
    errdefer gpa.free(owned);

    var inner = StdUnwind.initSection(.eh_frame, section_vaddr, owned);
    errdefer inner.deinit(gpa);
    // `need_lookup` builds the sorted FDE table; without it every step would be a
    // linear scan of every function in the image, once per frame.
    inner.prepare(gpa, 8, .little, true, false) catch return error.NoEhFrame;

    return .{
        .allocator = gpa,
        .section = owned,
        .inner = inner,
        .preferred_base = preferred_base,
        .actual_base = actual_base,
    };
}

pub fn deinit(self: *Self) void {
    self.inner.deinit(self.allocator);
    self.allocator.free(self.section);
}

/// DWARF x86-64 register numbers, as the psABI assigns them.
///
/// NOT in the same order as the CodeView numbering, and not in the same order as
/// our own `Unwind.Reg` either: DWARF puts rdx at 1 and rcx at 2, which is the
/// reverse of what the natural encoding order suggests. Two registers swapped
/// here means a caller's frame is rebuilt with two of its values exchanged — the
/// backtrace still walks, the addresses are still plausible, and any value read
/// through those registers is wrong.
fn ourRegister(dwarf_number: u8) ?Unwind.Reg {
    return switch (dwarf_number) {
        0 => .rax,
        1 => .rdx,
        2 => .rcx,
        3 => .rbx,
        4 => .rsi,
        5 => .rdi,
        6 => .rbp,
        7 => .rsp,
        8 => .r8,
        9 => .r9,
        10 => .r10,
        11 => .r11,
        12 => .r12,
        13 => .r13,
        14 => .r14,
        15 => .r15,
        else => null, // 16 is the return address; 17+ are SSE and friends
    };
}

/// The DWARF column that holds the return address on x86-64.
const return_address_column: u8 = 16;

/// Does this row say the stack ends here?
///
/// `DW_CFA_undefined` on the return-address column is how CFI spells "there is no
/// caller". It is what `_start` and every thread entry point emit, and it is the
/// only in-band signal that the walk has reached the outermost frame.
///
/// FOUND BY AUDIT: `step` treated `.undefined` on every column alike — "the
/// register keeps its value" — which for column 16 left `return_address` null and
/// sent the code after the rule loop to `[cfa - 8]`. That is a qword of whatever
/// sits *above* the outermost frame, read as a return address, and the walk then
/// continued with only `looksLikeCode` between it and a chain of functions that
/// are not on the stack. Exactly the failure this file's header promises to
/// refuse, arriving through the one rule nobody thought was a rule.
fn stackEndsHere(columns: []const VirtualMachine.Column) bool {
    for (columns) |column| {
        if (column.register != return_address_column) continue;
        switch (column.rule) {
            .undefined => return true,
            // Everything else is a real rule, or the absence of one — and the
            // absence of one is not the end of the stack, it is "the return
            // address is where `call` left it". Deliberately narrow: treating
            // `.default` as the end too would cut a backtrace short on any
            // producer that emits it, and there is no way to tell that apart from
            // a frame we simply cannot describe.
            else => return false,
        }
    }
    return false;
}

/// Undo one frame. Same contract as `Unwind.step`: true when the walk may go on.
///
/// Returns `error.UnwindRuleNotSupported` rather than a frame when a rule needs a
/// DWARF expression — see the header. The caller stops the backtrace there, which
/// reports fewer frames than exist and never reports frames that do not.
pub fn step(self: *Self, ctx: *Unwind.Context, reader: Unwind.Reader) StepError!bool {
    const entry_rsp = ctx.rsp();

    // Into the space the tables speak. For a non-PIE with ASLR off these are the
    // same number, which is exactly why getting it wrong is easy to miss.
    const link_pc = ctx.rip -% self.actual_base +% self.preferred_base;

    const fde_offset = (self.inner.lookupPc(link_pc, 8, .little) catch null) orelse
        return self.leafStep(ctx, reader, entry_rsp);
    const cie, const fde = self.inner.getFde(fde_offset, .little) catch
        return self.leafStep(ctx, reader, entry_rsp);
    if (link_pc < fde.pc_begin or link_pc - fde.pc_begin >= fde.pc_range)
        return self.leafStep(ctx, reader, entry_rsp);

    var vm: VirtualMachine = .{};
    defer vm.deinit(self.allocator);
    const row = vm.runTo(self.allocator, link_pc, cie, &fde, 8, .little) catch
        return self.leafStep(ctx, reader, entry_rsp);

    // The CFA is the anchor every other rule is measured from, so it comes first
    // and a missing one is fatal for this frame rather than defaulted to rsp.
    const cfa: u64 = switch (row.cfa) {
        .none => return self.leafStep(ctx, reader, entry_rsp),
        .expression => return error.UnwindRuleNotSupported,
        .reg_off => |spec| blk: {
            const reg = ourRegister(spec.register) orelse return error.UnwindRuleNotSupported;
            const base = ctx.get(reg);
            break :blk applyOffset(base, spec.offset) orelse return error.UnwindRuleNotSupported;
        },
    };

    // Built into a fresh context rather than in place: a rule may name a register
    // that a previous rule has already overwritten, and every rule is defined
    // against the state *on entry* to this frame.
    var next = ctx.*;
    var return_address: ?u64 = null;

    // Asked before any rule is applied: there is no caller to build, so building
    // one and then discarding it would only give the loop below a chance to fail
    // for some other reason and report *that* instead.
    if (stackEndsHere(vm.rowColumns(&row))) return false;

    for (vm.rowColumns(&row)) |column| {
        const value: ?u64 = switch (column.rule) {
            // "No rule" and "unchanged" both mean the register keeps its value,
            // which `next` already has.
            .default, .same_value => null,
            // The callee did not preserve it. Left as it is rather than zeroed:
            // zero is a value, and displaying it as the caller's would be a
            // confident lie about a register we simply do not know.
            .undefined => null,
            .offset => |n| try reader.u64At(applyOffset(cfa, n) orelse
                return error.UnwindRuleNotSupported),
            .val_offset => |n| applyOffset(cfa, n) orelse return error.UnwindRuleNotSupported,
            .register => |r| ctx.get(ourRegister(r) orelse return error.UnwindRuleNotSupported),
            .expression, .val_expression => return error.UnwindRuleNotSupported,
        };
        if (value) |v| {
            if (column.register == return_address_column) {
                return_address = v;
            } else if (ourRegister(column.register)) |reg| {
                next.set(reg, v);
            }
        }
    }

    // With no rule for the return address, it sits where `call` left it: just
    // below the CFA, which by definition is the caller's rsp before the push.
    const ra = return_address orelse try reader.u64At(cfa -% 8);

    next.rip = ra;
    next.set(.rsp, cfa);
    ctx.* = next;

    if (ra == 0) return false;
    // A frame that did not move the stack upwards means we followed garbage;
    // continuing would loop forever on the same bytes. Same guard as the
    // `.pdata` path, for the same reason.
    return ctx.rsp() > entry_rsp;
}

/// No FDE covers this pc: treat it as a leaf and pop the pushed return address.
///
/// The same fallback the `.pdata` unwinder uses, and it is a *guess* — an honest
/// one for a genuine leaf, wrong for a frame whose tables are simply missing. It
/// is bounded by the caller's `looksLikeCode` check, which is what keeps a wrong
/// guess from turning into a plausible chain of invented frames.
fn leafStep(self: *Self, ctx: *Unwind.Context, reader: Unwind.Reader, entry_rsp: u64) StepError!bool {
    _ = self;
    const return_address = try reader.u64At(ctx.rsp());
    ctx.rip = return_address;
    ctx.set(.rsp, ctx.rsp() + 8);
    if (return_address == 0) return false;
    return ctx.rsp() > entry_rsp;
}

/// `base + offset` where the offset is signed, refusing anything that leaves the
/// address space instead of wrapping into a plausible low address.
fn applyOffset(base: u64, offset: i64) ?u64 {
    if (offset >= 0) {
        const add: u64 = @intCast(offset);
        return std.math.add(u64, base, add) catch null;
    }
    // `-minInt(i64)` overflows i64, so negate in u64 space.
    const sub: u64 = @as(u64, @intCast(-(offset + 1))) + 1;
    return std.math.sub(u64, base, sub) catch null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "ourRegister matches the x86-64 psABI, including the rdx/rcx swap" {
    // The two that are easy to get backwards, and the reason this table is
    // written out rather than computed: DWARF numbers rdx before rcx.
    try testing.expectEqual(Unwind.Reg.rdx, ourRegister(1).?);
    try testing.expectEqual(Unwind.Reg.rcx, ourRegister(2).?);

    try testing.expectEqual(Unwind.Reg.rax, ourRegister(0).?);
    try testing.expectEqual(Unwind.Reg.rbx, ourRegister(3).?);
    try testing.expectEqual(Unwind.Reg.rsi, ourRegister(4).?);
    try testing.expectEqual(Unwind.Reg.rdi, ourRegister(5).?);
    try testing.expectEqual(Unwind.Reg.rbp, ourRegister(6).?);
    try testing.expectEqual(Unwind.Reg.rsp, ourRegister(7).?);
    try testing.expectEqual(Unwind.Reg.r8, ourRegister(8).?);
    try testing.expectEqual(Unwind.Reg.r15, ourRegister(15).?);

    // 16 is the return address column, not a general-purpose register: mapping it
    // onto one would write the caller's pc into whatever register sat there.
    try testing.expect(ourRegister(16) == null);
    // SSE and the rest are real columns we cannot restore. Null, so the caller
    // refuses rather than silently dropping them into a gpr slot.
    try testing.expect(ourRegister(17) == null);
    try testing.expect(ourRegister(255) == null);
}

test "stackEndsHere: only DW_CFA_undefined on column 16 ends the walk" {
    const Column = VirtualMachine.Column;

    // The end-of-stack marker itself: `_start` and thread entry points emit this,
    // and reading it as "the register keeps its value" is what made `step` read
    // [cfa-8] and invent a caller above the outermost frame.
    try testing.expect(stackEndsHere(&[_]Column{.{ .register = 16, .rule = .undefined }}));
    // Found among other columns, not just alone.
    try testing.expect(stackEndsHere(&[_]Column{
        .{ .register = 6, .rule = .{ .offset = -16 } },
        .{ .register = 16, .rule = .undefined },
        .{ .register = 3, .rule = .same_value },
    }));

    // The ordinary case, which must keep walking: the CIE's own
    // `DW_CFA_offset(16, 1)`.
    try testing.expect(!stackEndsHere(&[_]Column{.{ .register = 16, .rule = .{ .offset = -8 } }}));
    // No column for 16 at all. Not the end of the stack — it means the return
    // address is still where `call` put it, just below the CFA.
    try testing.expect(!stackEndsHere(&[_]Column{.{ .register = 6, .rule = .{ .offset = -16 } }}));
    try testing.expect(!stackEndsHere(&.{}));

    // `.undefined` on an ordinary register is a callee-clobbered GPR and says
    // nothing about the stack. Ending the walk on it would truncate a backtrace
    // at the first frame that scratched a register, which is every frame.
    try testing.expect(!stackEndsHere(&[_]Column{
        .{ .register = 0, .rule = .undefined },
        .{ .register = 2, .rule = .undefined },
    }));
    // 17 and up are SSE and friends; the boundary at 16 has to be exact.
    try testing.expect(!stackEndsHere(&[_]Column{.{ .register = 17, .rule = .undefined }}));
    try testing.expect(!stackEndsHere(&[_]Column{.{ .register = 15, .rule = .undefined }}));
}

test "applyOffset refuses to leave the address space instead of wrapping" {
    try testing.expectEqual(@as(?u64, 0x1010), applyOffset(0x1000, 0x10));
    try testing.expectEqual(@as(?u64, 0x0ff0), applyOffset(0x1000, -0x10));
    try testing.expectEqual(@as(?u64, 0x1000), applyOffset(0x1000, 0));

    // A CFA rule of `rsp - 8` at rsp = 0 is nonsense from a corrupt table.
    // Wrapping would give 0xfffffffffffffff8, an address that reads as a
    // perfectly ordinary pointer and belongs to nothing.
    try testing.expectEqual(@as(?u64, null), applyOffset(0, -8));
    try testing.expectEqual(@as(?u64, null), applyOffset(std.math.maxInt(u64), 1));

    // The extremes of the signed range. `-minInt(i64)` is not representable as
    // i64, which is why the negation is done in u64 space.
    try testing.expectEqual(@as(?u64, null), applyOffset(0, std.math.minInt(i64)));
    // maxInt(u64) - 2^63 is 2^63 - 1, not 2^63. Worth spelling out: this is the
    // one place the negation has to happen in u64 space, and an off-by-one here
    // would be an off-by-one on every address the rule produces.
    try testing.expectEqual(
        @as(?u64, std.math.maxInt(i64)),
        applyOffset(std.math.maxInt(u64), std.math.minInt(i64)),
    );
    try testing.expectEqual(@as(?u64, null), applyOffset(std.math.maxInt(u64), std.math.maxInt(i64)));
    try testing.expectEqual(
        @as(?u64, std.math.maxInt(i64)),
        applyOffset(0, std.math.maxInt(i64)),
    );
}

test "EhFrame.load refuses an empty section rather than indexing nothing" {
    // A stripped binary has no `.eh_frame`. Refusing by name lets the caller say
    // "backtraces stop at the current frame", which is what the CLI prints.
    try testing.expectError(error.NoEhFrame, load(testing.allocator, "", 0, 0, 0));
}
