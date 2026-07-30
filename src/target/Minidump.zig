//! Reading a Windows minidump: the post-mortem half of Phase 7.
//!
//! A minidump is a header, a directory of streams, and the streams. Nothing in it
//! is a process — there are no handles, no threads to suspend, and no way to run
//! anything. What it does have is enough to answer the questions a debugger is for:
//! which threads existed, what their registers held, which modules were loaded,
//! and the bytes of whatever memory the dump writer chose to save.
//!
//! Written as a **pure parser over a byte buffer**: no file handles, no OS calls.
//! That is what makes it testable against a dump built by hand in a test — which
//! is the only practical way to feed it the hostile inputs that matter (a stream
//! whose size runs past the end of the file, a thread count that would overflow
//! when multiplied, a memory descriptor pointing outside the buffer).
//!
//! Every accessor answers `null` or an error for anything it cannot read. A
//! minidump is by definition partial — that is the "mini" — so "this memory was
//! not saved" is a normal answer and must never be dressed up as a value.
//!
//! Reference: the `MINIDUMP_*` structures in `minidumpapiset.h`, and the x64
//! `CONTEXT` layout, which is what the thread records embed.

const std = @import("std");
const iface = @import("Target.zig");

const Self = @This();

pub const Error = error{
    NotAMinidump,
    UnsupportedVersion,
    TruncatedStream,
    MalformedStream,
    UnsupportedArchitecture,
} || std.mem.Allocator.Error;

const signature = "MDMP";

/// Stream types we read. The numbers are fixed by the format.
const StreamType = enum(u32) {
    thread_list = 3,
    module_list = 4,
    memory_list = 5,
    exception = 6,
    system_info = 7,
    memory64_list = 9,
    _,
};

/// One saved range of the debuggee's address space.
const Range = struct {
    address: u64,
    /// Offset of the bytes inside the dump file.
    offset: u64,
    size: u64,
};

pub const Thread = struct {
    id: u32,
    /// Offset of this thread's `CONTEXT` record in the file, and its size.
    context_offset: u32,
    context_size: u32,
    /// Where its stack was, which is what an unwinder needs to walk.
    stack: Range,
};

pub const Module = struct {
    base: u64,
    size: u64,
    /// Owned by the caller's allocator: the name lives in the file as UTF-16.
    path: []const u8,
};

/// What the process was doing when the dump was written, if it was written
/// because of a crash.
pub const Exception = struct {
    thread_id: u32,
    code: u32,
    address: u64,
};

bytes: []const u8,
allocator: std.mem.Allocator,
threads: []Thread,
modules: []Module,
/// Saved memory, sorted by address so a lookup is a binary search.
ranges: []Range,
exception: ?Exception,

pub fn deinit(self: *Self) void {
    for (self.modules) |module| self.allocator.free(module.path);
    self.allocator.free(self.modules);
    self.allocator.free(self.threads);
    self.allocator.free(self.ranges);
}

