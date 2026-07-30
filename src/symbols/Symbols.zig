//! Symbol lookup: the bridge between addresses and source code.
//!
//! Reality check for Windows: Zig's linker (LLD) emits a **PDB**, not DWARF
//! sections in the PE, so this backend reads CodeView out of the .pdb. On
//! Linux the same public API will be implemented over DWARF; keep the
//! surface below (`lineForAddress`, `addressForLine`, `functionForAddress`)
//! stable and callers won't care which format is underneath.
//!
//! Everything is stored as RVAs (offsets from the image base) because the
//! debuggee's actual base moves on every run thanks to ASLR. Absolute
//! addresses only exist at the API boundary.

const std = @import("std");
const pdb_types = std.pdb;
pub const Types = @import("Types.zig");
const Dwarf = @import("Dwarf.zig");

const Self = @This();

/// CodeView register numbers for x86-64 (CV_AMD64_*). Locals are almost
/// always expressed relative to rbp or rsp.
const CvRegister = struct {
    const rax: u16 = 328;
    const rbx: u16 = 329;
    const rcx: u16 = 330;
    const rdx: u16 = 331;
    const rsi: u16 = 332;
    const rdi: u16 = 333;
    const rbp: u16 = 334;
    const rsp: u16 = 335;
    const r8: u16 = 336;
    const r9: u16 = 337;
    const r10: u16 = 338;
    const r11: u16 = 339;
    const r12: u16 = 340;
    const r13: u16 = 341;
    const r14: u16 = 342;
    const r15: u16 = 343;
};

/// A local variable or parameter, located relative to a register.
pub const Local = struct {
    name: []const u8,
    /// Register the offset is relative to (a CV_AMD64_* number).
    register: u16,
    offset: i32,
    type_index: u32,
    is_parameter: bool,
    /// The value sits in a register rather than in memory, so there is no
    /// address to read it from.
    in_register: bool = false,
    /// PC range (RVA) where this location is valid. Zig emits these, and they
    /// are what lets us hide a variable that isn't live yet. `null` = always.
    valid_from: ?u32 = null,
    valid_to: ?u32 = null,
    /// The inlined body this variable was declared in, or null for one declared
    /// in the physical function itself.
    ///
    /// An inlined function's locals live in the *caller's* frame, so without this
    /// they were indistinguishable from the caller's own — and `locals` on a real
    /// frame listed variables belonging to a function the user is not looking at.
    /// The value is the CodeView item id of the inlinee, which is what
    /// `InlineSite.inlinee_id` carries, so a frame and its variables can be
    /// matched up.
    inlinee_id: ?u32 = null,

    pub fn isLiveAt(self: Local, rva: u32) bool {
        if (self.valid_from) |from| {
            if (rva < from) return false;
            if (self.valid_to) |to| {
                if (rva >= to) return false;
            }
        }
        return true;
    }
};

/// Append one `Local` per stretch of `[start, start + length)` that the gap list
/// does **not** punch a hole in.
///
/// THE BUG THIS CLOSES: every `S_DEFRANGE_*` record may be followed by a list of
/// `LocalVariableAddrGap` entries — sub-ranges where the location is *not* valid,
/// because the compiler reused the slot or had not filled it yet. They were read
/// as zero-length padding and dropped, so a variable was reported as live inside
/// its own holes and rendered from storage the debug info says not to read. In
/// the test program `args` has exactly one such gap, and it covers the address of
/// `main.zig:123`.
///
/// Splitting rather than storing the gaps keeps `Local` a plain value and
/// `isLiveAt` a comparison: a range with one hole becomes two locals with the
/// same name, and at most one of them can contain any given pc.
fn appendLiveRanges(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Local),
    template: Local,
    start: u32,
    length: u16,
    gap_bytes: []const u8,
) !void {
    var cursor: u32 = 0; // offset within the range
    var g: usize = 0;
    while (g + 4 <= gap_bytes.len) : (g += 4) {
        const gap_at = std.mem.readInt(u16, gap_bytes[g..][0..2], .little);
        const gap_len = std.mem.readInt(u16, gap_bytes[g + 2 ..][0..2], .little);
        // A gap that starts before where we are, or past the end of the range,
        // is a malformed list. Stop rather than produce inverted ranges: a
        // `valid_to` below `valid_from` makes `isLiveAt` answer false forever,
        // which would hide a variable that is perfectly fine.
        if (gap_at < cursor or gap_at > length) break;
        if (gap_at > cursor) {
            var piece = template;
            piece.valid_from = start + cursor;
            piece.valid_to = start + gap_at;
            try out.append(gpa, piece);
        }
        cursor = @min(@as(u32, gap_at) + gap_len, length);
    }
    if (cursor < length) {
        var piece = template;
        piece.valid_from = start + cursor;
        piece.valid_to = start + length;
        try out.append(gpa, piece);
    }
}

/// S_FRAMEPROC tells us which register the frame-relative offsets are based
/// on. Encoded 2 bits per role; for x64: 1 = rsp, 2 = rbp, 3 = r13.
fn decodeBasePointer(encoded: u32) u16 {
    return switch (encoded) {
        1 => CvRegister.rsp,
        2 => CvRegister.rbp,
        else => CvRegister.rbp,
    };
}

pub const SourceLine = struct {
    file: []const u8,
    line: u32,
};

pub const Function = struct {
    name: []const u8,
    rva_start: u32,
    rva_end: u32,
    /// Where this function's symbol record lives, so its locals can be found
    /// later without re-scanning every module. CodeView only.
    module_index: u32,
    symbol_offset: u32,
    /// DWARF only: this function's run inside `Symbols.dwarf_locals`.
    ///
    /// Two explicit fields rather than reusing `module_index`/`symbol_offset` for a
    /// second meaning. Those two are read by the CodeView path, and a field that
    /// means "symbol offset" on one platform and "local count" on the other is a
    /// bug waiting for whoever next touches either.
    local_start: u32 = 0,
    local_count: u32 = 0,
};

/// A variable with static storage: a module-level `var` or `const` that made it
/// into the debug info. Not collected at all before Phase 5, so `print` could
/// only ever see locals of the current frame.
/// A stretch of code that came from a function the compiler inlined.
///
/// In an optimized build an inlined function has **no proc symbol at all**: there
/// is no `add` to break on and no `add` frame to report, because there is no `add`
/// in the binary. What CodeView leaves instead is an `S_INLINESITE` inside the
/// enclosing function, carrying a compressed annotation stream that says which
/// byte ranges of the caller came from which inlinee, and at which source lines.
///
/// One entry per range, not per site: a single inlined call is routinely split into
/// several disjoint ranges by the scheduler, and pretending it is one span from the
/// first byte to the last would claim the gaps in between belong to the inlinee.
pub const InlineSite = struct {
    /// The inlined function's name.
    name: []const u8,
    /// Absolute range within the image, already resolved from the parent's rva.
    rva_start: u32,
    rva_end: u32,
    /// The line in the inlinee's own file that this range came from.
    line: u32,
    /// Index into `files` of the **inlinee's own** file — not the caller's.
    ///
    /// This is what tells two functions with the same short name apart, and it is
    /// not a nicety: `break add` in the test program matched nine inlined copies
    /// of compiler-rt's `add` inside `fma`, because "add" is also the name of a
    /// soft-float helper. Breakpoints landing in unrelated code, on a name the
    /// user typed for their own function.
    file_index: u32,
    /// The function this was inlined *into*, which is the frame that really exists
    /// on the stack.
    parent_name: []const u8,
    parent_rva_start: u32,
    /// CodeView item id of the inlinee, as it appears in the `S_INLINESITE`
    /// record. Carried so the locals declared inside that record — which
    /// `localsOf` tags with the same id — can be attributed to this frame rather
    /// than to the function it was inlined into.
    inlinee_id: u32,
};

pub const Global = struct {
    name: []const u8,
    rva: u32,
    type_index: u32,
};

pub const LineRow = struct {
    rva: u32,
    line: u32,
    /// Index into `files`.
    file: u32,
    /// Exclusive upper bound of the code this row can possibly describe: the
    /// end of the PDB line fragment it came from (`reloc + code_size`). Without
    /// it the last row of the table owns every address above it, which is both
    /// a wrong line number and a hole in `Debugger.looksLikeCode`.
    end_rva: u32,
};

/// What went wrong while reading the .pdb, when the answer is "some of it".
/// A module that fails to parse still leaves the others usable, so `load`
/// succeeds — but silently, which made a half-read .pdb indistinguishable from
/// a complete one. Callers can report this once.
pub const Diagnostics = struct {
    modules: u32 = 0,
    /// Modules whose symbol records could not be copied.
    symbols_dropped: u32 = 0,
    /// Modules whose function records could not be walked.
    function_failures: u32 = 0,
    /// Modules whose line tables could not be read.
    line_failures: u32 = 0,
    /// DWARF: compile units whose DIE tree was abandoned mid-walk. Their functions
    /// have no locals *at all* rather than an empty set, and the difference is
    /// exactly what a user needs told: one means "the optimizer removed them", the
    /// other means "the debugger could not read them".
    die_failures: u32 = 0,
    /// DWARF: the DIE walk failed outright, so there are no locals and no types.
    die_error: ?anyerror = null,
    /// DWARF: inlined calls whose extent is a `DW_AT_ranges` list, which is not read —
    /// so those calls are missing from `inline_sites`. Reported because an optimized
    /// backtrace with fewer source-level links than the program has needs a reason, not
    /// a shrug.
    inline_sites_skipped: u32 = 0,

    pub fn anyFailed(self: Diagnostics) bool {
        return self.symbols_dropped > 0 or self.function_failures > 0 or
            self.line_failures > 0 or self.die_failures > 0 or self.die_error != null;
    }
};

allocator: std.mem.Allocator,
/// Owns every string the tables point into.
arena: std.heap.ArenaAllocator,
/// Where the linker expected the image to land; RVA = link_address - this.
preferred_base: u64,
/// Actual load address of the image in the live process.
actual_base: u64,
files: [][]const u8,
/// Sorted by rva, so an address lookup is a binary search.
lines: []LineRow,
/// Sorted by `rva_start`, so `functionForAddress` is a binary search too.
functions: []Function,
/// `max_end[i]` is the largest `rva_end` among `functions[0..i+1]`. CodeView
/// ranges can overlap (identical-code folding, inlined copies), so a binary
/// search must be able to walk back over earlier entries — this says when it
/// is safe to stop, keeping the walk-back proportional to the overlap rather
/// than to the table.
function_max_end: []u32,
/// Function indices keyed by exact name, for `addressForFunction`. Suffix
/// matching stays linear: it is interactive, not in the stepping loop.
function_by_name: std.StringHashMapUnmanaged(u32),
/// The same line rows, sorted by (file, line, rva). `addressForLine` binary
/// searches one file's slice for the first row at or after the wanted line.
by_file_line: []LineRow,
/// Offsets into `by_file_line`: file `i` owns `[file_slices[i]..file_slices[i+1]]`.
/// Length is `files.len + 1`.
file_slices: []u32,
/// Variables with static storage, in the order the .pdb lists them.
globals: []Global,
/// Ranges of code that came from inlined functions. Empty in a Debug build, where
/// nothing is inlined.
///
/// Searched linearly, unlike everything else here, and deliberately: the lookups
/// that run in a loop (`lineForAddress`, `functionForAddress` while stepping)
/// never touch this list. It is read when a backtrace is printed or a breakpoint
/// is placed by name — both interactive, once.
inline_sites: []InlineSite,
/// Global indices by exact name. Suffix matching stays linear, like functions:
/// it is interactive, not in any loop.
global_by_name: std.StringHashMapUnmanaged(u32),
/// Symbol record bytes per module, kept so locals can be read on demand.
module_symbols: [][]const u8,
/// DWARF only: locals already parsed, in one flat array, with each function's run
/// named by `Function.local_start`/`local_count`.
///
/// WHY DWARF IS EAGER WHERE CODEVIEW IS LAZY. A .pdb's locals are reachable from
/// the proc symbol by walking forward a few records, so `localsOf` re-reads them on
/// demand and nothing is stored. A DIE tree cannot be entered in the middle: finding
/// one function's variables means walking from the start of its compile unit, so
/// doing it per query would re-walk megabytes per `locals` command. Parsed once, at
/// load, and indexed.
///
/// Empty for a .pdb, which is what `localsOf` branches on.
dwarf_locals: []const Local,
/// Virtual address of each PE section, to resolve (section, offset) pairs.
section_starts: []u32,
/// CodeView type records. Null if the TPI stream couldn't be parsed; values
/// then render as raw bytes instead of typed output.
types: ?Types,
/// DWARF only: the `.eh_frame` section, copied, and the address it is linked at.
/// Carried here rather than fetched separately because this is the one place that
/// already reads the image file — and unwinding on ELF cannot be built from the
/// mapped image alone, since the section headers that give `.eh_frame` its size
/// are not mapped at run time.
eh_frame: ?[]const u8 = null,
eh_frame_vaddr: u64 = 0,
/// How much of the .pdb failed to parse. All-zero counters mean a clean read.
diagnostics: Diagnostics,

pub fn deinit(self: *Self) void {
    if (self.types) |*t| t.deinit(self.allocator);
    self.allocator.free(self.lines);
    self.allocator.free(self.functions);
    self.allocator.free(self.function_max_end);
    self.function_by_name.deinit(self.allocator);
    self.allocator.free(self.by_file_line);
    self.allocator.free(self.file_slices);
    self.allocator.free(self.files);
    self.allocator.free(self.globals);
    self.allocator.free(self.inline_sites);
    self.global_by_name.deinit(self.allocator);
    self.allocator.free(self.module_symbols);
    self.allocator.free(self.section_starts);
    self.arena.deinit();
}

