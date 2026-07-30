//! The DWARF half of `symbols/`: builds the very same `Symbols` tables that the
//! CodeView reader builds, out of an ELF's `.debug_*` sections.
//!
//! WHY IT FILLS `Symbols` INSTEAD OF BEING A SECOND IMPLEMENTATION OF IT.
//!
//! The plan called for "a second implementation with the same public API", and
//! that turned out to be the wrong shape once the file was actually read. Almost
//! nothing in `Symbols.zig` is about CodeView: it is a set of sorted tables plus
//! the lookups over them — binary search by rva, binary search by (file, line),
//! the overlap-aware walk-back, the name maps. All of that is format-neutral and
//! all of it is already tested.
//!
//! What *is* CodeView-specific is exactly two things: `load`, which parses a
//! `.pdb`, and `localsOf`, which re-reads symbol records on demand. So this file
//! is a second **loader**, not a second reader, and every lookup, index and
//! rendering path is shared. A parallel implementation would have meant a parallel
//! set of bugs in the binary searches.
//!
//! WHAT COMES FROM `std.debug.Dwarf` AND WHAT DOES NOT. The standard library
//! already walks `.debug_abbrev`/`.debug_info` to find subprograms, and already
//! runs the `.debug_line` state machine — which is a bytecode interpreter, and the
//! part of DWARF most likely to be subtly wrong when hand-written. Both are used.
//! What it does not expose is the DIE tree itself (`Die.getAttr` is private and the
//! children are not retained), so types and locals need their own walk. That is
//! [DwarfInfo.zig](DwarfInfo.zig), and this header used to say "that is `Walker`
//! below" about code that had never been written — worth noting, because a comment
//! describing a component as present is harder to notice missing than the component
//! is.
//!
//! ONE THING TO KEEP IN MIND ABOUT ADDRESSES. DWARF records absolute link
//! addresses, and everything in `Symbols` is an RVA, because the debuggee's base
//! moves. The conversion is `rva = address - Elf.imageBase()`, and for a non-PIE
//! Zig binary that base is 0x1000000, not zero. Getting it wrong does not fail: it
//! produces a complete, plausible, uniformly wrong set of tables.

const std = @import("std");
const Elf = @import("Elf.zig");
const Symbols = @import("Symbols.zig");
const Types = @import("Types.zig");
const DwarfInfo = @import("DwarfInfo.zig");

const StdDwarf = std.debug.Dwarf;

pub const Error = error{
    NotAnElf64Image,
    NoDebugInfo,
    OutOfMemory,
};

/// Is this an ELF at all? Cheap enough to run before deciding which loader to
/// use, and it is only the magic — `Elf.init` does the real validation and says
/// what is wrong by name.
pub fn looksLikeElf(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], std.elf.MAGIC);
}

