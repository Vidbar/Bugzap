//! Windows x64 stack unwinding from the PE exception directory.
//!
//! On x64 Windows there is no frame pointer to rely on: the ABI makes rbp a
//! normal callee-saved register and optimized code uses it for whatever it
//! likes. Instead every non-leaf function is described in `.pdata` by a
//! `RUNTIME_FUNCTION`, which points at an `UNWIND_INFO` in `.xdata` listing the
//! prologue's stack operations. Replaying those operations backwards turns a
//! frame into its caller. That is exact, not heuristic, and it is what makes
//! backtraces work in ReleaseFast builds.
//!
//! Everything here reads through a `Reader` rather than touching the file on
//! disk, because the mapped image in the debuggee is the authority (and the
//! same code then works for a DLL, or for a JIT-registered table later). It
//! also means the whole module is testable against a synthetic image in a
//! buffer, with no process involved.
//!
//! Reference: "x64 exception handling" in the MSVC docs, and the
//! `RtlVirtualUnwind` behaviour it describes.
//!
//! EPILOGUES — the gap this header used to declare, now closed. Being stopped
//! *inside* a prologue was always handled (the codes carry their offsets, so we
//! replay only what has run). Being stopped inside an *epilogue* was not: by then the
//! stack has already been partly torn down, and undoing the whole prologue on top of
//! that over-unwinds by the frame size. Windows solves it by disassembling forward
//! from rip; that decoder now exists ([x86.zig](../x86.zig)) and `epilogueStep` below
//! does the same thing. One deliberate limitation is written down there: a `jmp`
//! terminator is not accepted, so a tail-call epilogue is still missed.

const std = @import("std");

const EhFrame = @import("EhFrame.zig");
const x86 = @import("../x86.zig");

const Self = @This();

pub const ReadError = error{ReadFailed};

pub const Error = error{
    NotAPeImage,
    NoExceptionDirectory,
    UnsupportedUnwindVersion,
    UnknownUnwindCode,
    MalformedUnwindInfo,
    UnwindChainTooDeep,
} || ReadError || std.mem.Allocator.Error;

/// How the unwinder gets at the debuggee's memory. A struct rather than a
/// generic parameter so `Unwind` stays a plain type callers can store.
pub const Reader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, address: u64, buffer: []u8) ReadError!void,

    pub fn read(self: Reader, address: u64, buffer: []u8) ReadError!void {
        return self.readFn(self.ctx, address, buffer);
    }

    pub fn u16At(self: Reader, address: u64) ReadError!u16 {
        var buf: [2]u8 = undefined;
        try self.read(address, &buf);
        return std.mem.readInt(u16, &buf, .little);
    }

    pub fn u32At(self: Reader, address: u64) ReadError!u32 {
        var buf: [4]u8 = undefined;
        try self.read(address, &buf);
        return std.mem.readInt(u32, &buf, .little);
    }

    pub fn u64At(self: Reader, address: u64) ReadError!u64 {
        var buf: [8]u8 = undefined;
        try self.read(address, &buf);
        return std.mem.readInt(u64, &buf, .little);
    }
};

/// x64 integer registers in the numbering the unwind codes use. Indexing an
/// array by this is why the opcodes below need no translation table.
pub const Reg = enum(u4) {
    rax,
    rcx,
    rdx,
    rbx,
    rsp,
    rbp,
    rsi,
    rdi,
    r8,
    r9,
    r10,
    r11,
    r12,
    r13,
    r14,
    r15,
};

/// The subset of machine state unwinding reads and writes. Volatile registers
/// are absent on purpose: unwinding cannot recover them, and pretending
/// otherwise would let a caller display a callee's leftovers as the caller's.
pub const Context = struct {
    rip: u64,
    gpr: [16]u64 = @splat(0),

    pub fn get(self: Context, r: Reg) u64 {
        return self.gpr[@intFromEnum(r)];
    }

    pub fn set(self: *Context, r: Reg, value: u64) void {
        self.gpr[@intFromEnum(r)] = value;
    }

    pub fn rsp(self: Context) u64 {
        return self.get(.rsp);
    }
};

/// One `.pdata` entry: the address range of a function and where its unwind
/// description lives.
pub const RuntimeFunction = struct {
    begin_rva: u32,
    end_rva: u32,
    unwind_info_rva: u32,
};

allocator: std.mem.Allocator,
image_base: u64,
/// Sorted by `begin_rva`. The PE spec requires the table to be sorted already,
/// but a binary search that silently misbehaves on a malformed image is a bad
/// trade for one sort at load time. Empty for an ELF image.
functions: []RuntimeFunction,
/// Set instead of `functions` when the image is an ELF: `.eh_frame` in place of
/// `.pdata`.
///
/// A field rather than a tagged union so that `Context`, `Reader`, `Reg` and the
/// contract of `step` stay one thing shared by both formats — the core asks the
/// same question either way, and only the answer's source differs. `step`
/// delegates on the first line; nothing else in this file knows ELF exists.
eh_frame: ?EhFrame = null,

pub fn deinit(self: *Self) void {
    if (self.eh_frame) |*eh| eh.deinit();
    self.allocator.free(self.functions);
}

/// An unwinder over an ELF's `.eh_frame`, for a module loaded at `image_base`.
pub fn loadEhFrame(
    gpa: std.mem.Allocator,
    image_base: u64,
    preferred_base: u64,
    section_bytes: []const u8,
    section_vaddr: u64,
) Error!Self {
    const eh = EhFrame.load(gpa, section_bytes, section_vaddr, preferred_base, image_base) catch
        return error.NoExceptionDirectory;
    return .{
        .allocator = gpa,
        .image_base = image_base,
        .functions = try gpa.alloc(RuntimeFunction, 0),
        .eh_frame = eh,
    };
}

/// A `.pdata` table with no entries at all is not an error: a tiny image can
/// legitimately be all leaf functions. It just means every unwind step falls
/// back to "return address on top of the stack".
const max_functions = 4 * 1024 * 1024;

/// Read the exception directory out of the image mapped at `image_base`.
pub fn load(gpa: std.mem.Allocator, image_base: u64, reader: Reader) Error!Self {
    const dir = try exceptionDirectory(image_base, reader);
    const count = @min(dir.size / 12, max_functions);

    const raw = try gpa.alloc(u8, count * 12);
    defer gpa.free(raw);
    if (count > 0) try reader.read(image_base + dir.rva, raw);

    const functions = try gpa.alloc(RuntimeFunction, count);
    errdefer gpa.free(functions);
    for (functions, 0..) |*f, i| {
        const entry = raw[i * 12 ..][0..12];
        f.* = .{
            .begin_rva = std.mem.readInt(u32, entry[0..4], .little),
            .end_rva = std.mem.readInt(u32, entry[4..8], .little),
            .unwind_info_rva = std.mem.readInt(u32, entry[8..12], .little),
        };
    }
    std.mem.sort(RuntimeFunction, functions, {}, struct {
        fn lessThan(_: void, a: RuntimeFunction, b: RuntimeFunction) bool {
            return a.begin_rva < b.begin_rva;
        }
    }.lessThan);

    return .{ .allocator = gpa, .image_base = image_base, .functions = functions };
}