pub const Indexes = struct {
    function_max_end: []u32,
    function_by_name: std.StringHashMapUnmanaged(u32),
    by_file_line: []LineRow,
    file_slices: []u32,
};

fn lineLessByRva(_: void, a: LineRow, b: LineRow) bool {
    return a.rva < b.rva;
}

fn lineLessByFileLine(_: void, a: LineRow, b: LineRow) bool {
    if (a.file != b.file) return a.file < b.file;
    if (a.line != b.line) return a.line < b.line;
    return a.rva < b.rva;
}

/// Globals indexed by exact name. Shared by both loaders — the CodeView one and
/// `Dwarf.load` — because "first definition wins" is a policy and not an
/// implementation detail: a name declared in several translation units must resolve
/// to the same one whichever format described it.
pub fn buildGlobalIndex(
    gpa: std.mem.Allocator,
    globals: []const Global,
) !std.StringHashMapUnmanaged(u32) {
    var by_name: std.StringHashMapUnmanaged(u32) = .empty;
    errdefer by_name.deinit(gpa);
    for (globals, 0..) |global, i| {
        // First definition wins, like functions: the same name can appear once
        // per translation unit that saw the declaration.
        _ = try by_name.getOrPutValue(gpa, global.name, @intCast(i));
    }
    return by_name;
}

/// Sorts `lines` by rva and `functions` by rva_start **in place**, then derives
/// the lookup indexes. Both `load` and `forTesting` go through here, so the two
/// tables are guaranteed to agree on ordering — the searches below assume it.
pub fn buildIndexes(
    gpa: std.mem.Allocator,
    lines: []LineRow,
    functions: []Function,
    file_count: usize,
) !Indexes {
    std.mem.sort(LineRow, lines, {}, lineLessByRva);
    std.mem.sort(Function, functions, {}, struct {
        fn lessThan(_: void, a: Function, b: Function) bool {
            return a.rva_start < b.rva_start;
        }
    }.lessThan);

    const max_end = try gpa.alloc(u32, functions.len);
    errdefer gpa.free(max_end);
    var running: u32 = 0;
    for (functions, max_end) |f, *slot| {
        running = @max(running, f.rva_end);
        slot.* = running;
    }

    var by_name: std.StringHashMapUnmanaged(u32) = .empty;
    errdefer by_name.deinit(gpa);
    try by_name.ensureTotalCapacity(gpa, @intCast(functions.len));
    for (functions, 0..) |f, i| {
        // Two modules can define the same static name; keep the first, which is
        // what the old linear scan returned.
        const slot = by_name.getOrPutAssumeCapacity(f.name);
        if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
    }

    // Rows pointing at a file we never interned are unusable for a reverse
    // lookup, so they never enter this index.
    var usable: usize = 0;
    for (lines) |row| {
        if (row.file < file_count) usable += 1;
    }
    const by_file_line = try gpa.alloc(LineRow, usable);
    errdefer gpa.free(by_file_line);
    var w: usize = 0;
    for (lines) |row| {
        if (row.file >= file_count) continue;
        by_file_line[w] = row;
        w += 1;
    }
    std.mem.sort(LineRow, by_file_line, {}, lineLessByFileLine);

    const file_slices = try gpa.alloc(u32, file_count + 1);
    errdefer gpa.free(file_slices);
    var cursor: usize = 0;
    for (file_slices, 0..) |*slot, file| {
        while (cursor < by_file_line.len and by_file_line[cursor].file < file) cursor += 1;
        slot.* = @intCast(cursor);
    }

    return .{
        .function_max_end = max_end,
        .function_by_name = by_name,
        .by_file_line = by_file_line,
        .file_slices = file_slices,
    };
}

/// Is this a PE image at all?
///
/// `MZ` at offset 0, a 32-bit offset to the PE header at 0x3c, and `PE\0\0`
/// there. Every bound is checked against the file's actual length: a truncated
/// download, an ELF, a shell script and a zero-byte file all have to come back
/// false rather than reading past the end of the buffer.
fn isPeImage(bytes: []const u8) bool {
    if (bytes.len < 0x40) return false;
    if (bytes[0] != 'M' or bytes[1] != 'Z') return false;
    const pe_offset = std.mem.readInt(u32, bytes[0x3c..0x40], .little);
    // The signature is four bytes, so the offset itself must leave room for them.
    if (pe_offset > bytes.len - 4) return false;
    return std.mem.eql(u8, bytes[pe_offset..][0..4], "PE\x00\x00");
}

/// Load symbols for `exe_path`, which is loaded at `actual_base` in the
/// debuggee. Returns error.NoDebugInfo when there's nothing usable, which
/// callers should treat as "keep working, just without symbols".
pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []const u8,
    actual_base: u64,
) !Self {
    // The image's bytes get their own arena, freed on every path out.
    //
    // They used to share the arena that the returned `Symbols` keeps, which is
    // harmless while the whole function is one code path — but the ELF branch
    // below returns early, and that leaked the entire executable, tens of
    // megabytes, on every launch. It showed up as a `DebugAllocator` report at
    // exit pointing at a `sendFile` inside std, which says nothing about the
    // early return that caused it.
    var file_arena = std.heap.ArenaAllocator.init(allocator);
    defer file_arena.deinit();
    const exe_bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        exe_path,
        file_arena.allocator(),
        .limited(512 * 1024 * 1024),
    ) catch return error.CannotReadExecutable;

    // Which format, decided by looking rather than by asking the host OS.
    //
    // The debugger runs on both, but that is not the reason the choice is made
    // here: a Windows minidump can be opened on Linux and a Linux core file on
    // Windows, so the format of the image is a property of the *image*, never of
    // the machine reading it.
    //
    // The DWARF branch takes over completely — see `Dwarf.load`, which fills these
    // same tables so every lookup below is shared.
    if (Dwarf.looksLikeElf(exe_bytes)) {
        // `exe_bytes` dies with this function, so `Dwarf.load` must copy every
        // string it keeps. It does.
        return Dwarf.load(allocator, exe_bytes, actual_base);
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    // Checked *before* std.coff sees the bytes, and this is not belt-and-braces.
    //
    // FOUND ON LINUX: `Coff.init` accepts an ELF file — it does not verify the
    // signature — and `getPdbPath` then walks a debug directory that is not
    // there and trips an `assert`. The whole debugger died on the first `continue`
    // against any Linux program, in std, with a stack that says nothing about the
    // real cause: this file was handed something that is not a PE.
    //
    // Refusing by name is the point. A debugger without symbols still runs a
    // program, sets breakpoints by address and reads memory; a debugger that
    // panics does none of it.
    if (!isPeImage(exe_bytes)) return error.NotAPeImage;
    var coff_obj = std.coff.Coff.init(exe_bytes, false) catch return error.NotAPeImage;
    const sections = coff_obj.getSectionHeadersAlloc(scratch) catch return error.NotAPeImage;

    // The PE records the .pdb path the linker wrote; it's usually relative to
    // the executable, so resolve it next to the exe rather than trusting cwd.
    const pdb_name = coff_obj.getPdbPath() catch null orelse return error.NoDebugInfo;
    const exe_dir = std.fs.path.dirname(exe_path) orelse ".";
    const pdb_path = if (std.fs.path.isAbsolute(pdb_name))
        pdb_name
    else
        try std.fs.path.join(scratch, &.{ exe_dir, std.fs.path.basename(pdb_name) });

    var pdb_file = std.Io.Dir.cwd().openFile(io, pdb_path, .{}) catch return error.NoDebugInfo;
    defer pdb_file.close(io);
    var pdb_buf: [4096]u8 = undefined;
    var pdb_reader = pdb_file.reader(io, &pdb_buf);

    var pdb = std.debug.Pdb.init(allocator, &pdb_reader) catch return error.NoDebugInfo;
    defer pdb.deinit();
    pdb.parseInfoStream() catch return error.NoDebugInfo;
    pdb.parseDbiStream() catch return error.NoDebugInfo;
    // The id stream, which is where an inline site's *name* lives: the site
    // record carries an id, and `LF_FUNC_ID` in this stream turns it into a
    // function name. Not fatal if absent — inline sites are then skipped, and a
    // build with no inlining has none anyway.
    pdb.parseIpiStream() catch {};

    // Guard against a stale .pdb left over from an older build: it would
    // silently report wrong lines, which is worse than reporting none.
    if (!std.mem.eql(u8, &coff_obj.guid, &pdb.guid) or coff_obj.age != pdb.age)
        return error.StaleDebugInfo;

    var lines: std.ArrayList(LineRow) = .empty;
    errdefer lines.deinit(allocator);
    var functions: std.ArrayList(Function) = .empty;
    errdefer functions.deinit(allocator);
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(allocator);
    // PDB file ids are per-module offsets into a checksum table; this maps
    // (module, file_id) pairs onto our flat `files` list.
    var file_ids: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer file_ids.deinit(scratch);

    var module_symbols: std.ArrayList([]const u8) = .empty;
    errdefer module_symbols.deinit(allocator);
    var globals: std.ArrayList(Global) = .empty;
    errdefer globals.deinit(allocator);
    var inline_sites: std.ArrayList(InlineSite) = .empty;
    errdefer inline_sites.deinit(allocator);

    // Per-module failures are survivable — the other modules still give useful
    // symbols — but they were swallowed silently, so a half-read .pdb looked
    // exactly like a complete one. Count them and report them instead.
    var diagnostics: Diagnostics = .{};

    var module_index: usize = 0;
    while (pdb.getModule(module_index) catch null) |module| : (module_index += 1) {
        diagnostics.modules += 1;
        // The Module owns `symbols`, and the Pdb is deinited when we return,
        // so copy the bytes into our arena.
        const copied = scratch.dupe(u8, module.symbols) catch blk: {
            diagnostics.symbols_dropped += 1;
            break :blk &.{};
        };
        try module_symbols.append(allocator, copied);
        collectFunctions(
            &pdb,
            module,
            @intCast(module_index),
            sections,
            allocator,
            scratch,
            &files,
            &file_ids,
            &functions,
            &globals,
            &inline_sites,
        ) catch {
            diagnostics.function_failures += 1;
        };
        collectLines(
            &pdb,
            module,
            module_index,
            sections,
            allocator,
            scratch,
            &files,
            &file_ids,
            &lines,
        ) catch {
            diagnostics.line_failures += 1;
        };
    }

    if (lines.items.len == 0 and functions.items.len == 0) return error.NoDebugInfo;

    const line_slice = try lines.toOwnedSlice(allocator);
    errdefer allocator.free(line_slice);
    const function_slice = try functions.toOwnedSlice(allocator);
    errdefer allocator.free(function_slice);
    const inline_slice = try inline_sites.toOwnedSlice(allocator);
    errdefer allocator.free(inline_slice);
    const file_slice = try files.toOwnedSlice(allocator);
    errdefer allocator.free(file_slice);

    var indexes = try buildIndexes(allocator, line_slice, function_slice, file_slice.len);
    errdefer {
        allocator.free(indexes.function_max_end);
        indexes.function_by_name.deinit(allocator);
        allocator.free(indexes.by_file_line);
        allocator.free(indexes.file_slices);
    }

    const global_slice = try globals.toOwnedSlice(allocator);
    errdefer allocator.free(global_slice);
    var global_by_name = try buildGlobalIndex(allocator, global_slice);
    errdefer global_by_name.deinit(allocator);

    const section_starts = try allocator.alloc(u32, sections.len);
    errdefer allocator.free(section_starts);
    for (sections, section_starts) |header, *start| start.* = header.virtual_address;

    // Type info is a bonus: without it we still resolve lines and functions,
    // we just can't name or format variable values.
    const types: ?Types = blk: {
        const stream = pdb.getStream(.tpi) orelse break :blk null;
        const bytes = stream.interface.allocRemaining(allocator, .limited(256 * 1024 * 1024)) catch
            break :blk null;
        break :blk Types.init(allocator, bytes) catch {
            allocator.free(bytes);
            break :blk null;
        };
    };

    return .{
        .allocator = allocator,
        .arena = arena,
        // Empty, which is what `localsOf` branches on: a .pdb's locals are read on
        // demand from the symbol records, not parsed up front.
        .dwarf_locals = &.{},
        .preferred_base = coff_obj.getImageBase(),
        .actual_base = actual_base,
        .files = file_slice,
        .lines = line_slice,
        .functions = function_slice,
        .function_max_end = indexes.function_max_end,
        .function_by_name = indexes.function_by_name,
        .by_file_line = indexes.by_file_line,
        .file_slices = indexes.file_slices,
        .globals = global_slice,
        .inline_sites = inline_slice,
        .global_by_name = global_by_name,
        .module_symbols = try module_symbols.toOwnedSlice(allocator),
        .section_starts = section_starts,
        .types = types,
        .diagnostics = diagnostics,
    };
}

/// One line-table row for `forTesting`. Named rather than anonymous so callers
/// outside this file can build the array.
pub const TestRow = struct { rva: u32, line: u32, file: u32 };

