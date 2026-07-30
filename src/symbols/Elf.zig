//! Just enough ELF to find the debug sections of a file we have in memory.
//!
//! WHY NOT `std.debug.ElfFile`, which does exactly this: it mmaps the file and
//! calls `std.posix.munmap`, so merely *referencing* it fails to compile for
//! Windows — and `symbols/` is compiled for both. It also resolves separate debug
//! files and build-ids, which is a lot of machinery to drag in for "give me the
//! bytes of `.debug_info`".
//!
//! Being host-independent is not incidental either. Nothing here asks the OS
//! anything, so a Windows build can read a Linux ELF: that is what will let a
//! Linux core file be opened post-mortem from anywhere, the same way a minidump
//! already can.
//!
//! Every field read out of the file is bounds-checked against the slice. A
//! truncated or hostile ELF has to come back as `null` or an error, never as a
//! slice pointing outside the buffer — this file's whole job is turning
//! attacker-controlled offsets into safe slices.

const std = @import("std");

const Self = @This();

/// The section headers we care about, resolved to slices of the file.
bytes: []const u8,
endian: std.builtin.Endian,
/// Section header table, already validated to be in bounds.
section_headers: []align(1) const std.elf.Elf64_Shdr,
/// The section name string table, or empty when there is none — in which case no
/// section can be found by name, which is honest rather than fatal.
section_names: []const u8,

pub const Error = error{NotAnElf64Image};

/// Parse the header and section table of a 64-bit little-endian ELF.
///
/// Refuses anything else by name. 32-bit and big-endian ELF are real formats and
/// this does not read them; pretending otherwise would mean interpreting a
/// 32-bit section table with 64-bit strides, which produces offsets that are
/// individually plausible and collectively nonsense.
pub fn init(bytes: []const u8) Error!Self {
    if (bytes.len < @sizeOf(std.elf.Elf64_Ehdr)) return error.NotAnElf64Image;
    if (!std.mem.eql(u8, bytes[0..4], std.elf.MAGIC)) return error.NotAnElf64Image;
    if (bytes[std.elf.EI_CLASS] != std.elf.ELFCLASS64) return error.NotAnElf64Image;
    if (bytes[std.elf.EI_DATA] != std.elf.ELFDATA2LSB) return error.NotAnElf64Image;

    const header: *align(1) const std.elf.Elf64_Ehdr = @ptrCast(bytes.ptr);
    if (header.e_shentsize != @sizeOf(std.elf.Elf64_Shdr)) return error.NotAnElf64Image;

    const count: usize = header.e_shnum;
    const table_start: usize = std.math.cast(usize, header.e_shoff) orelse
        return error.NotAnElf64Image;
    const table_len = std.math.mul(usize, count, @sizeOf(std.elf.Elf64_Shdr)) catch
        return error.NotAnElf64Image;
    const table_end = std.math.add(usize, table_start, table_len) catch
        return error.NotAnElf64Image;
    if (table_end > bytes.len) return error.NotAnElf64Image;

    const headers: []align(1) const std.elf.Elf64_Shdr =
        @ptrCast(bytes[table_start..table_end]);

    // The name table is itself a section, named by index in the header. An index
    // out of range leaves us with no names — the sections are still there, they
    // just cannot be looked up by name.
    var names: []const u8 = &.{};
    if (header.e_shstrndx != std.elf.SHN_UNDEF and header.e_shstrndx < count) {
        if (sliceOf(bytes, headers[header.e_shstrndx])) |data| names = data;
    }

    return .{
        .bytes = bytes,
        .endian = .little,
        .section_headers = headers,
        .section_names = names,
    };
}