/// A table built from literals, so the unwind logic can be tested without a PE.
pub fn forTesting(gpa: std.mem.Allocator, image_base: u64, functions: []const RuntimeFunction) !Self {
    const owned = try gpa.dupe(RuntimeFunction, functions);
    std.mem.sort(RuntimeFunction, owned, {}, struct {
        fn lessThan(_: void, a: RuntimeFunction, b: RuntimeFunction) bool {
            return a.begin_rva < b.begin_rva;
        }
    }.lessThan);
    return .{ .allocator = gpa, .image_base = image_base, .functions = owned };
}

const Directory = struct { rva: u32, size: u32 };

/// Walk DOS header -> PE signature -> optional header -> data directory 3.
fn exceptionDirectory(image_base: u64, reader: Reader) Error!Directory {
    const e_lfanew = try reader.u32At(image_base + 0x3c);
    const pe = image_base + e_lfanew;

    var signature: [4]u8 = undefined;
    try reader.read(pe, &signature);
    if (!std.mem.eql(u8, &signature, "PE\x00\x00")) return error.NotAPeImage;

    // COFF header is 20 bytes; the optional header follows it.
    const opt = pe + 4 + 20;
    // 0x20b = PE32+. A 32-bit image has no .pdata-based unwinding at all, and
    // its data directory sits at a different offset, so reject it outright
    // rather than read a field that means something else.
    if (try reader.u16At(opt) != 0x20b) return error.NotAPeImage;

    // NumberOfRvaAndSizes is the last field of the PE32+ optional header, at
    // +108; the directories start at +112, 8 bytes each.
    if (try reader.u32At(opt + 108) < 4) return error.NoExceptionDirectory;
    const rva = try reader.u32At(opt + 112 + 3 * 8);
    const size = try reader.u32At(opt + 112 + 3 * 8 + 4);
    if (rva == 0 or size < 12) return error.NoExceptionDirectory;
    return .{ .rva = rva, .size = size };
}

/// The `.pdata` entry covering `rva`, or null for a leaf function (which has
/// no entry at all) or an address outside the image's code.
pub fn lookup(self: *const Self, rva: u32) ?RuntimeFunction {
    var low: usize = 0;
    var high: usize = self.functions.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (self.functions[mid].begin_rva <= rva) low = mid + 1 else high = mid;
    }
    if (low == 0) return null;
    const f = self.functions[low - 1];
    return if (rva < f.end_rva) f else null;
}

// ---------------------------------------------------------------------------
// Unwinding
// ---------------------------------------------------------------------------

const UNW_FLAG_CHAININFO: u5 = 0x4;

const UnwindInfo = struct {
    version: u3,
    flags: u5,
    prolog_size: u8,
    count_of_codes: u8,
    frame_register: u4,
    frame_offset: u4,
    /// Raw code array, `count_of_codes` nodes of 2 bytes each.
    codes: []const u8,
};

/// Longest `UNWIND_INFO` possible: 4-byte header plus 255 two-byte nodes.
const max_info_bytes = 4 + 255 * 2;

fn readUnwindInfo(image_base: u64, rva: u32, reader: Reader, buf: *[max_info_bytes]u8) Error!UnwindInfo {
    try reader.read(image_base + rva, buf[0..4]);
    const version: u3 = @truncate(buf[0]);
    const flags: u5 = @truncate(buf[0] >> 3);
    const count = buf[2];
    // Version 1 is what LLD emits; version 2 adds epilogue codes, which we can
    // decode past but do not act on. Anything else is not this format.
    if (version != 1 and version != 2) return error.UnsupportedUnwindVersion;
    if (count > 0) try reader.read(image_base + rva + 4, buf[4..][0 .. @as(usize, count) * 2]);
    return .{
        .version = version,
        .flags = flags,
        .prolog_size = buf[1],
        .count_of_codes = count,
        .frame_register = @truncate(buf[3]),
        .frame_offset = @truncate(buf[3] >> 4),
        .codes = buf[4..][0 .. @as(usize, count) * 2],
    };
}

/// How many 2-byte nodes an opcode occupies, including its own. Getting this
/// wrong desynchronises the rest of the array, so it is kept as one table
/// rather than scattered through the switch.
fn nodeCount(op: u4, info: u4) Error!u8 {
    return switch (op) {
        0 => 1, // PUSH_NONVOL
        1 => switch (info) { // ALLOC_LARGE
            0 => 2,
            1 => 3,
            else => error.UnknownUnwindCode,
        },
        2 => 1, // ALLOC_SMALL
        3 => 1, // SET_FPREG
        4 => 2, // SAVE_NONVOL
        5 => 3, // SAVE_NONVOL_FAR
        6 => 2, // EPILOG (v2); deprecated SAVE_XMM (v1)
        7 => 3, // SPARE_CODE
        8 => 2, // SAVE_XMM128
        9 => 3, // SAVE_XMM128_FAR
        10 => 1, // PUSH_MACHFRAME
        else => error.UnknownUnwindCode,
    };
}

fn node(codes: []const u8, index: usize) Error!u16 {
    if ((index + 1) * 2 > codes.len) return error.MalformedUnwindInfo;
    return std.mem.readInt(u16, codes[index * 2 ..][0..2], .little);
}

/// Advance `ctx` from the current frame to its caller.
///
/// Returns false when there is no caller to walk to — a zero return address,
/// or a stack that stopped growing upwards, both of which mean we have run off
/// the end of the real frames.
pub fn step(self: *Self, ctx: *Context, reader: Reader) Error!bool {
    // ELF images answer from `.eh_frame`. Delegated on the first line so the rest
    // of this file remains purely about `.pdata`.
    if (self.eh_frame) |*eh| return eh.step(ctx, reader) catch |err| switch (err) {
        // A rule needing a DWARF expression stops the walk rather than inventing
        // a caller — see the header of EhFrame.zig. Reported as malformed info
        // because that is what the core already knows how to end a backtrace on.
        error.UnwindRuleNotSupported => error.MalformedUnwindInfo,
        else => |e| e,
    };

    const entry_rsp = ctx.rsp();

    if (ctx.rip >= self.image_base and ctx.rip - self.image_base <= std.math.maxInt(u32)) {
        const rva: u32 = @intCast(ctx.rip - self.image_base);
        if (self.lookup(rva)) |rf| {
            // Stopped inside the epilogue? Then the prologue must NOT be undone: the
            // stack has already been partly torn down and undoing it again
            // over-unwinds. See `epilogueStep`.
            if (try self.epilogueStep(ctx, reader, rf, entry_rsp)) |more| return more;

            var record = rf;
            var offset_in_function: u32 = rva - rf.begin_rva;
            var depth: u32 = 0;
            while (true) {
                depth += 1;
                if (depth > 32) return error.UnwindChainTooDeep;
                const outcome = try self.applyRecord(record, offset_in_function, ctx, reader);
                // PUSH_MACHFRAME already supplied rip and rsp; there is no
                // return address to pop on top of that.
                if (outcome.machine_frame) return ctx.rip != 0;
                const parent = outcome.chained_to orelse break;
                record = parent;
                // Only the function we are actually stopped in can be caught
                // mid-prologue. A chained parent's prologue ran to completion
                // long ago, so every one of its codes must be undone — an
                // offset past any possible prologue says exactly that.
                offset_in_function = std.math.maxInt(u32);
            }
        }
    }

    // Leaf function, or the prologue has been undone: the return address that
    // `call` pushed is now on top of the stack.
    const return_address = try reader.u64At(ctx.rsp());
    ctx.rip = return_address;
    ctx.set(.rsp, ctx.rsp() + 8);
    if (return_address == 0) return false;
    // A frame that did not move the stack upwards means we followed garbage;
    // continuing would loop forever on the same bytes.
    return ctx.rsp() > entry_rsp;
}