/// A symbol table built from literals instead of from a PE + .pdb pair, so the
/// address/line lookups can be tested without a compiled binary on disk.
///
/// Mirrors `load` in the two things the lookups depend on: `lines` ends up sorted
/// by rva, and everything is stored as RVAs. `types` is null and `module_symbols`
/// empty, so `localsOf` and value rendering are out of scope here.
pub fn forTesting(
    gpa: std.mem.Allocator,
    actual_base: u64,
    files: []const []const u8,
    rows: []const TestRow,
    functions: []const Function,
) !Self {
    const line_slice = try gpa.alloc(LineRow, rows.len);
    const function_slice = try gpa.dupe(Function, functions);
    const file_slice = try gpa.dupe([]const u8, files);

    for (rows, line_slice) |row, *out|
        out.* = .{ .rva = row.rva, .line = row.line, .file = row.file, .end_rva = 0 };
    // A real .pdb bounds a row by its line fragment; here the enclosing
    // function plays that role, which is the same thing for a hand-written
    // fixture. A row outside every function covers its own address and no more.
    for (line_slice) |*row| {
        row.end_rva = for (function_slice) |f| {
            if (row.rva >= f.rva_start and row.rva < f.rva_end) break f.rva_end;
        } else row.rva +| 1;
    }

    const indexes = try buildIndexes(gpa, line_slice, function_slice, file_slice.len);

    return .{
        .allocator = gpa,
        .arena = std.heap.ArenaAllocator.init(gpa),
        // The lookups these tables are built to exercise do not read locals.
        .dwarf_locals = &.{},
        .preferred_base = 0x1_4000_0000,
        .actual_base = actual_base,
        .files = file_slice,
        .lines = line_slice,
        .functions = function_slice,
        .function_max_end = indexes.function_max_end,
        .function_by_name = indexes.function_by_name,
        .by_file_line = indexes.by_file_line,
        .file_slices = indexes.file_slices,
        .globals = try gpa.alloc(Global, 0),
        .inline_sites = try gpa.alloc(InlineSite, 0),
        .global_by_name = .empty,
        .module_symbols = try gpa.alloc([]const u8, 0),
        .section_starts = try gpa.alloc(u32, 0),
        .types = null,
        .diagnostics = .{},
    };
}

/// Walk a module's symbol records, picking up every function (proc) symbol and
/// every variable with static storage.
fn collectFunctions(
    pdb: *std.debug.Pdb,
    module: *std.debug.Pdb.Module,
    module_index: u32,
    sections: []std.coff.SectionHeader,
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: *std.ArrayList([]const u8),
    file_ids: *std.AutoHashMapUnmanaged(u64, u32),
    out: *std.ArrayList(Function),
    globals: *std.ArrayList(Global),
    inline_sites: *std.ArrayList(InlineSite),
) !void {
    const symbols = module.symbols;
    var offset: usize = 0;
    while (offset + @sizeOf(pdb_types.RecordPrefix) <= symbols.len) {
        const prefix: *align(1) const pdb_types.RecordPrefix = @ptrCast(&symbols[offset]);
        if (prefix.record_len < 2) return;
        const record_start = offset;
        offset += @sizeOf(u16) + prefix.record_len;

        switch (prefix.record_kind) {
            .lproc32, .gproc32 => {
                const proc: *align(1) const pdb_types.ProcSym = @ptrCast(prefix);
                const rva = sectionRva(sections, proc.segment, proc.code_offset) orelse continue;
                // `name` is a flexible array member: NUL-terminated in place.
                const raw: [*:0]const u8 = @ptrCast(&proc.name[0]);
                const name = try scratch.dupe(u8, std.mem.span(raw));
                try out.append(gpa, .{
                    .name = name,
                    .rva_start = rva,
                    .rva_end = rva + proc.code_size,
                    .module_index = module_index,
                    .symbol_offset = @intCast(record_start),
                });
                // Anything this function inlined. Failures are per-function and
                // survivable: the proc itself is already recorded.
                collectInlineSites(
                    pdb,
                    module,
                    proc,
                    name,
                    rva,
                    module_index,
                    gpa,
                    scratch,
                    files,
                    file_ids,
                    inline_sites,
                ) catch {};
            },
            // DATASYM32, used for both `S_GDATA32` and `S_LDATA32`: u32 type
            // index, u32 section offset, u16 section, then the name in place.
            .gdata32, .ldata32 => {
                const body = record_start + @sizeOf(pdb_types.RecordPrefix);
                if (body + 10 >= symbols.len) continue;
                const type_index = std.mem.readInt(u32, symbols[body..][0..4], .little);
                const section_offset = std.mem.readInt(u32, symbols[body + 4 ..][0..4], .little);
                const segment = std.mem.readInt(u16, symbols[body + 8 ..][0..2], .little);
                const rva = sectionRva(sections, segment, section_offset) orelse continue;
                const raw: [*:0]const u8 = @ptrCast(&symbols[body + 10]);
                try globals.append(gpa, .{
                    .name = try scratch.dupe(u8, std.mem.span(raw)),
                    .rva = rva,
                    .type_index = type_index,
                });
            },
            else => {},
        }
    }
}

/// Every range of `proc` that came from an inlined function.
///
/// The annotation stream is a compressed list of deltas, and `std.debug.Pdb`
/// already decodes it into ranges — including the awkward part, where a range's
/// length is implied by where the *next* one starts. What is added here is turning
/// those into absolute rvas, resolving the inlinee's name through the id stream,
/// and keeping one entry per range.
///
/// One entry per range matters. A single inlined call is routinely split into
/// several disjoint stretches of the caller, and collapsing them into one span
/// from the first byte to the last would claim the code in the gaps — which
/// belongs to the caller — came from the inlinee.
fn collectInlineSites(
    pdb: *std.debug.Pdb,
    module: *std.debug.Pdb.Module,
    proc: *align(1) const pdb_types.ProcSym,
    proc_name: []const u8,
    proc_rva: u32,
    module_index: u32,
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: *std.ArrayList([]const u8),
    file_ids: *std.AutoHashMapUnmanaged(u64, u32),
    out: *std.ArrayList(InlineSite),
) !void {
    var sites = pdb.getInlinees(module, proc);
    while (sites.next(module)) |site| {
        // The name comes from the id stream. Without it there is nothing to call
        // this range, and an unnamed inline frame is worse than none: it would
        // appear in a backtrace as a mystery between two real frames.
        const raw_name = pdb.findInlineeName(site.inlinee) orelse continue;
        const name = try scratch.dupe(u8, raw_name);

        // The inlinee's own starting line and file, which the ranges are relative
        // to. Both come from the "inlinee lines" subsection rather than from the
        // line table, which describes the *caller*.
        const source_lines = pdb.getInlineeSourceLines(module, site.inlinee);
        if (source_lines.len == 0) continue;
        const base_line: u32 = source_lines[0].info.source_line_num;
        const file_index = internFile(
            pdb,
            module,
            module_index,
            source_lines[0].info.file_id,
            gpa,
            scratch,
            files,
            file_ids,
        ) catch continue;

        var ranges: std.debug.Pdb.BinaryAnnotation.RangeIterator =
            .init(pdb.getBinaryAnnotations(module, site));
        while (ranges.next() catch null) |range| {
            if (range.code_length == 0) continue;
            try out.append(gpa, .{
                .name = name,
                .rva_start = proc_rva + range.code_offset,
                .rva_end = proc_rva + range.code_offset + range.code_length,
                // The offset is signed and relative: a range can come from a line
                // *above* the inlinee's first, which happens with macros and with
                // code the optimizer moved.
                .line = applyLineOffset(base_line, range.line_offset),
                .file_index = file_index,
                .parent_name = proc_name,
                .parent_rva_start = proc_rva,
                .inlinee_id = site.inlinee,
            });
        }
    }
}

/// `base + offset`, where `offset` is signed and neither may go negative or wrap.
/// A line number is 1-based, so 0 means "unknown" rather than "the line before the
/// first one".
fn applyLineOffset(base: u32, offset: i32) u32 {
    if (offset >= 0) return base +| @as(u32, @intCast(offset));
    const back: u32 = @intCast(-@as(i64, offset));
    return if (back >= base) 0 else base - back;
}

/// The innermost inlined function covering `address`, or null.
///
/// Innermost, because inlining nests: `a` inlines `b` which inlines `c`, and at an
/// address inside `c` all three ranges contain it. The one the user is looking at
/// is the smallest.
pub fn inlineSiteForAddress(self: *const Self, address: u64) ?InlineSite {
    if (address < self.actual_base) return null;
    const rva_wide = address - self.actual_base;
    if (rva_wide > std.math.maxInt(u32)) return null;
    const rva: u32 = @intCast(rva_wide);

    var best: ?InlineSite = null;
    for (self.inline_sites) |site| {
        if (rva < site.rva_start or rva >= site.rva_end) continue;
        if (best) |current| {
            const shorter = site.rva_end - site.rva_start < current.rva_end - current.rva_start;
            if (shorter) best = site;
        } else {
            best = site;
        }
    }
    return best;
}

/// Every inlined range, outermost first, covering `address`.
///
/// This is what a backtrace needs: at an address where `a` inlined `b` inlined
/// `c`, the stack has one real frame and three source-level ones, and showing only
/// the innermost would hide the call chain the user is trying to follow.
pub fn inlineChainForAddress(
    self: *const Self,
    address: u64,
    out: *std.ArrayList(InlineSite),
    gpa: std.mem.Allocator,
) !void {
    if (address < self.actual_base) return;
    const rva_wide = address - self.actual_base;
    if (rva_wide > std.math.maxInt(u32)) return;
    const rva: u32 = @intCast(rva_wide);

    for (self.inline_sites) |site| {
        if (rva >= site.rva_start and rva < site.rva_end) try out.append(gpa, site);
    }
    // Widest range first: that is the outermost inlinee, the one called from the
    // real function.
    std.mem.sort(InlineSite, out.items, {}, struct {
        fn lessThan(_: void, a: InlineSite, b: InlineSite) bool {
            return (a.rva_end - a.rva_start) > (b.rva_end - b.rva_start);
        }
    }.lessThan);
}

/// Where an inlined function's code begins, for a breakpoint on its name.
///
/// The first range in address order, which is the entry to the inlined body. There
/// can be many — one per call site the compiler inlined — and this returns the
/// first: a breakpoint on `add` in an optimized build stops at *an* inlined copy
/// of `add`, which is the honest best answer when there is no single `add` to
/// break on.
pub fn inlineSiteByName(self: *const Self, name: []const u8) ?InlineSite {
    var best: ?InlineSite = null;
    for (self.inline_sites) |site| {
        if (!std.mem.eql(u8, site.name, name) and !matchesQualified(site.name, name)) continue;
        if (best == null or site.rva_start < best.?.rva_start) best = site;
    }
    return best;
}

/// A static variable by name. Exact match first, then a suffix match on a `.`
/// boundary, because Zig qualifies module-level names ("testee.main.counter")
/// and nobody types the whole thing.
pub fn globalByName(self: *const Self, name: []const u8) ?Global {
    if (self.global_by_name.get(name)) |index| return self.globals[index];
    for (self.globals) |global| {
        if (matchesQualified(global.name, name)) return global;
    }
    return null;
}

/// Does `qualified` end with `name` on a `.` boundary?
///
/// The boundary is the whole point: a plain `endsWith` would match `count`
/// against `total_count` and report a different variable's value under the name
/// the user asked for — a wrong answer that looks entirely correct.
fn matchesQualified(qualified: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > qualified.len) return false;
    if (!std.mem.endsWith(u8, qualified, name)) return false;
    const before = qualified.len - name.len;
    return before == 0 or qualified[before - 1] == '.';
}

/// Absolute address of a static variable in the running process.
pub fn globalAddress(self: *const Self, global: Global) u64 {
    return self.actual_base + global.rva;
}