/// The file bytes a section header describes, or null when it has none or the
/// header points outside the file.
///
/// `SHT_NOBITS` (`.bss`) occupies no file space: its `sh_offset` is meaningless
/// and reading `sh_size` bytes there would hand back unrelated file content as
/// if it were the section's. That is the sort of plausible-looking garbage this
/// project treats as the expensive kind of wrong.
fn sliceOf(bytes: []const u8, header: std.elf.Elf64_Shdr) ?[]const u8 {
    if (header.sh_type == std.elf.SHT_NOBITS) return null;
    const start = std.math.cast(usize, header.sh_offset) orelse return null;
    const size = std.math.cast(usize, header.sh_size) orelse return null;
    const end = std.math.add(usize, start, size) catch return null;
    if (end > bytes.len) return null;
    return bytes[start..end];
}

/// A section's contents by name, or null when it is absent.
///
/// Absent is the normal case, not an error: a binary built with `-fstrip` has no
/// `.debug_info`, and the caller's job is to say "no debug info" rather than to
/// fail.
pub fn section(self: Self, name: []const u8) ?[]const u8 {
    for (self.section_headers) |header| {
        const found = self.sectionName(header) orelse continue;
        if (!std.mem.eql(u8, found, name)) continue;
        return sliceOf(self.bytes, header);
    }
    return null;
}

/// Where a section is mapped in the process's address space, or null when it is
/// not mapped at all. Needed for `.eh_frame`, whose records are addressed by
/// virtual address rather than by file offset.
pub fn sectionAddress(self: Self, name: []const u8) ?u64 {
    for (self.section_headers) |header| {
        const found = self.sectionName(header) orelse continue;
        if (!std.mem.eql(u8, found, name)) continue;
        if (header.sh_addr == 0) return null;
        return header.sh_addr;
    }
    return null;
}

fn sectionName(self: Self, header: std.elf.Elf64_Shdr) ?[]const u8 {
    const at: usize = header.sh_name;
    if (at >= self.section_names.len) return null;
    // Terminated inside the table or not at all: `sliceTo` on the remainder
    // cannot run past the end of the string table.
    return std.mem.sliceTo(self.section_names[at..], 0);
}

/// The address the linker laid this image out at: the lowest `p_vaddr` among its
/// loadable segments, rounded down to a page.
///
/// This is the ELF answer to the PE's `ImageBase`, and it is what turns a DWARF
/// address into an RVA. The two cases it has to get right are opposites:
///
///   - A **non-PIE** executable is linked at a fixed address (0x1000000 for these
///     binaries), so its DWARF addresses are absolute and the RVA is the
///     difference. Returning 0 here would make every RVA enormous and every
///     lookup miss.
///   - A **PIE** is linked at 0, so its DWARF addresses already *are* RVAs and
///     this correctly returns 0.
///
/// Null when there is no loadable segment at all, which means this is not
/// something that gets loaded — an object file, say — and no address in it can be
/// related to a running process.
pub fn imageBase(self: Self) ?u64 {
    const header: *align(1) const std.elf.Elf64_Ehdr = @ptrCast(self.bytes.ptr);
    if (header.e_phentsize != @sizeOf(std.elf.Elf64_Phdr)) return null;
    const start = std.math.cast(usize, header.e_phoff) orelse return null;
    const len = std.math.mul(usize, header.e_phnum, @sizeOf(std.elf.Elf64_Phdr)) catch
        return null;
    const end = std.math.add(usize, start, len) catch return null;
    if (end > self.bytes.len) return null;

    const segments: []align(1) const std.elf.Elf64_Phdr = @ptrCast(self.bytes[start..end]);
    var lowest: ?u64 = null;
    for (segments) |segment| {
        if (segment.p_type != std.elf.PT_LOAD) continue;
        if (lowest == null or segment.p_vaddr < lowest.?) lowest = segment.p_vaddr;
    }
    const base = lowest orelse return null;
    // Rounded down to a page, because that is where the *mapping* starts: the
    // first segment's `p_vaddr` may sit a few bytes into its page, and the module
    // registry records the mapping. A base off by an offset smaller than a page is
    // the worst kind of wrong here — every symbol resolves to a plausible
    // neighbour instead of failing.
    return base & ~@as(u64, 0xfff);
}