/// How many instructions an epilogue may be before we stop looking.
///
/// An epilogue is a stack adjustment, a handful of pops and a `ret`. Sixteen is
/// several times the longest real one; the bound exists so a walk over data cannot
/// run to the end of the function looking for a `ret` that is not there.
const max_epilogue_instructions = 16;

/// If `ctx.rip` sits inside an epilogue, undo the rest of it and produce the caller.
/// Null when it does not, which is the ordinary case and leaves `step` to undo the
/// prologue as before.
///
/// THE BUG THIS CLOSES, which this file's header has described as a known gap since
/// it was written: `.pdata` says what a function's *prologue* did, and unwinding
/// replays that backwards. Inside an epilogue some of it has already been undone by
/// the program itself, so replaying the whole prologue on top over-unwinds — by the
/// frame size, which produces a caller frame built from the wrong stack slot. It
/// shows up when a breakpoint is set on a function's closing line, which is an
/// entirely ordinary thing to do.
///
/// HOW IT IS RECOGNISED, and why forward and not backward: an epilogue is only
/// identifiable by what *follows* rip, because the bytes before it could be anything.
/// So this decodes forward and requires the whole sequence to be epilogue-shaped —
/// at most one stack restore, then only pops, then `ret`. Anything else and it is not
/// an epilogue, which is the answer for almost every instruction in a program.
///
/// **`jmp` is deliberately not accepted as a terminator.** A tail call does end an
/// epilogue, and accepting it would also accept every unconditional `jmp` in the
/// middle of a function — a loop back-edge, a jump to a shared exit block — where the
/// stack has *not* been torn down. Treating one of those as an epilogue reads `[rsp]`
/// as a return address and invents a caller. Losing tail-call epilogues is the
/// cheaper mistake, and it is one this comment can name.
fn epilogueStep(
    self: *const Self,
    ctx: *Context,
    reader: Reader,
    rf: RuntimeFunction,
    entry_rsp: u64,
) Error!?bool {
    // What the scan found, applied only once the whole sequence is confirmed. An
    // epilogue that turns out not to be one must leave `ctx` untouched.
    var pops: [max_epilogue_instructions]u4 = undefined;
    var pop_count: usize = 0;
    var restore: ?x86.Insn = null;

    var address = ctx.rip;
    const function_end = self.image_base + rf.end_rva;
    var seen: usize = 0;
    while (seen < max_epilogue_instructions) : (seen += 1) {
        if (address >= function_end) return null; // ran out of function, no `ret`
        const insn = readInstruction(reader, address) orelse return null;
        address += insn.length;

        switch (insn.kind) {
            .ret => {
                // The whole sequence checked out. Apply it now, to a copy, and only
                // commit if every read succeeds.
                var next = ctx.*;
                if (restore) |r| switch (r.kind) {
                    .rsp_adjust => {
                        // Only upwards. A `sub rsp` here would mean we are in a
                        // prologue, not an epilogue.
                        if (r.rsp_delta <= 0) return null;
                        next.set(.rsp, std.math.add(u64, next.rsp(), @intCast(r.rsp_delta)) catch
                            return null);
                    },
                    .rsp_from_reg => next.set(.rsp, next.gpr[r.reg.?]),
                    .lea_rsp => {
                        const base = r.reg orelse return null;
                        const from = next.gpr[base];
                        const moved = if (r.disp >= 0)
                            std.math.add(u64, from, @intCast(r.disp)) catch return null
                        else
                            std.math.sub(u64, from, @intCast(-@as(i64, r.disp))) catch return null;
                        next.set(.rsp, moved);
                    },
                    else => return null,
                };
                for (pops[0..pop_count]) |register| {
                    next.gpr[register] = try reader.u64At(next.rsp());
                    next.set(.rsp, std.math.add(u64, next.rsp(), 8) catch return null);
                }
                // And now the return address really is on top, because the epilogue
                // has been finished by hand.
                const return_address = try reader.u64At(next.rsp());
                next.set(.rsp, next.rsp() + 8);
                next.rip = return_address;
                ctx.* = next;
                if (return_address == 0) return false;
                return ctx.rsp() > entry_rsp;
            },

            .pop => {
                const register = insn.reg orelse return null;
                if (pop_count >= pops.len) return null;
                pops[pop_count] = register;
                pop_count += 1;
            },

            .rsp_adjust, .rsp_from_reg, .lea_rsp => {
                // At most one, and only before any pop: a stack restore after the
                // registers have been popped is not an epilogue shape, and applying
                // them in the wrong order would read the pops from the wrong slots.
                if (restore != null or pop_count > 0) return null;
                restore = insn;
            },

            // A `nop` between the last instruction and the function's end is
            // alignment padding, not part of the epilogue — but it is also harmless
            // to step over while looking for the `ret`.
            .nop => {},

            // Anything else: not an epilogue. Including `int3`, which at this point
            // is a breakpoint of ours in code we are trying to read — and reading
            // through it is exactly what `readMemory` already prevents, so meeting
            // one here means it is genuinely in the program.
            else => return null,
        }
    }
    return null;
}

/// Read and decode one instruction from the debuggee.
///
/// Shrinking reads for the same reason as `Debugger.instructionAt`: the reader is
/// all-or-nothing, and the last instruction before an unmapped page cannot be read
/// fifteen bytes at a time.
fn readInstruction(reader: Reader, address: u64) ?x86.Insn {
    var buffer: [x86.max_length]u8 = undefined;
    var want: usize = buffer.len;
    while (want > 0) : (want /= 2) {
        if (reader.read(address, buffer[0..want])) |_| {
            return x86.decode(buffer[0..want]);
        } else |_| {}
    }
    return null;
}

const Outcome = struct {
    chained_to: ?RuntimeFunction = null,
    machine_frame: bool = false,
};