/// Locals and parameters of `func`, in declaration order.
///
/// A proc symbol is followed by its child records until a matching S_END.
/// Zig (via LLVM) emits **S_LOCAL** — name and type — immediately followed by
/// one or more **S_DEFRANGE_FRAMEPOINTER_REL** records giving the storage
/// offset and the PC range over which it applies. Other producers use
/// S_REGREL32, which packs both into one record, so we handle that too.
pub fn localsOf(self: *const Self, func: Function, gpa: std.mem.Allocator) ![]Local {
    // DWARF: already parsed at load time, so this is a lookup. Duplicated rather
    // than borrowed because every caller of this function frees what it gets — and
    // a returned slice that must *not* be freed, from a function whose other branch
    // returns one that must, is the kind of asymmetry that eventually frees the
    // arena's memory.
    if (self.dwarf_locals.len > 0) {
        const start = func.local_start;
        const end = start +| func.local_count;
        if (start >= self.dwarf_locals.len or end > self.dwarf_locals.len) return &.{};
        return gpa.dupe(Local, self.dwarf_locals[start..end]);
    }
    if (func.module_index >= self.module_symbols.len) return &.{};
    const symbols = self.module_symbols[func.module_index];

    var out: std.ArrayList(Local) = .empty;
    errdefer out.deinit(gpa);

    // Defaults until S_FRAMEPROC says otherwise.
    var frame_register: u16 = CvRegister.rbp;
    var param_register: u16 = CvRegister.rbp;
    // The S_LOCAL awaiting its location records.
    var pending: ?struct { name: []const u8, type_index: u32, is_param: bool } = null;

    // Which inlined body we are inside of, innermost last. `S_INLINESITE` nests —
    // an inlinee that itself inlined something — so this is a stack and not a
    // single value; the locals that follow belong to the innermost entry.
    var inline_scopes: std.ArrayList(u32) = .empty;
    defer inline_scopes.deinit(gpa);
    const currentInlinee = struct {
        fn get(stack: []const u32) ?u32 {
            return if (stack.len == 0) null else stack[stack.len - 1];
        }
    }.get;

    var offset: usize = func.symbol_offset;
    var depth: u32 = 0;
    var first = true;
    while (offset + @sizeOf(pdb_types.RecordPrefix) <= symbols.len) {
        const prefix: *align(1) const pdb_types.RecordPrefix = @ptrCast(&symbols[offset]);
        if (prefix.record_len < 2) break;
        const body = offset + @sizeOf(pdb_types.RecordPrefix);
        const record_end = @min(offset + 2 + prefix.record_len, symbols.len);
        offset += @sizeOf(u16) + prefix.record_len;

        switch (prefix.record_kind) {
            .lproc32, .gproc32 => {
                if (first) first = false else break; // reached the next function
            },
            .block32 => depth += 1,
            .end => {
                if (depth == 0) break; // end of our function
                depth -= 1;
            },

            // S_INLINESITE: u32 parent, u32 end, u32 inlinee, then the annotation
            // stream. Everything up to the matching S_INLINESITE_END was written
            // by the inlinee, including its locals.
            .inlinesite => {
                if (body + 12 > record_end) continue;
                const inlinee = std.mem.readInt(u32, symbols[body + 8 ..][0..4], .little);
                try inline_scopes.append(gpa, inlinee);
            },
            .inlinesite_end => {
                if (inline_scopes.items.len > 0) _ = inline_scopes.pop();
            },

            .frameproc => {
                // Flags live at the end: 5 u32 + u16 before them.
                const flags_at = body + 4 * 5 + 2;
                if (flags_at + 4 <= record_end) {
                    const flags = std.mem.readInt(u32, symbols[flags_at..][0..4], .little);
                    frame_register = decodeBasePointer((flags >> 14) & 0x3);
                    param_register = decodeBasePointer((flags >> 16) & 0x3);
                }
            },

            .local => {
                // S_LOCAL: u32 type index, u16 flags, then the name.
                if (body + 6 > record_end) continue;
                const type_index = std.mem.readInt(u32, symbols[body..][0..4], .little);
                const flags = std.mem.readInt(u16, symbols[body + 4 ..][0..2], .little);
                const raw: [*:0]const u8 = @ptrCast(&symbols[body + 6]);
                pending = .{
                    .name = std.mem.span(raw),
                    .type_index = type_index,
                    .is_param = (flags & 0x1) != 0, // is_parameter
                };
            },

            .defrange_framepointer_rel => {
                // i32 offset, then LocalVariableAddrRange { u32 start, u16 section, u16 len }.
                const local = pending orelse continue;
                if (body + 12 > record_end) continue;
                const frame_offset = std.mem.readInt(i32, symbols[body..][0..4], .little);
                const range_start = std.mem.readInt(u32, symbols[body + 4 ..][0..4], .little);
                const range_section = std.mem.readInt(u16, symbols[body + 8 ..][0..2], .little);
                const range_len = std.mem.readInt(u16, symbols[body + 10 ..][0..2], .little);

                const start_rva = sectionRvaSlice(self.section_starts, range_section, range_start);
                const template: Local = .{
                    .name = local.name,
                    .register = if (local.is_param) param_register else frame_register,
                    .offset = frame_offset,
                    .type_index = local.type_index,
                    .is_parameter = local.is_param,
                    .valid_from = start_rva,
                    .valid_to = if (start_rva) |s| s + range_len else null,
                    .inlinee_id = currentInlinee(inline_scopes.items),
                };
                if (start_rva) |s| {
                    try appendLiveRanges(gpa, &out, template, s, range_len, symbols[@min(body + 12, record_end)..record_end]);
                } else try out.append(gpa, template);
            },

            .defrange_register_rel => {
                // S_DEFRANGE_REGISTER_REL: u16 base register, u16 flags,
                // i32 offset, then the address range. Zig uses this for
                // aggregates it passes by reference (structs, arrays), which
                // is why they were missing before.
                const local = pending orelse continue;
                if (body + 16 > record_end) continue;
                const base_register = std.mem.readInt(u16, symbols[body..][0..2], .little);
                const rel_offset = std.mem.readInt(i32, symbols[body + 4 ..][0..4], .little);
                const range_start = std.mem.readInt(u32, symbols[body + 8 ..][0..4], .little);
                const range_section = std.mem.readInt(u16, symbols[body + 12 ..][0..2], .little);
                const range_len = std.mem.readInt(u16, symbols[body + 14 ..][0..2], .little);

                const start_rva = sectionRvaSlice(self.section_starts, range_section, range_start);
                const template: Local = .{
                    .name = local.name,
                    .register = base_register,
                    .offset = rel_offset,
                    .type_index = local.type_index,
                    .is_parameter = local.is_param,
                    .valid_from = start_rva,
                    .valid_to = if (start_rva) |s| s + range_len else null,
                    .inlinee_id = currentInlinee(inline_scopes.items),
                };
                if (start_rva) |s| {
                    try appendLiveRanges(gpa, &out, template, s, range_len, symbols[@min(body + 16, record_end)..record_end]);
                } else try out.append(gpa, template);
            },

            .defrange_register => {
                // The value lives in a register, not in memory, so there is no
                // address to read. Record it so the UI can say that instead of
                // silently dropping the variable.
                const local = pending orelse continue;
                if (body + 12 > record_end) continue;
                const reg = std.mem.readInt(u16, symbols[body..][0..2], .little);
                const range_start = std.mem.readInt(u32, symbols[body + 4 ..][0..4], .little);
                const range_section = std.mem.readInt(u16, symbols[body + 8 ..][0..2], .little);
                const range_len = std.mem.readInt(u16, symbols[body + 10 ..][0..2], .little);
                const start_rva = sectionRvaSlice(self.section_starts, range_section, range_start);
                const template: Local = .{
                    .name = local.name,
                    .register = reg,
                    .offset = 0,
                    .type_index = local.type_index,
                    .is_parameter = local.is_param,
                    .in_register = true,
                    .valid_from = start_rva,
                    .valid_to = if (start_rva) |s| s + range_len else null,
                    .inlinee_id = currentInlinee(inline_scopes.items),
                };
                if (start_rva) |s| {
                    try appendLiveRanges(gpa, &out, template, s, range_len, symbols[@min(body + 12, record_end)..record_end]);
                } else try out.append(gpa, template);
            },

            .defrange_framepointer_rel_full_scope => {
                const local = pending orelse continue;
                if (body + 4 > record_end) continue;
                try out.append(gpa, .{
                    .name = local.name,
                    .register = if (local.is_param) param_register else frame_register,
                    .offset = std.mem.readInt(i32, symbols[body..][0..4], .little),
                    .type_index = local.type_index,
                    .is_parameter = local.is_param,
                    .inlinee_id = currentInlinee(inline_scopes.items),
                });
            },

            .regrel32 => {
                // S_REGREL32: u32 offset, u32 type index, u16 register, then name.
                if (body + 10 > record_end) continue;
                const raw: [*:0]const u8 = @ptrCast(&symbols[body + 10]);
                try out.append(gpa, .{
                    .name = std.mem.span(raw),
                    .register = std.mem.readInt(u16, symbols[body + 8 ..][0..2], .little),
                    .offset = std.mem.readInt(i32, symbols[body..][0..4], .little),
                    .type_index = std.mem.readInt(u32, symbols[body + 4 ..][0..4], .little),
                    .is_parameter = false,
                    .inlinee_id = currentInlinee(inline_scopes.items),
                });
            },

            else => {},
        }
    }
    return out.toOwnedSlice(gpa);
}

/// A DWARF register number as a CodeView one.
///
/// The two numberings agree on nothing: DWARF counts rax, rdx, rcx, rbx and
/// CodeView counts rax, rbx, rcx, rdx from 328. Two swapped here places a local
/// against the wrong register, which yields a stack address that is readable and
/// belongs to something else.
///
/// Only the sixteen integer registers. 16 is the return address column and 17+ are
/// SSE — a variable located in one of those cannot be expressed as a CodeView
/// (register, offset) pair at all, so the caller drops it rather than picking a
/// register that happens to be in range.
pub fn cvRegisterForDwarf(number: u8) ?u16 {
    return switch (number) {
        0 => CvRegister.rax,
        1 => CvRegister.rdx,
        2 => CvRegister.rcx,
        3 => CvRegister.rbx,
        4 => CvRegister.rsi,
        5 => CvRegister.rdi,
        6 => CvRegister.rbp,
        7 => CvRegister.rsp,
        8 => CvRegister.r8,
        9 => CvRegister.r9,
        10 => CvRegister.r10,
        11 => CvRegister.r11,
        12 => CvRegister.r12,
        13 => CvRegister.r13,
        14 => CvRegister.r14,
        15 => CvRegister.r15,
        else => null,
    };
}

test "cvRegisterForDwarf: the two numberings disagree, and this is where" {
    // The pair that is easy to get backwards, and the only reason this is a table.
    try testing.expectEqual(@as(?u16, CvRegister.rdx), cvRegisterForDwarf(1));
    try testing.expectEqual(@as(?u16, CvRegister.rcx), cvRegisterForDwarf(2));
    // rbp and rsp, which every frame-relative local depends on.
    try testing.expectEqual(@as(?u16, CvRegister.rbp), cvRegisterForDwarf(6));
    try testing.expectEqual(@as(?u16, CvRegister.rsp), cvRegisterForDwarf(7));
    try testing.expectEqual(@as(?u16, CvRegister.rax), cvRegisterForDwarf(0));
    try testing.expectEqual(@as(?u16, CvRegister.r15), cvRegisterForDwarf(15));
    // 16 is the return address column, not a register. 17+ are SSE. Mapping either
    // onto a gpr would locate a variable against a register it is not in.
    try testing.expect(cvRegisterForDwarf(16) == null);
    try testing.expect(cvRegisterForDwarf(17) == null);
    try testing.expect(cvRegisterForDwarf(255) == null);
}

/// The whole 64-bit register a CV number names, or null for one we do not model.
///
/// Only the 64-bit numbers. **Their order is not the 32-bit one**: CodeView counts
/// `EAX, ECX, EDX, EBX` but `RAX, RBX, RCX, RDX`. Two of those swapped reads one
/// register and calls it another — a value that is real, plausible and not the
/// variable's.
fn wholeRegister(number: u16, registers: anytype) ?u64 {
    return switch (number) {
        CvRegister.rax => registers.rax,
        CvRegister.rbx => registers.rbx,
        CvRegister.rcx => registers.rcx,
        CvRegister.rdx => registers.rdx,
        CvRegister.rsi => registers.rsi,
        CvRegister.rdi => registers.rdi,
        CvRegister.rbp => registers.rbp,
        CvRegister.rsp => registers.rsp,
        CvRegister.r8 => registers.r8,
        CvRegister.r9 => registers.r9,
        CvRegister.r10 => registers.r10,
        CvRegister.r11 => registers.r11,
        CvRegister.r12 => registers.r12,
        CvRegister.r13 => registers.r13,
        CvRegister.r14 => registers.r14,
        CvRegister.r15 => registers.r15,
        else => null,
    };
}

/// A CV register number resolved to "which 64-bit register, and which part of it".
const RegisterPart = struct {
    /// CV number of the enclosing 64-bit register.
    whole: u16,
    /// How many bytes of it the name refers to: 1, 2, 4 or 8.
    width: u8,
    /// Bits to shift the whole register right by. Non-zero only for `AH`/`BH`/
    /// `CH`/`DH`, the four names that mean the *second* byte.
    shift: u6 = 0,
};

/// Split a CV register number into the 64-bit register and the slice of it named.
///
/// WHY THE SUB-REGISTERS MATTER: a `u8` or an `i32` living in a register is not
/// recorded as `RAX`. The compiler names the part it actually used — `AL`, `EAX` —
/// and those are entirely different CV numbers. Handling only the 64-bit ones
/// would answer `null` for most register-held variables, which is how they came to
/// be reported as unreadable in the first place.
///
/// The high-byte names are the ones worth staring at. `AH` is bits 8..15 of RAX,
/// not bits 0..7 — reading it without the shift gives `AL`'s value, which for a
/// small number is *also plausible*, and there is nothing in the output to say
/// which byte you are looking at.
fn registerPart(number: u16) ?RegisterPart {
    return switch (number) {
        // 8-bit, low: AL, CL, DL, BL.
        1 => .{ .whole = CvRegister.rax, .width = 1 },
        2 => .{ .whole = CvRegister.rcx, .width = 1 },
        3 => .{ .whole = CvRegister.rdx, .width = 1 },
        4 => .{ .whole = CvRegister.rbx, .width = 1 },
        // 8-bit, high: AH, CH, DH, BH — the second byte, hence the shift.
        5 => .{ .whole = CvRegister.rax, .width = 1, .shift = 8 },
        6 => .{ .whole = CvRegister.rcx, .width = 1, .shift = 8 },
        7 => .{ .whole = CvRegister.rdx, .width = 1, .shift = 8 },
        8 => .{ .whole = CvRegister.rbx, .width = 1, .shift = 8 },
        // 16-bit: AX, CX, DX, BX, SP, BP, SI, DI.
        9 => .{ .whole = CvRegister.rax, .width = 2 },
        10 => .{ .whole = CvRegister.rcx, .width = 2 },
        11 => .{ .whole = CvRegister.rdx, .width = 2 },
        12 => .{ .whole = CvRegister.rbx, .width = 2 },
        13 => .{ .whole = CvRegister.rsp, .width = 2 },
        14 => .{ .whole = CvRegister.rbp, .width = 2 },
        15 => .{ .whole = CvRegister.rsi, .width = 2 },
        16 => .{ .whole = CvRegister.rdi, .width = 2 },
        // 32-bit: EAX, ECX, EDX, EBX, ESP, EBP, ESI, EDI. This is the common one:
        // an `i32`/`u32` local is named here, not in the 64-bit block.
        17 => .{ .whole = CvRegister.rax, .width = 4 },
        18 => .{ .whole = CvRegister.rcx, .width = 4 },
        19 => .{ .whole = CvRegister.rdx, .width = 4 },
        20 => .{ .whole = CvRegister.rbx, .width = 4 },
        21 => .{ .whole = CvRegister.rsp, .width = 4 },
        22 => .{ .whole = CvRegister.rbp, .width = 4 },
        23 => .{ .whole = CvRegister.rsi, .width = 4 },
        24 => .{ .whole = CvRegister.rdi, .width = 4 },
        // R8..R15 and their B/W/D forms, which are contiguous blocks of eight.
        328...343 => .{ .whole = number, .width = 8 },
        344...351 => .{ .whole = CvRegister.r8 + (number - 344), .width = 1 },
        352...359 => .{ .whole = CvRegister.r8 + (number - 352), .width = 2 },
        360...367 => .{ .whole = CvRegister.r8 + (number - 360), .width = 4 },
        else => null,
    };
}

