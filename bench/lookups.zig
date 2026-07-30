//! Phase 1 acceptance measurement: the indexed symbol lookups against the
//! linear scans they replaced, on a table the size of a real one.
//!
//! `stepLine` calls `functionForAddress` once per single-step, so its cost is
//! multiplied by every instruction in a loop being stepped over — that is the
//! number that decides whether `next` feels instant. The linear versions below
//! are kept verbatim so the comparison stays honest as the code moves on.
//!
//! `acc` exists only to stop ReleaseFast from deleting the loops.
const std = @import("std");
const Symbols = @import("Symbols");

const N_FUNCS = 4000;
const N_ROWS = 60000;
const base: u64 = 0x1_4000_0000;

// The old implementations, verbatim, to time against.
fn linearFunctionForAddress(syms: *const Symbols, address: u64) ?Symbols.Function {
    const rva: u32 = @intCast(address - base);
    for (syms.functions) |f| {
        if (rva >= f.rva_start and rva < f.rva_end) return f;
    }
    return null;
}

fn linearSkipPrologue(syms: *const Symbols, func: Symbols.Function) u64 {
    var first_line: ?u32 = null;
    for (syms.lines) |row| {
        if (row.rva < func.rva_start or row.rva >= func.rva_end) continue;
        if (first_line == null) {
            first_line = row.line;
            continue;
        }
        if (row.line != first_line.?) return base + row.rva;
    }
    return base + func.rva_start;
}

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    const gpa = gpa_state.allocator();

    var names: [N_FUNCS][]const u8 = undefined;
    var funcs: [N_FUNCS]Symbols.Function = undefined;
    for (0..N_FUNCS) |i| {
        names[i] = try std.fmt.allocPrint(gpa, "mod.fn{d}", .{i});
        funcs[i] = .{
            .name = names[i],
            .rva_start = @intCast(0x1000 + i * 0x100),
            .rva_end = @intCast(0x1000 + i * 0x100 + 0xf0),
            .module_index = 0,
            .symbol_offset = 0,
        };
    }

    const Row = Symbols.TestRow;
    const rows = try gpa.alloc(Row, N_ROWS);
    defer gpa.free(rows);
    for (rows, 0..) |*r, i| r.* = .{
        .rva = @intCast(0x1000 + (i * 0x100) / (N_ROWS / N_FUNCS) + (i % 8) * 2),
        .line = @intCast(1 + i % 5000),
        .file = @intCast(i % 200),
    };

    var files: [200][]const u8 = undefined;
    for (0..200) |i| files[i] = try std.fmt.allocPrint(gpa, "C:\\proj\\src\\f{d}.zig", .{i});

    var syms = try Symbols.forTesting(gpa, base, &files, rows, &funcs);
    defer syms.deinit();

    // Addresses spread over the whole image, as a stepping loop would visit.
    const probes = 200_000;
    var acc: u64 = 0;

    var t = Clock.start();
    for (0..probes) |i| {
        const a = base + 0x1000 + (i * 7919) % (N_FUNCS * 0x100);
        if (syms.functionForAddress(a)) |f| acc +%= f.rva_start;
    }
    const indexed_fn = t.read();

    t.reset();
    for (0..probes) |i| {
        const a = base + 0x1000 + (i * 7919) % (N_FUNCS * 0x100);
        if (linearFunctionForAddress(&syms, a)) |f| acc +%= f.rva_start;
    }
    const linear_fn = t.read();

    t.reset();
    for (0..probes) |i| {
        const a = base + 0x1000 + (i * 7919) % (N_FUNCS * 0x100);
        if (syms.lineForAddress(a)) |l| acc +%= l.line;
    }
    const indexed_line = t.read();

    t.reset();
    for (0..2000) |i| {
        const f = syms.functions[i % N_FUNCS];
        acc +%= syms.skipPrologue(f);
    }
    const indexed_skip = t.read();

    t.reset();
    for (0..2000) |i| {
        const f = syms.functions[i % N_FUNCS];
        acc +%= linearSkipPrologue(&syms, f);
    }
    const linear_skip = t.read();

    t.reset();
    for (0..2000) |i| {
        if (syms.addressForLine("f7.zig", @intCast(1 + i % 5000))) |r| acc +%= r.address;
    }
    const indexed_addr = t.read();

    t.reset();
    for (0..2000) |i| {
        const want: u32 = @intCast(1 + i % 5000);
        var best: ?u64 = null;
        var best_line: u32 = 0;
        for (syms.lines) |row| {
            if (row.file >= syms.files.len) continue;
            if (!std.mem.endsWith(u8, syms.files[row.file], "f7.zig")) continue;
            if (row.line < want) continue;
            if (best == null or row.line < best_line) {
                best = base + row.rva;
                best_line = row.line;
            }
        }
        if (best) |a| acc +%= a;
    }
    const linear_addr = t.read();

    const out = std.debug.print;
    out("{d} funcs, {d} line rows, {d} files\n\n", .{ N_FUNCS, N_ROWS, files.len });
    out("functionForAddress x{d}:  lineal {d:>9.2} ms   indexado {d:>7.2} ms   x{d:.0}\n", .{
        probes, ms(linear_fn), ms(indexed_fn), ratio(linear_fn, indexed_fn),
    });
    out("skipPrologue      x2000:  lineal {d:>9.2} ms   indexado {d:>7.2} ms   x{d:.0}\n", .{
        ms(linear_skip), ms(indexed_skip), ratio(linear_skip, indexed_skip),
    });
    out("lineForAddress    x{d}:  (ya era binaria)     indexado {d:>7.2} ms\n", .{ probes, ms(indexed_line) });
    out("addressForLine    x2000:  lineal {d:>9.2} ms   indexado {d:>7.2} ms   x{d:.0}\n", .{ ms(linear_addr), ms(indexed_addr), ratio(linear_addr, indexed_addr) });
    out("\nacc = {d}\n", .{acc});
}

extern "kernel32" fn QueryPerformanceCounter(c: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(f: *i64) callconv(.winapi) i32;
fn qpc() u64 {
    var v: i64 = 0;
    _ = QueryPerformanceCounter(&v);
    return @intCast(v);
}
fn qpf() u64 {
    var v: i64 = 1;
    _ = QueryPerformanceFrequency(&v);
    return @intCast(v);
}

const Clock = struct {
    mark: u64,
    freq: u64,
    fn start() Clock {
        return .{ .mark = qpc(), .freq = qpf() };
    }
    fn read(self: Clock) u64 {
        const now = qpc();
        return (now - self.mark) * 1_000_000_000 / self.freq;
    }
    fn reset(self: *Clock) void {
        self.mark = qpc();
    }
};

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}
fn ratio(a: u64, b: u64) f64 {
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(@max(b, 1)));
}