/// Build symbol tables for the ELF in `bytes`, loaded at `actual_base`.
///
/// `bytes` is borrowed: every string that ends up in the result is copied into the
/// returned `Symbols`' arena, so the caller may free the file afterwards. That is
/// not a detail — the file is read into a scratch arena that `Symbols.load` drops
/// on the way out, and a table pointing into it would be a use-after-free that
/// renders as perfectly ordinary function names until it doesn't.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8, actual_base: u64) Error!Symbols {
    const elf = try Elf.init(bytes);
    if (!elf.hasDwarf()) return error.NoDebugInfo;
    const preferred_base = elf.imageBase() orelse return error.NoDebugInfo;

    var dwarf: StdDwarf = .{};
    setSection(&dwarf, .debug_info, elf.section(".debug_info"));
    setSection(&dwarf, .debug_abbrev, elf.section(".debug_abbrev"));
    setSection(&dwarf, .debug_str, elf.section(".debug_str"));
    setSection(&dwarf, .debug_str_offsets, elf.section(".debug_str_offsets"));
    setSection(&dwarf, .debug_line, elf.section(".debug_line"));
    setSection(&dwarf, .debug_line_str, elf.section(".debug_line_str"));
    setSection(&dwarf, .debug_ranges, elf.section(".debug_ranges"));
    setSection(&dwarf, .debug_loclists, elf.section(".debug_loclists"));
    setSection(&dwarf, .debug_rnglists, elf.section(".debug_rnglists"));
    setSection(&dwarf, .debug_addr, elf.section(".debug_addr"));
    setSection(&dwarf, .debug_names, elf.section(".debug_names"));
    defer dwarf.deinit(gpa);

    var diagnostics: Symbols.Diagnostics = .{};

    // `open` scans every compile unit for subprograms and builds the abbrev
    // tables. A failure here is fatal for this image: there is no partial answer
    // to give, and inventing one is how a debugger names the wrong function.
    dwarf.open(gpa, .little) catch return error.NoDebugInfo;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const strings = arena.allocator();

    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(gpa);
    var file_index_by_path: std.StringHashMapUnmanaged(u32) = .empty;
    defer file_index_by_path.deinit(gpa);

    var rows: std.ArrayList(Symbols.LineRow) = .empty;
    errdefer rows.deinit(gpa);

    diagnostics.modules = @intCast(dwarf.compile_unit_list.items.len);
    for (dwarf.compile_unit_list.items) |*unit| {
        collectLines(
            gpa,
            strings,
            &dwarf,
            unit,
            preferred_base,
            &files,
            &file_index_by_path,
            &rows,
        ) catch {
            // One compile unit with an unreadable line program leaves the others
            // usable, exactly as a half-read .pdb does. Counted so the CLI can
            // say so once rather than letting missing lines look like a program
            // that simply has none.
            diagnostics.line_failures += 1;
        };
    }

    var functions: std.ArrayList(Symbols.Function) = .empty;
    errdefer functions.deinit(gpa);
    for (dwarf.func_list.items) |func| {
        const range = func.pc_range orelse continue;
        const name = func.name orelse continue;
        if (range.end <= range.start) continue;
        if (range.start < preferred_base) continue;
        try functions.append(gpa, .{
            .name = try strings.dupe(u8, name),
            .rva_start = @intCast(range.start - preferred_base),
            .rva_end = @intCast(range.end - preferred_base),
            // No lazily-read symbol records in DWARF: locals are parsed up front,
            // and these two carry where they landed. See `Symbols.localsOf`.
            .module_index = 0,
            .symbol_offset = 0,
        });
    }
    if (functions.items.len == 0 and rows.items.len == 0) return error.NoDebugInfo;
    dropContainedFunctions(&functions);

    const file_slice = try files.toOwnedSlice(gpa);
    errdefer gpa.free(file_slice);
    const row_slice = try rows.toOwnedSlice(gpa);
    errdefer gpa.free(row_slice);
    const function_slice = try functions.toOwnedSlice(gpa);
    errdefer gpa.free(function_slice);

    boundLineRows(row_slice, function_slice);

    // The DIE walk: locals, globals and types. Everything std does not expose, and
    // the half of 9b that was missing — see `DwarfInfo`.
    //
    // A failure here costs the *values* and nothing else: names, lines, breakpoints
    // and `bt` all come from the tables above and stay usable. That is why it is
    // caught rather than propagated, and why the count of abandoned units is carried
    // in the diagnostics instead of being swallowed — locals silently missing looks
    // exactly like a program that has none.
    var types: ?Types = null;
    var dwarf_locals: []const Symbols.Local = &.{};
    var inline_sites: []Symbols.InlineSite = try gpa.alloc(Symbols.InlineSite, 0);
    errdefer gpa.free(inline_sites);
    var global_slice: []Symbols.Global = try gpa.alloc(Symbols.Global, 0);
    errdefer gpa.free(global_slice);
    if (DwarfInfo.walk(gpa, strings, .{
        .debug_info = elf.section(".debug_info") orelse "",
        .debug_abbrev = elf.section(".debug_abbrev") orelse "",
        .debug_str = elf.section(".debug_str") orelse "",
        .debug_line_str = elf.section(".debug_line_str") orelse "",
    }, preferred_base)) |info| {
        diagnostics.die_failures = info.units_failed;
        try attachLocals(gpa, function_slice, info.functions, preferred_base);
        dwarf_locals = info.locals;
        gpa.free(global_slice);
        global_slice = try gpa.dupe(Symbols.Global, info.globals);
        types = Types.fromEntries(gpa, info.types) catch null;
        diagnostics.inline_sites_skipped = info.ranged_sites_skipped;
        gpa.free(inline_sites);
        inline_sites = try buildInlineSites(gpa, info.inline_ranges, row_slice, preferred_base);
    } else |err| {
        diagnostics.die_error = err;
    }
    errdefer if (types) |*t| t.deinit(gpa);

    const global_names = try Symbols.buildGlobalIndex(gpa, global_slice);
    errdefer {
        var mutable = global_names;
        mutable.deinit(gpa);
    }

    const indexes = try Symbols.buildIndexes(gpa, row_slice, function_slice, file_slice.len);

    // Copied *before* the struct literal below, and that is not tidiness.
    //
    // `strings` is an `Allocator` whose context is a pointer to the local `arena`.
    // The literal sets `.arena = arena`, which takes a copy of the arena's state —
    // and Zig evaluates fields in order, so any allocation made in a *later* field
    // lands in the local's buffer list, after the copy was taken. The returned
    // `Symbols` then owns an arena that has never heard of that block, and
    // `deinit` cannot free it.
    //
    // It leaked the whole `.eh_frame` section, once per module, and the
    // `DebugAllocator` report at exit points at the `dupe` rather than at the field
    // ordering that caused it.
    const eh_frame: ?[]const u8 = if (elf.section(".eh_frame")) |section|
        try strings.dupe(u8, section)
    else
        null;

    return .{
        .allocator = gpa,
        .arena = arena,
        .preferred_base = preferred_base,
        .actual_base = actual_base,
        .files = file_slice,
        .lines = row_slice,
        .functions = function_slice,
        .function_max_end = indexes.function_max_end,
        .function_by_name = indexes.function_by_name,
        .by_file_line = indexes.by_file_line,
        .file_slices = indexes.file_slices,
        .globals = global_slice,
        .inline_sites = inline_sites,
        .global_by_name = global_names,
        .module_symbols = try gpa.alloc([]const u8, 0),
        .section_starts = try gpa.alloc(u32, 0),
        .dwarf_locals = dwarf_locals,
        .types = types,
        .eh_frame = eh_frame,
        .eh_frame_vaddr = elf.sectionAddress(".eh_frame") orelse 0,
        .diagnostics = diagnostics,
    };
}

