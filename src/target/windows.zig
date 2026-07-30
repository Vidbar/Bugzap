//! Windows backend: CreateProcessW + Win32 Debug API.
//!
//! Everything OS-specific lives here. The core talks to it through the
//! contract in Target.zig, so a linux.zig can replace this file wholesale.

const std = @import("std");
const win = std.os.windows;
const iface = @import("Target.zig");

const Self = @This();

// ---------------------------------------------------------------------------
// Win32 declarations the standard library doesn't expose.
// This is our little private windows.h.
// ---------------------------------------------------------------------------

const INFINITE: win.DWORD = 0xFFFFFFFF;
const DBG_CONTINUE: win.DWORD = 0x00010002;
const DBG_EXCEPTION_NOT_HANDLED: win.DWORD = 0x80010001;

pub const EXCEPTION_BREAKPOINT: u32 = 0x80000003;
pub const EXCEPTION_SINGLE_STEP: u32 = 0x80000004;

/// TF (trap flag) in EFlags: the CPU raises a single-step exception after
/// executing exactly one instruction.
const TRAP_FLAG: win.DWORD = 0x100;

const CONTEXT_AMD64: win.DWORD = 0x00100000;
const CONTEXT_CONTROL: win.DWORD = CONTEXT_AMD64 | 0x1;
const CONTEXT_INTEGER: win.DWORD = CONTEXT_AMD64 | 0x2;
const CONTEXT_SEGMENTS: win.DWORD = CONTEXT_AMD64 | 0x4;
/// 0x8 is FLOATING_POINT, and it is what fills `FltSave` — including the XMM
/// registers. This was the whole reason floats in registers were unreachable:
/// the flags below used to stop at 0x4, and a context fetched without 0x8
/// returns FltSave as zeroes, which reads exactly like "every float is 0.0".
const CONTEXT_FLOATING_POINT: win.DWORD = CONTEXT_AMD64 | 0x8;
const CONTEXT_FULL: win.DWORD = CONTEXT_CONTROL | CONTEXT_INTEGER | CONTEXT_SEGMENTS | CONTEXT_FLOATING_POINT;
/// NOT part of CONTEXT_FULL. Ask for a context without this and Dr0..Dr7 come
/// back as zero — indistinguishable from "no watchpoints are set".
const CONTEXT_DEBUG_REGISTERS: win.DWORD = CONTEXT_AMD64 | 0x10;

const DebugEventCode = enum(win.DWORD) {
    exception = 1,
    create_thread = 2,
    create_process = 3,
    exit_thread = 4,
    exit_process = 5,
    load_dll = 6,
    unload_dll = 7,
    output_debug_string = 8,
    rip_event = 9,
    _, // non-exhaustive: Windows may send codes we don't know
};

const EXCEPTION_DEBUG_INFO = extern struct {
    ExceptionRecord: win.EXCEPTION_RECORD,
    dwFirstChance: win.DWORD,
};
const CREATE_THREAD_DEBUG_INFO = extern struct {
    hThread: win.HANDLE,
    lpThreadLocalBase: ?*anyopaque,
    lpStartAddress: ?*anyopaque,
};
const CREATE_PROCESS_DEBUG_INFO = extern struct {
    hFile: ?win.HANDLE,
    hProcess: win.HANDLE,
    hThread: win.HANDLE,
    lpBaseOfImage: ?*anyopaque,
    dwDebugInfoFileOffset: win.DWORD,
    nDebugInfoSize: win.DWORD,
    lpThreadLocalBase: ?*anyopaque,
    lpStartAddress: ?*anyopaque,
    lpImageName: ?*anyopaque,
    fUnicode: win.WORD,
};
const EXIT_THREAD_DEBUG_INFO = extern struct { dwExitCode: win.DWORD };
const EXIT_PROCESS_DEBUG_INFO = extern struct { dwExitCode: win.DWORD };
const LOAD_DLL_DEBUG_INFO = extern struct {
    hFile: ?win.HANDLE,
    lpBaseOfDll: ?*anyopaque,
    dwDebugInfoFileOffset: win.DWORD,
    nDebugInfoSize: win.DWORD,
    lpImageName: ?*anyopaque,
    fUnicode: win.WORD,
};
const UNLOAD_DLL_DEBUG_INFO = extern struct { lpBaseOfDll: ?*anyopaque };
const OUTPUT_DEBUG_STRING_INFO = extern struct {
    lpDebugStringData: ?[*]u8,
    fUnicode: win.WORD,
    nDebugStringLength: win.WORD,
};
const RIP_INFO = extern struct { dwError: win.DWORD, dwType: win.DWORD };

/// The C-style tagged union: `dwDebugEventCode` says which union member is
/// valid. No compiler help here — reading the wrong member gives garbage.
const DEBUG_EVENT = extern struct {
    dwDebugEventCode: DebugEventCode,
    dwProcessId: win.DWORD,
    dwThreadId: win.DWORD,
    u: extern union {
        Exception: EXCEPTION_DEBUG_INFO,
        CreateThread: CREATE_THREAD_DEBUG_INFO,
        CreateProcessInfo: CREATE_PROCESS_DEBUG_INFO,
        ExitThread: EXIT_THREAD_DEBUG_INFO,
        ExitProcess: EXIT_PROCESS_DEBUG_INFO,
        LoadDll: LOAD_DLL_DEBUG_INFO,
        UnloadDll: UNLOAD_DLL_DEBUG_INFO,
        DebugString: OUTPUT_DEBUG_STRING_INFO,
        RipInfo: RIP_INFO,
    },
};