/// Parse a dump already in memory. `bytes` must outlive the result.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) Error!Self {
    // Header: signature, version, stream count, directory offset.
    if (bytes.len < 32) return error.NotAMinidump;
    if (!std.mem.eql(u8, bytes[0..4], signature)) return error.NotAMinidump;
    const stream_count = readInt(u32, bytes, 8) orelse return error.NotAMinidump;
    const directory_offset = readInt(u32, bytes, 12) orelse return error.NotAMinidump;

    var threads: []Thread = &.{};
    var modules: []Module = &.{};
    var ranges: std.ArrayList(Range) = .empty;
    var exception: ?Exception = null;
    errdefer {
        for (modules) |module| allocator.free(module.path);
        allocator.free(modules);
        allocator.free(threads);
        ranges.deinit(allocator);
    }

    var index: u32 = 0;
    while (index < stream_count) : (index += 1) {
        // Each directory entry is 12 bytes: type, size, offset.
        const entry = @as(u64, directory_offset) + @as(u64, index) * 12;
        const kind = readIntAt(u32, bytes, entry) orelse return error.TruncatedStream;
        const size = readIntAt(u32, bytes, entry + 4) orelse return error.TruncatedStream;
        const offset = readIntAt(u32, bytes, entry + 8) orelse return error.TruncatedStream;
        const stream = slice(bytes, offset, size) orelse return error.TruncatedStream;

        switch (@as(StreamType, @enumFromInt(kind))) {
            .system_info => try checkArchitecture(stream),
            .thread_list => threads = try parseThreadList(allocator, stream),
            .module_list => modules = try parseModuleList(allocator, bytes, stream),
            .memory_list => try parseMemoryList(allocator, stream, &ranges),
            .memory64_list => try parseMemory64List(allocator, stream, &ranges),
            .exception => exception = parseException(stream),
            _ => {},
        }
    }

    const owned = try ranges.toOwnedSlice(allocator);
    std.mem.sort(Range, owned, {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            return a.address < b.address;
        }
    }.lessThan);

    return .{
        .bytes = bytes,
        .allocator = allocator,
        .threads = threads,
        .modules = modules,
        .ranges = owned,
        .exception = exception,
    };
}

/// Refuse a dump from another architecture instead of decoding its registers as
/// x64 ones. Every field would land on the wrong bytes and every answer would be
/// a plausible number.
fn checkArchitecture(stream: []const u8) Error!void {
    const arch = readInt(u16, stream, 0) orelse return error.MalformedStream;
    const amd64 = 9;
    if (arch != amd64) return error.UnsupportedArchitecture;
}

fn parseThreadList(allocator: std.mem.Allocator, stream: []const u8) Error![]Thread {
    const count = readInt(u32, stream, 0) orelse return error.MalformedStream;
    // 48 bytes per MINIDUMP_THREAD. Checked against the stream's real length
    // before allocating: a count of 0xffffffff would otherwise ask for 200 GB on
    // the strength of four bytes from a file.
    const record = 48;
    const needed = 4 + @as(u64, count) * record;
    if (needed > stream.len) return error.MalformedStream;

    const out = try allocator.alloc(Thread, count);
    errdefer allocator.free(out);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const at = 4 + @as(u64, index) * record;
        out[index] = .{
            // MINIDUMP_THREAD, and the offsets are the whole battle: ThreadId 0,
            // SuspendCount 4, PriorityClass 8, Priority 12, **Teb 16**, then the
            // Stack descriptor at 24 (a u64 address plus a size/rva pair) and the
            // context descriptor at 40. Forgetting the Teb shifts everything by
            // eight and hands back the stack pointer as a thread's stack base —
            // numbers that all look like addresses, because they are.
            .id = readIntAt(u32, stream, at) orelse return error.MalformedStream,
            .stack = .{
                .address = readIntAt(u64, stream, at + 24) orelse return error.MalformedStream,
                .size = readIntAt(u32, stream, at + 32) orelse return error.MalformedStream,
                .offset = readIntAt(u32, stream, at + 36) orelse return error.MalformedStream,
            },
            .context_size = readIntAt(u32, stream, at + 40) orelse return error.MalformedStream,
            .context_offset = readIntAt(u32, stream, at + 44) orelse return error.MalformedStream,
        };
    }
    return out;
}

fn parseModuleList(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    stream: []const u8,
) Error![]Module {
    const count = readInt(u32, stream, 0) orelse return error.MalformedStream;
    const record = 108; // MINIDUMP_MODULE
    if (4 + @as(u64, count) * record > stream.len) return error.MalformedStream;

    var out: std.ArrayList(Module) = .empty;
    errdefer {
        for (out.items) |module| allocator.free(module.path);
        out.deinit(allocator);
    }
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const at = 4 + @as(u64, index) * record;
        const base = readIntAt(u64, stream, at) orelse return error.MalformedStream;
        const size = readIntAt(u32, stream, at + 8) orelse return error.MalformedStream;
        // BaseOfImage 0, SizeOfImage 8, CheckSum 12, TimeDateStamp 16, and the
        // name rva at 20.
        const name_rva = readIntAt(u32, stream, at + 20) orelse return error.MalformedStream;
        // The name is a MINIDUMP_STRING: a 4-byte byte-length then UTF-16.
        const path = readString(allocator, bytes, name_rva) catch "";
        try out.append(allocator, .{ .base = base, .size = size, .path = path });
    }
    return out.toOwnedSlice(allocator);
}

