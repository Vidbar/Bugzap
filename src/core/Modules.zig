//! Every image loaded into the debuggee: the exe and each DLL.
//!
//! Before this, the debugger knew one image. Symbols were loaded once for the
//! exe and `load_dll` events were dropped, so anything inside a DLL had no
//! function name, no line, and no locals.
//!
//! The quieter half of the problem was worse than the missing names. Unwinding
//! looks up `.pdata` in *one* image, and `Unwind.step` treats an address it has
//! no record for as a leaf function — it reads `[rsp]` and calls that the return
//! address. For a DLL frame with a perfectly good unwind record in its own
//! image, that produced a **plausible false caller**: a backtrace that looks
//! ordinary and is wrong. Choosing the right image per frame is the fix, and it
//! needs this registry to do it.
//!
//! Symbols are loaded **lazily**, on the first question about an address inside
//! the module, and a failure is remembered so it is never retried. A process
//! links thirty-odd system DLLs with no PDB anywhere; parsing them eagerly would
//! pay for debug info nobody asked about.

const std = @import("std");
const Symbols = @import("../symbols/Symbols.zig");
const Unwind = @import("../symbols/Unwind.zig");

/// One loaded image.
pub const Module = struct {
    base: u64,
    /// `SizeOfImage` from the mapped PE headers, or 0 when it could not be read.
    /// Zero means "extent unknown", and `contains` then claims nothing: a
    /// guessed range would attribute an address to the wrong module, which is
    /// how a wrong function name gets printed with total confidence.
    size: u64,
    /// Owned. The path the loader reported, used to find the .pdb.
    path: []const u8,
    /// The exe itself, as opposed to a DLL. It is the module name lookups start
    /// from, and the one whose absence is worth explaining to the user.
    is_main: bool,
    /// Set once loading has been attempted, successfully or not.
    attempted: bool = false,
    symbols: ?Symbols = null,
    symbol_error: ?anyerror = null,
    unwind: ?Unwind = null,
    unwind_error: ?anyerror = null,

    pub fn contains(self: Module, address: u64) bool {
        if (self.size == 0) return false;
        // Saturating: a bogus `SizeOfImage` near the top of the address space
        // overflows a plain `+`, which panics in a Debug build and wraps around
        // into claiming low addresses in a release one.
        return address >= self.base and address < self.base +| self.size;
    }

    /// Just the file name, for messages: `kernel32.dll` rather than the full path
    /// nobody wanted to read. The last component, cutting at either separator.
    ///
    /// NOT `std.fs.path.basename`, which cuts at whatever the *host* uses. The
    /// path in here comes from the debuggee's loader, not from our filesystem, so
    /// its flavour is a property of the program being debugged — and a Windows
    /// minidump can be opened on Linux. `basename` there returns the whole of
    /// `C:\Windows\System32\kernel32.dll` as the module's name.
    ///
    /// Cutting at both is safe in either direction: a backslash is not a legal
    /// character in a Linux path component, and a forward slash is not one in a
    /// Windows path component.
    pub fn name(self: Module) []const u8 {
        const cut = std.mem.lastIndexOfAny(u8, self.path, "/\\") orelse return self.path;
        return self.path[cut + 1 ..];
    }
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(Module) = .empty,

    pub fn deinit(self: *Registry) void {
        for (self.list.items) |*module| {
            if (module.symbols) |*s| s.deinit();
            if (module.unwind) |*u| u.deinit();
            self.allocator.free(module.path);
        }
        self.list.deinit(self.allocator);
    }

    /// Record a newly loaded image. `path` is copied.
    ///
    /// A base that is already known replaces the old entry rather than being
    /// added beside it: Windows reuses an address once a DLL is unloaded, and two
    /// modules claiming one range would answer with whichever came first.
    pub fn add(
        self: *Registry,
        base: u64,
        size: u64,
        path: []const u8,
        is_main: bool,
    ) !*Module {
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        if (self.indexOf(base)) |index| {
            self.destroy(&self.list.items[index]);
            self.list.items[index] = .{
                .base = base,
                .size = size,
                .path = owned,
                .is_main = is_main,
            };
            return &self.list.items[index];
        }
        try self.list.append(self.allocator, .{
            .base = base,
            .size = size,
            .path = owned,
            .is_main = is_main,
        });
        return &self.list.items[self.list.items.len - 1];
    }

    /// Drop a module on `unload_dll`. Its symbols go with it: answering from the
    /// tables of an image that is no longer mapped is the same class of lie as
    /// answering from a process that has exited.
    pub fn remove(self: *Registry, base: u64) void {
        const index = self.indexOf(base) orelse return;
        self.destroy(&self.list.items[index]);
        _ = self.list.orderedRemove(index);
    }

    fn destroy(self: *Registry, module: *Module) void {
        if (module.symbols) |*s| s.deinit();
        if (module.unwind) |*u| u.deinit();
        self.allocator.free(module.path);
    }

    fn indexOf(self: *const Registry, base: u64) ?usize {
        for (self.list.items, 0..) |module, index| {
            if (module.base == base) return index;
        }
        return null;
    }

    pub fn byBase(self: *Registry, base: u64) ?*Module {
        const index = self.indexOf(base) orelse return null;
        return &self.list.items[index];
    }

    /// The module an address belongs to, or null when no loaded image covers it.
    pub fn forAddress(self: *Registry, address: u64) ?*Module {
        for (self.list.items) |*module| {
            if (module.contains(address)) return module;
        }
        return null;
    }

    pub fn main(self: *Registry) ?*Module {
        for (self.list.items) |*module| {
            if (module.is_main) return module;
        }
        return null;
    }

    /// Modules in load order, main first. Callers iterate this for name lookups,
    /// which is why the order matters: a name defined in both the exe and a DLL
    /// resolves to the exe's, matching what the linker did.
    pub fn all(self: *Registry) []Module {
        return self.list.items;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Modules: an address belongs to the module whose range covers it" {
    var registry: Registry = .{ .allocator = testing.allocator };
    defer registry.deinit();

    _ = try registry.add(0x1_4000_0000, 0x2000, "testee.exe", true);
    _ = try registry.add(0x7ff8_0000_0000, 0x1000, "C:\\Windows\\System32\\kernel32.dll", false);

    try testing.expectEqualStrings("testee.exe", registry.forAddress(0x1_4000_0100).?.name());
    try testing.expectEqualStrings("kernel32.dll", registry.forAddress(0x7ff8_0000_0500).?.name());
    // Both separators, on either host. This used to go through
    // `std.fs.path.basename`, which cuts at the *host's* separator only — so the
    // Windows path above kept its drive letter and directories when the same code
    // was compiled for Linux, and the module list printed one enormous name.
    _ = try registry.add(0x9000, 0x100, "/usr/lib/libc.so.6", false);
    try testing.expectEqualStrings("libc.so.6", registry.forAddress(0x9000).?.name());
    // No separator at all: the whole string is the name, not an empty one.
    _ = try registry.add(0xA000, 0x100, "prog", false);
    try testing.expectEqualStrings("prog", registry.forAddress(0xA000).?.name());
    // A trailing separator has nothing after it. Empty is the honest answer —
    // there is no file name in `/usr/lib/` — and it must not read past the end.
    _ = try registry.add(0xB000, 0x100, "/usr/lib/", false);
    try testing.expectEqualStrings("", registry.forAddress(0xB000).?.name());
    // The first byte is inside; the byte at base+size is the next module's.
    try testing.expect(registry.forAddress(0x1_4000_0000) != null);
    try testing.expect(registry.forAddress(0x1_4000_2000) == null);
    // Between the two, and below the first: nothing may claim these.
    try testing.expect(registry.forAddress(0x1_5000_0000) == null);
    try testing.expect(registry.forAddress(0) == null);
    try testing.expect(registry.main().?.is_main);
}

test "Modules: an unknown size claims nothing" {
    var registry: Registry = .{ .allocator = testing.allocator };
    defer registry.deinit();

    // `SizeOfImage` could not be read. The module is still listed — the base and
    // the path are real — but no address may be attributed to it, because the
    // alternative is naming a function from the wrong image with a straight face.
    const module = try registry.add(0x1_4000_0000, 0, "mystery.dll", false);
    try testing.expect(!module.contains(0x1_4000_0000));
    try testing.expect(registry.forAddress(0x1_4000_0000) == null);
    try testing.expect(registry.byBase(0x1_4000_0000) != null);
}

test "Modules: unloading forgets the module, and a reused base does not duplicate" {
    var registry: Registry = .{ .allocator = testing.allocator };
    defer registry.deinit();

    _ = try registry.add(0x1000, 0x100, "a.dll", false);
    try testing.expectEqual(@as(usize, 1), registry.all().len);

    // Windows hands the same address back out after an unload. Adding on top of a
    // live entry replaces it: two modules over one range would answer with
    // whichever happened to be first in the list.
    _ = try registry.add(0x1000, 0x100, "b.dll", false);
    try testing.expectEqual(@as(usize, 1), registry.all().len);
    try testing.expectEqualStrings("b.dll", registry.forAddress(0x1050).?.name());

    registry.remove(0x1000);
    try testing.expectEqual(@as(usize, 0), registry.all().len);
    try testing.expect(registry.forAddress(0x1050) == null);
    // Unloading something that was never loaded is not an error.
    registry.remove(0xdead);
}

test "Modules: an overflowing range does not wrap around into a match" {
    var registry: Registry = .{ .allocator = testing.allocator };
    defer registry.deinit();

    // A hostile size: base + size overflows u64. `contains` must not wrap and
    // start claiming low addresses.
    _ = try registry.add(std.math.maxInt(u64) - 0xff, 0x1000, "edge.dll", false);
    try testing.expect(registry.forAddress(0) == null);
    try testing.expect(registry.forAddress(0x100) == null);
    try testing.expect(registry.forAddress(std.math.maxInt(u64) - 0x10) != null);
}