fn setSection(dwarf: *StdDwarf, id: StdDwarf.Section.Id, data: ?[]const u8) void {
    // `owned = false`: the bytes belong to the caller's file buffer, and telling
    // std it owns them would have `Dwarf.deinit` free memory from someone else's
    // allocator.
    dwarf.sections[@intFromEnum(id)] = if (data) |bytes|
        .{ .data = bytes, .owned = false }
    else
        null;
}

/// Read one compile unit's line program into `rows`, adding its files to `files`.
fn collectLines(
    gpa: std.mem.Allocator,
    strings: std.mem.Allocator,
    dwarf: *StdDwarf,
    unit: *StdDwarf.CompileUnit,
    preferred_base: u64,
    files: *std.ArrayList([]const u8),
    file_index_by_path: *std.StringHashMapUnmanaged(u32),
    rows: *std.ArrayList(Symbols.LineRow),
) !void {
    try dwarf.populateSrcLocCache(gpa, .little, unit);
    const cache = &unit.src_loc_cache.?;

    // DWARF 5 numbers files from 0 and earlier versions from 1. Getting this
    // backwards shifts every file name by one: the lines are right and they are
    // attributed to the neighbouring source file, which is the sort of confidently
    // wrong answer that costs an afternoon.
    const file_bias: u32 = @intFromBool(cache.version < 5);

    // Local path -> our global file index, so the same file mentioned by several
    // compile units is one entry.
    var local_to_global = std.AutoHashMapUnmanaged(u32, u32){};
    defer local_to_global.deinit(gpa);

    var it = cache.line_table.iterator();
    while (it.next()) |entry| {
        const address = entry.key_ptr.*;
        const row = entry.value_ptr.*;
        // The `end_sequence` marker: a row whose address is one past the last
        // instruction of the sequence. It is a boundary, not a location, and
        // keeping it would attribute the byte after a function to that function's
        // last line.
        if (row.isInvalid()) continue;
        if (address < preferred_base) continue;

        if (row.file < file_bias) continue;
        const local_index = row.file - file_bias;
        const global_index = local_to_global.get(local_index) orelse blk: {
            if (local_index >= cache.files.len) continue;
            const path = try joinPath(strings, cache, local_index);
            const gop = try file_index_by_path.getOrPut(gpa, path);
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(files.items.len);
                try files.append(gpa, path);
            }
            try local_to_global.put(gpa, local_index, gop.value_ptr.*);
            break :blk gop.value_ptr.*;
        };

        try rows.append(gpa, .{
            .rva = @intCast(address - preferred_base),
            .line = row.line,
            .file = global_index,
            // Filled in by `boundLineRows` once every row is known: a row's reach
            // ends where the next one begins, and that cannot be known one row at
            // a time.
            .end_rva = 0,
        });
    }
}