fn applyRecord(
    self: *const Self,
    rf: RuntimeFunction,
    offset_in_function: u32,
    ctx: *Context,
    reader: Reader,
) Error!Outcome {
    var buf: [max_info_bytes]u8 = undefined;
    const info = try readUnwindInfo(self.image_base, rf.unwind_info_rva, reader, &buf);

    const in_prologue = offset_in_function < info.prolog_size;

    // The offsets in SAVE_NONVOL are measured from the base of the fixed stack
    // allocation, which is where rsp sits once the prologue is done. With a
    // frame register that base is recoverable from the register; without one it
    // is simply the current rsp — but only if the allocation has happened,
    // which inside the prologue it may not have.
    const frame_base = if (info.frame_register != 0 and framePointerEstablished(info, offset_in_function, in_prologue))
        ctx.gpr[info.frame_register] -% @as(u64, info.frame_offset) * 16
    else
        ctx.rsp();

    var i: usize = 0;
    while (i < info.count_of_codes) {
        const first = try node(info.codes, i);
        const code_offset: u8 = @truncate(first);
        const op: u4 = @truncate(first >> 8);
        const op_info: u4 = @truncate(first >> 12);
        const slots = try nodeCount(op, op_info);

        // Inside the prologue, only the operations that have already executed
        // may be undone. The array is ordered from the last prologue operation
        // backwards, but we still walk it in order and skip the ones whose
        // offset is beyond where we stopped.
        const executed = !in_prologue or code_offset <= offset_in_function;
        if (executed) switch (op) {
            0 => { // PUSH_NONVOL
                ctx.gpr[op_info] = try reader.u64At(ctx.rsp());
                ctx.set(.rsp, ctx.rsp() + 8);
            },
            1 => { // ALLOC_LARGE
                const size: u64 = if (op_info == 0)
                    @as(u64, try node(info.codes, i + 1)) * 8
                else
                    @as(u64, try node(info.codes, i + 1)) |
                        (@as(u64, try node(info.codes, i + 2)) << 16);
                ctx.set(.rsp, ctx.rsp() + size);
            },
            2 => ctx.set(.rsp, ctx.rsp() + (@as(u64, op_info) + 1) * 8), // ALLOC_SMALL
            3 => ctx.set(.rsp, ctx.gpr[info.frame_register] -% @as(u64, info.frame_offset) * 16), // SET_FPREG
            4 => { // SAVE_NONVOL
                const offset = @as(u64, try node(info.codes, i + 1)) * 8;
                ctx.gpr[op_info] = try reader.u64At(frame_base +% offset);
            },
            5 => { // SAVE_NONVOL_FAR
                const offset = @as(u64, try node(info.codes, i + 1)) |
                    (@as(u64, try node(info.codes, i + 2)) << 16);
                ctx.gpr[op_info] = try reader.u64At(frame_base +% offset);
            },
            // Epilogue markers and XMM saves move no integer register and no
            // stack pointer, so unwinding only has to step over them.
            6, 7, 8, 9 => {},
            10 => { // PUSH_MACHFRAME: a trap frame, pushed by the kernel.
                const at = ctx.rsp() + (if (op_info == 0) @as(u64, 0) else 8);
                ctx.rip = try reader.u64At(at);
                ctx.set(.rsp, try reader.u64At(at + 24));
                return .{ .machine_frame = true };
            },
            else => return error.UnknownUnwindCode,
        };
        i += slots;
    }

    if (info.flags & UNW_FLAG_CHAININFO == 0) return .{};

    // The parent's RUNTIME_FUNCTION follows the code array, which is padded to
    // an even number of nodes.
    const padded: u32 = (@as(u32, info.count_of_codes) + 1) & ~@as(u32, 1);
    const at = self.image_base + rf.unwind_info_rva + 4 + padded * 2;
    var entry: [12]u8 = undefined;
    try reader.read(at, &entry);
    return .{ .chained_to = .{
        .begin_rva = std.mem.readInt(u32, entry[0..4], .little),
        .end_rva = std.mem.readInt(u32, entry[4..8], .little),
        .unwind_info_rva = std.mem.readInt(u32, entry[8..12], .little),
    } };
}

/// Has SET_FPREG run yet? Outside the prologue the answer is always yes; inside
/// it, the frame register holds whatever the caller left there, and using it as
/// a frame base would produce an address from another function's frame.
fn framePointerEstablished(info: UnwindInfo, offset_in_function: u32, in_prologue: bool) bool {
    if (!in_prologue) return true;
    var i: usize = 0;
    while (i < info.count_of_codes) {
        const first = node(info.codes, i) catch return false;
        const op: u4 = @truncate(first >> 8);
        const op_info: u4 = @truncate(first >> 12);
        if (op == 3) return @as(u8, @truncate(first)) <= offset_in_function;
        i += nodeCount(op, op_info) catch return false;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const test_base: u64 = 0x1_4000_0000;
const stack_base: u64 = 0x9000_0000;

/// A handful of address ranges backed by plain buffers, standing in for the
/// debuggee's address space.
const FakeMemory = struct {
    const Region = struct { base: u64, bytes: []u8 };
    regions: []const Region,

    fn readFn(ctx: *anyopaque, address: u64, buffer: []u8) ReadError!void {
        const self: *FakeMemory = @ptrCast(@alignCast(ctx));
        for (self.regions) |r| {
            if (address < r.base) continue;
            const offset = address - r.base;
            if (offset + buffer.len > r.bytes.len) continue;
            @memcpy(buffer, r.bytes[offset..][0..buffer.len]);
            return;
        }
        return error.ReadFailed;
    }

    fn reader(self: *FakeMemory) Reader {
        return .{ .ctx = self, .readFn = readFn };
    }
};

/// A stack laid out from the top down, so tests can say "these are the qwords
/// at rsp" and get back the address to set rsp to.
const Stack = struct {
    bytes: [1024]u8 = @splat(0),

    fn put(self: *Stack, offset: usize, value: u64) void {
        std.mem.writeInt(u64, self.bytes[offset..][0..8], value, .little);
    }

    fn address(_: *Stack, offset: usize) u64 {
        return stack_base + offset;
    }
};

fn unwindCode(offset: u8, op: u4, info: u4) [2]u8 {
    return .{ offset, @as(u8, op) | (@as(u8, info) << 4) };
}

test "lookup: binary search over the .pdata table, and leaves have no entry" {
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        // Deliberately unsorted: a malformed image must not break the search.
        .{ .begin_rva = 0x3000, .end_rva = 0x3100, .unwind_info_rva = 0x8020 },
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
        .{ .begin_rva = 0x2000, .end_rva = 0x2050, .unwind_info_rva = 0x8010 },
    });
    defer uw.deinit();

    try testing.expectEqual(@as(u32, 0x8000), uw.lookup(0x1000).?.unwind_info_rva);
    try testing.expectEqual(@as(u32, 0x8000), uw.lookup(0x10ff).?.unwind_info_rva);
    // end_rva is exclusive.
    try testing.expect(uw.lookup(0x1100) == null);
    try testing.expectEqual(@as(u32, 0x8010), uw.lookup(0x2049).?.unwind_info_rva);
    try testing.expectEqual(@as(u32, 0x8020), uw.lookup(0x3050).?.unwind_info_rva);
    // Below the first entry, and in the gap between two: a leaf function, or
    // not code at all.
    try testing.expect(uw.lookup(0) == null);
    try testing.expect(uw.lookup(0x1500) == null);
    try testing.expect(uw.lookup(0xffff_ffff) == null);
}

