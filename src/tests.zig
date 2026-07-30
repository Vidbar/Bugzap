//! Test root.
//!
//! WHY THIS FILE EXISTS: `zig build test` only runs the test blocks declared in
//! the *root* source file of the compilation. Test blocks in files reached via
//! `@import` are silently skipped — the build still reports success, which is
//! the worst possible failure mode for a test suite. Referencing a file from
//! inside a `test` block is what actually pulls its tests in.
//!
//! So: every file that contains tests must be listed here, or its tests do not
//! run. Adding a file to the tree is not enough.

const builtin = @import("builtin");

test {
    _ = @import("symbols/Symbols.zig");
    _ = @import("symbols/Types.zig");
    _ = @import("symbols/Unwind.zig");
    _ = @import("core/Value.zig");
    _ = @import("core/Expr.zig");
    _ = @import("core/Modules.zig");
    if (builtin.os.tag == .windows) _ = @import("target/Minidump.zig");
    // Platform backend: only compiled where it applies. The Linux half of this
    // only runs under `zig build test-linux`, which cross-compiles this same
    // root and is run with `wsl` — see TESTING.md.
    if (builtin.os.tag == .windows) _ = @import("target/windows.zig");
    if (builtin.os.tag == .linux) _ = @import("target/linux.zig");
    _ = @import("symbols/Elf.zig");
    _ = @import("x86.zig");
    _ = @import("symbols/Dwarf.zig");
    _ = @import("symbols/DwarfInfo.zig");
    _ = @import("symbols/EhFrame.zig");

    // Not for their tests — these have none — but so `zig build test` type-checks
    // them. Without this the unit suite went green while `zig build` failed to
    // compile the actual program, which is a rotten way to find out.
    _ = @import("main.zig");
    _ = @import("dap/Server.zig");
    _ = @import("mcp/Server.zig");
    _ = @import("session/Session.zig");
    _ = @import("core/Debugger.zig");
}