extern "kernel32" fn WaitForDebugEventEx(
    lpDebugEvent: *DEBUG_EVENT,
    dwMilliseconds: win.DWORD,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn ContinueDebugEvent(
    dwProcessId: win.DWORD,
    dwThreadId: win.DWORD,
    dwContinueStatus: win.DWORD,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn ReadProcessMemory(
    hProcess: win.HANDLE,
    lpBaseAddress: ?*const anyopaque,
    lpBuffer: [*]u8,
    nSize: usize,
    lpNumberOfBytesRead: ?*usize,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn WriteProcessMemory(
    hProcess: win.HANDLE,
    lpBaseAddress: ?*anyopaque,
    lpBuffer: [*]const u8,
    nSize: usize,
    lpNumberOfBytesWritten: ?*usize,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn FlushInstructionCache(
    hProcess: win.HANDLE,
    lpBaseAddress: ?*const anyopaque,
    dwSize: usize,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetThreadContext(
    hThread: win.HANDLE,
    lpContext: *win.CONTEXT,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn SetThreadContext(
    hThread: win.HANDLE,
    lpContext: *const win.CONTEXT,
) callconv(.winapi) win.BOOL;
/// Injects a thread into the debuggee that executes an `int 3`, so a process
/// that would never stop on its own raises a breakpoint exception we can catch.
extern "kernel32" fn DebugBreakProcess(Process: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn DebugActiveProcessStop(dwProcessId: win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn DebugActiveProcess(dwProcessId: win.DWORD) callconv(.winapi) win.BOOL;
/// Off means the debuggee survives us. On (the default) is why a debugger that
/// exits takes the program it attached to with it.
extern "kernel32" fn DebugSetProcessKillOnExit(KillOnExit: win.BOOL) callconv(.winapi) win.BOOL;
extern "kernel32" fn CreatePipe(
    hReadPipe: *win.HANDLE,
    hWritePipe: *win.HANDLE,
    lpPipeAttributes: ?*win.SECURITY_ATTRIBUTES,
    nSize: win.DWORD,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn SetHandleInformation(
    hObject: win.HANDLE,
    dwMask: win.DWORD,
    dwFlags: win.DWORD,
) callconv(.winapi) win.BOOL;
/// Lets us check for output without blocking, which matters because the
/// debuggee is frozen most of the time and would never fill a blocking read.
extern "kernel32" fn PeekNamedPipe(
    hNamedPipe: win.HANDLE,
    lpBuffer: ?[*]u8,
    nBufferSize: win.DWORD,
    lpBytesRead: ?*win.DWORD,
    lpTotalBytesAvail: ?*win.DWORD,
    lpBytesLeftThisMessage: ?*win.DWORD,
) callconv(.winapi) win.BOOL;

/// Both return the thread's *previous* suspend count, or (DWORD)-1 on failure.
/// The count is what makes these dangerous: they nest, so two suspends need two
/// resumes. `suspendThread`/`resumeThread` below keep the count at 0 or 1.
extern "kernel32" fn SuspendThread(hThread: win.HANDLE) callconv(.winapi) win.DWORD;
extern "kernel32" fn ResumeThread(hThread: win.HANDLE) callconv(.winapi) win.DWORD;
const SUSPEND_FAILED: win.DWORD = 0xFFFF_FFFF;

const HANDLE_FLAG_INHERIT: win.DWORD = 0x1;
const STARTF_USESTDHANDLES: win.DWORD = 0x100;
extern "kernel32" fn TerminateProcess(
    hProcess: win.HANDLE,
    uExitCode: win.UINT,
) callconv(.winapi) win.BOOL;

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

allocator: std.mem.Allocator,
/// Null until CREATE_PROCESS_DEBUG_EVENT arrives. It was `undefined`, so a
/// `deinit` before that first event -- an error on any path between launch and
/// the first waitForEvent -- called TerminateProcess on a garbage handle.
process_handle: ?win.HANDLE,
process_id: u32,
/// Thread id -> thread handle, kept in sync from CREATE/EXIT_THREAD events.
/// We need the handle to read and write registers.
thread_handles: std.AutoHashMapUnmanaged(u32, win.HANDLE),
/// The same thread ids in **creation order**. A hash map's iteration order is
/// unspecified and thread ids are handed out arbitrarily by the OS, so neither
/// would give the stable numbering a user typing `thread 2` needs.
thread_order: std.ArrayList(u32),
/// Threads *we* suspended, so a resume can tell "put this back the way it was"
/// from "leave alone whatever suspended it". Windows suspend counts nest: a
/// stray extra resume would unfreeze a thread someone else froze on purpose.
suspended: std.AutoHashMapUnmanaged(u32, void),
/// The event we last reported: ContinueDebugEvent must name that exact thread.
last_event_pid: u32,
last_event_tid: u32,
running: bool,
/// Text captured from OUTPUT_DEBUG_STRING events, waiting to be handed to
/// `readOutput` alongside the pipe contents.
pending_output: std.ArrayList(u8),
/// Read end of the pipe carrying the debuggee's stdout+stderr. Null when the
/// debuggee shares our console instead (the interactive CLI case).
output_pipe: ?win.HANDLE,
/// False when we attached to a process someone else started. It decides what
/// `deinit` is allowed to do: killing a program the user was already running,
/// because the debugger is shutting down, is not ours to decide.
owns_process: bool = true,
/// Set once `detach` succeeded, so `deinit` does not try to stop debugging a
/// process it is no longer attached to.
detached: bool = false,
/// Where the path of the module in the last `load_dll` event was written. Borrowed
/// by the event and only valid until the next `waitForEvent`, which is exactly
/// what the event's documentation promises.
module_path_buffer: [win.MAX_PATH * 4]u8 = undefined,

pub fn launch(allocator: std.mem.Allocator, exe_path: []const u8, args: []const []const u8) !Self {
    return launchWithOptions(allocator, exe_path, args, false);
}

/// Join a program path and its arguments into the single string CreateProcessW
/// wants, quoting so the child's own parser recovers the arguments intact.
///
/// Joining with plain spaces broke on any path containing one — `C:\Program
/// Files\...` launched as `C:\Program` with `Files\...` as an argument. The
/// rules below are the inverse of `CommandLineToArgvW`, which is what the C
/// runtime uses to rebuild argv:
///
///   - Backslashes are literal, *except* in a run immediately before a quote,
///     where each one must be doubled.
///   - A `"` is escaped as `\"`.
///   - An argument needs quoting when it is empty or contains a space, tab or
///     quote. Quoting when unnecessary is harmless but noisy.
fn buildCommandLine(
    gpa: std.mem.Allocator,
    exe_path: []const u8,
    args: []const []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendProgramPath(gpa, &out, exe_path);
    for (args) |arg| {
        try out.append(gpa, ' ');
        try appendArgument(gpa, &out, arg);
    }
    return out.toOwnedSlice(gpa);
}

/// The program path plays by different rules from the rest: `CommandLineToArgvW`
/// does not apply backslash escaping to argv[0], and neither does the parser
/// CreateProcessW uses to locate the executable. A quoted program path is taken
/// literally up to the closing quote.
///
/// So escaping it like an ordinary argument is wrong: doubling a trailing
/// backslash turned `C:\dir with space\` into `C:\dir with space\\`. Windows
/// paths cannot contain `"`, so quoting is all that is ever needed.
fn appendProgramPath(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    if (std.mem.indexOfAny(u8, path, " \t") == null) return out.appendSlice(gpa, path);
    try out.append(gpa, '"');
    try out.appendSlice(gpa, path);
    try out.append(gpa, '"');
}

fn appendArgument(gpa: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    const needs_quotes = arg.len == 0 or
        std.mem.indexOfAny(u8, arg, " \t\"") != null;
    if (!needs_quotes) return out.appendSlice(gpa, arg);

    try out.append(gpa, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        switch (c) {
            '\\' => {
                // Not emitted yet: whether they need doubling depends on what
                // follows.
                backslashes += 1;
            },
            '"' => {
                // This run of backslashes precedes a quote, so double it, then
                // escape the quote itself.
                try out.appendNTimes(gpa, '\\', backslashes * 2 + 1);
                backslashes = 0;
                try out.append(gpa, '"');
            },
            else => {
                try out.appendNTimes(gpa, '\\', backslashes);
                backslashes = 0;
                try out.append(gpa, c);
            },
        }
    }
    // A trailing run sits right before the closing quote, so it doubles too —
    // otherwise the closing quote would be escaped and the argument would eat
    // everything after it.
    try out.appendNTimes(gpa, '\\', backslashes * 2);
    try out.append(gpa, '"');
}

/// `capture_output` redirects the debuggee's stdout/stderr into a pipe we can
/// read. The CLI leaves it off so the program writes straight to the terminal;
/// the DAP and MCP servers turn it on because they must forward the text.
pub fn launchWithOptions(
    allocator: std.mem.Allocator,
    exe_path: []const u8,
    args: []const []const u8,
    capture_output: bool,
) !Self {
    // Win32 takes ONE command line string, not an argv array.
    const command_line_utf8 = try buildCommandLine(allocator, exe_path, args);
    defer allocator.free(command_line_utf8);

    // Must be UTF-16, zero-terminated, and mutable: CreateProcessW writes
    // into this buffer while parsing it.
    const command_line = std.unicode.wtf8ToWtf16LeAllocZ(allocator, command_line_utf8) catch
        return error.InvalidExePath;
    defer allocator.free(command_line);

    var startup_info = std.mem.zeroes(win.STARTUPINFOW);
    startup_info.cb = @sizeOf(win.STARTUPINFOW);
    var process_information: win.PROCESS.INFORMATION = undefined;

    var read_end: ?win.HANDLE = null;
    var write_end: ?win.HANDLE = null;
    if (capture_output) {
        // The child needs an inheritable write end; our read end must NOT be
        // inheritable or the pipe never reports EOF when the child exits.
        var attributes = std.mem.zeroes(win.SECURITY_ATTRIBUTES);
        attributes.nLength = @sizeOf(win.SECURITY_ATTRIBUTES);
        attributes.bInheritHandle = .TRUE;
        var r: win.HANDLE = undefined;
        var w: win.HANDLE = undefined;
        if (CreatePipe(&r, &w, &attributes, 64 * 1024).toBool()) {
            _ = SetHandleInformation(r, HANDLE_FLAG_INHERIT, 0);
            read_end = r;
            write_end = w;
            startup_info.dwFlags |= STARTF_USESTDHANDLES;
            startup_info.hStdOutput = w;
            startup_info.hStdError = w;
            startup_info.hStdInput = null;
        }
    }
    errdefer if (read_end) |h| win.CloseHandle(h);

    const ok = win.kernel32.CreateProcessW(
        null, // lpApplicationName: taken from the command line
        command_line.ptr,
        null, // process security attributes
        null, // thread security attributes
        // Handle inheritance must be on for the child to receive the pipe.
        if (capture_output) .TRUE else .FALSE,
        .{ .debug_only_this_process = true }, // <- this makes us the debugger
        null, // inherit environment
        null, // inherit current directory
        &startup_info,
        &process_information,
    );
    // Our copy of the write end must go away, otherwise the pipe stays open
    // forever and reads never see end-of-file.
    if (write_end) |h| win.CloseHandle(h);
    if (!ok.toBool()) {
        std.debug.print("CreateProcessW failed: {t}\n", .{win.GetLastError()});
        return error.LaunchFailed;
    }
    // The same handles arrive again via CREATE_PROCESS_DEBUG_EVENT, where we
    // register them; close these copies so they don't leak.
    win.CloseHandle(process_information.hThread);
    win.CloseHandle(process_information.hProcess);

    return .{
        .allocator = allocator,
        .process_handle = null, // set on CREATE_PROCESS_DEBUG_EVENT
        .process_id = process_information.dwProcessId,
        .thread_handles = .empty,
        .thread_order = .empty,
        .suspended = .empty,
        .last_event_pid = process_information.dwProcessId,
        .last_event_tid = process_information.dwThreadId,
        .running = true,
        .pending_output = .empty,
        .output_pipe = read_end,
    };
}

/// Take over a process that is already running.
///
/// `DebugActiveProcess` does far more than register us: the kernel *replays* the
/// process's existence into the event stream. A `CREATE_PROCESS_DEBUG_EVENT`
/// arrives with the exe's base, then one `LOAD_DLL_DEBUG_EVENT` per module
/// already mapped, then one `CREATE_THREAD_DEBUG_EVENT` per existing thread, and
/// finally a breakpoint exception on a thread the kernel injects for the purpose.
///
/// So nothing has to be enumerated by hand. The plan for this phase called for
/// `EnumProcessModules` and `Thread32First` to reconstruct the state; that would
/// have been a second, worse source for information the event stream already
/// delivers — and one that could disagree with it.
///
/// `DebugSetProcessKillOnExit(false)` is what makes attaching non-destructive.
/// The default is *on*: a debugger that exits kills what it attached to, which
/// for an attach-to-running-process feature is the opposite of what anyone wants.
/// It is a per-debugger setting, so it is set here rather than at detach time —
/// by then a crash of ours has already taken the debuggee down.
pub fn attach(allocator: std.mem.Allocator, pid: u32) !Self {
    if (!DebugActiveProcess(pid).toBool()) {
        // The usual reasons: no such pid, another debugger already attached, or
        // the process runs at a level we cannot touch. The OS code says which,
        // and passing it up beats inventing a single generic failure.
        std.debug.print("DebugActiveProcess({d}) failed: {t}\n", .{ pid, win.GetLastError() });
        return error.AttachFailed;
    }
    if (!DebugSetProcessKillOnExit(.FALSE).toBool()) {
        // Refusing to continue: attaching while still holding the power to kill
        // the process on our way out is the destructive version of this feature,
        // and doing it silently would be worse than not attaching.
        _ = DebugActiveProcessStop(pid);
        return error.CannotDisownProcess;
    }

    return .{
        .allocator = allocator,
        .process_handle = null, // arrives with the synthesized create-process event
        .process_id = pid,
        .thread_handles = .empty,
        .thread_order = .empty,
        .suspended = .empty,
        .last_event_pid = pid,
        // No thread yet. `ContinueDebugEvent` needs a real one, which is why the
        // core does not continue until the first event has named it.
        .last_event_tid = 0,
        .running = true,
        .pending_output = .empty,
        // Attaching cannot capture output: the process already owns its handles
        // and its stdout went wherever it went before we arrived.
        .output_pipe = null,
        .owns_process = false,
    };
}

/// Stop debugging and leave the process running.
///
/// The caller must have removed its breakpoints first — a `0xCC` left behind is
/// an int3 in the middle of the program's code with no debugger to catch it, so
/// the process dies the moment it reaches that instruction. That ordering lives
/// in the core, which is what knows about breakpoints; this only lets go.
pub fn detach(self: *Self) !void {
    if (!self.running) return;
    if (!DebugActiveProcessStop(self.process_id).toBool()) return error.DetachFailed;
    self.running = false;
    self.detached = true;
}

/// Where a just-loaded DLL came from, as UTF-8 in `module_path_buffer`.
///
/// Two sources, in this order, because neither is reliable alone:
///
/// 1. `K32GetModuleFileNameExW`, which asks the loader. This works for every
///    module that is actually mapped, which at `load_dll` time is all of them.
/// 2. The event's own `lpImageName` — a pointer *in the debuggee* to a pointer to
///    the string, so it needs two reads. Documented as frequently null, and it is.
///
/// Empty when both fail. An empty path is honest: the module is still registered
/// by base and range, it just has nowhere to look for a .pdb. Inventing a name
/// from the base address would put a plausible file name on the wrong image.
fn modulePath(self: *Self, base: u64, info: LOAD_DLL_DEBUG_INFO) []const u8 {
    if (self.process_handle) |process| {
        var wide: [win.MAX_PATH]u16 = undefined;
        const len = K32GetModuleFileNameExW(process, @ptrFromInt(base), &wide, wide.len);
        if (len > 0 and len <= wide.len) {
            const written = std.unicode.wtf16LeToWtf8(&self.module_path_buffer, wide[0..len]);
            return self.module_path_buffer[0..written];
        }
    }

    const slot = @intFromPtr(info.lpImageName orelse return "");
    var pointer: [8]u8 = undefined;
    self.readMemory(slot, &pointer) catch return "";
    const address = std.mem.readInt(u64, &pointer, .little);
    if (address == 0) return "";

    if (info.fUnicode != 0) {
        var wide: [win.MAX_PATH]u16 = undefined;
        const bytes = self.readStringBytes(address, std.mem.sliceAsBytes(wide[0..]));
        const text = std.mem.sliceTo(wide[0 .. bytes / 2], 0);
        // A slice as long as the read means no terminator was found before the
        // readable memory ran out: the path is incomplete, and a truncated path
        // is a wrong path, not a shorter one.
        if (text.len == bytes / 2) return "";
        const written = std.unicode.wtf16LeToWtf8(&self.module_path_buffer, text);
        return self.module_path_buffer[0..written];
    }
    var narrow: [win.MAX_PATH]u8 = undefined;
    const bytes = self.readStringBytes(address, narrow[0..]);
    const text = std.mem.sliceTo(narrow[0..bytes], 0);
    if (text.len == bytes) return "";
    @memcpy(self.module_path_buffer[0..text.len], text);
    return self.module_path_buffer[0..text.len];
}

/// Read up to `buffer.len` bytes of a string that lives in the debuggee,
/// page by page. A single read of the full buffer fails *entirely* when the
/// string sits near the end of its last mapped page — the loader's path
/// strings regularly do — so each page is read on its own and a failure just
/// ends the string early instead of discarding what was already readable.
/// Returns how many bytes were actually read.
fn readStringBytes(self: *Self, address: u64, buffer: []u8) usize {
    const page_size: u64 = 4096;
    var read: usize = 0;
    while (read < buffer.len) {
        const at = address + read;
        const page_left: usize = @intCast(page_size - (at % page_size));
        const chunk = @min(page_left, buffer.len - read);
        self.readMemory(at, buffer[read..][0..chunk]) catch break;
        read += chunk;
    }
    return read;
}

/// Write a minidump of the debuggee to `path`.
///
/// `MiniDumpWithFullMemory` on purpose. The small default saves the stacks and
/// little else, which is enough for a backtrace and useless for looking at a
/// struct — and "the value is not in the dump" for most of the heap makes the
/// post-mortem session a worse version of itself. Dumps get large; that is the
/// trade, and it is the right way round for a debugger.
pub fn writeDump(self: *Self, path: []const u8) !void {
    const process = self.process_handle orelse return error.ProcessNotStarted;

    var wide_buffer: [win.MAX_PATH * 2]u16 = undefined;
    const wide_len = std.unicode.wtf8ToWtf16Le(&wide_buffer, path) catch return error.InvalidPath;
    if (wide_len + 1 > wide_buffer.len) return error.InvalidPath;
    wide_buffer[wide_len] = 0;

    const file = CreateFileW(
        wide_buffer[0..wide_len :0].ptr,
        GENERIC_WRITE,
        0,
        null,
        CREATE_ALWAYS,
        0,
        null,
    );
    if (file == INVALID_HANDLE_VALUE) return error.CannotCreateDump;
    defer win.CloseHandle(file);

    const MiniDumpWithFullMemory: win.DWORD = 0x2;
    if (!MiniDumpWriteDump(
        process,
        self.process_id,
        file,
        MiniDumpWithFullMemory,
        null,
        null,
        null,
    ).toBool()) return error.DumpWriteFailed;
}

extern "dbghelp" fn MiniDumpWriteDump(
    hProcess: win.HANDLE,
    ProcessId: win.DWORD,
    hFile: win.HANDLE,
    DumpType: win.DWORD,
    ExceptionParam: ?*anyopaque,
    UserStreamParam: ?*anyopaque,
    CallbackParam: ?*anyopaque,
) callconv(.winapi) win.BOOL;

extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: win.DWORD,
    dwShareMode: win.DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: win.DWORD,
    dwFlagsAndAttributes: win.DWORD,
    hTemplateFile: ?win.HANDLE,
) callconv(.winapi) win.HANDLE;

const GENERIC_WRITE: win.DWORD = 0x4000_0000;
const CREATE_ALWAYS: win.DWORD = 2;
const INVALID_HANDLE_VALUE: win.HANDLE = @ptrFromInt(std.math.maxInt(usize));

/// Path of the process's own image, asked of the loader.
///
/// Needed because attaching gets no command line: the exe path is where the .pdb
/// is looked for, and on attach the only source for it is the OS. Shares
/// `module_path_buffer` with `modulePath` under the same rule — valid until the
/// next event — and the core copies it straight into the module registry.
pub fn mainImagePath(self: *Self) []const u8 {
    const process = self.process_handle orelse return "";
    var wide: [win.MAX_PATH]u16 = undefined;
    const len = K32GetModuleFileNameExW(process, null, &wide, wide.len);
    if (len == 0 or len > wide.len) return "";
    const written = std.unicode.wtf16LeToWtf8(&self.module_path_buffer, wide[0..len]);
    return self.module_path_buffer[0..written];
}

extern "kernel32" fn K32GetModuleFileNameExW(
    hProcess: win.HANDLE,
    hModule: ?win.HMODULE,
    lpFilename: [*]u16,
    nSize: win.DWORD,
) callconv(.winapi) win.DWORD;

/// Read an OutputDebugString payload out of the debuggee and queue it with the
/// rest of its output.
fn captureDebugString(self: *Self, info: OUTPUT_DEBUG_STRING_INFO) !void {
    const address = @intFromPtr(info.lpDebugStringData orelse return);
    if (info.nDebugStringLength == 0) return;
    // The length counts bytes for the A variant and UTF-16 code units for W.
    const count = @min(@as(usize, info.nDebugStringLength), 8192);

    if (info.fUnicode != 0) {
        // Allocated as u16 rather than reinterpreted from a byte buffer: a
        // []u8 from the allocator is only 1-aligned, and casting that to
        // []u16 is a compile error.
        const units = try self.allocator.alloc(u16, count);
        defer self.allocator.free(units);
        try self.readMemory(address, std.mem.sliceAsBytes(units));
        const utf8 = try std.unicode.wtf16LeToWtf8Alloc(self.allocator, units);
        defer self.allocator.free(utf8);
        try self.pending_output.appendSlice(self.allocator, std.mem.sliceTo(utf8, 0));
    } else {
        const raw = try self.allocator.alloc(u8, count);
        defer self.allocator.free(raw);
        try self.readMemory(address, raw);
        try self.pending_output.appendSlice(self.allocator, std.mem.sliceTo(raw, 0));
    }
}

/// Drain whatever the debuggee has written so far. Never blocks: returns an
/// empty slice when there's nothing pending, which is the normal case while
/// the process sits stopped at a breakpoint.
pub fn readOutput(self: *Self, buffer: []u8) usize {
    // Queued OutputDebugString text first: it arrived through the event stream
    // rather than the pipe, but callers should not have to care.
    if (self.pending_output.items.len > 0) {
        const n = @min(buffer.len, self.pending_output.items.len);
        @memcpy(buffer[0..n], self.pending_output.items[0..n]);
        self.pending_output.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }
    const pipe = self.output_pipe orelse return 0;
    var available: win.DWORD = 0;
    if (!PeekNamedPipe(pipe, null, 0, null, &available, null).toBool()) return 0;
    if (available == 0) return 0;

    var read: usize = 0;
    const want = @min(buffer.len, available);
    const ok = ReadProcessMemoryFile(pipe, buffer.ptr, want, &read);
    return if (ok) read else 0;
}

/// Plain ReadFile, named to avoid confusion with debuggee memory reads.
fn ReadProcessMemoryFile(handle: win.HANDLE, buffer: [*]u8, len: usize, out: *usize) bool {
    var read: win.DWORD = 0;
    const ok = ReadFile(handle, buffer, @intCast(len), &read, null);
    out.* = read;
    return ok.toBool();
}

extern "kernel32" fn ReadFile(
    hFile: win.HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: win.DWORD,
    lpNumberOfBytesRead: ?*win.DWORD,
    lpOverlapped: ?*anyopaque,
) callconv(.winapi) win.BOOL;

pub fn deinit(self: *Self) void {
    if (self.running) {
        // A process we started is ours to clean up: kill it rather than leave an
        // orphan stopped at a breakpoint with nobody to continue it.
        //
        // A process we *attached* to is not. The user was running it before we
        // showed up, and terminating it because the debugger is going away would
        // be the destructive version of attach. Let go and leave it running.
        //
        // The handle may still be null: a launched process is created suspended
        // and we only receive its handle with the first debug event, so anything
        // that fails in between lands here with nothing to terminate. Detaching
        // still applies — that only needs the pid.
        if (self.owns_process) {
            if (self.process_handle) |handle| _ = TerminateProcess(handle, 1);
        }
        if (!self.detached) _ = DebugActiveProcessStop(self.process_id);
    }
    if (self.output_pipe) |h| win.CloseHandle(h);
    // Thread handles from debug events belong to the system: it closes them
    // when we continue past EXIT_THREAD/EXIT_PROCESS. Closing them ourselves
    // would be a double close.
    self.pending_output.deinit(self.allocator);
    self.thread_handles.deinit(self.allocator);
    self.thread_order.deinit(self.allocator);
    self.suspended.deinit(self.allocator);
}

extern "kernel32" fn SetConsoleCtrlHandler(
    HandlerRoutine: ?*const fn (win.DWORD) callconv(.winapi) win.BOOL,
    Add: win.BOOL,
) callconv(.winapi) win.BOOL;

/// Where the console handler leaves word that ^C was pressed.
///
/// A global because the handler's signature is fixed by Windows and carries no
/// context of its own. One debugger per process, so one slot is enough — and
/// making it a slot rather than a bool means the core still owns the flag and
/// this file only knows where to poke it.
var console_interrupt_flag: ?*std.atomic.Value(bool) = null;

fn consoleCtrlHandler(ctrl_type: win.DWORD) callconv(.winapi) win.BOOL {
    // 0 is CTRL_C_EVENT, 1 is CTRL_BREAK_EVENT. The others (close, logoff,
    // shutdown) are the system taking the process away, and pretending to
    // handle those would only delay an exit that is going to happen anyway.
    if (ctrl_type != 0 and ctrl_type != 1) return .FALSE;
    if (console_interrupt_flag) |flag| flag.store(true, .release);
    // TRUE means handled: without it Windows runs the default handler and kills
    // the debugger, taking the session and the debuggee's state with it.
    return .TRUE;
}

pub fn catchConsoleInterrupt(flag: *std.atomic.Value(bool)) void {
    console_interrupt_flag = flag;
    // Best effort. A debugger with no console — driven over a pipe — has nothing
    // to install into, and that is not a reason to refuse to start.
    _ = SetConsoleCtrlHandler(consoleCtrlHandler, .TRUE);
}

/// Break a running debuggee into the debugger.
///
/// Windows does this by creating a thread inside the process whose only job is
/// to execute `int 3`. Two consequences the core has to know about: the stop
/// lands on a thread that is not one of the program's own, and it arrives as an
/// ordinary `EXCEPTION_BREAKPOINT` at an address no breakpoint was ever planted
/// at — so it can only be recognised by having asked for it.
pub fn interrupt(self: *Self) !void {
    const process = self.process_handle orelse return error.ProcessNotStarted;
    if (!DebugBreakProcess(process).toBool()) return error.InterruptFailed;
}

pub fn waitForEvent(self: *Self, timeout_ms: ?u32) !?iface.DebugEvent {
    var event: DEBUG_EVENT = undefined;
    if (!WaitForDebugEventEx(&event, timeout_ms orelse INFINITE).toBool()) {
        // A timeout is not a failure: nothing has happened yet. Windows says so
        // with ERROR_SEM_TIMEOUT specifically, and telling it apart from a real
        // failure matters — reporting "wait failed" for a program that is simply
        // still working would end the session over nothing.
        if (win.GetLastError() == .SEM_TIMEOUT) return null;
        std.debug.print("WaitForDebugEventEx failed: {t}\n", .{win.GetLastError()});
        return error.WaitForEventFailed;
    }
    self.last_event_pid = event.dwProcessId;
    self.last_event_tid = event.dwThreadId;

    // Translate from the unsafe C union into our safe tagged union.
    switch (event.dwDebugEventCode) {
        .create_process => {
            const info = event.u.CreateProcessInfo;
            self.process_handle = info.hProcess;
            try self.registerThread(event.dwThreadId, info.hThread);
            if (info.hFile) |f| win.CloseHandle(f);
            return .{ .process_created = .{
                .pid = event.dwProcessId,
                .base_address = @intFromPtr(info.lpBaseOfImage),
            } };
        },
        .exit_process => {
            self.running = false;
            return .{ .process_exited = .{ .exit_code = event.u.ExitProcess.dwExitCode } };
        },
        .create_thread => {
            try self.registerThread(event.dwThreadId, event.u.CreateThread.hThread);
            return .{ .thread_created = .{ .tid = event.dwThreadId } };
        },
        .exit_thread => {
            // Windows closes the thread handle for us after we continue.
            self.forgetThread(event.dwThreadId);
            return .{ .thread_exited = .{ .tid = event.dwThreadId } };
        },
        .load_dll => {
            const info = event.u.LoadDll;
            if (info.hFile) |f| win.CloseHandle(f);
            const base = @intFromPtr(info.lpBaseOfDll);
            return .{ .module_loaded = .{
                .base_address = base,
                .path = self.modulePath(base, info),
            } };
        },
        .unload_dll => {
            return .{ .module_unloaded = .{ .base_address = @intFromPtr(event.u.UnloadDll.lpBaseOfDll) } };
        },
        .output_debug_string => {
            // OutputDebugStringA/W is how a Windows program talks to its
            // debugger, and Zig's panic handler is one caller. Dropping it lost
            // exactly the message you most want when something goes wrong.
            //
            // The text joins the debuggee's other output rather than riding on
            // the event, so there is no slice to keep alive across the next
            // wait, and every consumer already drains that path.
            self.captureDebugString(event.u.DebugString) catch {};
            return .{ .output_string = &.{} };
        },
        .exception => {
            const info = event.u.Exception;
            return .{ .exception = .{
                .tid = event.dwThreadId,
                .address = @intFromPtr(info.ExceptionRecord.ExceptionAddress),
                .code = info.ExceptionRecord.ExceptionCode,
                .first_chance = info.dwFirstChance != 0,
            } };
        },
        .rip_event => return error.RipEvent, // internal debuggee failure; very rare
        _ => return .{ .output_string = "" }, // unknown code: ignore it
    }
}

pub fn resumeExecution(self: *Self, handled: bool) !void {
    const status = if (handled) DBG_CONTINUE else DBG_EXCEPTION_NOT_HANDLED;
    if (!ContinueDebugEvent(self.last_event_pid, self.last_event_tid, status).toBool()) {
        std.debug.print("ContinueDebugEvent failed: {t}\n", .{win.GetLastError()});
        return error.ResumeFailed;
    }
}

/// Fails rather than reaching the OS with a null handle: memory access before
/// the process handle arrives is a bug in the caller, and a named error points
/// at it far better than an access violation would.
fn liveProcess(self: *Self) !win.HANDLE {
    return self.process_handle orelse error.ProcessNotStarted;
}

pub fn readMemory(self: *Self, address: u64, buffer: []u8) !void {
    // A request for zero bytes is already satisfied. `ReadProcessMemory` reports
    // failure for it, and passing that up says "this address is unreadable" about
    // an address that may be perfectly fine — a false diagnosis about memory,
    // which is exactly the kind of answer that sends someone after the wrong bug.
    if (buffer.len == 0) return;
    var read: usize = 0;
    const ok = ReadProcessMemory(
        try self.liveProcess(),
        @ptrFromInt(address),
        buffer.ptr,
        buffer.len,
        &read,
    );
    if (!ok.toBool() or read != buffer.len) return error.ReadMemoryFailed;
}

pub fn writeMemory(self: *Self, address: u64, bytes: []const u8) !void {
    const handle = try self.liveProcess();
    var written: usize = 0;
    const ok = WriteProcessMemory(
        handle,
        @ptrFromInt(address),
        bytes.ptr,
        bytes.len,
        &written,
    );
    if (!ok.toBool() or written != bytes.len) return error.WriteMemoryFailed;
    // We may have patched code; the CPU could still hold the old bytes.
    _ = FlushInstructionCache(handle, @ptrFromInt(address), bytes.len);
}

fn threadHandle(self: *Self, tid: u32) !win.HANDLE {
    return self.thread_handles.get(tid) orelse error.UnknownThread;
}

fn registerThread(self: *Self, tid: u32, handle: win.HANDLE) !void {
    // A tid can be reused after a thread exits, so guard against listing the
    // same one twice rather than assuming the OS never repeats itself.
    const previous = try self.thread_handles.fetchPut(self.allocator, tid, handle);
    if (previous == null)
        try self.thread_order.append(self.allocator, tid);
}

fn forgetThread(self: *Self, tid: u32) void {
    _ = self.thread_handles.remove(tid);
    // Dropped without resuming: the thread is gone, and its handle is about to
    // be closed by the system when we continue past the event.
    _ = self.suspended.remove(tid);
    for (self.thread_order.items, 0..) |other, i| {
        if (other == tid) {
            _ = self.thread_order.orderedRemove(i); // ordered: creation order is the point
            break;
        }
    }
}

/// Live thread ids, in creation order. Caller owns the slice.
pub fn threads(self: *Self, allocator: std.mem.Allocator) ![]u32 {
    return allocator.dupe(u32, self.thread_order.items);
}

/// Freeze a thread. Idempotent on purpose: the suspend count nests, and a
/// second `SuspendThread` would need a second resume to undo — a leak that
/// shows up as a thread that never runs again, long after the cause.
pub fn suspendThread(self: *Self, tid: u32) !void {
    const handle = try self.threadHandle(tid);
    if (self.suspended.contains(tid)) return;
    if (SuspendThread(handle) == SUSPEND_FAILED) return error.SuspendThreadFailed;
    errdefer _ = ResumeThread(handle);
    try self.suspended.put(self.allocator, tid, {});
}

/// Undo our own suspend. A thread we did not suspend is left alone: resuming
/// it would decrement a count someone else owns.
pub fn resumeThread(self: *Self, tid: u32) !void {
    if (!self.suspended.contains(tid)) return;
    const handle = try self.threadHandle(tid);
    _ = self.suspended.remove(tid);
    if (ResumeThread(handle) == SUSPEND_FAILED) return error.ResumeThreadFailed;
}

fn fetchContext(self: *Self, tid: u32) !win.CONTEXT {
    var ctx = std.mem.zeroes(win.CONTEXT);
    ctx.ContextFlags = CONTEXT_FULL;
    if (!GetThreadContext(try self.threadHandle(tid), &ctx).toBool())
        return error.GetContextFailed;
    return ctx;
}

fn xmmFromContext(c: *const win.CONTEXT) [16]u128 {
    var out: [16]u128 = undefined;
    for (&c.DUMMYUNIONNAME.FltSave.XmmRegisters, 0..) |r, i| {
        // M128A declares High as *signed*; bitcast rather than intCast, which
        // would trap on any negative-looking high half.
        out[i] = (@as(u128, @as(u64, @bitCast(r.High))) << 64) | r.Low;
    }
    return out;
}

pub fn getRegisters(self: *Self, tid: u32) !iface.Registers {
    const c = try self.fetchContext(tid);
    return .{
        .xmm = xmmFromContext(&c),
        .rip = c.Rip,
        .rsp = c.Rsp,
        .rbp = c.Rbp,
        .rax = c.Rax,
        .rbx = c.Rbx,
        .rcx = c.Rcx,
        .rdx = c.Rdx,
        .rsi = c.Rsi,
        .rdi = c.Rdi,
        .r8 = c.R8,
        .r9 = c.R9,
        .r10 = c.R10,
        .r11 = c.R11,
        .r12 = c.R12,
        .r13 = c.R13,
        .r14 = c.R14,
        .r15 = c.R15,
        .eflags = c.EFlags,
    };
}

pub fn setRegisters(self: *Self, tid: u32, regs: iface.Registers) !void {
    // Read-modify-write: CONTEXT holds far more than we model, and we must
    // not clobber the parts we don't touch (FPU/SSE state, segments...).
    var c = try self.fetchContext(tid);
    c.Rip = regs.rip;
    c.Rsp = regs.rsp;
    c.Rbp = regs.rbp;
    c.Rax = regs.rax;
    c.Rbx = regs.rbx;
    c.Rcx = regs.rcx;
    c.Rdx = regs.rdx;
    c.Rsi = regs.rsi;
    c.Rdi = regs.rdi;
    c.R8 = regs.r8;
    c.R9 = regs.r9;
    c.R10 = regs.r10;
    c.R11 = regs.r11;
    c.R12 = regs.r12;
    c.R13 = regs.r13;
    c.R14 = regs.r14;
    c.R15 = regs.r15;
    c.EFlags = @truncate(regs.eflags);
    // Null means the caller never had trustworthy XMM values (an unwound
    // frame's register set, say) — leave the thread's own state alone rather
    // than writing zeroes over it.
    if (regs.xmm) |xmm| {
        for (&c.DUMMYUNIONNAME.FltSave.XmmRegisters, xmm) |*slot, value| {
            slot.Low = @truncate(value);
            slot.High = @bitCast(@as(u64, @truncate(value >> 64)));
        }
    }
    if (!SetThreadContext(try self.threadHandle(tid), &c).toBool())
        return error.SetContextFailed;
}

// ---------------------------------------------------------------------------
// Hardware watchpoints (Dr0-Dr3)
// ---------------------------------------------------------------------------

/// The hardware watches 1, 2, 4 or 8 bytes, and the address must be aligned to
/// that width. Returns the width to program, or null if the request cannot be
/// expressed at all.
///
/// Rounds **up** when the variable's size is not a legal width: covering a byte
/// too many can produce a spurious stop, which the user sees and can explain,
/// while covering too few would silently miss the write they asked to catch.
/// In a debugger that trade is not close.
fn watchLength(address: u64, size: u8) ?u8 {
    if (size == 0 or size > 8) return null;
    var width: u8 = 1;
    while (width < size) width *= 2; // 1, 2, 4, 8
    return if (address % width == 0) width else null;
}

/// LEN field encoding. Note that 4 and 8 are **not** in numeric order: 8 bytes
/// is 0b10 and 4 bytes is 0b11. Getting this backwards watches the wrong span
/// and is not visible in any other way.
fn encodeLength(width: u8) ?u2 {
    return switch (width) {
        1 => 0b00,
        2 => 0b01,
        8 => 0b10,
        4 => 0b11,
        else => null,
    };
}

/// Rewrite one slot's fields in Dr7, leaving the other three alone.
///
/// Layout: the local-enable bits are L0..L3 at bit 0, 2, 4, 6 (the odd bits are
/// the global ones, which need the task switch flag and are not used here).
/// From bit 16 each slot has a 4-bit group: R/W in the low two bits, LEN in the
/// high two.
fn encodeDr7(current: u64, slot: u2, watch: ?iface.Watch) ?u64 {
    const enable_shift: u6 = @as(u6, slot) * 2;
    const field_shift: u6 = 16 + @as(u6, slot) * 4;

    // Clear first, so disabling is just "write no new bits".
    var dr7 = current & ~(@as(u64, 1) << enable_shift);
    dr7 &= ~(@as(u64, 0b1111) << field_shift);

    const w = watch orelse return dr7;
    const width = watchLength(w.address, w.size) orelse return null;
    const len_bits: u64 = encodeLength(width) orelse return null;
    const rw_bits: u64 = switch (w.kind) {
        .write => 0b01,
        .read_write => 0b11,
    };
    return dr7 | (@as(u64, 1) << enable_shift) | ((rw_bits | (len_bits << 2)) << field_shift);
}

/// Which watchpoint fired, from Dr6's B0..B3. Bit 14 (BS) means an ordinary
/// single step and is deliberately not consulted: that is what the trap flag
/// already tells us.
fn firedSlot(dr6: u64) ?u2 {
    for (0..4) |i| {
        if (dr6 & (@as(u64, 1) << @intCast(i)) != 0) return @intCast(i);
    }
    return null;
}

/// CONTEXT_FULL does **not** include the debug registers: ask with it and
/// Dr0..Dr7 come back as zero, which reads exactly like "no watchpoints set".
fn fetchDebugContext(self: *Self, tid: u32) !win.CONTEXT {
    var ctx = std.mem.zeroes(win.CONTEXT);
    ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    if (!GetThreadContext(try self.threadHandle(tid), &ctx).toBool())
        return error.GetContextFailed;
    return ctx;
}

/// Program (or clear, with `watch = null`) one slot on one thread.
pub fn setWatchpoint(self: *Self, tid: u32, slot: u2, watch: ?iface.Watch) !void {
    var ctx = try self.fetchDebugContext(tid);
    const dr7 = encodeDr7(ctx.Dr7, slot, watch) orelse return error.WatchpointNotExpressible;
    const address = if (watch) |w| w.address else 0;
    switch (slot) {
        0 => ctx.Dr0 = address,
        1 => ctx.Dr1 = address,
        2 => ctx.Dr2 = address,
        3 => ctx.Dr3 = address,
    }
    ctx.Dr7 = dr7;
    // Stale hit bits would be reported as a fresh hit by the next event.
    ctx.Dr6 = 0;
    ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
    if (!SetThreadContext(try self.threadHandle(tid), &ctx).toBool())
        return error.SetContextFailed;
}

/// Which watchpoint just fired on this thread, clearing the status as we go.
/// The CPU never clears Dr6 by itself, so leaving it set would make every later
/// single step look like the same watchpoint firing again.
pub fn watchpointHit(self: *Self, tid: u32) !?u2 {
    var ctx = try self.fetchDebugContext(tid);
    const slot = firedSlot(ctx.Dr6);
    if (ctx.Dr6 != 0) {
        ctx.Dr6 = 0;
        ctx.ContextFlags = CONTEXT_DEBUG_REGISTERS;
        if (!SetThreadContext(try self.threadHandle(tid), &ctx).toBool())
            return error.SetContextFailed;
    }
    return slot;
}

pub fn setSingleStep(self: *Self, tid: u32, enabled: bool) !void {
    var c = try self.fetchContext(tid);
    c.EFlags = if (enabled) c.EFlags | TRAP_FLAG else c.EFlags & ~TRAP_FLAG;
    if (!SetThreadContext(try self.threadHandle(tid), &c).toBool())
        return error.SetContextFailed;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectCommandLine(expected: []const u8, exe: []const u8, args: []const []const u8) !void {
    const line = try buildCommandLine(testing.allocator, exe, args);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings(expected, line);
}

test "buildCommandLine: plain arguments are passed through" {
    try expectCommandLine("prog.exe", "prog.exe", &.{});
    try expectCommandLine("prog.exe a b", "prog.exe", &.{ "a", "b" });
    try expectCommandLine(
        "C:\\bin\\prog.exe --flag=1",
        "C:\\bin\\prog.exe",
        &.{"--flag=1"},
    );
}

test "buildCommandLine: paths with spaces are quoted" {
    // The bug this fixes: joining with plain spaces launched
    // `C:\Program Files\app.exe` as the program `C:\Program`.
    try expectCommandLine(
        "\"C:\\Program Files\\app.exe\"",
        "C:\\Program Files\\app.exe",
        &.{},
    );
    try expectCommandLine(
        "\"C:\\Program Files\\app.exe\" \"my file.txt\"",
        "C:\\Program Files\\app.exe",
        &.{"my file.txt"},
    );
    // A tab counts as a separator too.
    try expectCommandLine("\"a\tb\"", "a\tb", &.{});
}

test "buildCommandLine: an empty argument survives as an empty argument" {
    // Without quotes it would vanish, silently shifting every later argument.
    try expectCommandLine("prog.exe \"\"", "prog.exe", &.{""});
    try expectCommandLine("prog.exe \"\" x", "prog.exe", &.{ "", "x" });
}

test "buildCommandLine: the program path is quoted but never escaped" {
    // argv[0] plays by different rules: no backslash escaping. Doubling a
    // trailing backslash here produced `C:\dir with space\\` in the child.
    try expectCommandLine("C:\\a\\b\\c", "C:\\a\\b\\c", &.{});
    try expectCommandLine("\"C:\\a b\\c\"", "C:\\a b\\c", &.{});
    try expectCommandLine("\"C:\\dir with space\\\"", "C:\\dir with space\\", &.{});
}

test "buildCommandLine: backslashes in arguments only double before a quote" {
    // Ordinary backslashes stay literal, or the child sees C:\\dir\\file.
    try expectCommandLine("p a\\b\\c", "p", &.{"a\\b\\c"});
    // Quoted for the space, backslashes still literal.
    try expectCommandLine("p \"a b\\c\"", "p", &.{"a b\\c"});
    // A trailing run sits against the closing quote, so it doubles; otherwise
    // it would escape that quote and swallow the rest of the line.
    try expectCommandLine("p \"a b\\\\\"", "p", &.{"a b\\"});
    try expectCommandLine("p \"a b\\\\\\\\\"", "p", &.{"a b\\\\"});
}

test "buildCommandLine: quotes in arguments are escaped" {
    try expectCommandLine("p \"say \\\"hi\\\"\"", "p", &.{"say \"hi\""});
    // A quote with no space still forces quoting, or the child would see the
    // quote as a delimiter.
    try expectCommandLine("p \"a\\\"b\"", "p", &.{"a\"b"});
    // Backslashes immediately before a quote double, and the quote is escaped.
    try expectCommandLine("p \"a\\\\\\\"b\"", "p", &.{"a\\\"b"});
}

test "buildCommandLine: round-trips through the Windows argv parser" {
    // The real contract is not the exact spelling but that the child recovers
    // the same argument vector. Check it against the OS parser itself.
    const gpa = testing.allocator;
    const cases = [_][]const []const u8{
        &.{ "prog.exe", "simple" },
        &.{ "C:\\Program Files\\app.exe", "my file.txt" },
        &.{ "prog.exe", "", "after empty" },
        &.{ "prog.exe", "trailing\\", "quote\"inside" },
        &.{ "prog.exe", "a\\\\b", "c\\\\\"d" },
        &.{ "C:\\dir with space\\", "x" },
    };
    for (cases) |case| {
        const line = try buildCommandLine(gpa, case[0], case[1..]);
        defer gpa.free(line);
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, line);
        defer gpa.free(wide);

        var count: c_int = 0;
        const argv = CommandLineToArgvW(wide.ptr, &count) orelse return error.ParseFailed;
        defer _ = LocalFree(@ptrCast(argv));

        try testing.expectEqual(@as(c_int, @intCast(case.len)), count);
        for (case, 0..) |want, i| {
            const got_wide = std.mem.span(argv[i]);
            const got = try std.unicode.wtf16LeToWtf8Alloc(gpa, got_wide);
            defer gpa.free(got);
            try testing.expectEqualStrings(want, got);
        }
    }
}

test "watchLength rounds up to a legal width, or refuses" {
    // Exact widths pass through.
    try testing.expectEqual(@as(?u8, 1), watchLength(0x1001, 1));
    try testing.expectEqual(@as(?u8, 2), watchLength(0x1002, 2));
    try testing.expectEqual(@as(?u8, 4), watchLength(0x1004, 4));
    try testing.expectEqual(@as(?u8, 8), watchLength(0x1008, 8));

    // Odd sizes round up rather than down: missing the write we were asked to
    // catch is the failure that costs an afternoon.
    try testing.expectEqual(@as(?u8, 4), watchLength(0x1004, 3));
    try testing.expectEqual(@as(?u8, 8), watchLength(0x1008, 5));
    try testing.expectEqual(@as(?u8, 8), watchLength(0x1008, 7));

    // Alignment is a hardware rule, and it applies to the *rounded* width: a
    // 3-byte variable at 0x1002 needs a 4-byte watch that 0x1002 cannot hold.
    try testing.expectEqual(@as(?u8, null), watchLength(0x1002, 3));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1001, 2));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1004, 8));

    // Hostile sizes: nothing to watch, and more than the hardware can cover.
    try testing.expectEqual(@as(?u8, null), watchLength(0x1000, 0));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1000, 9));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1000, 255));
}