/// A file's path as the user would recognise it, directory included.
///
/// The compilation directory is deliberately *not* prepended to an already
/// absolute path, and DWARF 5 routinely gives absolute paths. Joining them anyway
/// produces `/home/u/proj//home/u/proj/src/main.zig`, which no `break
/// main.zig:161` will ever match, because that lookup compares basenames of paths
/// it believes are real.
fn joinPath(
    strings: std.mem.Allocator,
    cache: *const StdDwarf.CompileUnit.SrcLocCache,
    index: u32,
) ![]const u8 {
    const file = cache.files[index];
    if (file.path.len > 0 and file.path[0] == '/') return strings.dupe(u8, file.path);
    if (file.dir_index >= cache.directories.len) return strings.dupe(u8, file.path);
    const dir = cache.directories[file.dir_index].path;
    if (dir.len == 0) return strings.dupe(u8, file.path);
    return std.fmt.allocPrint(strings, "{s}/{s}", .{ dir, file.path });
}

/// Give every line row an exclusive upper bound.
///
/// A row describes code from its own address up to the next row's, and the last
/// row of a function up to that function's end. Without this the final row owns
/// every address above it — which is both a wrong line number for unrelated code
/// and a hole in `Debugger.looksLikeCode`, the check that keeps a backtrace from
/// walking into data.
/// Drop entries whose range is strictly inside another's.
///
/// FOUND BY THE INLINE FRAMES, and it was already wrong before them: `std.debug.Dwarf`
/// puts `DW_TAG_inlined_subroutine` into `func_list` alongside real subprograms — its
/// own `getSymbolName` iterates the list *backwards* to prefer the inlinee, which is
/// right for naming an address and wrong for a table of functions. So `functions` mixed
/// physical functions with inlined ranges, and a backtrace named the *physical* frame
/// after something inlined into it: `#4 in printIntAny [physical]` where the machine
/// frame is `main`, and `main` never appeared at all.
///
/// The filter is the property `std`'s own comment describes: an inlined subroutine's
/// range is a sub-range of its caller's, and a physical function is never strictly
/// inside another physical function. Sorted by start ascending and end *descending* so
/// the widest range at each start comes first, then a single pass keeping the widest end
/// seen — anything ending inside it is contained.
///
/// This also catches the inlined calls whose extent is a `DW_AT_ranges` list, which
/// `DwarfInfo` does not read: they are still in `func_list`, and they are still
/// contained.
fn dropContainedFunctions(functions: *std.ArrayList(Symbols.Function)) void {
    std.mem.sort(Symbols.Function, functions.items, {}, struct {
        fn lessThan(_: void, a: Symbols.Function, b: Symbols.Function) bool {
            if (a.rva_start != b.rva_start) return a.rva_start < b.rva_start;
            return a.rva_end > b.rva_end;
        }
    }.lessThan);

    var kept: usize = 0;
    var cover_end: u32 = 0;
    var have_cover = false;
    for (functions.items) |func| {
        if (have_cover and func.rva_end <= cover_end) continue; // inside the last one
        functions.items[kept] = func;
        kept += 1;
        cover_end = func.rva_end;
        have_cover = true;
    }
    functions.shrinkRetainingCapacity(kept);
}