test "step: a leaf function returns through the top of the stack" {
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x2000, .end_rva = 0x2100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var stack: Stack = .{};
    stack.put(0x100, test_base + 0x2050); // return address at [rsp]
    var regions = [_]FakeMemory.Region{.{ .base = stack_base, .bytes = &stack.bytes }};
    var mem: FakeMemory = .{ .regions = &regions };

    // rip is at 0x1000, which has no .pdata entry at all.
    var ctx: Context = .{ .rip = test_base + 0x1000 };
    ctx.set(.rsp, stack.address(0x100));

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x2050, ctx.rip);
    // Exactly one qword consumed: the leaf pushed nothing.
    try testing.expectEqual(stack.address(0x108), ctx.rsp());
}

test "step: push rbp; sub rsp, N — the everyday Zig Debug prologue" {
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    // UNWIND_INFO: version 1, no flags, prolog 8 bytes, 2 codes, no frame reg.
    // Codes are stored last-operation-first: ALLOC_SMALL 0x20 then PUSH rbp.
    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1; // version 1, flags 0
    xdata[1] = 8; // size of prolog
    xdata[2] = 2; // count of codes
    xdata[3] = 0; // no frame register
    @memcpy(xdata[4..6], &unwindCode(8, 2, 3)); // ALLOC_SMALL (3+1)*8 = 32
    @memcpy(xdata[6..8], &unwindCode(1, 0, @intFromEnum(Reg.rbp))); // PUSH_NONVOL rbp

    var stack: Stack = .{};
    // rsp points at the 32-byte local area; saved rbp above it, then the
    // return address the `call` pushed.
    stack.put(0x120, 0xdead_beef); // saved rbp
    stack.put(0x128, test_base + 0x2222); // return address
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1040 }; // well past the prologue
    ctx.set(.rsp, stack.address(0x100));
    ctx.set(.rbp, 0x1111); // the callee's own rbp, about to be replaced

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x2222, ctx.rip);
    try testing.expectEqual(stack.address(0x130), ctx.rsp());
    // The caller's rbp was recovered from the stack, not guessed.
    try testing.expectEqual(@as(u64, 0xdead_beef), ctx.get(.rbp));
}

test "step: stopped mid-prologue, only the executed pushes are undone" {
    // This is the case the old frame-pointer walker patched by hand: `step`
    // into a call lands on the first instruction, before anything has run.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 9; // prolog: push rbx (offset 1), push rbp (offset 2), sub rsp (offset 9)
    xdata[2] = 3;
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(9, 2, 3)); // ALLOC_SMALL 32
    @memcpy(xdata[6..8], &unwindCode(2, 0, @intFromEnum(Reg.rbp)));
    @memcpy(xdata[8..10], &unwindCode(1, 0, @intFromEnum(Reg.rbx)));

    var stack: Stack = .{};
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    // At the function's very first instruction: nothing has been pushed, so the
    // return address is right there at [rsp].
    {
        stack.put(0x200, test_base + 0x3333);
        var ctx: Context = .{ .rip = test_base + 0x1000 };
        ctx.set(.rsp, stack.address(0x200));
        try testing.expect(try uw.step(&ctx, mem.reader()));
        try testing.expectEqual(test_base + 0x3333, ctx.rip);
        try testing.expectEqual(stack.address(0x208), ctx.rsp());
    }

    // After `push rbx` only. One qword of ours on the stack, then the return
    // address. Applying the whole prologue here would overshoot by 40 bytes.
    {
        stack.put(0x1f8, 0xbbbb); // saved rbx
        stack.put(0x200, test_base + 0x3333);
        var ctx: Context = .{ .rip = test_base + 0x1001 };
        ctx.set(.rsp, stack.address(0x1f8));
        try testing.expect(try uw.step(&ctx, mem.reader()));
        try testing.expectEqual(test_base + 0x3333, ctx.rip);
        try testing.expectEqual(stack.address(0x208), ctx.rsp());
        try testing.expectEqual(@as(u64, 0xbbbb), ctx.get(.rbx));
    }

    // After both pushes but before the sub.
    {
        stack.put(0x1f0, 0xaaaa); // saved rbp
        stack.put(0x1f8, 0xbbbb);
        stack.put(0x200, test_base + 0x3333);
        var ctx: Context = .{ .rip = test_base + 0x1002 };
        ctx.set(.rsp, stack.address(0x1f0));
        try testing.expect(try uw.step(&ctx, mem.reader()));
        try testing.expectEqual(stack.address(0x208), ctx.rsp());
        try testing.expectEqual(@as(u64, 0xaaaa), ctx.get(.rbp));
        try testing.expectEqual(@as(u64, 0xbbbb), ctx.get(.rbx));
    }
}

test "step: a large frame with lea rbp, [rsp+N] — where rbp-walking broke" {
    // This is exactly the shape the old `finish` could not handle: rbp points
    // into the middle of the frame, so [rbp+8] is a local, not a return
    // address. SET_FPREG says how far into the frame it points.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1200, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 15;
    // Four *nodes*, not four operations: ALLOC_LARGE carries its size in a
    // second node, and count_of_codes counts nodes.
    xdata[2] = 4;
    // frame register rbp, offset 4 -> rbp = rsp + 64 at the end of the prologue.
    xdata[3] = @as(u8, @intFromEnum(Reg.rbp)) | (4 << 4);
    // Codes run from the END of the prologue backwards, so SET_FPREG — the last
    // thing the prologue does — is the first code. Undoing it first is what
    // recovers the frame base; only then can the allocation and the push be
    // undone. Written the other way round, SET_FPREG would clobber the rsp the
    // earlier codes had just computed.
    //   push rbp        @1
    //   sub  rsp, 1024  @12
    //   lea  rbp, [rsp+64] @15
    @memcpy(xdata[4..6], &unwindCode(15, 3, 0)); // SET_FPREG
    @memcpy(xdata[6..8], &unwindCode(12, 1, 0)); // ALLOC_LARGE, slots*8
    @memcpy(xdata[8..10], &[_]u8{ 0x80, 0x00 }); // 0x80 slots = 1024 bytes
    @memcpy(xdata[10..12], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    // Frame base (post-prologue rsp) at offset 0; 1024 bytes of locals, then
    // the saved rbp, then the return address.
    var big: [2048]u8 = .{0} ** 2048;
    std.mem.writeInt(u64, big[1024..][0..8], 0xcafe, .little); // saved rbp
    std.mem.writeInt(u64, big[1032..][0..8], test_base + 0x4444, .little); // return address
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &big },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1100 };
    ctx.set(.rsp, stack_base); // frame base
    ctx.set(.rbp, stack_base + 64); // what SET_FPREG established

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x4444, ctx.rip);
    try testing.expectEqual(stack_base + 1040, ctx.rsp());
    try testing.expectEqual(@as(u64, 0xcafe), ctx.get(.rbp));
}