test "encodeDr7 places the enable, type and length bits per slot" {
    // Slot 0, 4-byte write watch: L0 set, R/W0 = 01, LEN0 = 11.
    const w: iface.Watch = .{ .address = 0x1004, .size = 4, .kind = .write };
    const dr7 = encodeDr7(0, 0, w).?;
    try testing.expectEqual(@as(u64, 1), dr7 & 0b1); // L0
    try testing.expectEqual(@as(u64, 0b1101), (dr7 >> 16) & 0b1111); // LEN|RW

    // Slot 3 lands 6 bits further along for the enable and 12 for the fields.
    const three = encodeDr7(0, 3, w).?;
    try testing.expectEqual(@as(u64, 1), (three >> 6) & 0b1);
    try testing.expectEqual(@as(u64, 0b1101), (three >> 28) & 0b1111);
    try testing.expectEqual(@as(u64, 0), three & 0b1); // slot 0 untouched

    // read_write is 11, and an 8-byte length is 0b10 — not 0b11, which is 4.
    // Swapping those two watches the wrong span and shows up nowhere else.
    const eight: iface.Watch = .{ .address = 0x1008, .size = 8, .kind = .read_write };
    try testing.expectEqual(@as(u64, 0b1011), (encodeDr7(0, 0, eight).? >> 16) & 0b1111);
}