/// Whether this image has DWARF to read. Checked before doing any work so the
/// caller can report "no debug info" rather than an obscure parse failure from a
/// section that was never there.
pub fn hasDwarf(self: Self) bool {
    return self.section(".debug_info") != null and self.section(".debug_abbrev") != null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Build a minimal but real 64-bit ELF: a header, three section headers (the
/// mandatory null one, `.shstrtab`, and one named section), and the payload.
///
/// Hand-built rather than compiled, because the interesting inputs are the broken
/// ones and a compiler will not emit those.
fn buildElf(gpa: std.mem.Allocator, section_name: []const u8, payload: []const u8) ![]u8 {
    const shdr_size = @sizeOf(std.elf.Elf64_Shdr);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, 0); // index 0 is the empty name
    const shstrtab_name_at: u32 = @intCast(names.items.len);
    try names.appendSlice(gpa, ".shstrtab");
    try names.append(gpa, 0);
    const section_name_at: u32 = @intCast(names.items.len);
    try names.appendSlice(gpa, section_name);
    try names.append(gpa, 0);

    const header_size = @sizeOf(std.elf.Elf64_Ehdr);
    const phdr_size = @sizeOf(std.elf.Elf64_Phdr);
    const table_at = header_size;
    // Two loadable segments, deliberately out of address order, so `imageBase`
    // has to take the minimum rather than the first.
    const phdr_at = table_at + 3 * shdr_size;
    const names_at = phdr_at + 2 * phdr_size;
    const payload_at = names_at + names.items.len;
    const total = payload_at + payload.len;

    const out = try gpa.alloc(u8, total);
    @memset(out, 0);

    var header: std.elf.Elf64_Ehdr = std.mem.zeroes(std.elf.Elf64_Ehdr);
    @memcpy(header.e_ident[0..4], std.elf.MAGIC);
    header.e_ident[std.elf.EI_CLASS] = std.elf.ELFCLASS64;
    header.e_ident[std.elf.EI_DATA] = std.elf.ELFDATA2LSB;
    header.e_shentsize = shdr_size;
    header.e_shnum = 3;
    header.e_shoff = table_at;
    header.e_shstrndx = 1;
    header.e_phentsize = phdr_size;
    header.e_phnum = 2;
    header.e_phoff = phdr_at;
    @memcpy(out[0..header_size], std.mem.asBytes(&header));

    var high: std.elf.Elf64_Phdr = std.mem.zeroes(std.elf.Elf64_Phdr);
    high.p_type = std.elf.PT_LOAD;
    high.p_vaddr = 0x402000;
    @memcpy(out[phdr_at..][0..phdr_size], std.mem.asBytes(&high));
    var low: std.elf.Elf64_Phdr = std.mem.zeroes(std.elf.Elf64_Phdr);
    low.p_type = std.elf.PT_LOAD;
    // Deliberately not page-aligned: the first segment routinely starts a few
    // bytes into its page, and the mapping begins at the page.
    low.p_vaddr = 0x400040;
    @memcpy(out[phdr_at + phdr_size ..][0..phdr_size], std.mem.asBytes(&low));

    var shstrtab: std.elf.Elf64_Shdr = std.mem.zeroes(std.elf.Elf64_Shdr);
    shstrtab.sh_name = shstrtab_name_at;
    shstrtab.sh_type = std.elf.SHT_STRTAB;
    shstrtab.sh_offset = names_at;
    shstrtab.sh_size = names.items.len;
    @memcpy(out[table_at + shdr_size ..][0..shdr_size], std.mem.asBytes(&shstrtab));

    var payload_header: std.elf.Elf64_Shdr = std.mem.zeroes(std.elf.Elf64_Shdr);
    payload_header.sh_name = section_name_at;
    payload_header.sh_type = std.elf.SHT_PROGBITS;
    payload_header.sh_offset = payload_at;
    payload_header.sh_size = payload.len;
    payload_header.sh_addr = 0x401000;
    @memcpy(out[table_at + 2 * shdr_size ..][0..shdr_size], std.mem.asBytes(&payload_header));

    @memcpy(out[names_at..][0..names.items.len], names.items);
    @memcpy(out[payload_at..][0..payload.len], payload);
    return out;
}

test "Elf: a section is found by name, with its bytes and its address" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "PAYLOAD");
    defer gpa.free(image);

    const elf = try Self.init(image);
    try testing.expectEqualStrings("PAYLOAD", elf.section(".debug_info").?);
    try testing.expectEqual(@as(?u64, 0x401000), elf.sectionAddress(".debug_info"));

    // A name that is a prefix of a real one must not match: `.debug` is not
    // `.debug_info`, and returning the latter for the former would hand a parser
    // a section of a different format.
    try testing.expect(elf.section(".debug") == null);
    try testing.expect(elf.section(".debug_info_extra") == null);
    try testing.expect(elf.section(".text") == null);
    try testing.expect(elf.sectionAddress(".text") == null);
}