test "step: SAVE_NONVOL reads from the frame base, not from rsp" {
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 12;
    xdata[2] = 3;
    xdata[3] = 0; // no frame register: the base is rsp
    @memcpy(xdata[4..6], &unwindCode(12, 4, @intFromEnum(Reg.r15))); // SAVE_NONVOL r15
    @memcpy(xdata[6..8], &[_]u8{ 0x02, 0x00 }); // at frame_base + 2*8
    @memcpy(xdata[8..10], &unwindCode(8, 2, 3)); // ALLOC_SMALL 32

    var stack: Stack = .{};
    stack.put(0x110, 0xf15f15); // r15 spill slot, frame_base + 16
    stack.put(0x120, test_base + 0x5555); // return address, above the 32-byte alloc
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1050 };
    ctx.set(.rsp, stack.address(0x100));

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x5555, ctx.rip);
    try testing.expectEqual(@as(u64, 0xf15f15), ctx.get(.r15));
}

test "step: the 32-bit ALLOC_LARGE encoding is unscaled and three nodes wide" {
    // Two encodings share opcode 1. With info=0 the operand is a count of
    // 8-byte slots in one node; with info=1 it is a raw byte count spread over
    // two. Reading one as the other is wrong by a factor of eight, and getting
    // the node count wrong desynchronises every code after it.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 8;
    xdata[2] = 4; // 3 nodes for the alloc, 1 for the push
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(8, 1, 1)); // ALLOC_LARGE, raw byte count
    std.mem.writeInt(u32, xdata[6..10], 0x300, .little); // 768 bytes, not 768*8
    @memcpy(xdata[10..12], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    var stack: Stack = .{};
    stack.put(768, 0x1234);
    stack.put(776, test_base + 0x7777);
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack_base);

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x7777, ctx.rip);
    try testing.expectEqual(@as(u64, 0x1234), ctx.get(.rbp));
    try testing.expectEqual(stack_base + 784, ctx.rsp());
}

test "step: with a frame register, spills are found from rbp and not from rsp" {
    // The case a frame register exists for: rsp has moved somewhere unknowable
    // below the frame base (an alloca, a dynamic call area), so the spill slots
    // can only be located through the frame register. Measuring them from the
    // current rsp reads whatever happens to be there.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 20;
    xdata[2] = 6;
    xdata[3] = @as(u8, @intFromEnum(Reg.rbp)) | (4 << 4); // rbp = frame_base + 64
    @memcpy(xdata[4..6], &unwindCode(20, 4, @intFromEnum(Reg.r12))); // SAVE_NONVOL r12
    @memcpy(xdata[6..8], &[_]u8{ 0x03, 0x00 }); // at frame_base + 24
    @memcpy(xdata[8..10], &unwindCode(15, 3, 0)); // SET_FPREG
    @memcpy(xdata[10..12], &unwindCode(8, 1, 0)); // ALLOC_LARGE
    @memcpy(xdata[12..14], &[_]u8{ 0x20, 0x00 }); // 32 slots = 256 bytes
    @memcpy(xdata[14..16], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    const frame_base = stack_base + 512;
    var stack: Stack = .{};
    stack.put(512 + 24, 0xc12c12); // r12 spill, relative to the frame base
    stack.put(24, 0xbad); // what a frame_base-of-rsp bug would read instead
    stack.put(768, 0x5678); // saved rbp
    stack.put(776, test_base + 0x8888);
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack_base); // 512 bytes below the frame base
    ctx.set(.rbp, frame_base + 64);

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(@as(u64, 0xc12c12), ctx.get(.r12));
    try testing.expectEqual(test_base + 0x8888, ctx.rip);
    try testing.expectEqual(@as(u64, 0x5678), ctx.get(.rbp));
    try testing.expectEqual(stack_base + 784, ctx.rsp());
}

test "step: mid-prologue, the frame register is not trusted until SET_FPREG ran" {
    // Compilers spill registers right after the stack allocation and only then
    // establish the frame register, so there is a window where the spill slots
    // exist but rbp still holds the CALLER's value. Using it as a frame base
    // there reads out of another function's frame — and it reads something,
    // which is worse than failing.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    //   push rbp             @1
    //   sub  rsp, 0x100      @8
    //   mov  [rsp+0x18], r12 @13
    //   lea  rbp, [rsp+0x40] @20
    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 24;
    xdata[2] = 6;
    xdata[3] = @as(u8, @intFromEnum(Reg.rbp)) | (4 << 4);
    @memcpy(xdata[4..6], &unwindCode(20, 3, 0)); // SET_FPREG
    @memcpy(xdata[6..8], &unwindCode(13, 4, @intFromEnum(Reg.r12))); // SAVE_NONVOL r12
    @memcpy(xdata[8..10], &[_]u8{ 0x03, 0x00 }); // at frame_base + 24
    @memcpy(xdata[10..12], &unwindCode(8, 1, 0)); // ALLOC_LARGE
    @memcpy(xdata[12..14], &[_]u8{ 0x20, 0x00 }); // 32 slots = 256 bytes
    @memcpy(xdata[14..16], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    var stack: Stack = .{};
    stack.put(24, 0xc12c12); // the real r12 spill, at frame_base + 24
    stack.put(472, 0xdead); // where a "rbp is already the frame base" bug lands
    stack.put(256, 0x5678); // saved rbp
    stack.put(264, test_base + 0x9999);
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    // Stopped at prologue offset 16: the spill has happened, the lea has not.
    var ctx: Context = .{ .rip = test_base + 0x1010 };
    ctx.set(.rsp, stack_base);
    ctx.set(.rbp, stack_base + 512); // the caller's rbp, still untouched

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(@as(u64, 0xc12c12), ctx.get(.r12));
    try testing.expectEqual(@as(u64, 0x5678), ctx.get(.rbp));
    try testing.expectEqual(test_base + 0x9999, ctx.rip);
    try testing.expectEqual(stack_base + 272, ctx.rsp());
}

test "step: stopped mid-epilogue, the prologue is NOT replayed on top" {
    // The gap this file's header used to declare. `.pdata` describes the prologue,
    // and unwinding replays it backwards — but inside an epilogue the program has
    // already undone part of it, so replaying the whole thing over-unwinds by the
    // frame size and builds a caller frame out of the wrong stack slot.
    //
    // Stopped **after** `add rsp, 0x20` and before `pop rbp`, which is the state that
    // exposes it: at the epilogue's first instruction nothing has been undone yet and
    // the old path is accidentally right.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    // Prologue: push rbp @1, sub rsp 0x20 @8.
    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 8;
    xdata[2] = 2;
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(8, 2, 3)); // ALLOC_SMALL 32
    @memcpy(xdata[6..8], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    // The rest of the epilogue, sitting at rip: `pop rbp` then `ret`.
    var code: [64]u8 = .{0} ** 64;
    code[0] = 0x5d; // pop rbp
    code[1] = 0xc3; // ret

    var stack: Stack = .{};
    stack.put(0x120, 0xcafe); // saved rbp, where the epilogue's `pop` will read it
    stack.put(0x128, test_base + 0x2222); // the real return address
    // Where replaying the prologue on top would land instead: rsp 0x120 + 0x20 = 0x140
    // for the alloc, then a "saved rbp" at 0x140 and a "return address" at 0x148. Given
    // distinctive values so a regression is legible rather than just unequal.
    stack.put(0x140, 0xbadbad);
    stack.put(0x148, test_base + 0x9999);

    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
        .{ .base = test_base + 0x1080, .bytes = &code },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack.address(0x120)); // `add rsp, 0x20` has already run
    ctx.set(.rbp, 0x1111); // still the callee's; the `pop` is what restores it

    try testing.expect(try uw.step(&ctx, mem.reader()));
    // The real caller, reached by finishing the epilogue rather than by undoing the
    // prologue a second time.
    try testing.expectEqual(test_base + 0x2222, ctx.rip);
    try testing.expectEqual(stack.address(0x130), ctx.rsp());
    // And the `pop` restored rbp from the slot the program was about to read.
    try testing.expectEqual(@as(u64, 0xcafe), ctx.get(.rbp));
}