/// A UTF-16 MINIDUMP_STRING converted to UTF-8. An unreadable name yields an
/// empty path rather than a guess: the module is still real, it just has nowhere
/// to look for symbols.
fn readString(allocator: std.mem.Allocator, bytes: []const u8, rva: u32) ![]const u8 {
    const byte_length = readInt(u32, bytes, rva) orelse return error.MalformedStream;
    if (byte_length % 2 != 0) return error.MalformedStream;
    const raw = slice(bytes, rva + 4, byte_length) orelse return error.MalformedStream;
    const units = try allocator.alloc(u16, raw.len / 2);
    defer allocator.free(units);
    for (units, 0..) |*unit, i| unit.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
    return std.unicode.wtf16LeToWtf8Alloc(allocator, units);
}

/// MINIDUMP_MEMORY_LIST: descriptors with a 32-bit size and an rva.
fn parseMemoryList(
    allocator: std.mem.Allocator,
    stream: []const u8,
    out: *std.ArrayList(Range),
) Error!void {
    const count = readInt(u32, stream, 0) orelse return error.MalformedStream;
    const record = 16;
    if (4 + @as(u64, count) * record > stream.len) return error.MalformedStream;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const at = 4 + @as(u64, index) * record;
        try out.append(allocator, .{
            .address = readIntAt(u64, stream, at) orelse return error.MalformedStream,
            .size = readIntAt(u32, stream, at + 8) orelse return error.MalformedStream,
            .offset = readIntAt(u32, stream, at + 12) orelse return error.MalformedStream,
        });
    }
}

/// MINIDUMP_MEMORY64_LIST, which is what a full-memory dump uses: one base file
/// offset, then a size per range, with the bytes laid end to end. The offsets are
/// implicit — accumulated — which is exactly the kind of detail that produces
/// silently shifted memory if you get it wrong.
fn parseMemory64List(
    allocator: std.mem.Allocator,
    stream: []const u8,
    out: *std.ArrayList(Range),
) Error!void {
    const count = readInt(u64, stream, 0) orelse return error.MalformedStream;
    const base_offset = readInt(u64, stream, 8) orelse return error.MalformedStream;
    const record = 16;
    if (16 + count * record > stream.len) return error.MalformedStream;

    var offset = base_offset;
    var index: u64 = 0;
    while (index < count) : (index += 1) {
        const at = 16 + index * record;
        const address = readIntAt(u64, stream, at) orelse return error.MalformedStream;
        const size = readIntAt(u64, stream, at + 8) orelse return error.MalformedStream;
        try out.append(allocator, .{ .address = address, .offset = offset, .size = size });
        // Saturating: a hostile size must not wrap the running offset around into
        // pointing at earlier bytes of the file, which would serve one range's
        // contents as another's.
        offset +|= size;
    }
}