test "Elf: hasDwarf needs both info and abbrev" {
    const gpa = testing.allocator;
    // Only `.debug_info`: half the sections is not readable DWARF, and saying it
    // is would turn "this binary was stripped" into a parse error deep inside a
    // reader.
    const partial = try buildElf(gpa, ".debug_info", "x");
    defer gpa.free(partial);
    try testing.expect(!(try Self.init(partial)).hasDwarf());

    const unrelated = try buildElf(gpa, ".text", "x");
    defer gpa.free(unrelated);
    try testing.expect(!(try Self.init(unrelated)).hasDwarf());
}

test "Elf: refuses anything that is not a 64-bit little-endian ELF" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "x");
    defer gpa.free(image);

    // A PE. This is the mirror of the check that had to be added on the other
    // side: `std.coff` accepted an ELF and asserted deep inside.
    try testing.expectError(error.NotAnElf64Image, Self.init("MZ\x00\x00"));
    try testing.expectError(error.NotAnElf64Image, Self.init(""));
    try testing.expectError(error.NotAnElf64Image, Self.init("\x7fELF"));

    // 32-bit and big-endian are real formats this does not read. Refused by name
    // rather than parsed with the wrong strides.
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        wrong[std.elf.EI_CLASS] = std.elf.ELFCLASS32;
        try testing.expectError(error.NotAnElf64Image, Self.init(wrong));
    }
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        wrong[std.elf.EI_DATA] = std.elf.ELFDATA2MSB;
        try testing.expectError(error.NotAnElf64Image, Self.init(wrong));
    }
}

test "Elf: a section table pointing outside the file is refused, not trusted" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "x");
    defer gpa.free(image);

    // The section count and offset both come out of the file, so both are
    // attacker-controlled. Multiplying them is where the overflow lives.
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
        header.e_shnum = std.math.maxInt(u16);
        try testing.expectError(error.NotAnElf64Image, Self.init(wrong));
    }
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
        header.e_shoff = std.math.maxInt(u64);
        try testing.expectError(error.NotAnElf64Image, Self.init(wrong));
    }
    // A wrong entry size means we are not looking at a section table we
    // understand, whatever the rest says.
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
        header.e_shentsize = 1;
        try testing.expectError(error.NotAnElf64Image, Self.init(wrong));
    }
}