test "step: the epilogue shape Zig actually emits — mov rsp, rbp" {
    // `objdump` of the testee's `add`: `mov %rbp,%rsp` / `pop %rbp` / `ret`. Not a
    // `lea`, which is what this was first written to expect — so this pins the shape
    // that a real compiler produces rather than the one the manual suggests.
    //
    // WHAT THIS TEST DOES AND DOES NOT SHOW. It exercises the `rsp_from_reg`
    // simulation end to end. It does **not** distinguish the epilogue path from the
    // prologue one: stopped at the epilogue's *first* instruction nothing has been
    // undone yet, so replaying the prologue happens to give the same answer. Verified
    // by mutation — disabling `epilogueStep` leaves this test green and turns the
    // mid-epilogue one above red. Both are worth having, for different reasons.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 8;
    xdata[2] = 2;
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(8, 2, 3));
    @memcpy(xdata[6..8], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    var code: [64]u8 = .{0} ** 64;
    @memcpy(code[0..3], &[_]u8{ 0x48, 0x89, 0xec }); // mov rsp, rbp
    code[3] = 0x5d; // pop rbp
    code[4] = 0xc3; // ret

    var stack: Stack = .{};
    stack.put(0x120, 0xfeed); // saved rbp
    stack.put(0x128, test_base + 0x3333); // return address

    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
        .{ .base = test_base + 0x1090, .bytes = &code },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1090 };
    // rsp is still deep in the frame; rbp is what the `mov` will restore it from.
    ctx.set(.rsp, stack.address(0x100));
    ctx.set(.rbp, stack.address(0x120));

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x3333, ctx.rip);
    try testing.expectEqual(stack.address(0x130), ctx.rsp());
    try testing.expectEqual(@as(u64, 0xfeed), ctx.get(.rbp));
}

test "step: a jmp is not an epilogue terminator, and ordinary code is not an epilogue" {
    // The false positive the `jmp` rule exists to prevent. An unconditional `jmp` in
    // the middle of a function — a loop back-edge, a jump to a shared exit block —
    // sits on a stack that has NOT been torn down. Accepting it as an epilogue reads
    // [rsp] as a return address and invents a caller out of a local variable.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 8;
    xdata[2] = 2;
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(8, 2, 3)); // ALLOC_SMALL 32
    @memcpy(xdata[6..8], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    var stack: Stack = .{};
    stack.put(0x120, 0xaaaa); // saved rbp, where the prologue path finds it
    stack.put(0x128, test_base + 0x4444); // the correct return address
    stack.put(0x100, test_base + 0x7777); // a local that an epilogue misread would take

    // `jmp rel8` followed by a `ret`, which is the shape most likely to be mistaken
    // for an epilogue: everything after the jmp looks like one.
    var code: [64]u8 = .{0} ** 64;
    code[0] = 0xeb; // jmp +0
    code[1] = 0x00;
    code[2] = 0xc3; // ret

    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
        .{ .base = test_base + 0x10a0, .bytes = &code },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x10a0 };
    ctx.set(.rsp, stack.address(0x100));

    try testing.expect(try uw.step(&ctx, mem.reader()));
    // The prologue path was used, so the answer comes from the unwind codes and not
    // from the top of the stack.
    try testing.expectEqual(test_base + 0x4444, ctx.rip);
    try testing.expectEqual(stack.address(0x130), ctx.rsp());
    try testing.expectEqual(@as(u64, 0xaaaa), ctx.get(.rbp));
    // Specifically NOT the local sitting at [rsp], which is what an epilogue that
    // accepted the `jmp` would have reported.
    try testing.expect(ctx.rip != test_base + 0x7777);
}

test "step: an opcode that runs past the end of the code array is rejected" {
    // count_of_codes says two bytes; ALLOC_LARGE needs a second node to hold
    // its size. Reading it would be an out-of-bounds read of the .xdata blob.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 8;
    xdata[2] = 1; // one node...
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(8, 1, 0)); // ...but this opcode needs two

    var stack: Stack = .{};
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack.address(0x100));
    try testing.expectError(error.MalformedUnwindInfo, uw.step(&ctx, mem.reader()));
}

test "step: chained unwind info continues into the parent record" {
    // Funclets (which Zig emits for error-return traces and landing pads) point
    // at the parent function's unwind info instead of repeating it.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [128]u8 = .{0} ** 128;
    // Child at 0x8000: one ALLOC_SMALL, then chain to the parent.
    xdata[0] = 1 | (@as(u8, UNW_FLAG_CHAININFO) << 3);
    xdata[1] = 4;
    xdata[2] = 1;
    xdata[3] = 0;
    @memcpy(xdata[4..6], &unwindCode(4, 2, 0)); // ALLOC_SMALL 8
    // One code means two nodes of padding, so the chained RUNTIME_FUNCTION
    // starts at 4 + 4 = 8.
    std.mem.writeInt(u32, xdata[8..12], 0x1000, .little);
    std.mem.writeInt(u32, xdata[12..16], 0x1100, .little);
    std.mem.writeInt(u32, xdata[16..20], 0x8040, .little); // parent info

    // Parent at 0x8040: push rbp.
    xdata[0x40] = 1;
    xdata[0x41] = 1;
    xdata[0x42] = 1;
    xdata[0x43] = 0;
    @memcpy(xdata[0x44..0x46], &unwindCode(1, 0, @intFromEnum(Reg.rbp)));

    var stack: Stack = .{};
    stack.put(0x108, 0x9999); // saved rbp, after the child's 8-byte alloc
    stack.put(0x110, test_base + 0x6666);
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack.address(0x100));

    try testing.expect(try uw.step(&ctx, mem.reader()));
    try testing.expectEqual(test_base + 0x6666, ctx.rip);
    try testing.expectEqual(@as(u64, 0x9999), ctx.get(.rbp));
    try testing.expectEqual(stack.address(0x118), ctx.rsp());
}

test "step: a chain that points back at itself is cut off, not followed" {
    // Same class of hostile input as the type-record cycles in Types.zig: a
    // corrupt .xdata can chain a record to itself, and following it is an
    // unbounded loop inside a single unwind step.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1 | (@as(u8, UNW_FLAG_CHAININFO) << 3);
    xdata[1] = 0;
    xdata[2] = 0;
    xdata[3] = 0;
    // No codes, so the chained RUNTIME_FUNCTION sits right after the header —
    // and names this very record as the parent.
    std.mem.writeInt(u32, xdata[4..8], 0x1000, .little);
    std.mem.writeInt(u32, xdata[8..12], 0x1100, .little);
    std.mem.writeInt(u32, xdata[12..16], 0x8000, .little);

    var stack: Stack = .{};
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack.address(0x100));
    try testing.expectError(error.UnwindChainTooDeep, uw.step(&ctx, mem.reader()));
}