fn parseException(stream: []const u8) ?Exception {
    // MINIDUMP_EXCEPTION_STREAM: thread id, padding, then the exception record.
    const thread_id = readInt(u32, stream, 0) orelse return null;
    const code = readInt(u32, stream, 8) orelse return null;
    const address = readInt(u64, stream, 24) orelse return null;
    return .{ .thread_id = thread_id, .code = code, .address = address };
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

/// Read from the dump's saved memory. Fails when the range was not saved — which
/// is normal for a minidump and must stay an error: zero-filling would hand back
/// a page of plausible nothing.
pub fn readMemory(self: *const Self, address: u64, buffer: []u8) !void {
    if (buffer.len == 0) return;
    var written: usize = 0;
    while (written < buffer.len) {
        const want = address + written;
        const range = self.rangeFor(want) orelse return error.MemoryNotInDump;
        const into_range = want - range.address;
        const available = range.size - into_range;
        const take = @min(available, buffer.len - written);
        const from = range.offset + into_range;
        const source = slice(self.bytes, from, take) orelse return error.TruncatedStream;
        @memcpy(buffer[written..][0..take], source);
        written += take;
    }
}

fn rangeFor(self: *const Self, address: u64) ?Range {
    // Ranges are sorted, so this is the last range starting at or below the
    // address — then one containment check.
    var low: usize = 0;
    var high: usize = self.ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (self.ranges[mid].address <= address) low = mid + 1 else high = mid;
    }
    if (low == 0) return null;
    const candidate = self.ranges[low - 1];
    if (address < candidate.address +| candidate.size) return candidate;
    return null;
}

/// Registers of a saved thread, from its `CONTEXT` record.
///
/// The offsets are the x64 `CONTEXT` layout. Getting one wrong yields a register
/// set that looks entirely reasonable and describes nothing, so the layout is
/// spelled out rather than computed from a struct definition that could drift.
pub fn registers(self: *const Self, tid: u32) !iface.Registers {
    const thread = self.threadById(tid) orelse return error.UnknownThread;
    const context = slice(self.bytes, thread.context_offset, thread.context_size) orelse
        return error.TruncatedStream;
    // Rax sits at 0x78; the integer registers run in the ABI's odd order from
    // there, and Rip is at 0xf8.
    if (context.len < 0x100) return error.MalformedStream;
    const at = struct {
        fn read(buf: []const u8, offset: usize) u64 {
            return std.mem.readInt(u64, buf[offset..][0..8], .little);
        }
    }.read;
    return .{
        .rax = at(context, 0x78),
        .rcx = at(context, 0x80),
        .rdx = at(context, 0x88),
        .rbx = at(context, 0x90),
        .rsp = at(context, 0x98),
        .rbp = at(context, 0xa0),
        .rsi = at(context, 0xa8),
        .rdi = at(context, 0xb0),
        .r8 = at(context, 0xb8),
        .r9 = at(context, 0xc0),
        .r10 = at(context, 0xc8),
        .r11 = at(context, 0xd0),
        .r12 = at(context, 0xd8),
        .r13 = at(context, 0xe0),
        .r14 = at(context, 0xe8),
        .r15 = at(context, 0xf0),
        .rip = at(context, 0xf8),
        .eflags = std.mem.readInt(u32, context[0x44..][0..4], .little),
        .xmm = xmmFromContext(context),
    };
}

/// XMM0..15 from a saved CONTEXT, or null when the record cannot vouch for
/// them: the writer must have asked for the floating-point state (bit 0x8 of
/// ContextFlags) and the record must actually contain the FltSave area.
/// Without the flag the area is present but zero-filled, and sixteen 0.0s are
/// indistinguishable from sixteen measurements.
fn xmmFromContext(context: []const u8) ?[16]u128 {
    const flags = std.mem.readInt(u32, context[0x30..][0..4], .little);
    if (flags & 0x8 == 0) return null;
    // FltSave sits at 0x100; XmmRegisters at +0xa0 inside it, 16 x 16 bytes.
    const area = slice(context, 0x100 + 0xa0, 16 * 16) orelse return null;
    var out: [16]u128 = undefined;
    for (&out, 0..) |*r, i| {
        r.* = std.mem.readInt(u128, area[i * 16 ..][0..16], .little);
    }
    return out;
}