test "encodeDr7 clears one slot without disturbing the others" {
    const a: iface.Watch = .{ .address = 0x2000, .size = 8, .kind = .read_write };
    const b: iface.Watch = .{ .address = 0x3000, .size = 1, .kind = .write };
    var dr7 = encodeDr7(0, 0, a).?;
    dr7 = encodeDr7(dr7, 1, b).?;

    const after = encodeDr7(dr7, 0, null).?;
    try testing.expectEqual(@as(u64, 0), after & 0b1); // slot 0 disabled
    try testing.expectEqual(@as(u64, 0), (after >> 16) & 0b1111); // and its fields cleared
    try testing.expectEqual(@as(u64, 1), (after >> 2) & 0b1); // slot 1 still enabled
    try testing.expectEqual(@as(u64, 0b0001), (after >> 20) & 0b1111); // and unchanged
}

test "encodeDr7 refuses a watch the hardware cannot express" {
    // Would otherwise be programmed as *some* length, silently watching the
    // wrong bytes.
    try testing.expect(encodeDr7(0, 0, .{ .address = 0x1001, .size = 4, .kind = .write }) == null);
    try testing.expect(encodeDr7(0, 0, .{ .address = 0x1000, .size = 0, .kind = .write }) == null);
    try testing.expect(encodeDr7(0, 0, .{ .address = 0x1000, .size = 16, .kind = .write }) == null);
}