/// The bytes of a variable that lives in a register, little-endian, or null when
/// the register is one we cannot name.
///
/// This is the other half of `localAddress`: that one answers "where is it", and
/// for a register-resident variable the honest answer is "nowhere" — but the
/// *value* is right there in the frame's register set, which the unwinder already
/// recovered per frame. Reporting `<held in a register>` while holding the value
/// was leaving the most common case in an optimized build unanswered.
///
/// Returned as bytes rather than a `u64` so the caller can hand them to the same
/// renderer that formats everything else, at the width the type says.
pub fn registerBytes(local: Local, registers: anytype) ?[8]u8 {
    const part = registerPart(local.register) orelse return null;
    const whole = wholeRegister(part.whole, registers) orelse return null;
    const shifted = whole >> part.shift;
    // Masked to the named width. Without this an `i32` in EAX would render the
    // upper half of RAX as part of its value — leftovers from whatever used the
    // register last, which look exactly like a number the program computed.
    const masked = if (part.width >= 8)
        shifted
    else
        shifted & ((@as(u64, 1) << @intCast(@as(u16, part.width) * 8)) - 1);

    var out: [8]u8 = @splat(0);
    std.mem.writeInt(u64, &out, masked, .little);
    return out;
}

/// How many bytes of `registerBytes` are the variable's, for a register-held local.
pub fn registerWidth(local: Local) ?u8 {
    const part = registerPart(local.register) orelse return null;
    return part.width;
}

/// Which XMM register a CV number names, and which slice of it.
///
/// Same shape as `RegisterPart`, separate table: an XMM value does not fit the
/// u64 pipeline (`wholeRegister`/`registerBytes`), and folding it in would have
/// every integer caller handling a width no integer has.
///
/// The layout of the number space is the part worth writing down: XMM0..7 and
/// XMM8..15 are **not adjacent**. The first eight run at 154, their dword parts
/// (`XMM0_0`..`XMM7_3`) at 162, low/high qwords at 194/202 — and then the upper
/// eight repeat the whole pattern starting at 252. A single formula across both
/// halves lands in unrelated registers (211 is MXCSR).
const XmmPart = struct {
    /// 0..15, into `Registers.xmm`.
    index: u4,
    /// Byte offset of the named slice within the register.
    offset: u8,
    /// Bytes the name refers to: 4 (`XMMn_k`), 8 (`XMMnL`/`XMMnH`) or 16.
    width: u8,
};

fn xmmPart(number: u16) ?XmmPart {
    return switch (number) {
        // Whole registers. This is what LLVM emits for an f64 local (measured:
        // `ratio` in the release testee is reg 160, XMM6 whole, not XMM6L).
        154...161 => .{ .index = @intCast(number - 154), .offset = 0, .width = 16 },
        252...259 => .{ .index = @intCast(number - 252 + 8), .offset = 0, .width = 16 },
        // Dword parts, four per register: XMM0_0..XMM7_3.
        162...193 => .{ .index = @intCast((number - 162) / 4), .offset = @intCast(((number - 162) % 4) * 4), .width = 4 },
        260...291 => .{ .index = @intCast((number - 260) / 4 + 8), .offset = @intCast(((number - 260) % 4) * 4), .width = 4 },
        // Low qwords: XMM0L..XMM7L, XMM8L..XMM15L.
        194...201 => .{ .index = @intCast(number - 194), .offset = 0, .width = 8 },
        292...299 => .{ .index = @intCast(number - 292 + 8), .offset = 0, .width = 8 },
        // High qwords: XMM0H..XMM7H, XMM8H..XMM15H.
        202...209 => .{ .index = @intCast(number - 202), .offset = 8, .width = 8 },
        300...307 => .{ .index = @intCast(number - 300 + 8), .offset = 8, .width = 8 },
        else => null,
    };
}

/// The bytes of a variable living in (part of) an XMM register, little-endian,
/// left-aligned into 16 bytes. Null when the number is not an XMM one — or when
/// `registers.xmm` is null, which is a frame whose XMM state nobody can vouch
/// for, and serving the live thread's values there would be answering about the
/// wrong frame.
pub fn xmmBytes(local: Local, registers: anytype) ?[16]u8 {
    const part = xmmPart(local.register) orelse return null;
    const bank = registers.xmm orelse return null;
    var whole: [16]u8 = undefined;
    std.mem.writeInt(u128, &whole, bank[part.index], .little);
    var out: [16]u8 = @splat(0);
    @memcpy(out[0..part.width], whole[part.offset..][0..part.width]);
    return out;
}

/// How many bytes of `xmmBytes` are the variable's.
pub fn xmmWidth(local: Local) ?u8 {
    const part = xmmPart(local.register) orelse return null;
    return part.width;
}

/// Absolute address of a local, given the frame's register values.
pub fn localAddress(local: Local, registers: anytype) ?u64 {
    const base = wholeRegister(local.register, registers) orelse return null;
    const signed: i64 = @as(i64, @intCast(base)) + local.offset;
    return if (signed < 0) null else @intCast(signed);
}

/// Walk a module's DEBUG_S_LINES subsections and flatten them into rows.
/// This is what makes the *reverse* lookup (file:line -> address) possible;
/// the stdlib only ever needs the forward direction.
fn collectLines(
    pdb: *std.debug.Pdb,
    module: *std.debug.Pdb.Module,
    module_index: usize,
    sections: []std.coff.SectionHeader,
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: *std.ArrayList([]const u8),
    file_ids: *std.AutoHashMapUnmanaged(u64, u32),
    out: *std.ArrayList(LineRow),
) !void {
    const info = module.subsect_info;
    var offset: usize = 0;
    while (offset + @sizeOf(pdb_types.DebugSubsectionHeader) <= info.len) {
        const header: *align(1) const pdb_types.DebugSubsectionHeader = @ptrCast(&info[offset]);
        const body = offset + @sizeOf(pdb_types.DebugSubsectionHeader);
        const body_end = @min(body + header.length, info.len);
        offset = body + header.length;

        if (header.kind != .lines) continue;
        if (body + @sizeOf(pdb_types.LineFragmentHeader) > body_end) continue;

        const frag: *align(1) const pdb_types.LineFragmentHeader = @ptrCast(&info[body]);
        const frag_rva = sectionRva(sections, frag.reloc_segment, frag.reloc_offset) orelse continue;
        // The fragment's code size is the only end address a PDB gives us. A
        // corrupt one can overflow; treat that as "no bound beyond this row".
        const frag_end = addRva(frag_rva, frag.code_size) orelse std.math.maxInt(u32);

        var cursor = body + @sizeOf(pdb_types.LineFragmentHeader);
        while (cursor + @sizeOf(pdb_types.LineBlockFragmentHeader) <= body_end) {
            const block: *align(1) const pdb_types.LineBlockFragmentHeader = @ptrCast(&info[cursor]);
            cursor += @sizeOf(pdb_types.LineBlockFragmentHeader);

            const file_index = try internFile(pdb, module, module_index, block.name_index, gpa, scratch, files, file_ids);

            var i: u32 = 0;
            while (i < block.num_lines and cursor + @sizeOf(pdb_types.LineNumberEntry) <= body_end) : (i += 1) {
                const entry: *align(1) const pdb_types.LineNumberEntry = @ptrCast(&info[cursor]);
                cursor += @sizeOf(pdb_types.LineNumberEntry);
                const row_rva = addRva(frag_rva, entry.offset) orelse continue;
                try out.append(gpa, .{
                    .rva = row_rva,
                    .line = entry.flags.start,
                    .file = file_index,
                    .end_rva = @max(frag_end, row_rva +| 1),
                });
            }
            // Column records, when present, follow the line records.
            if (frag.flags.have_columns)
                cursor += @sizeOf(pdb_types.ColumnNumberEntry) * block.num_lines;
        }
    }
}

fn internFile(
    pdb: *std.debug.Pdb,
    module: *std.debug.Pdb.Module,
    module_index: usize,
    name_index: u32,
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    files: *std.ArrayList([]const u8),
    file_ids: *std.AutoHashMapUnmanaged(u64, u32),
) !u32 {
    const key = (@as(u64, module_index) << 32) | name_index;
    if (file_ids.get(key)) |existing| return existing;

    const name = pdb.getFileName(scratch, module, name_index) catch "<unknown>";
    const index: u32 = @intCast(files.items.len);
    try files.append(gpa, name);
    try file_ids.put(scratch, key, index);
    return index;
}

/// PDB stores code positions as (1-based section index, offset in section).
///
/// A corrupt or hostile .pdb can carry an offset that overflows the RVA when
/// added to the section base. That must reject the record, not panic: one bad
/// symbol should cost us that symbol, not the whole debug session.
fn sectionRva(sections: []std.coff.SectionHeader, segment: u16, offset: u32) ?u32 {
    if (segment == 0 or segment > sections.len) return null;
    return addRva(sections[segment - 1].virtual_address, offset);
}

fn sectionRvaSlice(starts: []const u32, segment: u16, offset: u32) ?u32 {
    if (segment == 0 or segment > starts.len) return null;
    return addRva(starts[segment - 1], offset);
}

fn addRva(base: u32, offset: u32) ?u32 {
    const sum, const overflow = @addWithOverflow(base, offset);
    return if (overflow != 0) null else sum;
}

// ---------------------------------------------------------------------------
// Lookups — the public surface a Linux/DWARF backend must also provide
// ---------------------------------------------------------------------------

fn toRva(self: *const Self, address: u64) ?u32 {
    if (address < self.actual_base) return null;
    const delta = address - self.actual_base;
    return if (delta > std.math.maxInt(u32)) null else @intCast(delta);
}

fn toAddress(self: *const Self, rva: u32) u64 {
    return self.actual_base + rva;
}

/// Index of the last row with `rva <= target`, or null if there is none.
fn lastRowAtOrBefore(lines: []const LineRow, rva: u32) ?usize {
    var low: usize = 0;
    var high: usize = lines.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (lines[mid].rva <= rva) low = mid + 1 else high = mid;
    }
    return if (low == 0) null else low - 1;
}

/// Which source line does this address belong to?
pub fn lineForAddress(self: *const Self, address: u64) ?SourceLine {
    const rva = self.toRva(address) orelse return null;
    // Last row whose rva <= target: that row's line owns this address...
    const index = lastRowAtOrBefore(self.lines, rva) orelse return null;
    const row = self.lines[index];
    // ...but only up to the end of its line fragment. Past that we are in code
    // the table says nothing about — padding, a different section, or nothing
    // at all — and the honest answer is "no line".
    if (rva >= row.end_rva) return null;
    if (row.file >= self.files.len) return null;
    return .{ .file = self.files[row.file], .line = row.line };
}

pub const Resolved = struct {
    address: u64,
    /// The line actually used, which may be later than requested when the
    /// requested line has no code (a comment, a blank line, a declaration).
    line: u32,
    file: []const u8,
};

/// Resolve `file:line` to an address. `file` matches by path suffix, so
/// "main.zig" finds "src/main.zig" and callers can be lazy.
pub fn addressForLine(self: *const Self, file: []const u8, line: u32) ?Resolved {
    var best: ?LineRow = null;
    // Only the file names are scanned linearly — there are a few hundred at
    // most, against tens of thousands of line rows.
    for (self.files, 0..) |name, file_index| {
        if (!fileMatches(name, file)) continue;
        const slice = self.by_file_line[self.file_slices[file_index]..self.file_slices[file_index + 1]];
        // Sorted by (line, rva), so the first row at or after the requested
        // line is both the earliest line with code and its lowest address —
        // exactly where a breakpoint on that statement belongs.
        var low: usize = 0;
        var high: usize = slice.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (slice[mid].line < line) low = mid + 1 else high = mid;
        }
        if (low == slice.len) continue;
        const row = slice[low];
        const b = best orelse {
            best = row;
            continue;
        };
        // Several files can match the same suffix; take the best across them.
        if (row.line < b.line or (row.line == b.line and row.rva < b.rva)) best = row;
    }
    const row = best orelse return null;
    return .{
        .address = self.toAddress(row.rva),
        .line = row.line,
        .file = self.files[row.file],
    };
}