fn threadById(self: *const Self, tid: u32) ?Thread {
    for (self.threads) |thread| {
        if (thread.id == tid) return thread;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Bounds-checked reads. Every one answers null rather than trusting the file.
// ---------------------------------------------------------------------------

fn slice(bytes: []const u8, offset: u64, size: u64) ?[]const u8 {
    const end = offset +| size;
    if (end > bytes.len) return null;
    return bytes[@intCast(offset)..@intCast(end)];
}

fn readInt(comptime T: type, bytes: []const u8, offset: usize) ?T {
    return readIntAt(T, bytes, offset);
}

fn readIntAt(comptime T: type, bytes: []const u8, offset: u64) ?T {
    const size = @sizeOf(T);
    const raw = slice(bytes, offset, size) orelse return null;
    return std.mem.readInt(T, raw[0..size], .little);
}

// ---------------------------------------------------------------------------
// Tests
//
// Every one builds a dump by hand. That is deliberate: it documents the layout,
// and it is the only way to hand the parser the inputs a real dump writer would
// never produce — which are the ones that decide whether this reads a file or
// trusts it.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Builds minidumps for the tests. Streams are appended, then the directory is
/// written last, so a test reads like the format does.
const Builder = struct {
    buffer: std.ArrayList(u8) = .empty,
    entries: std.ArrayList([3]u32) = .empty,
    gpa: std.mem.Allocator,

    fn deinit(self: *Builder) void {
        self.buffer.deinit(self.gpa);
        self.entries.deinit(self.gpa);
    }

    fn start(gpa: std.mem.Allocator) !Builder {
        var self: Builder = .{ .gpa = gpa };
        // Header: signature, version, stream count and directory rva get patched
        // in `finish`; 32 bytes reserved for it.
        try self.buffer.appendSlice(gpa, signature);
        try self.buffer.appendNTimes(gpa, 0, 28);
        return self;
    }

    fn u16At(self: *Builder, value: u16) !void {
        var raw: [2]u8 = undefined;
        std.mem.writeInt(u16, &raw, value, .little);
        try self.buffer.appendSlice(self.gpa, &raw);
    }

    fn u32At(self: *Builder, value: u32) !void {
        var raw: [4]u8 = undefined;
        std.mem.writeInt(u32, &raw, value, .little);
        try self.buffer.appendSlice(self.gpa, &raw);
    }

    fn u64At(self: *Builder, value: u64) !void {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        try self.buffer.appendSlice(self.gpa, &raw);
    }

    fn here(self: *const Builder) u32 {
        return @intCast(self.buffer.items.len);
    }

    fn addStream(self: *Builder, kind: StreamType, offset: u32, size: u32) !void {
        try self.entries.append(self.gpa, .{ @intFromEnum(kind), size, offset });
    }

    fn finish(self: *Builder) ![]u8 {
        const directory = self.here();
        for (self.entries.items) |entry| {
            try self.u32At(entry[0]);
            try self.u32At(entry[1]);
            try self.u32At(entry[2]);
        }
        std.mem.writeInt(u32, self.buffer.items[8..12], @intCast(self.entries.items.len), .little);
        std.mem.writeInt(u32, self.buffer.items[12..16], directory, .little);
        return self.buffer.items;
    }

    /// A SystemInfo stream saying x64.
    fn systemInfo(self: *Builder, arch: u16) !void {
        const at = self.here();
        try self.u16At(arch);
        try self.buffer.appendNTimes(self.gpa, 0, 54);
        try self.addStream(.system_info, at, self.here() - at);
    }

    /// One thread with the given id, stack range and context offset.
    fn threadList(self: *Builder, ids: []const u32, context_offset: u32, context_size: u32) !void {
        const at = self.here();
        try self.u32At(@intCast(ids.len));
        for (ids) |id| {
            try self.u32At(id); // ThreadId
            try self.u32At(0); // SuspendCount
            try self.u32At(0); // PriorityClass
            try self.u32At(0); // Priority
            try self.u64At(0); // Teb
            try self.u64At(0x2000); // Stack.StartOfMemoryRange
            try self.u32At(0x10); // Stack.Memory.DataSize
            try self.u32At(0); // Stack.Memory.Rva
            try self.u32At(context_size);
            try self.u32At(context_offset);
        }
        try self.addStream(.thread_list, at, self.here() - at);
    }

    /// A CONTEXT record with rip and rsp set, everything else zero.
    fn context(self: *Builder, rip: u64, rsp: u64) !u32 {
        const at = self.here();
        try self.buffer.appendNTimes(self.gpa, 0, 0x100);
        std.mem.writeInt(u64, self.buffer.items[at + 0xf8 ..][0..8], rip, .little);
        std.mem.writeInt(u64, self.buffer.items[at + 0x98 ..][0..8], rsp, .little);
        return at;
    }

    fn memoryList(self: *Builder, address: u64, payload: []const u8) !void {
        const data_at = self.here();
        try self.buffer.appendSlice(self.gpa, payload);
        const at = self.here();
        try self.u32At(1);
        try self.u64At(address);
        try self.u32At(@intCast(payload.len));
        try self.u32At(data_at);
        try self.addStream(.memory_list, at, self.here() - at);
    }
};

test "Minidump: a non-dump and a truncated header are refused" {
    try testing.expectError(error.NotAMinidump, parse(testing.allocator, "not a dump at all!!!!!!!!!!!!!!!!"));
    try testing.expectError(error.NotAMinidump, parse(testing.allocator, "MDMP"));
    try testing.expectError(error.NotAMinidump, parse(testing.allocator, ""));
}

test "Minidump: threads, registers and saved memory come back exactly" {
    var builder = try Builder.start(testing.allocator);
    defer builder.deinit();

    try builder.systemInfo(9);
    const context_at = try builder.context(0x7ff6_1234_5678, 0x2010);
    try builder.threadList(&.{ 4242, 99 }, context_at, 0x100);
    try builder.memoryList(0x1000, "zig rules");
    const bytes = try builder.finish();

    var dump = try parse(testing.allocator, bytes);
    defer dump.deinit();

    try testing.expectEqual(@as(usize, 2), dump.threads.len);
    try testing.expectEqual(@as(u32, 4242), dump.threads[0].id);

    const regs = try dump.registers(4242);
    try testing.expectEqual(@as(u64, 0x7ff6_1234_5678), regs.rip);
    try testing.expectEqual(@as(u64, 0x2010), regs.rsp);
    try testing.expectError(error.UnknownThread, dump.registers(7));

    var buffer: [9]u8 = undefined;
    try dump.readMemory(0x1000, &buffer);
    try testing.expectEqualStrings("zig rules", &buffer);

    // Reading past the end of a saved range is not a partial answer.
    var over: [10]u8 = undefined;
    try testing.expectError(error.MemoryNotInDump, dump.readMemory(0x1000, &over));
    // And neither is reading somewhere that was never saved. A minidump is
    // partial by design; zero-filling would look like real memory full of zeroes.
    try testing.expectError(error.MemoryNotInDump, dump.readMemory(0x9000, &buffer));
    // A zero-length read is satisfied without touching anything.
    try dump.readMemory(0x9000, buffer[0..0]);
}

test "Minidump: a dump from another architecture is refused, not decoded" {
    var builder = try Builder.start(testing.allocator);
    defer builder.deinit();

    // 0 is x86. Its CONTEXT has a completely different layout, so reading rip at
    // the x64 offset would return some other register's value — a plausible
    // address, and the wrong one.
    try builder.systemInfo(0);
    const bytes = try builder.finish();
    try testing.expectError(error.UnsupportedArchitecture, parse(testing.allocator, bytes));
}

test "Minidump: counts and sizes are checked against the file, not trusted" {
    var builder = try Builder.start(testing.allocator);
    defer builder.deinit();
    try builder.systemInfo(9);

    // A thread count of four billion in a stream twelve bytes long. Trusting it
    // means a 200 GB allocation on the strength of four bytes from a file.
    const at = builder.here();
    try builder.u32At(0xffff_ffff);
    try builder.u64At(0);
    try builder.addStream(.thread_list, at, builder.here() - at);
    const bytes = try builder.finish();

    try testing.expectError(error.MalformedStream, parse(testing.allocator, bytes));
}

test "Minidump: a stream reaching past the end of the file is refused" {
    var builder = try Builder.start(testing.allocator);
    defer builder.deinit();
    try builder.systemInfo(9);
    // Size and offset that are fine on their own and impossible together.
    try builder.addStream(.thread_list, 16, 0xffff_0000);
    const bytes = try builder.finish();
    try testing.expectError(error.TruncatedStream, parse(testing.allocator, bytes));
}

test "Minidump: memory64 offsets accumulate, and a hostile size does not wrap" {
    var builder = try Builder.start(testing.allocator);
    defer builder.deinit();
    try builder.systemInfo(9);

    // Two ranges back to back in the file: the second range's bytes start where
    // the first's end, and the offset is implicit. Getting this wrong serves one
    // range's contents as another's.
    const payload_at = builder.here();
    try builder.buffer.appendSlice(builder.gpa, "AAAABBBB");
    const at = builder.here();
    try builder.u64At(2); // NumberOfMemoryRanges
    try builder.u64At(payload_at); // BaseRva
    try builder.u64At(0x1000);
    try builder.u64At(4);
    try builder.u64At(0x5000);
    try builder.u64At(4);
    try builder.addStream(.memory64_list, at, builder.here() - at);
    const bytes = try builder.finish();

    var dump = try parse(testing.allocator, bytes);
    defer dump.deinit();

    var four: [4]u8 = undefined;
    try dump.readMemory(0x1000, &four);
    try testing.expectEqualStrings("AAAA", &four);
    try dump.readMemory(0x5000, &four);
    try testing.expectEqualStrings("BBBB", &four);
    // The gap between them was never saved.
    try testing.expectError(error.MemoryNotInDump, dump.readMemory(0x2000, &four));
}

test "Minidump: modules and the exception record are read" {
    var builder = try Builder.start(testing.allocator);
    defer builder.deinit();
    try builder.systemInfo(9);

    // A MINIDUMP_STRING: byte length, then UTF-16.
    const name_at = builder.here();
    const name = "a.dll";
    try builder.u32At(name.len * 2);
    for (name) |c| try builder.u16At(c);

    const at = builder.here();
    try builder.u32At(1);
    try builder.u64At(0x7ff0_0000_0000); // BaseOfImage
    try builder.u32At(0x2000); // SizeOfImage
    try builder.u32At(0); // CheckSum
    try builder.u32At(0); // TimeDateStamp
    try builder.u32At(name_at); // ModuleNameRva
    try builder.buffer.appendNTimes(builder.gpa, 0, 108 - 24);
    try builder.addStream(.module_list, at, builder.here() - at);

    const exception_at = builder.here();
    try builder.u32At(77); // ThreadId
    try builder.u32At(0); // alignment
    try builder.u32At(0xc000_0005); // ExceptionCode: access violation
    try builder.u32At(0); // ExceptionFlags
    try builder.u64At(0); // ExceptionRecord
    try builder.u64At(0x7ff6_dead_beef); // ExceptionAddress
    try builder.addStream(.exception, exception_at, builder.here() - exception_at);

    const bytes = try builder.finish();
    var dump = try parse(testing.allocator, bytes);
    defer dump.deinit();

    try testing.expectEqual(@as(usize, 1), dump.modules.len);
    try testing.expectEqual(@as(u64, 0x7ff0_0000_0000), dump.modules[0].base);
    try testing.expectEqual(@as(u64, 0x2000), dump.modules[0].size);
    try testing.expectEqualStrings("a.dll", dump.modules[0].path);

    try testing.expectEqual(@as(u32, 77), dump.exception.?.thread_id);
    try testing.expectEqual(@as(u32, 0xc000_0005), dump.exception.?.code);
    try testing.expectEqual(@as(u64, 0x7ff6_dead_beef), dump.exception.?.address);
}