test "firedSlot reads B0..B3 and ignores the single-step bit" {
    try testing.expectEqual(@as(?u2, null), firedSlot(0));
    try testing.expectEqual(@as(?u2, 0), firedSlot(0b0001));
    try testing.expectEqual(@as(?u2, 2), firedSlot(0b0100));
    try testing.expectEqual(@as(?u2, 3), firedSlot(0b1000));
    // BS (bit 14) is set on every ordinary single step. Reading it as a
    // watchpoint hit would report a data breakpoint on every `stepi`.
    try testing.expectEqual(@as(?u2, null), firedSlot(1 << 14));
    try testing.expectEqual(@as(?u2, 1), firedSlot((1 << 14) | 0b0010));
    // Windows leaves reserved high bits set in Dr6; they are not slots.
    try testing.expectEqual(@as(?u2, null), firedSlot(0xffff_0ff0));
}

/// A `Self` with nothing but the thread bookkeeping filled in. `running` is
/// false so `deinit` does not try to terminate a process that never existed.
fn testTarget(gpa: std.mem.Allocator) Self {
    return .{
        .allocator = gpa,
        .process_handle = null,
        .process_id = 0,
        .thread_handles = .empty,
        .thread_order = .empty,
        .suspended = .empty,
        .last_event_pid = 0,
        .last_event_tid = 0,
        .running = false,
        .pending_output = .empty,
        .output_pipe = null,
    };
}