/// Case-insensitive path-suffix match on component boundaries, since Windows
/// paths in PDBs are absolute, backslashed and arbitrarily cased.
fn fileMatches(full: []const u8, query: []const u8) bool {
    // An empty query matched an empty path, and would go on to match anything
    // if the boundary rule ever loosened. Nothing useful can match nothing.
    if (query.len == 0) return false;
    if (query.len > full.len) return false;
    const tail = full[full.len - query.len ..];
    for (tail, query) |a, b| {
        const na = if (a == '\\') '/' else std.ascii.toLower(a);
        const nb = if (b == '\\') '/' else std.ascii.toLower(b);
        if (na != nb) return false;
    }
    if (query.len == full.len) return true;
    const boundary = full[full.len - query.len - 1];
    return boundary == '/' or boundary == '\\';
}

pub fn functionForAddress(self: *const Self, address: u64) ?Function {
    const rva = self.toRva(address) orelse return null;
    // Last function whose start is at or below the address.
    var low: usize = 0;
    var high: usize = self.functions.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (self.functions[mid].rva_start <= rva) low = mid + 1 else high = mid;
    }
    // Ranges may overlap, so that candidate is not necessarily the one that
    // contains `rva`; walk back until no earlier function can reach this far.
    var i = low;
    while (i > 0) {
        i -= 1;
        const f = self.functions[i];
        if (rva >= f.rva_start and rva < f.rva_end) return f;
        if (self.function_max_end[i] <= rva) return null;
    }
    return null;
}

/// All functions whose name contains `needle`, for a `functions` command.
pub fn findFunctions(self: *const Self, needle: []const u8, out: *std.ArrayList(Function), gpa: std.mem.Allocator) !void {
    for (self.functions) |f| {
        if (needle.len == 0 or std.mem.indexOf(u8, f.name, needle) != null)
            try out.append(gpa, f);
    }
}

/// Address of a function by exact-ish name: prefers an exact match, then a
/// suffix match so "add" finds "testee.add".
pub fn addressForFunction(self: *const Self, name: []const u8) ?u64 {
    if (name.len == 0) return null;
    if (self.function_by_name.get(name)) |i|
        return self.toAddress(self.functions[i].rva_start);

    // No exact match: fall back to a linear suffix scan. This is only reached
    // from interactive commands, never from the stepping loop.
    var suffix: ?Function = null;
    for (self.functions) |f| {
        if (std.mem.endsWith(u8, f.name, name)) {
            const boundary = f.name[f.name.len - name.len -| 1];
            if (f.name.len == name.len or boundary == '.') suffix = f;
        }
    }
    if (suffix) |f| return self.toAddress(f.rva_start);
    return null;
}

/// Skip the prologue so a function breakpoint stops after the frame is set
/// up, where arguments are actually readable. Heuristic: the second line-table
/// row inside the function, which is what debuggers conventionally use.
pub fn skipPrologue(self: *const Self, func: Function) u64 {
    // Start at the first row inside the function instead of at the top of the
    // table: `lines` is sorted by rva, so the function's rows are contiguous.
    var low: usize = 0;
    var high: usize = self.lines.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (self.lines[mid].rva < func.rva_start) low = mid + 1 else high = mid;
    }

    var i = low;
    var first_line: ?u32 = null;
    while (i < self.lines.len) : (i += 1) {
        const row = self.lines[i];
        if (row.rva >= func.rva_end) break;
        if (first_line == null) {
            first_line = row.line;
            continue;
        }
        if (row.line != first_line.?) return self.toAddress(row.rva);
    }
    return self.toAddress(func.rva_start);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "fileMatches: matches on a path-component boundary" {
    // The everyday case: user types a bare filename, the PDB holds an absolute
    // Windows path.
    try testing.expect(fileMatches("C:\\proj\\src\\main.zig", "main.zig"));
    try testing.expect(fileMatches("C:\\proj\\src\\main.zig", "src\\main.zig"));
    // Separators are interchangeable in both directions.
    try testing.expect(fileMatches("C:\\proj\\src\\main.zig", "src/main.zig"));
    try testing.expect(fileMatches("/home/u/src/main.zig", "src\\main.zig"));
    // Case-insensitive, because PDB paths are arbitrarily cased.
    try testing.expect(fileMatches("C:\\Proj\\SRC\\Main.Zig", "src/main.zig"));
    // Whole-string equality.
    try testing.expect(fileMatches("main.zig", "main.zig"));
}

test "fileMatches: rejects a suffix that is not a whole component" {
    // The bug this guards: a plain endsWith would match here and set the
    // breakpoint in the wrong file.
    try testing.expect(!fileMatches("C:\\proj\\src\\xmain.zig", "main.zig"));
    try testing.expect(!fileMatches("C:\\proj\\notsrc\\main.zig", "src/main.zig"));
    try testing.expect(!fileMatches("main.zig", "ain.zig"));
    // Query longer than the path.
    try testing.expect(!fileMatches("main.zig", "src/main.zig"));
    try testing.expect(!fileMatches("", "main.zig"));
    // Same length, different content: must not fall through to the boundary
    // check, which would read out of bounds.
    try testing.expect(!fileMatches("main.zip", "main.zig"));
}

test "fileMatches: degenerate queries do not crash or match everything" {
    // An empty query must not match every file; that would make `break :42`
    // land in an arbitrary translation unit.
    try testing.expect(!fileMatches("C:\\proj\\main.zig", ""));
    try testing.expect(!fileMatches("", ""));
    // A query that is nothing but a separator.
    try testing.expect(!fileMatches("C:\\proj\\main.zig", "/"));
    // Trailing separator on the path: there is no filename component to match.
    try testing.expect(!fileMatches("C:\\proj\\", "main.zig"));
}

fn testSection(virtual_address: u32) std.coff.SectionHeader {
    var header = std.mem.zeroes(std.coff.SectionHeader);
    header.virtual_address = virtual_address;
    return header;
}

test "sectionRva: resolves a (segment, offset) pair" {
    var sections = [_]std.coff.SectionHeader{ testSection(0x1000), testSection(0x5000) };
    // PDB segments are 1-based.
    try testing.expectEqual(@as(?u32, 0x1000), sectionRva(&sections, 1, 0));
    try testing.expectEqual(@as(?u32, 0x1010), sectionRva(&sections, 1, 0x10));
    try testing.expectEqual(@as(?u32, 0x5abc), sectionRva(&sections, 2, 0xabc));
}

test "sectionRva: out-of-range segments yield null" {
    var sections = [_]std.coff.SectionHeader{testSection(0x1000)};
    // Segment 0 is the reserved "no section" value, not an index.
    try testing.expectEqual(@as(?u32, null), sectionRva(&sections, 0, 0x10));
    try testing.expectEqual(@as(?u32, null), sectionRva(&sections, 2, 0x10));
    try testing.expectEqual(@as(?u32, null), sectionRva(&sections, 0xffff, 0x10));
    // Empty section table: every segment is out of range.
    try testing.expectEqual(@as(?u32, null), sectionRva(&.{}, 1, 0));
}

test "sectionRva: an offset that overflows the RVA yields null, not a panic" {
    // A corrupt or hostile PDB can carry an absurd offset. Adding it to the
    // section base overflows u32; the debugger must reject the record rather
    // than crash the whole session.
    var sections = [_]std.coff.SectionHeader{testSection(0x1000)};
    try testing.expectEqual(@as(?u32, null), sectionRva(&sections, 1, 0xffff_ffff));
    try testing.expectEqual(@as(?u32, null), sectionRva(&sections, 1, 0xffff_f001));
    // Exactly at the boundary: the last representable RVA is still valid.
    try testing.expectEqual(@as(?u32, 0xffff_ffff), sectionRva(&sections, 1, 0xffff_efff));
}

test "sectionRvaSlice: same contract as sectionRva" {
    const starts = [_]u32{ 0x1000, 0x5000 };
    try testing.expectEqual(@as(?u32, 0x1010), sectionRvaSlice(&starts, 1, 0x10));
    try testing.expectEqual(@as(?u32, null), sectionRvaSlice(&starts, 0, 0x10));
    try testing.expectEqual(@as(?u32, null), sectionRvaSlice(&starts, 3, 0x10));
    // Overflow, as above.
    try testing.expectEqual(@as(?u32, null), sectionRvaSlice(&starts, 1, 0xffff_ffff));
}

test "Local.isLiveAt: honours the PC range" {
    const local: Local = .{
        .name = "x",
        .register = CvRegister.rbp,
        .offset = -8,
        .type_index = 0x74,
        .is_parameter = false,
        .valid_from = 0x100,
        .valid_to = 0x200,
    };
    try testing.expect(!local.isLiveAt(0));
    try testing.expect(!local.isLiveAt(0xff));
    try testing.expect(local.isLiveAt(0x100)); // inclusive lower bound
    try testing.expect(local.isLiveAt(0x1ff));
    try testing.expect(!local.isLiveAt(0x200)); // exclusive upper bound
    try testing.expect(!local.isLiveAt(0xffff_ffff));
}

test "Local.isLiveAt: an absent range means always live" {
    var local: Local = .{
        .name = "x",
        .register = CvRegister.rbp,
        .offset = -8,
        .type_index = 0x74,
        .is_parameter = false,
    };
    // S_DEFRANGE_FRAMEPOINTER_REL_FULL_SCOPE produces exactly this shape.
    try testing.expect(local.isLiveAt(0));
    try testing.expect(local.isLiveAt(0xffff_ffff));

    // An open-ended range: live from a point onwards.
    local.valid_from = 0x100;
    local.valid_to = null;
    try testing.expect(!local.isLiveAt(0xff));
    try testing.expect(local.isLiveAt(0x100));
    try testing.expect(local.isLiveAt(0xffff_ffff));
}

test "Local.isLiveAt: an empty range is never live" {
    // LLVM does emit zero-length ranges for variables optimised away. Treating
    // one as live shows an uninitialised stack slot as a real value.
    const local: Local = .{
        .name = "x",
        .register = CvRegister.rbp,
        .offset = -8,
        .type_index = 0x74,
        .is_parameter = false,
        .valid_from = 0x100,
        .valid_to = 0x100,
    };
    try testing.expect(!local.isLiveAt(0xff));
    try testing.expect(!local.isLiveAt(0x100));
    try testing.expect(!local.isLiveAt(0x101));
}

test "localAddress: applies a signed frame offset" {
    const regs = .{
        .rip = 0,
        .rsp = 0x2000,
        .rbp = 0x3000,
        .rax = 0,
        .rbx = 0,
        .rcx = 0,
        .rdx = 0,
        .rsi = 0,
        .rdi = 0,
        .r8 = 0,
        .r9 = 0,
        .r10 = 0,
        .r11 = 0,
        .r12 = 0,
        .r13 = 0,
        .r14 = 0,
        .r15 = 0,
        .eflags = 0,
    };
    var local: Local = .{
        .name = "x",
        .register = CvRegister.rbp,
        .offset = -8,
        .type_index = 0x74,
        .is_parameter = false,
    };
    // Locals sit below rbp, parameters above it: both signs must work.
    try testing.expectEqual(@as(?u64, 0x2ff8), localAddress(local, regs));
    local.offset = 0x10;
    try testing.expectEqual(@as(?u64, 0x3010), localAddress(local, regs));
    local.offset = 0;
    try testing.expectEqual(@as(?u64, 0x3000), localAddress(local, regs));

    // rsp-relative, which is what S_FRAMEPROC selects for frameless functions.
    local.register = CvRegister.rsp;
    local.offset = 0x8;
    try testing.expectEqual(@as(?u64, 0x2008), localAddress(local, regs));

    // A register we do not model must fail rather than silently read address 0.
    local.register = 9999;
    try testing.expectEqual(@as(?u64, null), localAddress(local, regs));
}