test "dropContainedFunctions keeps physical functions and drops inlined ranges" {
    const gpa = testing.allocator;
    var functions: std.ArrayList(Symbols.Function) = .empty;
    defer functions.deinit(gpa);

    // Two real functions, and inside the first one two inlined calls — which is what
    // `std.debug.Dwarf` hands back, all in one list with nothing to tell them apart.
    try functions.append(gpa, .{ .name = "inner_a", .rva_start = 0x1010, .rva_end = 0x1020, .module_index = 0, .symbol_offset = 0 });
    try functions.append(gpa, .{ .name = "main", .rva_start = 0x1000, .rva_end = 0x1100, .module_index = 0, .symbol_offset = 0 });
    try functions.append(gpa, .{ .name = "inner_b", .rva_start = 0x1030, .rva_end = 0x1040, .module_index = 0, .symbol_offset = 0 });
    try functions.append(gpa, .{ .name = "other", .rva_start = 0x1100, .rva_end = 0x1200, .module_index = 0, .symbol_offset = 0 });

    dropContainedFunctions(&functions);
    try testing.expectEqual(@as(usize, 2), functions.items.len);
    try testing.expectEqualStrings("main", functions.items[0].name);
    // `other` starts exactly where `main` ends, so it abuts rather than nests. An
    // off-by-one in the comparison would swallow every function that follows another.
    try testing.expectEqualStrings("other", functions.items[1].name);
}

test "dropContainedFunctions: an inlined call covering its whole caller keeps the caller" {
    const gpa = testing.allocator;
    var functions: std.ArrayList(Symbols.Function) = .empty;
    defer functions.deinit(gpa);

    // Identical ranges, which happens when a function's whole body is one inlined call.
    // The sort puts the wider-or-equal first, and with equal ends that is whichever the
    // sort saw first — so this pins that *one* of them survives and the list does not
    // keep both, because two entries covering the same bytes make `functionForAddress`
    // depend on search order.
    try functions.append(gpa, .{ .name = "inlinee", .rva_start = 0x2000, .rva_end = 0x2100, .module_index = 0, .symbol_offset = 0 });
    try functions.append(gpa, .{ .name = "caller", .rva_start = 0x2000, .rva_end = 0x2100, .module_index = 0, .symbol_offset = 0 });

    dropContainedFunctions(&functions);
    try testing.expectEqual(@as(usize, 1), functions.items.len);

    // And a range that starts inside another and ends past it — overlapping without
    // nesting, which corrupt or unusual debug info can produce. Kept, because it is not
    // contained and dropping it would lose a function that exists.
    var overlapping: std.ArrayList(Symbols.Function) = .empty;
    defer overlapping.deinit(gpa);
    try overlapping.append(gpa, .{ .name = "a", .rva_start = 0x3000, .rva_end = 0x3100, .module_index = 0, .symbol_offset = 0 });
    try overlapping.append(gpa, .{ .name = "b", .rva_start = 0x3050, .rva_end = 0x3200, .module_index = 0, .symbol_offset = 0 });
    dropContainedFunctions(&overlapping);
    try testing.expectEqual(@as(usize, 2), overlapping.items.len);
}

/// Turn the DIE tree's inlined calls into `Symbols.InlineSite`s.
///
/// The line and the file come from the **line table**, not from `DW_AT_call_line`, and
/// that is the substantive decision here. `DW_AT_call_line` is where the *caller*
/// called from; `InlineSite.line` is documented as the line in the *inlinee's own*
/// file, which is what a backtrace shows for an inlined frame. DWARF puts exactly that
/// in `.debug_line`: the rows covering an inlined range are attributed to the inlinee's
/// source. So the row at the range's start is the honest answer, and using the call line
/// instead would report every inlined frame as sitting on its caller's line.
///
/// A range with no line row is dropped. It would otherwise be a site with line 0 and
/// file 0, and file 0 is a real file — so it would claim to come from whatever source
/// happened to be interned first.
fn buildInlineSites(
    gpa: std.mem.Allocator,
    ranges: []const DwarfInfo.InlineRange,
    rows: []const Symbols.LineRow,
    preferred_base: u64,
) ![]Symbols.InlineSite {
    var out: std.ArrayList(Symbols.InlineSite) = .empty;
    errdefer out.deinit(gpa);

    for (ranges) |range| {
        if (range.low_pc < preferred_base or range.parent_low_pc < preferred_base) continue;
        const start = std.math.cast(u32, range.low_pc - preferred_base) orelse continue;
        const end = std.math.cast(u32, range.high_pc - preferred_base) orelse continue;
        const parent_start = std.math.cast(u32, range.parent_low_pc - preferred_base) orelse continue;
        const row = rowFor(rows, start) orelse continue;
        try out.append(gpa, .{
            .name = range.name,
            .rva_start = start,
            .rva_end = end,
            .line = row.line,
            .file_index = row.file,
            .parent_name = range.parent_name,
            .parent_rva_start = parent_start,
            .inlinee_id = range.inlinee_id,
        });
    }
    return out.toOwnedSlice(gpa);
}