test "threads are listed in creation order, not hash or id order" {
    // Ids chosen so that hash order and numeric order both differ from
    // creation order: a list that happens to come out sorted would pass a
    // fixture where those coincide.
    const gpa = testing.allocator;
    var target = testTarget(gpa);
    defer target.deinit();

    const fake: win.HANDLE = @ptrFromInt(0x1000); // never passed to the OS
    try target.registerThread(900, fake);
    try target.registerThread(100, fake);
    try target.registerThread(500, fake);
    try target.registerThread(700, fake);

    {
        const list = try target.threads(gpa);
        defer gpa.free(list);
        try testing.expectEqualSlices(u32, &.{ 900, 100, 500, 700 }, list);
    }

    // A thread exiting must not disturb the position of the others, which is
    // what `thread 2` means to a user mid-session. Four entries, and the one
    // removed is neither first nor last: with three, a swap-remove of the
    // middle element produces the same list as an ordered one, and the test
    // would pass either way.
    target.forgetThread(100);
    {
        const list = try target.threads(gpa);
        defer gpa.free(list);
        try testing.expectEqualSlices(u32, &.{ 900, 500, 700 }, list);
    }

    // Windows reuses thread ids. Re-registering a live one must not list it
    // twice; a genuinely new thread with a recycled id goes at the end.
    try target.registerThread(900, fake);
    try target.registerThread(100, fake);
    {
        const list = try target.threads(gpa);
        defer gpa.free(list);
        try testing.expectEqualSlices(u32, &.{ 900, 500, 700, 100 }, list);
    }
}