test "registerBytes: the named part of the register, masked and shifted" {
    const regs = .{
        .rip = 0,
        .rsp = 0,
        .rbp = 0,
        .rax = 0xdead_beef_1234_5678,
        .rbx = 0,
        .rcx = 0,
        .rdx = 0,
        .rsi = 0,
        .rdi = 0,
        .r8 = 0,
        .r9 = 0xaaaa_bbbb_cccc_dddd,
        .r10 = 0,
        .r11 = 0,
        .r12 = 0,
        .r13 = 0,
        .r14 = 0,
        .r15 = 0xffff_ffff_ffff_ffff,
        .eflags = 0,
    };
    var local: Local = .{
        .name = "x",
        .register = 0,
        .offset = 0,
        .type_index = 0x74,
        .is_parameter = false,
        .in_register = true,
    };

    // RAX whole: all eight bytes.
    local.register = CvRegister.rax;
    try testing.expectEqual(@as(?u8, 8), registerWidth(local));
    try testing.expectEqual(@as(u64, 0xdead_beef_1234_5678), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));

    // EAX: the low four bytes only. Without the mask, an i32 here would render
    // 0xdeadbeef's bits as part of its value — leftovers from whoever used the
    // register last, indistinguishable from a number the program computed.
    local.register = 17;
    try testing.expectEqual(@as(?u8, 4), registerWidth(local));
    try testing.expectEqual(@as(u64, 0x1234_5678), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));

    // AX and AL.
    local.register = 9;
    try testing.expectEqual(@as(u64, 0x5678), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));
    local.register = 1;
    try testing.expectEqual(@as(u64, 0x78), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));
    // AH is the *second* byte, not the first. Read without the shift it gives
    // AL's value, which for a small number is also plausible and says nothing
    // about which byte you are looking at.
    local.register = 5;
    try testing.expectEqual(@as(u64, 0x56), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));

    // The 32-bit block counts EAX, ECX, EDX, EBX; the 64-bit one counts RAX, RBX,
    // RCX, RDX. Number 20 is EBX, and rbx is zero here — so a table that reused
    // the 64-bit order would answer with rdx's value instead.
    local.register = 20;
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));

    // R9 through its four spellings: whole, dword, word and byte.
    local.register = CvRegister.r9;
    try testing.expectEqual(@as(u64, 0xaaaa_bbbb_cccc_dddd), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));
    local.register = 361; // R9D
    try testing.expectEqual(@as(u64, 0xcccc_dddd), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));
    local.register = 353; // R9W
    try testing.expectEqual(@as(u64, 0xdddd), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));
    local.register = 345; // R9B
    try testing.expectEqual(@as(u64, 0xdd), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));
    // The end of each block, where an off-by-one would land on another register.
    local.register = 367; // R15D
    try testing.expectEqual(@as(u64, 0xffff_ffff), std.mem.readInt(u64, &registerBytes(local, regs).?, .little));

    // A register we do not model refuses rather than reporting rax's value.
    local.register = 9999;
    try testing.expect(registerBytes(local, regs) == null);
    try testing.expect(registerWidth(local) == null);
    // XMM0 is 331 in the 32-bit tables and RDX in the 64-bit ones; the boundaries
    // of the blocks we do claim have to be exact.
    local.register = 25; // ES, a segment register
    try testing.expect(registerBytes(local, regs) == null);
    local.register = 327; // one below RAX
    try testing.expect(registerBytes(local, regs) == null);
    local.register = 368; // one above R15D
    try testing.expect(registerBytes(local, regs) == null);
}

test "xmmBytes: the named slice of the right XMM register, and refusal without the bank" {
    var xmm: [16]u128 = @splat(0);
    // Distinct halves, so a byte from the wrong qword is visibly wrong.
    xmm[6] = (@as(u128, 0x4022_0000_0000_0000) << 64) | 0x3ff0_0000_0000_0000;
    xmm[8] = 0x1111_2222_3333_4444_5555_6666_7777_8888;
    const regs = .{ .xmm = @as(?[16]u128, xmm) };

    var local: Local = .{
        .name = "ratio",
        .register = 160, // XMM6 whole — what LLVM emits for an f64 (measured).
        .offset = 0,
        .type_index = 0x41,
        .is_parameter = false,
        .in_register = true,
    };
    try testing.expectEqual(@as(?u8, 16), xmmWidth(local));
    {
        const bytes = xmmBytes(local, regs).?;
        try testing.expectEqual(@as(u64, 0x3ff0_0000_0000_0000), std.mem.readInt(u64, bytes[0..8], .little));
        try testing.expectEqual(@as(u64, 0x4022_0000_0000_0000), std.mem.readInt(u64, bytes[8..16], .little));
    }

    // XMM6H names the *high* qword. Read without the offset it returns the low
    // one — a perfectly plausible f64 that is the wrong half of the register.
    local.register = 208; // XMM6H
    try testing.expectEqual(@as(?u8, 8), xmmWidth(local));
    try testing.expectEqual(
        @as(u64, 0x4022_0000_0000_0000),
        std.mem.readInt(u64, xmmBytes(local, regs).?[0..8], .little),
    );

    // The upper eight registers live in a second block far from the first;
    // 252 is XMM8, and a single formula across both halves lands elsewhere.
    local.register = 252;
    try testing.expectEqual(
        @as(u128, 0x1111_2222_3333_4444_5555_6666_7777_8888),
        std.mem.readInt(u128, &xmmBytes(local, regs).?, .little),
    );
    // XMM8_1: dword 1 of XMM8, through the second dword-part block.
    local.register = 261;
    try testing.expectEqual(@as(?u8, 4), xmmWidth(local));
    try testing.expectEqual(
        @as(u32, 0x5555_6666),
        std.mem.readInt(u32, xmmBytes(local, regs).?[0..4], .little),
    );

    // Boundaries. 211 is MXCSR and 153/308 flank the blocks: answering for any
    // of them would read a register the record never named.
    for ([_]u16{ 153, 210, 211, 251, 308, 9999 }) |number| {
        local.register = number;
        try testing.expect(xmmBytes(local, regs) == null);
        try testing.expect(xmmWidth(local) == null);
    }

    // No bank, no answer: a frame whose XMM state nobody captured must refuse,
    // not serve zeroes that render as 0.0.
    local.register = 160;
    const bankless = .{ .xmm = @as(?[16]u128, null) };
    try testing.expect(xmmBytes(local, bankless) == null);
}

test "localAddress: an offset below zero yields null instead of wrapping" {
    const regs = .{
        .rip = 0,
        .rsp = 0,
        .rbp = 0x10,
        .rax = 0,
        .rbx = 0,
        .rcx = 0,
        .rdx = 0,
        .rsi = 0,
        .rdi = 0,
        .r8 = 0,
        .r9 = 0,
        .r10 = 0,
        .r11 = 0,
        .r12 = 0,
        .r13 = 0,
        .r14 = 0,
        .r15 = 0,
        .eflags = 0,
    };
    // Garbage debug info, or a frame register that is not set up yet (rbp = 0
    // at a function's first instruction). Wrapping would produce a huge address
    // and a confusing read failure far from the cause.
    const local: Local = .{
        .name = "x",
        .register = CvRegister.rbp,
        .offset = -0x20,
        .type_index = 0x74,
        .is_parameter = false,
    };
    try testing.expectEqual(@as(?u64, null), localAddress(local, regs));
}

test "matchesQualified: a suffix only counts on a dot boundary" {
    // Zig qualifies statics ("testee.main.counter") and nobody types the whole
    // thing, so a suffix match is necessary — but an unanchored one silently
    // answers about the wrong variable.
    try testing.expect(matchesQualified("testee.main.counter", "counter"));
    try testing.expect(matchesQualified("testee.main.counter", "main.counter"));
    try testing.expect(matchesQualified("counter", "counter"));
    try testing.expect(!matchesQualified("testee.main.total_count", "count"));
    try testing.expect(!matchesQualified("counter", "ounter"));
    try testing.expect(!matchesQualified("counter", "counters"));
    // Hostile: an empty query must not match everything.
    try testing.expect(!matchesQualified("counter", ""));
    try testing.expect(!matchesQualified("", ""));
}

test "decodeBasePointer: maps the S_FRAMEPROC encoding" {
    try testing.expectEqual(CvRegister.rsp, decodeBasePointer(1));
    try testing.expectEqual(CvRegister.rbp, decodeBasePointer(2));
    // 0 means "no frame pointer"; anything else is unknown. Both fall back to
    // rbp, which is right for Zig's Debug builds.
    try testing.expectEqual(CvRegister.rbp, decodeBasePointer(0));
    try testing.expectEqual(CvRegister.rbp, decodeBasePointer(3));
}

// ---------------------------------------------------------------------------
// Lookup tests
//
// These pin the behaviour of the four functions Phase 1 replaces with indexed
// versions (lineForAddress, addressForLine, skipPrologue, addressForFunction).
// Without them that rewrite is unverifiable except by hand.
// ---------------------------------------------------------------------------

const test_base: u64 = 0x1_4000_0000;

/// Two functions with a small line table each, laid out like a real one:
/// `main` at RVA 0x1000 covering lines 10-12, `add` at 0x2000 covering 20-21.
/// `add` has two rows for line 20 (prologue then body), which is what makes
/// prologue skipping meaningful.
fn testSymbols(gpa: std.mem.Allocator) !Self {
    return forTesting(
        gpa,
        test_base,
        &.{ "C:\\proj\\src\\main.zig", "C:\\proj\\src\\util.zig" },
        // Deliberately out of rva order: `load` appends module by module and a
        // PDB guarantees no ordering, so every lookup below depends on the sort
        // that `buildIndexes` does rather than on how the fixture is written.
        &.{
            .{ .rva = 0x2008, .line = 20, .file = 0 },
            .{ .rva = 0x1020, .line = 12, .file = 0 },
            .{ .rva = 0x3000, .line = 5, .file = 1 },
            .{ .rva = 0x1000, .line = 10, .file = 0 },
            .{ .rva = 0x2010, .line = 21, .file = 0 },
            .{ .rva = 0x1010, .line = 11, .file = 0 },
            .{ .rva = 0x2000, .line = 20, .file = 0 },
        },
        &.{
            .{ .name = "main", .rva_start = 0x1000, .rva_end = 0x1030, .module_index = 0, .symbol_offset = 0 },
            .{ .name = "testee.add", .rva_start = 0x2000, .rva_end = 0x2020, .module_index = 0, .symbol_offset = 0 },
            // `helper` and `util.helper` collide by suffix, and `helper` is
            // listed FIRST on purpose: the suffix loop keeps the last match, so
            // with the exact-match preference removed this ordering returns
            // util.helper. Listed the other way round the bug is invisible.
            // Real PDBs have no useful order, which is why the preference must
            // not depend on one.
            .{ .name = "helper", .rva_start = 0x4000, .rva_end = 0x4010, .module_index = 0, .symbol_offset = 0 },
            .{ .name = "util.helper", .rva_start = 0x3000, .rva_end = 0x3010, .module_index = 0, .symbol_offset = 0 },
            // Same trap for `main`, but sprung from the other side: this one
            // sorts *after* the exact match, so the suffix loop's "keep the
            // last" would win here even though the table is sorted by rva.
            .{ .name = "other.main", .rva_start = 0x5000, .rva_end = 0x5010, .module_index = 0, .symbol_offset = 0 },
        },
    );
}

test "lineForAddress: the row at or below the address owns it" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    // Exactly on a row.
    const exact = syms.lineForAddress(test_base + 0x1010).?;
    try testing.expectEqual(@as(u32, 11), exact.line);
    // Between rows: the earlier row still owns the address.
    const between = syms.lineForAddress(test_base + 0x1018).?;
    try testing.expectEqual(@as(u32, 11), between.line);
    // First row.
    try testing.expectEqual(@as(u32, 10), syms.lineForAddress(test_base + 0x1000).?.line);
    // A different file resolves to that file name.
    const other = syms.lineForAddress(test_base + 0x3004).?;
    try testing.expectEqual(@as(u32, 5), other.line);
    try testing.expectEqualStrings("C:\\proj\\src\\util.zig", other.file);
}

test "lineForAddress: addresses below the image have no line" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    // Before the first row but inside the image.
    try testing.expect(syms.lineForAddress(test_base + 0x100) == null);
    // Below the load address entirely: toRva must reject rather than wrap.
    try testing.expect(syms.lineForAddress(test_base - 1) == null);
    try testing.expect(syms.lineForAddress(0) == null);
    // Further than a u32 RVA can express.
    try testing.expect(syms.lineForAddress(test_base + 0x1_0000_0000) == null);
}

test "lineForAddress: the line table has an upper bound" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    // The last row is at 0x3000, inside util.helper (0x3000-0x3010). Addresses
    // past the end of that row's fragment belong to no line at all: the table
    // simply says nothing about them.
    //
    // This is not only about a wrong line number. `Debugger.looksLikeCode` uses
    // `lineForAddress(addr) != null` to judge whether a candidate return address
    // is plausible code; unbounded, that check passed for any value above the
    // image base and the backtrace guard let garbage frames through.
    try testing.expect(syms.lineForAddress(test_base + 0x9_0000) == null);
    try testing.expect(syms.lineForAddress(test_base + 0x3010) == null);
    // Right up to the bound, though, the row still owns the address.
    try testing.expectEqual(@as(u32, 5), syms.lineForAddress(test_base + 0x300f).?.line);

    // The same bound applies in the middle of the image: 0x1030 is past the end
    // of `main` and before `add`, so it is in nobody's line table.
    try testing.expect(syms.lineForAddress(test_base + 0x1030) == null);
    try testing.expect(syms.lineForAddress(test_base + 0x1500) == null);
    try testing.expectEqual(@as(u32, 12), syms.lineForAddress(test_base + 0x102f).?.line);
}

test "addressForLine: resolves by path suffix and takes the lowest address" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    const r = syms.addressForLine("main.zig", 11).?;
    try testing.expectEqual(test_base + 0x1010, r.address);
    try testing.expectEqual(@as(u32, 11), r.line);

    // Line 20 has two rows; a breakpoint belongs on the first instruction.
    const first = syms.addressForLine("main.zig", 20).?;
    try testing.expectEqual(test_base + 0x2000, first.address);

    // Suffix matching, so callers need not spell the full path.
    try testing.expectEqual(test_base + 0x1010, syms.addressForLine("src/main.zig", 11).?.address);
    try testing.expectEqual(test_base + 0x1010, syms.addressForLine("src\\main.zig", 11).?.address);
}

test "addressForLine: a line with no code moves to the next one that has" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    // Nothing is emitted for lines 1-4 of util.zig, so asking for a blank line
    // (or a comment) must land on the next real statement, not fail.
    const r = syms.addressForLine("util.zig", 1).?;
    try testing.expectEqual(@as(u32, 5), r.line);
    try testing.expectEqual(test_base + 0x3000, r.address);
}