/// The line row covering `rva`. Binary search over rows already sorted by
/// `boundLineRows`, because this runs once per inlined range and there are tens of
/// thousands of them in an optimized build — a linear scan here is the same mistake
/// `boundLineRows` was rewritten to remove.
fn rowFor(rows: []const Symbols.LineRow, rva: u32) ?Symbols.LineRow {
    var low: usize = 0;
    var high: usize = rows.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (rows[mid].rva <= rva) low = mid + 1 else high = mid;
    }
    if (low == 0) return null;
    const row = rows[low - 1];
    return if (rva < row.end_rva) row else null;
}

/// Point each function at its run of locals in the flat array.
///
/// Matched by **address**, not by name. `main.add` and std's `add` share a short
/// name, two instantiations of a generic share one exactly, and giving a function
/// another function's variables produces a `locals` listing that is complete,
/// plausible and about different code — which is worse than an empty one.
///
/// Linear over both sides after a sort, rather than a map: this runs once per image
/// at load, and it was a hash lookup per function until the `boundLineRows` rewrite
/// made it obvious that "once at load" is not an excuse for a shape that scales
/// badly with a real binary's function count.
fn attachLocals(
    gpa: std.mem.Allocator,
    functions: []Symbols.Function,
    found: []const DwarfInfo.FunctionLocals,
    preferred_base: u64,
) !void {
    if (found.len == 0 or functions.len == 0) return;

    // `found` comes out of the walk in DIE order, which is neither sorted nor the
    // order `functions` is in.
    const sorted = try gpa.dupe(DwarfInfo.FunctionLocals, found);
    defer gpa.free(sorted);
    std.mem.sort(DwarfInfo.FunctionLocals, sorted, {}, struct {
        fn lessThan(_: void, a: DwarfInfo.FunctionLocals, b: DwarfInfo.FunctionLocals) bool {
            return a.low_pc < b.low_pc;
        }
    }.lessThan);
    std.mem.sort(Symbols.Function, functions, {}, struct {
        fn lessThan(_: void, a: Symbols.Function, b: Symbols.Function) bool {
            return a.rva_start < b.rva_start;
        }
    }.lessThan);

    var next: usize = 0;
    for (functions) |*func| {
        while (next < sorted.len) {
            const entry = sorted[next];
            if (entry.low_pc < preferred_base) {
                next += 1;
                continue;
            }
            const rva = std.math.cast(u32, entry.low_pc - preferred_base) orelse {
                next += 1;
                continue;
            };
            if (rva < func.rva_start) {
                // A subprogram with no matching `Symbols.Function`: std's function
                // list dropped it (no name, or a zero-length range). Skipped, not
                // attached to the next function along.
                next += 1;
                continue;
            }
            if (rva > func.rva_start) break; // this function has no locals
            func.local_start = entry.start;
            func.local_count = entry.count;
            next += 1;
            break;
        }
    }
}