test "suspend and resume reject a thread we know nothing about" {
    const gpa = testing.allocator;
    var target = testTarget(gpa);
    defer target.deinit();
    try testing.expectError(error.UnknownThread, target.suspendThread(4242));
    // Resume of an unknown tid we never suspended is a no-op, not an error:
    // it means "leave it alone", and there is nothing to leave alone.
    try target.resumeThread(4242);
}

const THREAD_SUSPEND_RESUME: win.DWORD = 0x0002;
const THREAD_QUERY_INFORMATION: win.DWORD = 0x0040;
extern "kernel32" fn OpenThread(
    dwDesiredAccess: win.DWORD,
    bInheritHandle: win.BOOL,
    dwThreadId: win.DWORD,
) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) win.DWORD;

/// A thread that does nothing but bump a counter, so "is it running?" is
/// answerable by watching the counter rather than by asking the OS.
extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) win.BOOL;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) win.BOOL;

/// Milliseconds since some arbitrary origin. `std.time.Timer` is gone in this
/// Zig version, and the tests below need a real clock, not an iteration count:
/// an iteration count means something different on every machine.
fn nowMs() u64 {
    var ticks: i64 = 0;
    var frequency: i64 = 1;
    _ = QueryPerformanceCounter(&ticks);
    _ = QueryPerformanceFrequency(&frequency);
    if (frequency <= 0) return 0;
    return @intCast(@divTrunc(ticks * 1000, frequency));
}