test "Elf: a section whose contents run past the end yields null, not a wild slice" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "PAYLOAD");
    defer gpa.free(image);

    const table_at = @sizeOf(std.elf.Elf64_Ehdr);
    const shdr_size = @sizeOf(std.elf.Elf64_Shdr);
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Shdr =
            @ptrCast(wrong[table_at + 2 * shdr_size ..].ptr);
        header.sh_size = std.math.maxInt(u64);
        const elf = try Self.init(wrong);
        try testing.expect(elf.section(".debug_info") == null);
    }
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Shdr =
            @ptrCast(wrong[table_at + 2 * shdr_size ..].ptr);
        header.sh_offset = std.math.maxInt(u64);
        const elf = try Self.init(wrong);
        try testing.expect(elf.section(".debug_info") == null);
    }
    // SHT_NOBITS occupies no file space. Its `sh_offset` points at whatever
    // happens to follow, and honouring it hands back unrelated file bytes as if
    // they were the section's contents.
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Shdr =
            @ptrCast(wrong[table_at + 2 * shdr_size ..].ptr);
        header.sh_type = std.elf.SHT_NOBITS;
        const elf = try Self.init(wrong);
        try testing.expect(elf.section(".debug_info") == null);
    }
}

test "Elf: a broken name table costs names, not sections" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "x");
    defer gpa.free(image);

    // `e_shstrndx` out of range: no names, so nothing resolves by name — and no
    // read past the end of the string table either.
    const wrong = try gpa.dupe(u8, image);
    defer gpa.free(wrong);
    const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
    header.e_shstrndx = 99;
    const elf = try Self.init(wrong);
    try testing.expect(elf.section(".debug_info") == null);
    try testing.expect(!elf.hasDwarf());
}

test "Elf: imageBase is the lowest loadable segment, rounded to its page" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "x");
    defer gpa.free(image);
    const elf = try Self.init(image);

    // The fixture has two PT_LOADs, the higher one first. 0x400040 rounds down to
    // 0x400000, which is where the mapping starts.
    try testing.expectEqual(@as(?u64, 0x400000), elf.imageBase());
}

test "Elf: imageBase is null when nothing is loadable, and never a guess" {
    const gpa = testing.allocator;
    const image = try buildElf(gpa, ".debug_info", "x");
    defer gpa.free(image);
    const phdr_at = @sizeOf(std.elf.Elf64_Ehdr) + 3 * @sizeOf(std.elf.Elf64_Shdr);
    const phdr_size = @sizeOf(std.elf.Elf64_Phdr);

    // No PT_LOAD at all: an object file. Zero would be an *answer* — and a wrong
    // one for a non-PIE, where every RVA would come out enormous.
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        for (0..2) |i| {
            const segment: *align(1) std.elf.Elf64_Phdr =
                @ptrCast(wrong[phdr_at + i * phdr_size ..].ptr);
            segment.p_type = std.elf.PT_NOTE;
        }
        try testing.expect((try Self.init(wrong)).imageBase() == null);
    }
    // A program header table pointing outside the file, and a stride we do not
    // understand. Both come out of the file, so both are hostile input.
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
        header.e_phnum = std.math.maxInt(u16);
        try testing.expect((try Self.init(wrong)).imageBase() == null);
    }
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
        header.e_phoff = std.math.maxInt(u64);
        try testing.expect((try Self.init(wrong)).imageBase() == null);
    }
    {
        const wrong = try gpa.dupe(u8, image);
        defer gpa.free(wrong);
        const header: *align(1) std.elf.Elf64_Ehdr = @ptrCast(wrong.ptr);
        header.e_phentsize = 7;
        try testing.expect((try Self.init(wrong)).imageBase() == null);
    }
    // A PIE is linked at zero, so zero is the *right* answer there and must be
    // told apart from "no segments".
    {
        const pie = try gpa.dupe(u8, image);
        defer gpa.free(pie);
        for (0..2) |i| {
            const segment: *align(1) std.elf.Elf64_Phdr =
                @ptrCast(pie[phdr_at + i * phdr_size ..].ptr);
            segment.p_vaddr = if (i == 0) 0x1000 else 0;
        }
        try testing.expectEqual(@as(?u64, 0), (try Self.init(pie)).imageBase());
    }
}