test "a row pointing at a nonexistent file is dropped, not followed" {
    // A truncated checksum table leaves rows whose file id names nothing. The
    // index must not carry them: `file_slices` is sized by the file count, so a
    // stray row would either read out of bounds or answer a lookup with a file
    // name that does not exist.
    const gpa = testing.allocator;
    var syms = try forTesting(
        gpa,
        test_base,
        &.{"a.zig"},
        &.{
            .{ .rva = 0x1000, .line = 10, .file = 0 },
            .{ .rva = 0x1010, .line = 11, .file = 7 }, // no such file
            // A row belonging to no function at all — data misattributed as
            // code. It must cover its own address and stop there.
            .{ .rva = 0x5000, .line = 99, .file = 0 },
        },
        &.{.{ .name = "f", .rva_start = 0x1000, .rva_end = 0x1020, .module_index = 0, .symbol_offset = 0 }},
    );
    defer syms.deinit();

    try testing.expectEqual(@as(usize, 2), syms.by_file_line.len);
    try testing.expectEqual(@as(u32, 99), syms.lineForAddress(test_base + 0x5000).?.line);
    try testing.expect(syms.lineForAddress(test_base + 0x5001) == null);
    // The forward lookup declines rather than indexing past the file table.
    try testing.expect(syms.lineForAddress(test_base + 0x1010) == null);
    try testing.expectEqual(@as(u32, 10), syms.lineForAddress(test_base + 0x1000).?.line);
    // And the reverse lookup never answers with line 11: it skips to the next
    // row that does have a file, exactly as it would for a blank source line.
    try testing.expectEqual(@as(u32, 99), syms.addressForLine("a.zig", 11).?.line);
}

test "addressForLine: files interleaved in the address space stay separate" {
    // Inlining puts rows from several files inside one address range, so the
    // reverse index cannot assume a file's rows are contiguous by rva — it has
    // to group by file first. Sorted only by address, `b.zig` line 1 would sit
    // between `a.zig` rows and a per-file search would run off into the wrong
    // file's lines.
    const gpa = testing.allocator;
    var syms = try forTesting(
        gpa,
        test_base,
        &.{ "a.zig", "b.zig" },
        &.{
            .{ .rva = 0x1000, .line = 10, .file = 0 },
            .{ .rva = 0x1008, .line = 1, .file = 1 },
            .{ .rva = 0x1010, .line = 11, .file = 0 },
            .{ .rva = 0x1018, .line = 2, .file = 1 },
            .{ .rva = 0x1020, .line = 12, .file = 0 },
        },
        &.{.{ .name = "mixed", .rva_start = 0x1000, .rva_end = 0x1030, .module_index = 0, .symbol_offset = 0 }},
    );
    defer syms.deinit();

    try testing.expectEqual(test_base + 0x1010, syms.addressForLine("a.zig", 11).?.address);
    try testing.expectEqual(test_base + 0x1018, syms.addressForLine("b.zig", 2).?.address);
    // Line 3 exists in a.zig's numbering space but not in b.zig's: asking b.zig
    // must not fall through to a.zig's rows.
    try testing.expect(syms.addressForLine("b.zig", 3) == null);
    // And a line only b.zig has must not be answered from a.zig.
    try testing.expectEqual(@as(u32, 10), syms.addressForLine("a.zig", 1).?.line);
}

test "addressForLine: when two files match the suffix, the earliest line wins" {
    // `break util.zig:3` is ambiguous when two directories both hold a
    // util.zig. Neither answer is more correct, but the choice must be made on
    // the line/address, not on whichever file happens to be interned first —
    // otherwise the same command lands somewhere else after an unrelated edit
    // reorders the module list.
    const gpa = testing.allocator;
    var syms = try forTesting(
        gpa,
        test_base,
        &.{ "src\\b\\util.zig", "src\\a\\util.zig" },
        &.{
            .{ .rva = 0x1000, .line = 8, .file = 0 },
            .{ .rva = 0x2000, .line = 4, .file = 1 },
            .{ .rva = 0x2010, .line = 8, .file = 1 },
        },
        &.{
            .{ .name = "b", .rva_start = 0x1000, .rva_end = 0x1010, .module_index = 0, .symbol_offset = 0 },
            .{ .name = "a", .rva_start = 0x2000, .rva_end = 0x2020, .module_index = 0, .symbol_offset = 0 },
        },
    );
    defer syms.deinit();

    // Line 4 only exists in a\util.zig, even though b\util.zig is listed first.
    try testing.expectEqual(test_base + 0x2000, syms.addressForLine("util.zig", 3).?.address);
    // Both have a line 8; the lower address breaks the tie.
    try testing.expectEqual(test_base + 0x1000, syms.addressForLine("util.zig", 8).?.address);
    // Spelling out the directory disambiguates.
    try testing.expectEqual(test_base + 0x2010, syms.addressForLine("a/util.zig", 8).?.address);
}

test "addressForLine: past the end of a file, and unknown files, yield null" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    try testing.expect(syms.addressForLine("main.zig", 999) == null);
    try testing.expect(syms.addressForLine("nosuch.zig", 1) == null);
    // A suffix that is not a whole component must not match.
    try testing.expect(syms.addressForLine("ain.zig", 10) == null);
    // Line 0 is not a valid source line, but must not misbehave: it resolves to
    // the first row of the file, which is the least surprising answer.
    try testing.expectEqual(@as(u32, 10), syms.addressForLine("main.zig", 0).?.line);
}

test "functionForAddress: matches the half-open range" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    try testing.expectEqualStrings("main", syms.functionForAddress(test_base + 0x1000).?.name);
    try testing.expectEqualStrings("main", syms.functionForAddress(test_base + 0x102f).?.name);
    // rva_end is exclusive: 0x1030 is past the end of main and in no function.
    try testing.expect(syms.functionForAddress(test_base + 0x1030) == null);
    try testing.expectEqualStrings("testee.add", syms.functionForAddress(test_base + 0x2000).?.name);
    // In the gap between functions.
    try testing.expect(syms.functionForAddress(test_base + 0x1500) == null);
    try testing.expect(syms.functionForAddress(test_base - 1) == null);
}

test "functionForAddress: finds a function whose range a later one starts inside" {
    // CodeView ranges are not disjoint: identical-code folding and inlined
    // copies produce functions that start inside another one. A plain binary
    // search lands on the last function that *starts* at or below the address,
    // which here is the wrong one — the search has to walk back.
    //
    // The input is also deliberately out of rva order, because `load` builds
    // this table module by module and a PDB imposes no ordering.
    const gpa = testing.allocator;
    var syms = try forTesting(
        gpa,
        test_base,
        &.{"a.zig"},
        &.{.{ .rva = 0x1000, .line = 1, .file = 0 }},
        &.{
            .{ .name = "inner", .rva_start = 0x1100, .rva_end = 0x1110, .module_index = 0, .symbol_offset = 0 },
            .{ .name = "outer", .rva_start = 0x1000, .rva_end = 0x2000, .module_index = 0, .symbol_offset = 0 },
            .{ .name = "after", .rva_start = 0x3000, .rva_end = 0x3010, .module_index = 0, .symbol_offset = 0 },
        },
    );
    defer syms.deinit();

    // Past `inner`'s end but still inside `outer`: only the walk-back finds it.
    try testing.expectEqualStrings("outer", syms.functionForAddress(test_base + 0x1200).?.name);
    try testing.expectEqualStrings("outer", syms.functionForAddress(test_base + 0x1fff).?.name);
    // Inside both: the innermost (latest-starting) range wins.
    try testing.expectEqualStrings("inner", syms.functionForAddress(test_base + 0x1100).?.name);
    // Before everything, and in the gap after `outer`.
    try testing.expect(syms.functionForAddress(test_base + 0x500) == null);
    try testing.expect(syms.functionForAddress(test_base + 0x2000) == null);
    try testing.expect(syms.functionForAddress(test_base + 0x2fff) == null);
    try testing.expectEqualStrings("after", syms.functionForAddress(test_base + 0x3000).?.name);
}

test "addressForFunction: exact match wins over a suffix match" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    // Bare name, found through the module.name spelling.
    try testing.expectEqual(test_base + 0x2000, syms.addressForFunction("add").?);
    // Exact, fully qualified.
    try testing.expectEqual(test_base + 0x2000, syms.addressForFunction("testee.add").?);
    // `main` and `other.main` both match by suffix, and `other.main` sits at a
    // higher rva — so with the exact-match preference gone, the rva ordering of
    // the table would pick the wrong one.
    try testing.expectEqual(test_base + 0x1000, syms.addressForFunction("main").?);
    try testing.expectEqual(test_base + 0x5000, syms.addressForFunction("other.main").?);
    // Both `helper` and `util.helper` exist. An exact match must win, or
    // `break helper` lands in the wrong function.
    try testing.expectEqual(test_base + 0x4000, syms.addressForFunction("helper").?);
    try testing.expectEqual(test_base + 0x3000, syms.addressForFunction("util.helper").?);
    // A suffix not preceded by a dot is not a match.
    try testing.expect(syms.addressForFunction("dd") == null);
    try testing.expect(syms.addressForFunction("nosuch") == null);
    try testing.expect(syms.addressForFunction("") == null);
}

test "skipPrologue: stops at the first row of a different line" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    // add has rows 20 @0x2000, 20 @0x2008, 21 @0x2010. The prologue belongs to
    // the first line, so the first *different* line is where arguments are live.
    const add = syms.functionForAddress(test_base + 0x2000).?;
    try testing.expectEqual(test_base + 0x2010, syms.skipPrologue(add));

    // main has one row per line, so the second row already differs.
    const main_fn = syms.functionForAddress(test_base + 0x1000).?;
    try testing.expectEqual(test_base + 0x1010, syms.skipPrologue(main_fn));
}

test "skipPrologue: a single-line function falls back to its entry" {
    const gpa = testing.allocator;
    var syms = try forTesting(
        gpa,
        test_base,
        &.{"one.zig"},
        &.{
            .{ .rva = 0x1000, .line = 1, .file = 0 },
            .{ .rva = 0x1004, .line = 1, .file = 0 },
            // The *next* function's rows. They differ in line, so a scan that
            // does not stop at rva_end would happily return 0x1010 — a
            // breakpoint address outside the function being asked about.
            .{ .rva = 0x1010, .line = 9, .file = 0 },
            .{ .rva = 0x1018, .line = 10, .file = 0 },
        },
        &.{
            .{ .name = "only", .rva_start = 0x1000, .rva_end = 0x1010, .module_index = 0, .symbol_offset = 0 },
            .{ .name = "next", .rva_start = 0x1010, .rva_end = 0x1020, .module_index = 0, .symbol_offset = 0 },
        },
    );
    defer syms.deinit();

    const only = syms.functionForAddress(test_base + 0x1000).?;
    // No differing line exists: better the entry point than an address outside
    // the function.
    try testing.expectEqual(test_base + 0x1000, syms.skipPrologue(only));
    // The neighbour still skips normally, which pins that the search starts at
    // the right row rather than at the top of the table.
    const next = syms.functionForAddress(test_base + 0x1010).?;
    try testing.expectEqual(test_base + 0x1018, syms.skipPrologue(next));
}

test "findFunctions: substring search, and an empty needle lists everything" {
    const gpa = testing.allocator;
    var syms = try testSymbols(gpa);
    defer syms.deinit();

    var out: std.ArrayList(Function) = .empty;
    defer out.deinit(gpa);
    try syms.findFunctions("add", &out, gpa);
    try testing.expectEqual(@as(usize, 1), out.items.len);

    out.clearRetainingCapacity();
    try syms.findFunctions("", &out, gpa);
    try testing.expectEqual(@as(usize, 5), out.items.len);

    // A substring shared by two names returns both.
    out.clearRetainingCapacity();
    try syms.findFunctions("helper", &out, gpa);
    try testing.expectEqual(@as(usize, 2), out.items.len);

    out.clearRetainingCapacity();
    try syms.findFunctions("zzz", &out, gpa);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "isPeImage refuses anything that is not a PE, without reading past the end" {
    const t = std.testing;

    // The minimum shape: MZ, an offset at 0x3c, PE\0\0 there.
    var pe: [0x48]u8 = @splat(0);
    pe[0] = 'M';
    pe[1] = 'Z';
    std.mem.writeInt(u32, pe[0x3c..0x40], 0x40, .little);
    @memcpy(pe[0x40..0x44], "PE\x00\x00");
    try t.expect(isPeImage(&pe));

    // An ELF. This is the one that mattered: `std.coff.Coff.init` accepts it and
    // `getPdbPath` then asserts, taking the whole debugger down.
    var elf: [0x48]u8 = @splat(0);
    @memcpy(elf[0..4], "\x7fELF");
    try t.expect(!isPeImage(&elf));

    // Hostile lengths. Nothing here may read past the slice.
    try t.expect(!isPeImage(""));
    try t.expect(!isPeImage("MZ"));
    try t.expect(!isPeImage(&[_]u8{'M'} ** 0x3f));

    // An offset that points past the end, and one that leaves fewer than four
    // bytes. Both are the same bug — trusting a number out of the file.
    var far = pe;
    std.mem.writeInt(u32, far[0x3c..0x40], std.math.maxInt(u32), .little);
    try t.expect(!isPeImage(&far));
    var edge = pe;
    std.mem.writeInt(u32, edge[0x3c..0x40], @intCast(edge.len - 3), .little);
    try t.expect(!isPeImage(&edge));
    // Exactly at the end with room for the signature, but the wrong signature.
    var wrong = pe;
    @memcpy(wrong[0x40..0x44], "NE\x00\x00");
    try t.expect(!isPeImage(&wrong));
}