/// Both slices are sorted **in place** by rva, which `Symbols.buildIndexes` is
/// about to do anyway — this needs the order first, to stay linear.
///
/// FOUND BY AUDIT: this used to scan every function for every row, and run
/// eagerly at `process_created`. A realistic Zig binary is on the order of 10^5
/// line rows and 10^4 functions, so launching cost ~10^9 comparisons before the
/// prompt appeared. Nothing was wrong with the answers; the whole cost was the
/// shape of the loop.
fn boundLineRows(rows: []Symbols.LineRow, functions: []Symbols.Function) void {
    std.mem.sort(Symbols.LineRow, rows, {}, struct {
        fn lessThan(_: void, a: Symbols.LineRow, b: Symbols.LineRow) bool {
            return a.rva < b.rva;
        }
    }.lessThan);
    std.mem.sort(Symbols.Function, functions, {}, struct {
        fn lessThan(_: void, a: Symbols.Function, b: Symbols.Function) bool {
            return a.rva_start < b.rva_start;
        }
    }.lessThan);

    // Index of the next function not yet started, and the highest `rva_end` among
    // all the ones that have.
    //
    // That running maximum is the whole trick, and it is exact rather than an
    // approximation: it can only come from a function whose `rva_start` is at or
    // below the current row, so whenever it is *above* the row, that function
    // contains the row — start <= rva < end. When functions do not overlap it is
    // simply the enclosing function's end, which is what the old scan returned.
    // When they do (a DWARF producer emitting nested or ranged subprograms), it
    // takes the outermost end, so a row is never cut short by a shorter function
    // that happens to be listed first.
    var next_function: usize = 0;
    var started_max_end: u32 = 0;

    var i: usize = 0;
    while (i < rows.len) {
        // Every row at this address, together: several rows share one routinely (a
        // statement boundary and a line boundary at the same instruction), and
        // bounding each by "the next row in the array" would give all but the last
        // a zero-length reach, describing no address at all.
        const rva = rows[i].rva;
        var run_end = i + 1;
        while (run_end < rows.len and rows[run_end].rva == rva) run_end += 1;
        const next: ?u32 = if (run_end < rows.len) rows[run_end].rva else null;

        while (next_function < functions.len and functions[next_function].rva_start <= rva) {
            started_max_end = @max(started_max_end, functions[next_function].rva_end);
            next_function += 1;
        }
        // Bounded by the enclosing function: the gap between two functions belongs
        // to neither, and a row that reached across it would name the padding after
        // a function as one of its lines.
        const function_end: ?u32 = if (started_max_end > rva) started_max_end else null;

        const bound = if (next != null and function_end != null)
            @min(next.?, function_end.?)
        else
            next orelse function_end orelse rva +| 1;
        for (rows[i..run_end]) |*row| row.end_rva = bound;
        i = run_end;
    }
}

// ---------------------------------------------------------------------------
// Tests
//
// The parsing this file does not do itself is std's, and the parts that are ours
// are the address arithmetic and the bookkeeping — which is where the expensive
// mistakes live, and which can be tested without a compiler.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn makeRow(rva: u32, line: u32, file: u32) Symbols.LineRow {
    return .{ .rva = rva, .line = line, .file = file, .end_rva = 0 };
}

fn makeFunc(rva_start: u32, rva_end: u32) Symbols.Function {
    return .{
        .name = "f",
        .rva_start = rva_start,
        .rva_end = rva_end,
        .module_index = 0,
        .symbol_offset = 0,
    };
}

test "boundLineRows: a row reaches the next row, and no further than its function" {
    var rows = [_]Symbols.LineRow{
        makeRow(0x30, 12, 0),
        makeRow(0x10, 10, 0),
        makeRow(0x20, 11, 0),
    };
    var functions = [_]Symbols.Function{makeFunc(0x10, 0x40)};
    boundLineRows(&rows, &functions);

    // Sorted, and each bounded by the next.
    try testing.expectEqual(@as(u32, 0x10), rows[0].rva);
    try testing.expectEqual(@as(u32, 0x20), rows[0].end_rva);
    try testing.expectEqual(@as(u32, 0x30), rows[1].end_rva);
    // The last row of the function stops at the function's end, not at infinity.
    try testing.expectEqual(@as(u32, 0x40), rows[2].end_rva);
}