const Spinner = struct {
    tid: std.atomic.Value(u32) = .init(0),
    ticks: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *Spinner) void {
        self.tid.store(GetCurrentThreadId(), .release);
        while (!self.stop.load(.monotonic)) {
            _ = self.ticks.fetchAdd(1, .monotonic);
        }
    }

    /// True if the counter stops moving for `ms`. The thread increments
    /// millions of times a second, so a quiet window that long means frozen.
    fn frozenFor(self: *Spinner, ms: u64) bool {
        const start = self.ticks.load(.monotonic);
        const deadline = nowMs() + ms;
        while (nowMs() < deadline) {
            if (self.ticks.load(.monotonic) != start) return false;
        }
        return true;
    }

    /// True if the counter moves within `ms`.
    fn runsWithin(self: *Spinner, ms: u64) bool {
        const start = self.ticks.load(.monotonic);
        const deadline = nowMs() + ms;
        while (nowMs() < deadline) {
            if (self.ticks.load(.monotonic) != start) return true;
        }
        return false;
    }
};

test "a second suspend does not leak a count that one resume cannot undo" {
    // The failure this guards against is nasty and delayed: Windows suspend
    // counts nest, so suspending twice and resuming once leaves the thread
    // frozen forever, long after the code that did it has returned.
    const gpa = testing.allocator;
    var spinner: Spinner = .{};
    const thread = try std.Thread.spawn(.{}, Spinner.run, .{&spinner});
    defer {
        spinner.stop.store(true, .monotonic);
        thread.join();
    }
    while (spinner.tid.load(.acquire) == 0) std.atomic.spinLoopHint();
    const tid = spinner.tid.load(.acquire);

    const handle = OpenThread(
        THREAD_SUSPEND_RESUME | THREAD_QUERY_INFORMATION,
        .FALSE,
        tid,
    ) orelse return error.OpenThreadFailed;
    defer win.CloseHandle(handle);

    var target = testTarget(gpa);
    defer target.deinit();
    try target.registerThread(tid, handle);
    // Never leave the spinner frozen: the deferred join above would hang.
    defer _ = ResumeThread(handle);

    try target.suspendThread(tid);
    try target.suspendThread(tid);
    try testing.expect(spinner.frozenFor(25));

    try target.resumeThread(tid);
    try testing.expect(spinner.runsWithin(2000));
}

test "resume leaves alone a thread somebody else suspended" {
    // The mirror image: an unconditional ResumeThread would decrement a count
    // we do not own and unfreeze a thread on purpose held frozen.
    const gpa = testing.allocator;
    var spinner: Spinner = .{};
    const thread = try std.Thread.spawn(.{}, Spinner.run, .{&spinner});
    defer {
        spinner.stop.store(true, .monotonic);
        thread.join();
    }
    while (spinner.tid.load(.acquire) == 0) std.atomic.spinLoopHint();
    const tid = spinner.tid.load(.acquire);

    const handle = OpenThread(
        THREAD_SUSPEND_RESUME | THREAD_QUERY_INFORMATION,
        .FALSE,
        tid,
    ) orelse return error.OpenThreadFailed;
    defer win.CloseHandle(handle);

    var target = testTarget(gpa);
    defer target.deinit();
    try target.registerThread(tid, handle);
    defer _ = ResumeThread(handle);

    // Suspended behind our back, exactly as another debugger or the program
    // itself might.
    try testing.expect(SuspendThread(handle) != SUSPEND_FAILED);
    try target.resumeThread(tid);
    try testing.expect(spinner.frozenFor(25));
}

extern "shell32" fn CommandLineToArgvW(
    lpCmdLine: [*:0]const u16,
    pNumArgs: *c_int,
) callconv(.winapi) ?[*][*:0]u16;
extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