test "step: stops instead of looping on a zero or non-advancing return address" {
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{});
    defer uw.deinit();

    var stack: Stack = .{};
    var regions = [_]FakeMemory.Region{.{ .base = stack_base, .bytes = &stack.bytes }};
    var mem: FakeMemory = .{ .regions = &regions };

    // Zero return address: the outermost frame of a thread.
    var ctx: Context = .{ .rip = test_base + 0x1000 };
    ctx.set(.rsp, stack.address(0x100));
    try testing.expect(!try uw.step(&ctx, mem.reader()));

    // Reading past the end of the stack region fails rather than inventing a
    // frame out of zeroes.
    ctx = .{ .rip = test_base + 0x1000 };
    ctx.set(.rsp, stack_base + 0x1000);
    try testing.expectError(error.ReadFailed, uw.step(&ctx, mem.reader()));
}

test "step: a frame that moves the stack backwards is refused" {
    // Corrupt unwind info, or a frame register holding a stale value, can make
    // the "caller" frame sit at a lower address than the callee's. Following
    // that walks the same bytes forever, so a backtrace over it never ends.
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 1;
    xdata[1] = 4;
    xdata[2] = 1;
    xdata[3] = @intFromEnum(Reg.rbp); // frame register, offset 0
    @memcpy(xdata[4..6], &unwindCode(4, 3, 0)); // SET_FPREG: rsp := rbp

    var stack: Stack = .{};
    stack.put(0x100, test_base + 0x1080); // a plausible-looking return address
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1080 };
    ctx.set(.rsp, stack.address(0x200));
    ctx.set(.rbp, stack.address(0x100)); // below where we started

    // The address it produces is not nonsense — that is the point. Only the
    // direction of the stack gives it away.
    try testing.expect(!try uw.step(&ctx, mem.reader()));
}

test "readUnwindInfo: an unknown version is rejected, not misread" {
    const gpa = testing.allocator;
    var uw = try forTesting(gpa, test_base, &.{
        .{ .begin_rva = 0x1000, .end_rva = 0x1100, .unwind_info_rva = 0x8000 },
    });
    defer uw.deinit();

    var xdata: [64]u8 = .{0} ** 64;
    xdata[0] = 3; // version 3 does not exist
    var stack: Stack = .{};
    var regions = [_]FakeMemory.Region{
        .{ .base = stack_base, .bytes = &stack.bytes },
        .{ .base = test_base + 0x8000, .bytes = &xdata },
    };
    var mem: FakeMemory = .{ .regions = &regions };

    var ctx: Context = .{ .rip = test_base + 0x1050 };
    ctx.set(.rsp, stack.address(0x100));
    try testing.expectError(error.UnsupportedUnwindVersion, uw.step(&ctx, mem.reader()));

    // An opcode outside the defined range must fail too: guessing its length
    // would desynchronise every code after it.
    xdata[0] = 1;
    xdata[1] = 4;
    xdata[2] = 1;
    @memcpy(xdata[4..6], &unwindCode(4, 11, 0));
    ctx = .{ .rip = test_base + 0x1050 };
    ctx.set(.rsp, stack.address(0x100));
    try testing.expectError(error.UnknownUnwindCode, uw.step(&ctx, mem.reader()));
}

test "load: finds the exception directory in a PE32+ image" {
    const gpa = testing.allocator;

    // A minimal image: DOS stub pointing at a PE header whose data directory 3
    // names a two-entry .pdata at rva 0x1000.
    var image: [0x2000]u8 = .{0} ** 0x2000;
    const pe_at = 0x80;
    std.mem.writeInt(u32, image[0x3c..][0..4], pe_at, .little);
    @memcpy(image[pe_at..][0..4], "PE\x00\x00");
    const opt = pe_at + 4 + 20;
    std.mem.writeInt(u16, image[opt..][0..2], 0x20b, .little); // PE32+
    std.mem.writeInt(u32, image[opt + 108 ..][0..4], 16, .little); // NumberOfRvaAndSizes
    std.mem.writeInt(u32, image[opt + 112 + 24 ..][0..4], 0x1000, .little); // .pdata rva
    std.mem.writeInt(u32, image[opt + 112 + 28 ..][0..4], 24, .little); // .pdata size

    // Two entries, written out of order to prove `load` sorts them.
    inline for (.{ .{ 0x3000, 0x3100, 0x8010 }, .{ 0x2000, 0x2100, 0x8000 } }, 0..) |e, i| {
        const at = 0x1000 + i * 12;
        std.mem.writeInt(u32, image[at..][0..4], e[0], .little);
        std.mem.writeInt(u32, image[at + 4 ..][0..4], e[1], .little);
        std.mem.writeInt(u32, image[at + 8 ..][0..4], e[2], .little);
    }

    var regions = [_]FakeMemory.Region{.{ .base = test_base, .bytes = &image }};
    var mem: FakeMemory = .{ .regions = &regions };

    var uw = try load(gpa, test_base, mem.reader());
    defer uw.deinit();

    try testing.expectEqual(@as(usize, 2), uw.functions.len);
    try testing.expectEqual(@as(u32, 0x2000), uw.functions[0].begin_rva);
    try testing.expectEqual(@as(u32, 0x8000), uw.lookup(0x2050).?.unwind_info_rva);
    try testing.expectEqual(@as(u32, 0x8010), uw.lookup(0x3050).?.unwind_info_rva);
}

test "load: rejects what is not a 64-bit PE, and images with no .pdata" {
    const gpa = testing.allocator;
    var image: [0x2000]u8 = .{0} ** 0x2000;
    const pe_at = 0x80;
    const opt = pe_at + 4 + 20;
    var regions = [_]FakeMemory.Region{.{ .base = test_base, .bytes = &image }};
    var mem: FakeMemory = .{ .regions = &regions };

    // No PE signature at all.
    std.mem.writeInt(u32, image[0x3c..][0..4], pe_at, .little);
    try testing.expectError(error.NotAPeImage, load(gpa, test_base, mem.reader()));

    // A 32-bit image: its data directory is at a different offset, so reading
    // it as PE32+ would return a field that means something else entirely.
    @memcpy(image[pe_at..][0..4], "PE\x00\x00");
    std.mem.writeInt(u16, image[opt..][0..2], 0x10b, .little);
    try testing.expectError(error.NotAPeImage, load(gpa, test_base, mem.reader()));

    // PE32+, but the exception directory is empty — a plausible tiny image.
    std.mem.writeInt(u16, image[opt..][0..2], 0x20b, .little);
    std.mem.writeInt(u32, image[opt + 108 ..][0..4], 16, .little);
    try testing.expectError(error.NoExceptionDirectory, load(gpa, test_base, mem.reader()));

    // Fewer directories than the exception one.
    std.mem.writeInt(u32, image[opt + 108 ..][0..4], 2, .little);
    try testing.expectError(error.NoExceptionDirectory, load(gpa, test_base, mem.reader()));
}