test "boundLineRows: the gap between two functions belongs to neither" {
    var rows = [_]Symbols.LineRow{
        makeRow(0x10, 10, 0),
        makeRow(0x100, 20, 0),
    };
    // Padding between 0x20 and 0x100. Without the function bound, the first row
    // would claim it — and `looksLikeCode` would happily walk a backtrace through
    // alignment bytes because they "have a line".
    var functions = [_]Symbols.Function{ makeFunc(0x10, 0x20), makeFunc(0x100, 0x110) };
    boundLineRows(&rows, &functions);
    try testing.expectEqual(@as(u32, 0x20), rows[0].end_rva);
    try testing.expectEqual(@as(u32, 0x110), rows[1].end_rva);
}

test "boundLineRows: rows sharing an address still describe something" {
    // A statement boundary and a line boundary at the same instruction is
    // routine. Bounding each by "the next row in the array" would give the first
    // of them end_rva == rva, an empty range that answers no address at all.
    var rows = [_]Symbols.LineRow{
        makeRow(0x10, 10, 0),
        makeRow(0x10, 11, 0),
        makeRow(0x20, 12, 0),
    };
    var functions = [_]Symbols.Function{makeFunc(0x10, 0x30)};
    boundLineRows(&rows, &functions);
    try testing.expectEqual(@as(u32, 0x20), rows[0].end_rva);
    try testing.expectEqual(@as(u32, 0x20), rows[1].end_rva);
    try testing.expect(rows[0].end_rva > rows[0].rva);
}

test "boundLineRows: unsorted functions, and a row inside a nested one" {
    // The linear rewrite walks both slices in step, so it sorts the functions
    // itself. Handed them out of order, a version that only sorted the rows would
    // stop advancing its cursor at the first descent and report no enclosing
    // function for every row after it — lines that vanish from the middle of a
    // program, which is a far quieter symptom than a crash.
    var rows = [_]Symbols.LineRow{
        makeRow(0x300, 30, 0),
        makeRow(0x110, 11, 0),
        makeRow(0x100, 10, 0),
    };
    var functions = [_]Symbols.Function{
        makeFunc(0x300, 0x400),
        makeFunc(0x100, 0x200),
    };
    boundLineRows(&rows, &functions);
    try testing.expectEqual(@as(u32, 0x110), rows[0].end_rva); // 0x100 -> next row
    try testing.expectEqual(@as(u32, 0x200), rows[1].end_rva); // 0x110 -> function end
    try testing.expectEqual(@as(u32, 0x400), rows[2].end_rva); // 0x300 -> function end

    // Overlapping records: a short one listed first must not clip a row that the
    // enclosing one still covers. The old scan took whichever came first in the
    // array, so this depended on the order the producer happened to emit.
    var nested_rows = [_]Symbols.LineRow{makeRow(0x1010, 7, 0)};
    var nested = [_]Symbols.Function{
        makeFunc(0x1000, 0x1020), // a nested range that ends early
        makeFunc(0x1000, 0x2000), // the real enclosing function
    };
    boundLineRows(&nested_rows, &nested);
    try testing.expectEqual(@as(u32, 0x2000), nested_rows[0].end_rva);
}

test "boundLineRows: a row outside every function covers only itself" {
    var rows = [_]Symbols.LineRow{makeRow(0x1000, 5, 0)};
    var none: [0]Symbols.Function = .{};
    boundLineRows(&rows, &none);
    // Not "everything above it". A row with no next row and no function is the
    // end of what we know, and claiming more would put a line number on data.
    try testing.expectEqual(@as(u32, 0x1001), rows[0].end_rva);

    // Saturating, not wrapping: at the top of the address space `rva + 1`
    // overflows, and wrapping to 0 would make the range inverted — matching
    // nothing, or everything, depending on the comparison.
    var top = [_]Symbols.LineRow{makeRow(std.math.maxInt(u32), 5, 0)};
    boundLineRows(&top, &none);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), top[0].end_rva);
}

test "Dwarf.load refuses what it cannot read, by name" {
    const gpa = testing.allocator;
    // A PE, and a truncated file. Both must be refused rather than parsed: this
    // is the mirror of the check the CodeView side needed, where `std.coff`
    // accepted an ELF and asserted deep inside std.
    try testing.expectError(error.NotAnElf64Image, load(gpa, "MZ\x00\x00", 0));
    try testing.expectError(error.NotAnElf64Image, load(gpa, "", 0));
}
