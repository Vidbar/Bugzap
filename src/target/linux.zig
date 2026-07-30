//! Linux backend: fork + `PTRACE_TRACEME` + `waitpid`, behind the same contract
//! `windows.zig` implements. Everything OS-specific lives here.
//!
//! FOUR PLACES WHERE LINUX IS NOT WINDOWS, and what this file does about each.
//! They are written down because every one of them is a place where a backend
//! that merely "compiles" would report something plausible and wrong.
//!
//! 1. **Linux traces threads, not processes.** There is no single handle for the
//!    program: every thread is attached separately, `waitpid` reports per thread,
//!    and `PTRACE_CONT` resumes exactly one. The core was written against the
//!    Windows model, where one stop freezes the world. So this file *builds* that
//!    model: when any thread reports an event, `stopTheWorld` sends every other
//!    thread a `SIGSTOP` and waits for it, and `resumeExecution` starts them all
//!    again. Anything less and a `step` would have other threads running through
//!    it — the classic way to get a backtrace of a program that has already moved.
//!
//! 2. **There is no loader breakpoint and no create-process event.** Windows
//!    hands the debugger a `CREATE_PROCESS_DEBUG_EVENT` and then an `int 3` from
//!    the loader; Linux gives one `SIGTRAP` at `execve` and nothing else. Rather
//!    than teach the core a second startup shape, the two events are synthesized
//!    from that one stop — see `pending`, and the reason `resumeExecution` is a
//!    no-op while it has entries.
//!
//! 3. **There is no `first_chance`.** Windows offers a fatal exception twice, so
//!    the core can hand it to the program's handler and only report it if nobody
//!    took it. A signal-delivery-stop is offered once: pass `SIGSEGV` on and, if
//!    the program has no handler, it dies and the debugger never gets to say what
//!    happened. So a fatal signal is reported straight away (`first_chance =
//!    false`) and the signal is remembered, to be delivered on the next resume.
//!    The program still crashes if the user continues — it just crashes *after*
//!    being told about it, instead of instead of.
//!
//! 4. **Shared libraries arrive without an event.** Windows sends `load_dll`;
//!    Linux's equivalent is a breakpoint in the dynamic loader's rendezvous
//!    structure. This file reads `/proc/<pid>/maps` at every stop and reports the
//!    difference. Coarser — a library is noticed at the next stop rather than at
//!    the instant it is mapped — and that is stated rather than papered over.
//!
//! What is NOT here, and is the rest of Linux support: DWARF. `symbols/` reads
//! CodeView, so this backend can run a program, stop it, and read its memory and
//! registers, but the symbol layer above it has nothing to say about an ELF file.
//! That is a `symbols/` problem, not a target problem, which is exactly why the
//! split is where it is.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const iface = @import("Target.zig");

const Self = @This();

// ---------------------------------------------------------------------------
// ptrace: the raw syscall, not glibc's.
//
// The libc wrapper and the kernel disagree on purpose. `ptrace(PTRACE_PEEKDATA)`
// in C *returns* the word and signals failure with -1 plus errno, which cannot
// tell a word that happens to be -1 from an error. The syscall writes the word
// through the `data` pointer and returns 0, so there is no ambiguity. Going
// straight to the kernel also means this file has no libc dependency.
// ---------------------------------------------------------------------------

const PTRACE = struct {
    const TRACEME: usize = 0;
    const PEEKDATA: usize = 2;
    const POKEDATA: usize = 5;
    const PEEKUSER: usize = 3;
    const POKEUSER: usize = 6;
    const CONT: usize = 7;
    const KILL: usize = 8;
    const SINGLESTEP: usize = 9;
    const GETREGS: usize = 12;
    const SETREGS: usize = 13;
    const DETACH: usize = 17;
    const SETOPTIONS: usize = 0x4200;
    const GETEVENTMSG: usize = 0x4201;
    const GETSIGINFO: usize = 0x4202;
    const SEIZE: usize = 0x4206;
    const INTERRUPT: usize = 0x4207;
};

// Spelled out rather than computed, because getting one of these wrong silently
// disables the option rather than failing.
//
// Without TRACECLONE a thread the debuggee creates is simply not traced: it runs
// free while everything else is stopped, and it is invisible to `threads`.
const O_TRACECLONE: usize = 0x00000008;
const O_TRACEEXEC: usize = 0x00000010;
const O_TRACEEXIT: usize = 0x00000040;
/// The debuggee dies with us. Only used for processes we launched: an orphan
/// stopped at a breakpoint with no debugger to continue it never runs again.
const O_EXITKILL: usize = 0x00100000;

const PTRACE_EVENT_CLONE: u32 = 3;
const PTRACE_EVENT_EXEC: u32 = 4;
const PTRACE_EVENT_EXIT: u32 = 6;

const Sig = struct {
    const INT: u32 = 2;
    const TRAP: u32 = 5;
    const ABRT: u32 = 6;
    const BUS: u32 = 7;
    const FPE: u32 = 8;
    const KILL: u32 = 9;
    const SEGV: u32 = 11;
    const ILL: u32 = 4;
    const STOP: u32 = 19;
};

/// `waitpid` on a *thread* needs this. Without `__WALL` the kernel only reports
/// children that are "clone children" by the old, signal-based definition, and
/// the threads of the debuggee are not among them — the wait blocks forever
/// while the program sits stopped, which looks exactly like a hung debugger.
const WALL: u32 = 0x40000000;
const WNOHANG: u32 = 1;

/// `si_code` values on a `SIGTRAP`. This is the only way to tell an `int 3` from
/// a single step from a hardware watchpoint, and telling them apart is what
/// decides whether RIP has to be rewound by one byte.
const TRAP_BRKPT: i32 = 1;
const TRAP_TRACE: i32 = 2;
const TRAP_BRANCH: i32 = 3;
const TRAP_HWBKPT: i32 = 4;
/// What the kernel actually reports for `int 3` on x86-64 most of the time.
const SI_KERNEL: i32 = 0x80;

/// The exception codes the core recognises. They are Windows numbers because the
/// core was written against Windows first, and inventing a Linux-only pair would
/// mean the core has to know which OS it is on — which is the one thing this
/// boundary exists to prevent.
const EXCEPTION_BREAKPOINT: u32 = 0x80000003;
const EXCEPTION_SINGLE_STEP: u32 = 0x80000004;

/// `offsetof(struct user, u_debugreg)` on x86-64. Hardcoded because `struct user`
/// is not in any header we can reach from here, and computing it from a
/// hand-rolled copy of the struct would be the same constant with more places to
/// get it wrong.
const DEBUGREG_OFFSET: usize = 848;

/// `personality(ADDR_NO_RANDOMIZE)`. Load addresses stay put between runs, which
/// makes a breakpoint address the user wrote down still mean something the second
/// time. Applied only to processes we launch — a process we attach to has already
/// been randomized, and the module registry handles that either way.
const ADDR_NO_RANDOMIZE: usize = 0x0040000;

fn ptrace(request: usize, pid: i32, addr: usize, data: usize) !usize {
    const rc = linux.syscall4(
        .ptrace,
        request,
        @bitCast(@as(isize, pid)),
        addr,
        data,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .SRCH => error.NoSuchThread,
        .PERM => error.PtracePermissionDenied,
        .IO, .FAULT => error.PtraceBadAddress,
        .BUSY => error.PtraceBusy,
        else => error.PtraceFailed,
    };
}

/// Read a whole `/proc` file. Straight syscalls rather than `std.Io.Dir`,
/// because `Target`'s contract hands the backend no `Io` — and a backend that
/// needed one to answer "which libraries are mapped" would push an OS detail
/// back across the boundary this file exists to hold.
///
/// Read until EOF rather than trusting a size: every file under `/proc` reports
/// zero bytes, so a stat-then-read would read nothing and report an empty
/// process — no modules, no threads, and no sign anything went wrong.
fn readProcFile(gpa: std.mem.Allocator, path: [*:0]const u8) ![]u8 {
    const fd_raw = linux.openat(AT_FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd_raw) != .SUCCESS) return error.NoSuchProcess;
    const fd: i32 = @intCast(fd_raw);
    defer _ = linux.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ProcReadFailed,
        }
        if (n == 0) break;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

const AT_FDCWD: i32 = -100;

/// Raw `open`/`fcntl` bits. Spelled as numbers because these go through
/// `syscall`, which takes a `usize` — the typed `linux.O` struct cannot be
/// handed to `pipe2`, whose flags are a plain integer.
const O_NONBLOCK: usize = 0o4000;
const O_CLOEXEC: usize = 0o2000000;
const F_SETFL: usize = 4;

/// Sleep for a whole number of milliseconds, ignoring an early wake.
///
/// Only used to give `waitForEvent` a deadline; an interrupted sleep just means
/// the loop looks around sooner, which is harmless.
fn sleepMilliseconds(ms: u64) void {
    const request: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&request, null);
}

fn tgkill(tgid: i32, tid: i32, sig: u32) !void {
    const rc = linux.syscall3(
        .tgkill,
        @bitCast(@as(isize, tgid)),
        @bitCast(@as(isize, tid)),
        sig,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => error.NoSuchThread,
        else => error.SignalFailed,
    };
}

/// `wait4`, returning null when `WNOHANG` found nothing and `error.NoChildren`
/// when there is nothing left to wait for at all. Those two are very different
/// answers and collapsing them is how a debugger ends up spinning on a process
/// that exited.
/// What a `wait` reported, and which thread it was about. Named rather than
/// anonymous because two functions return it: an anonymous struct written twice is
/// two distinct types, and the compiler is right to refuse to pass one for the other.
const WaitResult = struct { pid: i32, status: u32 };

fn wait4(pid: i32, flags: u32) !?WaitResult {
    var status: u32 = 0;
    const rc = linux.syscall4(
        .wait4,
        @bitCast(@as(isize, pid)),
        @intFromPtr(&status),
        flags,
        0,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => if (rc == 0) null else .{ .pid = @intCast(rc), .status = status },
        .CHILD => error.NoChildren,
        .INTR => null,
        else => error.WaitFailed,
    };
}

/// How long to wait for a thread to acknowledge a `SIGSTOP` before giving up on it.
///
/// A stop signal normally lands in microseconds; this is three orders of magnitude
/// above that, so it never fires for a thread that is merely busy. What it is for is
/// a thread that will not stop *soon*: one blocked in an uninterruptible syscall,
/// which does not receive the signal until the I/O completes.
const freeze_timeout_ms: u64 = 2000;

/// `wait4` on one thread with a deadline, built from `WNOHANG` and short sleeps.
///
/// FOUND BY AUDIT: the two callers used a blocking `wait4`, so a thread in `D` state
/// hung the debugger — inside `stopTheWorld` on the way *in* to a stop, and inside
/// `freezeAll` on the way out of a detach. No diagnostic, no ^C: the wait is all the
/// debugger is doing. That is the exact limitation `timeout_ms` was added to
/// `waitForEvent` to remove, and these two paths never got it.
///
/// A `null` return is "it has not stopped yet", which the callers treat the way the
/// core already treats a thread it could not freeze: leave it running and say so in
/// the bookkeeping. `stop_sent` stays set, so when the `SIGSTOP` does eventually
/// arrive it is recognised as ours and absorbed rather than reported as something
/// the program did.
fn waitForThread(tid: u32, timeout_ms: u64) !?WaitResult {
    var waited: u64 = 0;
    while (true) {
        if (try wait4(@intCast(tid), WALL | WNOHANG)) |result| return result;
        if (waited >= timeout_ms) return null;
        sleepMilliseconds(1);
        waited += 1;
    }
}

/// The `wait` status word, decoded. The macros are simple and the encoding is
/// stable, but reading a raw `status` at three call sites is how the `>> 8` gets
/// forgotten at one of them.
const WaitStatus = union(enum) {
    exited: u32,
    /// Killed by a signal. Reported as an exit, because from the core's point of
    /// view the process is equally gone.
    signalled: u32,
    /// A ptrace stop. `event` is the `PTRACE_EVENT_*` code, 0 for an ordinary
    /// signal-delivery or trap stop.
    stopped: struct { signal: u32, event: u32 },
    continued,

    fn decode(status: u32) WaitStatus {
        // First, and this order is not cosmetic: 0xffff also satisfies the
        // stopped test below (0xffff & 0x7f == 0x7f), so checking that one first
        // reports a continued process as stopped by signal 255.
        if (status == 0xffff) return .continued;
        if (status & 0x7f == 0x7f) {
            return .{ .stopped = .{
                .signal = (status >> 8) & 0xff,
                .event = (status >> 16) & 0xff,
            } };
        }
        if (status & 0x7f == 0) return .{ .exited = (status >> 8) & 0xff };
        return .{ .signalled = status & 0x7f };
    }
};

/// x86-64 `struct user_regs_struct`, in the kernel's order. The order is the ABI:
/// `PTRACE_GETREGS` fills this layout and nothing checks that we agree with it,
/// so a field out of place reads as a register with another register's value —
/// the most expensive kind of wrong answer this project has.
const UserRegs = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    rbp: u64,
    rbx: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rax: u64,
    rcx: u64,
    rdx: u64,
    rsi: u64,
    rdi: u64,
    orig_rax: u64,
    rip: u64,
    cs: u64,
    eflags: u64,
    rsp: u64,
    ss: u64,
    fs_base: u64,
    gs_base: u64,
    ds: u64,
    es: u64,
    fs: u64,
    gs: u64,
};

/// Only the head of `siginfo_t` is needed, and only for `si_code`.
const SigInfo = extern struct {
    signo: i32,
    errno: i32,
    code: i32,
    _pad: [29]i32 = undefined,
};

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

/// What we know about one traced thread.
const Thread = struct {
    /// Stopped under ptrace right now. Every thread is stopped whenever the core
    /// is looking at the world; this tracks it so a resume knows what to restart.
    stopped: bool = false,
    /// A signal the thread stopped for that has not been delivered yet. Carried
    /// across the stop and given to it on the next resume — see point 3 in the
    /// header. Zero means nothing pending.
    pending_signal: u32 = 0,
    /// We sent this thread a `SIGSTOP` to freeze the world and have not yet seen
    /// it arrive. Needed to swallow it later: reporting our own stop signal as
    /// something that happened to the program is a fabricated event.
    stop_sent: bool = false,
    /// The core asked for one instruction. Consumed by the next resume, which
    /// uses `PTRACE_SINGLESTEP` for this thread instead of `PTRACE_CONT`.
    single_step: bool = false,
    /// The core froze this thread on purpose (`suspendThread`). It is left out of
    /// resumes until `resumeThread`.
    user_suspended: bool = false,
    /// Reaped. Kept in the table only long enough to be reported.
    exited: bool = false,
};

allocator: std.mem.Allocator,
process_id: u32,
last_event_tid: u32,
running: bool,

/// tid -> state. Keyed by tid because that is what `waitpid` and `ptrace` speak.
threads_map: std.AutoHashMapUnmanaged(u32, Thread),
/// The same ids in creation order, for the same reason as the Windows backend:
/// `thread 2` has to mean the same thread every run.
thread_order: std.ArrayList(u32),

/// Events produced but not yet handed out. Three things fill it:
///   - the synthesized create-process and entry-breakpoint pair (point 2);
///   - module loads and unloads noticed by diffing `/proc/<pid>/maps`;
///   - a real stop that arrived on another thread while we were freezing the
///     world, which must not be dropped just because we were not asking for it.
///
/// While this is non-empty, `resumeExecution` deliberately does nothing: the core
/// resumes between bookkeeping events, and actually restarting the program would
/// run it past the stop the queued events describe.
pending: std.ArrayList(iface.DebugEvent),
/// Backing storage for path slices inside `pending`. The event contract says a
/// path is borrowed until the next `waitForEvent`; these outlive that, which is
/// allowed, and it keeps the queue from needing per-event ownership rules.
paths: std.ArrayList([]u8),

/// Path -> load address for every file-backed executable mapping we have already
/// reported. The diff against a fresh read of `/proc/<pid>/maps` is what turns
/// "no load event exists on Linux" into `module_loaded`/`module_unloaded`.
known_modules: std.StringHashMapUnmanaged(u64),

/// Read end of the pipe carrying the debuggee's stdout+stderr, or null when it
/// shares our terminal (the interactive CLI case).
output_pipe: ?i32,

/// False when we attached to something already running: it decides whether
/// `deinit` may kill the debuggee. Killing a program the user was running
/// because the debugger is going away is not ours to decide.
owns_process: bool,
detached: bool,

/// An `interrupt()` is in flight. The `SIGSTOP` it sends arrives as an ordinary
/// stop; without this flag it would be swallowed as one of our own world-freezing
/// stops and the user's ^C would appear to do nothing.
interrupt_pending: bool,

/// `/proc/<pid>/exe`, resolved once the process exists.
image_path: []u8,

// ---------------------------------------------------------------------------
// Launch
// ---------------------------------------------------------------------------

pub fn launch(allocator: std.mem.Allocator, exe_path: []const u8, args: []const []const u8) !Self {
    return launchWithOptions(allocator, exe_path, args, false);
}

pub fn launchWithOptions(
    allocator: std.mem.Allocator,
    exe_path: []const u8,
    args: []const []const u8,
    capture_output: bool,
) !Self {
    // Everything the child needs is built *before* the fork. Between fork and
    // execve only async-signal-safe work is legal, and an allocator is not:
    // the child would deadlock on a mutex the parent happened to hold.
    const exe_z = try allocator.dupeZ(u8, exe_path);
    defer allocator.free(exe_z);

    const argv = try allocator.allocSentinel(?[*:0]const u8, args.len + 1, null);
    defer {
        for (argv[0 .. args.len + 1]) |maybe| {
            if (maybe) |p| allocator.free(std.mem.span(p));
        }
        allocator.free(argv);
    }
    @memset(argv[0 .. args.len + 1], null);
    argv[0] = (try allocator.dupeZ(u8, exe_path)).ptr;
    for (args, 0..) |arg, i| argv[i + 1] = (try allocator.dupeZ(u8, arg)).ptr;

    // The child inherits our environment, read out of `/proc/self/environ`
    // rather than from a global.
    //
    // There is no process-wide `environ` to point at: this build does not link
    // libc, and the standard library keeps the block on the thread that started
    // `main`. Handing the child an empty environment instead would be the quiet
    // kind of wrong — the program launches, and then fails to find its HOME, its
    // PATH or its locale, for reasons that look nothing like the debugger.
    const environ_blob = try readProcFile(allocator, "/proc/self/environ");
    defer allocator.free(environ_blob);
    var envp_list: std.ArrayList(?[*:0]const u8) = .empty;
    defer envp_list.deinit(allocator);
    {
        // NUL-separated, with a trailing NUL. `splitScalar` yields one empty
        // trailing piece for that, which must not become an empty variable.
        var it = std.mem.splitScalar(u8, environ_blob, 0);
        while (it.next()) |entry| {
            if (entry.len == 0) continue;
            // The blob is already NUL-terminated in place, so each slice can be
            // pointed at directly.
            try envp_list.append(allocator, @ptrCast(entry.ptr));
        }
    }
    try envp_list.append(allocator, null);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envp_list.items.ptr);

    var pipe_fds: ?[2]i32 = null;
    if (capture_output) {
        // O_CLOEXEC on both ends: the child dup2s the write end onto 1 and 2,
        // and dup2 clears the flag on the copy. Without it the *read* end would
        // survive the exec inside the child, and a pipe whose write side is held
        // by the reader never reports end of file — the debugger would wait for
        // output from a program that had already finished.
        //
        var fds: [2]i32 = undefined;
        const rc = linux.syscall2(.pipe2, @intFromPtr(&fds), O_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.LaunchFailed;
        // Non-blocking, and only on the read end: `readOutput` must never block,
        // because the debuggee sits stopped most of the time and would never
        // fill a read. Set here rather than in `pipe2`, whose flags apply to
        // both ends — a non-blocking *write* end would make the debuggee's own
        // writes fail whenever the pipe filled up, which is a bug in the program
        // being debugged that the debugger caused.
        _ = linux.syscall3(.fcntl, @intCast(fds[0]), F_SETFL, O_NONBLOCK);
        pipe_fds = fds;
    }
    // Cleanup for the window where *we* still own both ends: from `pipe2` until
    // the fork hands one to the child and the target struct takes the other.
    //
    // FOUND BY AUDIT: this used to close both ends unconditionally, and by the time
    // any later step could fail, `fds[1]` had already been closed below and `fds[0]`
    // belonged to `self.output_pipe` — which `errdefer self.deinit()` closes too. A
    // failure in `SETOPTIONS`, `resolveImagePath` or `synthesizeStartup` therefore
    // closed each descriptor twice. Harmless-looking, and not: a debugger opens
    // `/proc` constantly, so the number is very likely live again by then, and what
    // gets closed is somebody else's file.
    var owned_read: ?i32 = if (pipe_fds) |fds| fds[0] else null;
    var owned_write: ?i32 = if (pipe_fds) |fds| fds[1] else null;
    errdefer {
        if (owned_read) |fd| _ = linux.close(fd);
        if (owned_write) |fd| _ = linux.close(fd);
    }

    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) return error.LaunchFailed;
    const child: isize = @bitCast(fork_rc);
    if (child == 0) {
        // ---- child ----
        // No allocation, no error handling that unwinds: any failure here has to
        // end in _exit, or a half-initialized copy of the debugger keeps running.
        _ = linux.syscall4(.ptrace, PTRACE.TRACEME, 0, 0, 0);
        _ = linux.syscall1(.personality, ADDR_NO_RANDOMIZE);
        if (pipe_fds) |fds| {
            _ = linux.close(@bitCast(fds[0]));
            _ = linux.dup2(@bitCast(fds[1]), 1);
            _ = linux.dup2(@bitCast(fds[1]), 2);
            _ = linux.close(@bitCast(fds[1]));
        }
        const rc = linux.execve(exe_z.ptr, argv.ptr, envp);
        _ = rc;
        linux.exit(127);
    }
    // ---- parent ----
    // The write end is the child's now. Ours must go, or the pipe never reports
    // end of file — and it must stop being ours, or the errdefer closes it again.
    if (owned_write) |fd| {
        _ = linux.close(fd);
        owned_write = null;
    }

    const pid: i32 = @intCast(child);

    // The child stops at execve with a SIGTRAP. Options can only be set on a
    // stopped tracee, so this wait is not optional plumbing — it is the moment
    // the child becomes controllable.
    const first = (try wait4(pid, WALL)) orelse return error.LaunchFailed;
    switch (WaitStatus.decode(first.status)) {
        .stopped => {},
        // execve failed inside the child (bad path, not executable, wrong
        // architecture). The child is gone; say so as a launch failure rather
        // than returning a target with nothing behind it.
        else => return error.LaunchFailed,
    }

    _ = try ptrace(
        PTRACE.SETOPTIONS,
        pid,
        0,
        O_TRACECLONE | O_TRACEEXEC | O_TRACEEXIT | O_EXITKILL,
    );

    var self: Self = .{
        .allocator = allocator,
        .process_id = @intCast(pid),
        .last_event_tid = @intCast(pid),
        .running = true,
        .threads_map = .empty,
        .thread_order = .empty,
        .pending = .empty,
        .paths = .empty,
        .known_modules = .empty,
        .output_pipe = owned_read,
        .owns_process = true,
        .detached = false,
        .interrupt_pending = false,
        .image_path = &.{},
    };
    // The read end belongs to `self` from here on, and `deinit` is what closes it.
    owned_read = null;
    errdefer self.deinit();

    try self.registerThread(@intCast(pid));
    self.markStopped(@intCast(pid), 0);
    try self.resolveImagePath();
    try self.synthesizeStartup(@intCast(pid));
    return self;
}

/// Take over a process that is already running, and leave it running afterwards.
///
/// `PTRACE_SEIZE` rather than `PTRACE_ATTACH`, and the difference matters:
/// `ATTACH` sends a `SIGSTOP` the tracee cannot distinguish from a real one and
/// which stays queued, so the program observes a stop it never asked for.
/// `SEIZE` attaches without any signal and enables the same event options as a
/// launch, and `PTRACE_INTERRUPT` then stops it cleanly.
///
/// Every thread must be seized separately — there is no process-wide attach. The
/// list comes from `/proc/<pid>/task`, and it is re-read after the first pass:
/// a thread created while we were working through the list would otherwise be
/// running untraced, invisible to `threads` and free to run through a `step`.
pub fn attach(allocator: std.mem.Allocator, pid: u32) !Self {
    var self: Self = .{
        .allocator = allocator,
        .process_id = pid,
        // No thread has reported yet. The core does not resume until an event
        // has named one.
        .last_event_tid = 0,
        .running = true,
        .threads_map = .empty,
        .thread_order = .empty,
        .pending = .empty,
        .paths = .empty,
        .known_modules = .empty,
        // Attaching cannot capture output: the process already owns its
        // descriptors, and its stdout went wherever it went before we arrived.
        .output_pipe = null,
        .owns_process = false,
        .detached = false,
        .interrupt_pending = false,
        .image_path = &.{},
    };
    errdefer self.deinit();

    // Deliberately without O_EXITKILL: the whole point of attach is that the
    // debuggee outlives the debugger.
    const options = O_TRACECLONE | O_TRACEEXEC | O_TRACEEXIT;

    var seized_any = false;
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        var found_new = false;
        var tids = try self.listTaskIds();
        defer tids.deinit(allocator);
        for (tids.items) |tid| {
            if (self.threads_map.contains(tid)) continue;
            found_new = true;
            _ = ptrace(PTRACE.SEIZE, @intCast(tid), 0, options) catch |err| {
                // A thread that died between the directory listing and here is
                // not a failure. Anything else on the *first* thread is.
                if (err == error.NoSuchThread) continue;
                if (!seized_any) return error.AttachFailed;
                continue;
            };
            seized_any = true;
            try self.registerThread(tid);
            _ = ptrace(PTRACE.INTERRUPT, @intCast(tid), 0, 0) catch {};
        }
        if (!found_new) break;
    }
    if (!seized_any) return error.AttachFailed;

    // Collect the interrupt-stop from each thread, so the world is frozen before
    // the caller sees anything.
    for (self.thread_order.items) |tid| {
        const result = wait4(@intCast(tid), WALL) catch continue;
        const r = result orelse continue;
        switch (WaitStatus.decode(r.status)) {
            .stopped => self.markStopped(tid, 0),
            else => {},
        }
    }

    self.last_event_tid = self.thread_order.items[0];
    try self.resolveImagePath();
    try self.synthesizeStartup(self.thread_order.items[0]);
    return self;
}

/// Build the startup events Linux does not send: a create-process, one
/// module-load per mapped image, and the entry breakpoint. See point 2.
fn synthesizeStartup(self: *Self, tid: u32) !void {
    const base = try self.mainImageBase();
    try self.pending.append(self.allocator, .{ .process_created = .{
        .pid = self.process_id,
        .base_address = base,
    } });
    try self.scanModules();
    const regs = self.getRegisters(tid) catch UserRegsZero;
    try self.pending.append(self.allocator, .{ .exception = .{
        .tid = tid,
        .address = regs.rip,
        .code = EXCEPTION_BREAKPOINT,
        .first_chance = true,
    } });
}

const UserRegsZero: iface.Registers = std.mem.zeroes(iface.Registers);

pub fn deinit(self: *Self) void {
    if (self.running and !self.detached) {
        if (self.owns_process) {
            // O_EXITKILL covers the normal case, but a tracee that is stopped
            // right now needs to actually be killed: it will not notice us
            // exiting until it runs.
            _ = linux.kill(@intCast(self.process_id), @enumFromInt(Sig.KILL));
            var it = self.threads_map.keyIterator();
            while (it.next()) |tid| {
                _ = ptrace(PTRACE.KILL, @intCast(tid.*), 0, 0) catch {};
            }
        } else {
            self.detach() catch {};
        }
    }
    if (self.output_pipe) |fd| _ = linux.close(fd);
    for (self.paths.items) |p| self.allocator.free(p);
    self.paths.deinit(self.allocator);
    self.pending.deinit(self.allocator);
    self.threads_map.deinit(self.allocator);
    self.thread_order.deinit(self.allocator);
    var it = self.known_modules.keyIterator();
    while (it.next()) |k| self.allocator.free(k.*);
    self.known_modules.deinit(self.allocator);
    if (self.image_path.len > 0) self.allocator.free(self.image_path);
}

/// Stop debugging and leave the process running.
///
/// The caller must have removed its breakpoints first: a `0xCC` left behind is an
/// `int 3` in the program's code with nobody to catch it, so the process dies of
/// SIGTRAP the moment it reaches that byte. That ordering lives in the core,
/// which is what knows about breakpoints.
pub fn detach(self: *Self) !void {
    if (!self.running) return;
    // Stopped again first, and this is the whole reason `detach` is more than one
    // ptrace call on Linux.
    //
    // FOUND ON LINUX: the core calls `resumeExecution` immediately before
    // `detach`, on purpose — on Windows a pending exception that is never
    // acknowledged gets handed to the *process*, which then dies of a breakpoint
    // seconds after a debug session that ended cleanly. That resume leaves every
    // thread running, and `PTRACE_DETACH` on a running tracee fails with ESRCH.
    //
    // The failure was invisible from outside: a tracer that exits detaches its
    // tracees automatically, so the debuggee kept running either way and the only
    // symptom was an error message. Treating ESRCH as success here would have
    // been worse than the error — it would report a clean detach for a process
    // still being traced, right up until the debugger quit.
    self.freezeAll();

    // The first real failure, kept and reported by name rather than collapsed
    // into a generic one. "DetachFailed" says nothing about whether the program
    // is still traced, still stopped, or gone — and that is exactly what the user
    // needs to know at the moment they are letting go of it.
    var first_error: ?anyerror = null;
    for (self.thread_order.items) |tid| {
        const t = self.threads_map.getPtr(tid) orelse continue;
        if (t.exited) continue;
        // The pending signal goes with it: dropping a SIGSEGV on the way out
        // would leave the program running past a fault it never received.
        // ESRCH is NOT forgiven here, and that is deliberate. It is tempting: a
        // thread that died on its own has, in a sense, been detached from. But
        // ESRHC is also what `PTRACE_DETACH` returns for a thread that is alive
        // and *running* — and forgiving it is how "detached; pid N keeps running"
        // gets printed about a process still under our control.
        //
        // FOUND BY MUTATION: with ESRCH skipped, removing the `freezeAll` above
        // changed nothing that any test could see. The debuggee kept running
        // afterwards either way, because a tracer that exits detaches its tracees
        // automatically — so the only evidence was a message, and skipping ESRCH
        // deleted the message too. Threads that really are gone are marked
        // `exited` by `freezeAll` and skipped above, which is the honest filter.
        _ = ptrace(PTRACE.DETACH, @intCast(tid), 0, t.pending_signal) catch |err| {
            if (first_error == null) first_error = err;
            continue;
        };
        t.stopped = false;
    }
    if (first_error) |err| return err;
    self.running = false;
    self.detached = true;
}

// ---------------------------------------------------------------------------
// Threads
// ---------------------------------------------------------------------------

fn registerThread(self: *Self, tid: u32) !void {
    const gop = try self.threads_map.getOrPut(self.allocator, tid);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{};
        try self.thread_order.append(self.allocator, tid);
    }
}

fn forgetThread(self: *Self, tid: u32) void {
    _ = self.threads_map.remove(tid);
    for (self.thread_order.items, 0..) |other, i| {
        if (other == tid) {
            _ = self.thread_order.orderedRemove(i); // ordered: creation order is the point
            break;
        }
    }
}

fn markStopped(self: *Self, tid: u32, signal: u32) void {
    const t = self.threads_map.getPtr(tid) orelse return;
    t.stopped = true;
    t.pending_signal = signal;
}

pub fn threads(self: *Self, allocator: std.mem.Allocator) ![]u32 {
    return allocator.dupe(u32, self.thread_order.items);
}

/// Freeze a thread across resumes. Idempotent, like the Windows one, but for a
/// different reason: here it is a flag rather than a counter, so a second call is
/// naturally harmless — and the contract is the same either way.
pub fn suspendThread(self: *Self, tid: u32) !void {
    const t = self.threads_map.getPtr(tid) orelse return error.UnknownThread;
    t.user_suspended = true;
}

pub fn resumeThread(self: *Self, tid: u32) !void {
    const t = self.threads_map.getPtr(tid) orelse return error.UnknownThread;
    t.user_suspended = false;
}

fn listTaskIds(self: *Self) !std.ArrayList(u32) {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(self.allocator);

    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "/proc/{d}/task", .{self.process_id});
    const fd_raw = linux.openat(AT_FDCWD, path.ptr, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
    }, 0);
    if (linux.errno(fd_raw) != .SUCCESS) return error.NoSuchProcess;
    const fd: i32 = @intCast(fd_raw);
    defer _ = linux.close(fd);

    // `getdents64` rather than a directory iterator, for the same reason as
    // `readProcFile`: no `Io` reaches this file.
    var dents: [8192]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &dents, dents.len);
        if (linux.errno(n) != .SUCCESS) return error.NoSuchProcess;
        if (n == 0) break;
        var offset: usize = 0;
        while (offset < n) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&dents[offset]);
            offset += entry.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            // "." and ".." fail to parse, which is the filter.
            const tid = std.fmt.parseInt(u32, name, 10) catch continue;
            try out.append(self.allocator, tid);
        }
    }
    // Ascending, so the main thread (whose tid equals the pid) comes first and
    // the ordering does not depend on directory order.
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out;
}

// ---------------------------------------------------------------------------
// The all-stop model
// ---------------------------------------------------------------------------

/// Freeze every thread except `except`, which is already stopped.
///
/// This is what makes Linux behave like the model the core was written against.
/// A thread that reports a *real* stop while being frozen has its event queued
/// rather than dropped: it happened, and a debugger that quietly loses a
/// breakpoint hit is worse than one that reports it a moment late.
fn stopTheWorld(self: *Self, except: u32) !void {
    for (self.thread_order.items) |tid| {
        if (tid == except) continue;
        const t = self.threads_map.getPtr(tid) orelse continue;
        if (t.stopped or t.exited) continue;
        tgkill(@intCast(self.process_id), @intCast(tid), Sig.STOP) catch continue;
        t.stop_sent = true;

        // Bounded: see `waitForThread`. A thread that does not stop within the
        // deadline is left running and left recorded as running, which is the same
        // outcome `lockWorld` already documents as acceptable — "stepping with one
        // thread unfrozen" beats a debugger that never comes back.
        const result = waitForThread(tid, freeze_timeout_ms) catch continue;
        const r = result orelse continue;
        switch (WaitStatus.decode(r.status)) {
            .exited, .signalled => {
                t.exited = true;
                try self.pending.append(self.allocator, .{ .thread_exited = .{ .tid = tid } });
            },
            .stopped => |s| {
                t.stopped = true;
                if (s.signal == Sig.STOP and t.stop_sent) {
                    // Ours. Swallowed rather than reported: the program did not
                    // do this, we did.
                    t.stop_sent = false;
                    t.pending_signal = 0;
                } else if (s.event != 0) {
                    // A ptrace event on the way to being frozen. Queue whatever
                    // it was; our SIGSTOP is still in flight and will be
                    // swallowed when it lands.
                    if (try self.translateEvent(tid, s.signal, s.event)) |ev|
                        try self.pending.append(self.allocator, ev);
                } else {
                    t.pending_signal = s.signal;
                    if (try self.translateSignal(tid, s.signal)) |ev|
                        try self.pending.append(self.allocator, ev);
                }
            },
            .continued => {},
        }
    }
}

pub fn resumeExecution(self: *Self, handled: bool) !void {
    // Events still to hand out describe a world that is stopped. Restarting it
    // now would run the program past the stop those events are about.
    if (self.pending.items.len > 0) return;
    if (!self.running) return;

    for (self.thread_order.items) |tid| {
        const t = self.threads_map.getPtr(tid) orelse continue;
        if (!t.stopped or t.exited or t.user_suspended) continue;

        // `handled` is honoured only for the traps the debugger itself caused.
        // A real signal is delivered either way — see point 3 in the header:
        // swallowing a SIGSEGV puts the program back on the faulting instruction
        // and it faults again, forever.
        const signal: u32 = if (t.pending_signal == Sig.TRAP or t.pending_signal == Sig.STOP)
            0
        else if (handled and t.pending_signal == Sig.INT)
            0
        else
            t.pending_signal;

        const request = if (t.single_step) PTRACE.SINGLESTEP else PTRACE.CONT;
        _ = ptrace(request, @intCast(tid), 0, signal) catch continue;
        t.stopped = false;
        t.pending_signal = 0;
    }
}

/// Break a running debuggee into the debugger.
///
/// Windows injects a thread that executes `int 3`; Linux has no such thing, so
/// this sends `SIGSTOP` and the resulting stop is *reported* as a breakpoint
/// exception. That translation is the honest one for this contract: the core's
/// question is "did the thing I asked for happen", and the answer arrives through
/// the event stream exactly as it does on Windows.
pub fn interrupt(self: *Self) !void {
    if (!self.running) return error.ProcessNotStarted;
    self.interrupt_pending = true;
    tgkill(@intCast(self.process_id), @intCast(self.process_id), Sig.STOP) catch
        return error.InterruptFailed;
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

pub fn waitForEvent(self: *Self, timeout_ms: ?u32) !?iface.DebugEvent {
    if (self.pending.items.len > 0) return self.pending.orderedRemove(0);
    if (!self.running) return null;

    // No blocking wait with a deadline exists for waitpid, so the deadline is
    // built from short sleeps around WNOHANG. One millisecond of latency on a
    // path that is otherwise idle, against the alternative of a wait that cannot
    // be given up — which is the limitation `timeout_ms` exists to remove.
    var waited: u64 = 0;
    const limit: u64 = timeout_ms orelse std.math.maxInt(u64);
    while (true) {
        const result = wait4(-1, WALL | WNOHANG) catch |err| switch (err) {
            error.NoChildren => {
                self.running = false;
                return .{ .process_exited = .{ .exit_code = 0 } };
            },
            else => return err,
        };
        if (result) |r| {
            const tid: u32 = @intCast(r.pid);
            if (try self.handleStatus(tid, WaitStatus.decode(r.status))) |event| {
                if (self.pending.items.len > 0) {
                    // Module diffs and queued thread events go out first: the
                    // core registers modules before it is asked about addresses
                    // inside them.
                    try self.pending.append(self.allocator, event);
                    return self.pending.orderedRemove(0);
                }
                return event;
            }
            // Handled internally (a swallowed SIGSTOP of our own). Keep waiting
            // without charging the caller for the time.
            continue;
        }
        if (waited >= limit) return null;
        sleepMilliseconds(1);
        waited += 1;
    }
}

/// Turn one `waitpid` status into an event, or null when it was ours to absorb.
fn handleStatus(self: *Self, tid: u32, status: WaitStatus) !?iface.DebugEvent {
    self.last_event_tid = tid;
    switch (status) {
        .continued => return null,
        .exited, .signalled => {
            const code: u32 = switch (status) {
                .exited => |c| c,
                .signalled => |s| 128 + s,
                else => unreachable,
            };
            if (tid == self.process_id) {
                self.running = false;
                // Threads that never reported are gone with the process; the
                // table is torn down by deinit.
                return .{ .process_exited = .{ .exit_code = code } };
            }
            self.forgetThread(tid);
            return .{ .thread_exited = .{ .tid = tid } };
        },
        .stopped => |s| {
            // A thread can report before its clone event has been seen — the
            // child's stop and the parent's PTRACE_EVENT_CLONE race.
            try self.registerThread(tid);
            const t = self.threads_map.getPtr(tid).?;
            t.stopped = true;

            // Ours to absorb: the SIGSTOP we sent to freeze the world, arriving
            // late because the thread was already stopping for another reason.
            if (s.signal == Sig.STOP and t.stop_sent and !self.interrupt_pending) {
                t.stop_sent = false;
                t.pending_signal = 0;
                self.resumeOne(tid);
                return null;
            }

            // Decided *before* freezing anything, and this ordering is the bug
            // this shape exists to prevent.
            //
            // FOUND ON LINUX, and it hung the debugger every single run: the
            // world was frozen first and only then was the stop found to be one
            // we absorb — a `PTRACE_EVENT_EXIT`, which is a stop like any other
            // and has to be continued before the thread will actually die. The
            // thread stayed parked, no further event ever arrived, and
            // `waitForEvent` polled forever on a program that had finished. From
            // the outside: the debuggee printed everything it was going to print
            // and the prompt never came back.
            const event: ?iface.DebugEvent = if (s.event != 0) blk: {
                t.pending_signal = 0;
                break :blk try self.translateEvent(tid, s.signal, s.event);
            } else blk: {
                t.pending_signal = s.signal;
                break :blk try self.translateSignal(tid, s.signal);
            };

            const real = event orelse {
                // Absorbed. Only this thread was stopped, so only this thread is
                // restarted; the rest were never touched.
                t.pending_signal = 0;
                self.resumeOne(tid);
                return null;
            };

            try self.stopTheWorld(tid);
            // Every stop is a chance to notice a library that was mapped while
            // the program ran. Cheap enough: stops are rare, and this is one
            // /proc read. Queued events go out before `real` — the core registers
            // a module before it is asked about addresses inside it.
            self.scanModules() catch {};
            return real;
        },
    }
}

/// Stop every thread that is running, and record what stopped it.
///
/// Unlike `stopTheWorld` this reports nothing: it is used on the way out, where
/// there is no caller left to hand an event to. A thread that dies while being
/// stopped is marked exited rather than retried.
fn freezeAll(self: *Self) void {
    for (self.thread_order.items) |tid| {
        const t = self.threads_map.getPtr(tid) orelse continue;
        if (t.stopped or t.exited) continue;
        tgkill(@intCast(self.process_id), @intCast(tid), Sig.STOP) catch {
            t.exited = true;
            continue;
        };
        t.stop_sent = true;
        const result = waitForThread(tid, freeze_timeout_ms) catch {
            t.exited = true;
            continue;
        };
        // Not stopped in time, and NOT marked exited: it is alive and running. The
        // difference matters one line down in `detach`, which skips threads marked
        // exited — so calling this one dead would silently drop its `PTRACE_DETACH`
        // and leave a thread traced by a debugger that has announced it let go.
        const r = result orelse continue;
        switch (WaitStatus.decode(r.status)) {
            .exited, .signalled => t.exited = true,
            .stopped => |s| {
                t.stopped = true;
                if (s.signal == Sig.STOP and t.stop_sent) {
                    // Ours. It must not be delivered on the way out: the program
                    // would be left stopped by a signal it never received, which
                    // looks exactly like a debugger that hung it.
                    t.stop_sent = false;
                    t.pending_signal = 0;
                } else if (s.event == 0) {
                    t.pending_signal = s.signal;
                }
            },
            .continued => {},
        }
    }
}

/// Restart one thread, leaving the others as they are. Used only for stops the
/// backend absorbs: a thread parked in a stop nobody is going to report is a
/// thread that never runs again.
fn resumeOne(self: *Self, tid: u32) void {
    const t = self.threads_map.getPtr(tid) orelse return;
    if (t.exited or t.user_suspended) return;
    const request = if (t.single_step) PTRACE.SINGLESTEP else PTRACE.CONT;
    _ = ptrace(request, @intCast(tid), 0, 0) catch return;
    t.stopped = false;
    t.pending_signal = 0;
}

fn translateEvent(self: *Self, tid: u32, signal: u32, event: u32) !?iface.DebugEvent {
    _ = signal;
    switch (event) {
        PTRACE_EVENT_CLONE => {
            var new_tid: u64 = 0;
            _ = ptrace(PTRACE.GETEVENTMSG, @intCast(tid), 0, @intFromPtr(&new_tid)) catch
                return null;
            const child: u32 = @intCast(new_tid);
            try self.registerThread(child);
            // The child is stopped by the clone event itself; record that so the
            // next resume restarts it rather than leaving it frozen forever.
            if (self.threads_map.getPtr(child)) |c| {
                c.stopped = true;
                c.pending_signal = 0;
            }
            return .{ .thread_created = .{ .tid = child } };
        },
        PTRACE_EVENT_EXIT => {
            if (self.threads_map.getPtr(tid)) |t| t.pending_signal = 0;
            // Not reported: the real exit status arrives as an ordinary wait
            // result right after, and reporting both would give the core two
            // deaths for one thread.
            return null;
        },
        PTRACE_EVENT_EXEC => {
            // The program replaced itself. Everything mapped is new.
            self.clearModules();
            self.scanModules() catch {};
            return null;
        },
        else => return null,
    }
}

fn translateSignal(self: *Self, tid: u32, signal: u32) !?iface.DebugEvent {
    const regs = self.getRegisters(tid) catch return null;

    if (signal == Sig.TRAP) {
        // `si_code` is the only thing that tells an `int 3` from a single step
        // from a watchpoint, and the difference decides whether RIP has to be
        // rewound. Guessing from context here would put the reported address one
        // byte off, which reads as a breakpoint on the wrong instruction.
        var info: SigInfo = std.mem.zeroes(SigInfo);
        const known = ptrace(PTRACE.GETSIGINFO, @intCast(tid), 0, @intFromPtr(&info)) catch null;
        const code: i32 = if (known != null) info.code else SI_KERNEL;

        return switch (code) {
            TRAP_TRACE, TRAP_BRANCH, TRAP_HWBKPT => .{ .exception = .{
                .tid = tid,
                .address = regs.rip,
                .code = EXCEPTION_SINGLE_STEP,
                .first_chance = true,
            } },
            else => .{ .exception = .{
                .tid = tid,
                // After `int 3` the CPU has already advanced RIP past the
                // patched byte. Windows reports the address of the instruction;
                // matching that is what lets the core's rewind logic be shared.
                .address = if (regs.rip > 0) regs.rip - 1 else 0,
                .code = EXCEPTION_BREAKPOINT,
                .first_chance = true,
            } },
        };
    }

    if (signal == Sig.STOP and self.interrupt_pending) {
        self.interrupt_pending = false;
        if (self.threads_map.getPtr(tid)) |t| t.pending_signal = 0;
        // Reported as a breakpoint because that is what the core recognises as
        // "the interrupt you asked for arrived". See `interrupt`.
        return .{ .exception = .{
            .tid = tid,
            .address = regs.rip,
            .code = EXCEPTION_BREAKPOINT,
            .first_chance = true,
        } };
    }

    return .{ .exception = .{
        .tid = tid,
        .address = regs.rip,
        .code = exceptionCode(signal),
        // Linux offers a fatal signal once, not twice. Reporting it as a first
        // chance would have the core hand it straight back to a program that
        // usually has no handler — and the debuggee would die without the
        // debugger ever saying why. See point 3 in the header.
        .first_chance = false,
    } };
}

/// Signals mapped onto the exception codes the rest of the debugger prints.
/// The numbers are Windows' because the core's vocabulary is; the mapping is
/// by meaning, not by number.
fn exceptionCode(signal: u32) u32 {
    return switch (signal) {
        Sig.SEGV => 0xC0000005, // ACCESS_VIOLATION
        Sig.BUS => 0x80000002, // DATATYPE_MISALIGNMENT
        Sig.ILL => 0xC000001D, // ILLEGAL_INSTRUCTION
        Sig.FPE => 0xC0000094, // INTEGER_DIVIDE_BY_ZERO
        Sig.ABRT => 0xC0000602, // FAIL_FAST_EXCEPTION
        // Anything else keeps its signal number visible rather than being
        // flattened into a generic code that says nothing.
        else => 0xE0000000 | signal,
    };
}

// ---------------------------------------------------------------------------
// Memory
// ---------------------------------------------------------------------------

pub fn readMemory(self: *Self, address: u64, buffer: []u8) !void {
    // Zero bytes is already satisfied. `process_vm_readv` reports success for it,
    // but saying so explicitly keeps this the same shape as the Windows backend,
    // where the API does report failure and a false "unreadable address" was a
    // real bug.
    if (buffer.len == 0) return;

    const local = [1]std.posix.iovec{.{ .base = buffer.ptr, .len = buffer.len }};
    const remote = [1]std.posix.iovec_const{.{
        .base = @ptrFromInt(@as(usize, @intCast(address))),
        .len = buffer.len,
    }};
    const rc = linux.syscall6(
        .process_vm_readv,
        @intCast(self.process_id),
        @intFromPtr(&local),
        1,
        @intFromPtr(&remote),
        1,
        0,
    );
    if (linux.errno(rc) == .SUCCESS and rc == buffer.len) return;

    // Fall back to word-at-a-time PEEKDATA. Slower, but it works where
    // process_vm_readv does not — and refusing here would report a readable
    // address as unreadable.
    try self.peekInto(address, buffer);
}

fn peekInto(self: *Self, address: u64, buffer: []u8) !void {
    const tid = self.anyStoppedThread() orelse return error.ReadMemoryFailed;
    var done: usize = 0;
    while (done < buffer.len) {
        const at = address + done;
        const aligned = at & ~@as(u64, 7);
        var word: u64 = 0;
        _ = ptrace(PTRACE.PEEKDATA, @intCast(tid), @intCast(aligned), @intFromPtr(&word)) catch
            return error.ReadMemoryFailed;
        const bytes = std.mem.asBytes(&word);
        const skip: usize = @intCast(at - aligned);
        const n = @min(8 - skip, buffer.len - done);
        @memcpy(buffer[done .. done + n], bytes[skip .. skip + n]);
        done += n;
    }
}

/// Writing goes through `PTRACE_POKEDATA`, never `process_vm_writev`.
///
/// This is not a fallback, it is the only thing that works: `process_vm_writev`
/// respects page protection, and every breakpoint this debugger plants is a byte
/// written into a read-only text page. `POKEDATA` goes through the tracer's
/// access path and is allowed. Getting this backwards produces a debugger whose
/// breakpoints silently never fire.
pub fn writeMemory(self: *Self, address: u64, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const tid = self.anyStoppedThread() orelse return error.WriteMemoryFailed;

    var done: usize = 0;
    while (done < bytes.len) {
        const at = address + done;
        const aligned = at & ~@as(u64, 7);
        // Read-modify-write: POKEDATA writes a whole word, so the bytes around
        // the ones we care about have to be preserved or we corrupt the
        // instructions next to a breakpoint.
        var word: u64 = 0;
        _ = ptrace(PTRACE.PEEKDATA, @intCast(tid), @intCast(aligned), @intFromPtr(&word)) catch
            return error.WriteMemoryFailed;
        const raw = std.mem.asBytes(&word);
        const skip: usize = @intCast(at - aligned);
        const n = @min(8 - skip, bytes.len - done);
        @memcpy(raw[skip .. skip + n], bytes[done .. done + n]);
        _ = ptrace(PTRACE.POKEDATA, @intCast(tid), @intCast(aligned), @intCast(word)) catch
            return error.WriteMemoryFailed;
        done += n;
    }
}

/// ptrace requests are addressed to a thread, and only to one that is stopped.
/// Any of them can speak for the process's memory.
fn anyStoppedThread(self: *Self) ?u32 {
    for (self.thread_order.items) |tid| {
        const t = self.threads_map.get(tid) orelse continue;
        if (t.stopped and !t.exited) return tid;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Registers
// ---------------------------------------------------------------------------

fn fetchRegs(self: *Self, tid: u32) !UserRegs {
    _ = self;
    var regs: UserRegs = std.mem.zeroes(UserRegs);
    _ = ptrace(PTRACE.GETREGS, @intCast(tid), 0, @intFromPtr(&regs)) catch
        return error.GetContextFailed;
    return regs;
}

pub fn getRegisters(self: *Self, tid: u32) !iface.Registers {
    const r = try self.fetchRegs(tid);
    return .{
        .rip = r.rip,
        .rsp = r.rsp,
        .rbp = r.rbp,
        .rax = r.rax,
        .rbx = r.rbx,
        .rcx = r.rcx,
        .rdx = r.rdx,
        .rsi = r.rsi,
        .rdi = r.rdi,
        .r8 = r.r8,
        .r9 = r.r9,
        .r10 = r.r10,
        .r11 = r.r11,
        .r12 = r.r12,
        .r13 = r.r13,
        .r14 = r.r14,
        .r15 = r.r15,
        .eflags = r.eflags,
    };
}

pub fn setRegisters(self: *Self, tid: u32, regs: iface.Registers) !void {
    // Read-modify-write for the same reason as Windows: the register file holds
    // segments and `orig_rax`, and zeroing `orig_rax` turns a stopped syscall
    // into a restart of syscall number 0.
    var r = try self.fetchRegs(tid);
    r.rip = regs.rip;
    r.rsp = regs.rsp;
    r.rbp = regs.rbp;
    r.rax = regs.rax;
    r.rbx = regs.rbx;
    r.rcx = regs.rcx;
    r.rdx = regs.rdx;
    r.rsi = regs.rsi;
    r.rdi = regs.rdi;
    r.r8 = regs.r8;
    r.r9 = regs.r9;
    r.r10 = regs.r10;
    r.r11 = regs.r11;
    r.r12 = regs.r12;
    r.r13 = regs.r13;
    r.r14 = regs.r14;
    r.r15 = regs.r15;
    r.eflags = regs.eflags;
    _ = ptrace(PTRACE.SETREGS, @intCast(tid), 0, @intFromPtr(&r)) catch
        return error.SetContextFailed;
}

/// Single stepping is a property of the *resume*, not of the register file.
///
/// Windows sets the trap flag in EFLAGS; Linux has `PTRACE_SINGLESTEP`, and the
/// kernel manages the flag itself. Setting TF by hand appears to work and then
/// leaks: the flag survives into signal handlers and the kernel's own
/// bookkeeping disagrees with it. So this records the intent and
/// `resumeExecution` picks the request.
pub fn setSingleStep(self: *Self, tid: u32, enabled: bool) !void {
    const t = self.threads_map.getPtr(tid) orelse return error.UnknownThread;
    t.single_step = enabled;
}

// ---------------------------------------------------------------------------
// Hardware watchpoints (Dr0-Dr3)
//
// Same four slots and the same Dr7 encoding as x86 everywhere; only the way to
// reach the registers differs — POKEUSER into `struct user` instead of a
// CONTEXT with CONTEXT_DEBUG_REGISTERS.
// ---------------------------------------------------------------------------

/// The hardware watches 1, 2, 4 or 8 bytes, aligned to that width. Rounds **up**
/// when the size is not a legal width: covering a byte too many gives a spurious
/// stop the user can see and explain, covering too few silently misses the write
/// they asked to catch.
fn watchLength(address: u64, size: u8) ?u8 {
    if (size == 0 or size > 8) return null;
    var width: u8 = 1;
    while (width < size) width *= 2; // 1, 2, 4, 8
    return if (address % width == 0) width else null;
}

/// LEN encoding. 4 and 8 are **not** in numeric order: 8 bytes is 0b10 and 4
/// bytes is 0b11. Backwards watches the wrong span and shows up no other way.
fn encodeLength(width: u8) ?u2 {
    return switch (width) {
        1 => 0b00,
        2 => 0b01,
        8 => 0b10,
        4 => 0b11,
        else => null,
    };
}

/// Rewrite one slot's fields in Dr7, leaving the other three alone. L0..L3 are at
/// bits 0, 2, 4, 6; from bit 16 each slot has a 4-bit group with R/W low and LEN
/// high.
fn encodeDr7(current: u64, slot: u2, watch: ?iface.Watch) ?u64 {
    const enable_shift: u6 = @as(u6, slot) * 2;
    const field_shift: u6 = 16 + @as(u6, slot) * 4;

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

fn firedSlot(dr6: u64) ?u2 {
    for (0..4) |i| {
        if (dr6 & (@as(u64, 1) << @intCast(i)) != 0) return @intCast(i);
    }
    return null;
}

fn debugRegisterOffset(index: usize) usize {
    return DEBUGREG_OFFSET + index * 8;
}

fn peekDebugRegister(self: *Self, tid: u32, index: usize) !u64 {
    _ = self;
    var value: u64 = 0;
    _ = try ptrace(
        PTRACE.PEEKUSER,
        @intCast(tid),
        debugRegisterOffset(index),
        @intFromPtr(&value),
    );
    return value;
}

fn pokeDebugRegister(self: *Self, tid: u32, index: usize, value: u64) !void {
    _ = self;
    _ = try ptrace(
        PTRACE.POKEUSER,
        @intCast(tid),
        debugRegisterOffset(index),
        @intCast(value),
    );
}

pub fn setWatchpoint(self: *Self, tid: u32, slot: u2, watch: ?iface.Watch) !void {
    const current = self.peekDebugRegister(tid, 7) catch return error.SetContextFailed;
    const dr7 = encodeDr7(current, slot, watch) orelse return error.WatchpointNotExpressible;
    const address = if (watch) |w| w.address else 0;
    self.pokeDebugRegister(tid, @intCast(slot), address) catch return error.SetContextFailed;
    // Stale hit bits would be read as a fresh hit by the next event.
    self.pokeDebugRegister(tid, 6, 0) catch return error.SetContextFailed;
    self.pokeDebugRegister(tid, 7, dr7) catch return error.SetContextFailed;
}

/// Which watchpoint fired, clearing the status as we go. The CPU never clears Dr6
/// itself, so leaving it set makes every later single step look like the same
/// watchpoint firing again.
pub fn watchpointHit(self: *Self, tid: u32) !?u2 {
    const dr6 = self.peekDebugRegister(tid, 6) catch return error.GetContextFailed;
    const slot = firedSlot(dr6);
    if (dr6 != 0) self.pokeDebugRegister(tid, 6, 0) catch return error.SetContextFailed;
    return slot;
}

// ---------------------------------------------------------------------------
// Modules, from /proc/<pid>/maps
// ---------------------------------------------------------------------------

/// One executable image, as `/proc/<pid>/maps` describes it: the lowest mapped
/// address of a file that has at least one executable mapping.
pub const MappedImage = struct {
    path: []const u8,
    base: u64,
};

/// Parse `/proc/<pid>/maps` into one entry per executable image.
///
/// A single ELF appears as several lines — text, rodata, data — and the load
/// address is the lowest of them, not the address of the executable one. Taking
/// the executable line's address instead is off by a page or two, which is worse
/// than being wrong: every symbol resolves to a plausible neighbour.
///
/// Anonymous mappings, `[stack]`, `[heap]`, `[vdso]` and deleted files are
/// skipped: none of them has an image to read symbols from.
pub fn parseMaps(
    gpa: std.mem.Allocator,
    text: []const u8,
    out: *std.ArrayList(MappedImage),
) !void {
    var lowest: std.StringHashMapUnmanaged(u64) = .empty;
    var executable: std.StringHashMapUnmanaged(void) = .empty;
    var order: std.ArrayList([]const u8) = .empty;
    defer {
        lowest.deinit(gpa);
        executable.deinit(gpa);
        order.deinit(gpa);
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const range = fields.next() orelse continue;
        const perms = fields.next() orelse continue;
        _ = fields.next() orelse continue; // offset
        _ = fields.next() orelse continue; // dev
        _ = fields.next() orelse continue; // inode
        const path = fields.next() orelse continue;

        if (path.len == 0 or path[0] != '/') continue;
        // The kernel appends " (deleted)" as a *separate* whitespace-delimited
        // word, so it is the next token and not a suffix of the path. Testing the
        // path with `endsWith` never matches, and a file that has been unlinked
        // gets registered as a module whose image cannot be reopened.
        if (fields.next()) |trailer| {
            if (std.mem.eql(u8, trailer, "(deleted)")) continue;
        }

        const dash = std.mem.indexOfScalar(u8, range, '-') orelse continue;
        const start = std.fmt.parseInt(u64, range[0..dash], 16) catch continue;

        const gop = try lowest.getOrPut(gpa, path);
        if (!gop.found_existing) {
            gop.value_ptr.* = start;
            try order.append(gpa, path);
        } else if (start < gop.value_ptr.*) {
            gop.value_ptr.* = start;
        }
        if (std.mem.indexOfScalar(u8, perms, 'x') != null)
            try executable.put(gpa, path, {});
    }

    for (order.items) |path| {
        if (!executable.contains(path)) continue;
        try out.append(gpa, .{ .path = path, .base = lowest.get(path).? });
    }
}

fn readMaps(self: *Self) ![]u8 {
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "/proc/{d}/maps", .{self.process_id});
    return readProcFile(self.allocator, path.ptr);
}

fn clearModules(self: *Self) void {
    var it = self.known_modules.keyIterator();
    while (it.next()) |k| self.allocator.free(k.*);
    self.known_modules.clearRetainingCapacity();
}

/// Diff the current mappings against what we have already reported, and queue
/// the difference as load/unload events. This is Linux's substitute for
/// `LOAD_DLL_DEBUG_EVENT` — see point 4 in the header.
fn scanModules(self: *Self) !void {
    const text = self.readMaps() catch return;
    defer self.allocator.free(text);

    var images: std.ArrayList(MappedImage) = .empty;
    defer images.deinit(self.allocator);
    try parseMaps(self.allocator, text, &images);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(self.allocator);

    for (images.items) |image| {
        try seen.put(self.allocator, image.path, {});
        if (self.known_modules.get(image.path) != null) continue;
        // The main image is reported as `process_created`, not as a module load;
        // reporting it twice would register the exe under two entries and the
        // second would win for address lookups.
        const owned_path = try self.allocator.dupe(u8, image.path);
        errdefer self.allocator.free(owned_path);
        try self.known_modules.put(self.allocator, owned_path, image.base);
        if (std.mem.eql(u8, image.path, self.image_path)) continue;
        // Kept alive past the next wait on purpose: the contract allows it, and
        // it is what lets these events sit in a queue.
        const event_path = try self.allocator.dupe(u8, image.path);
        try self.paths.append(self.allocator, event_path);
        try self.pending.append(self.allocator, .{ .module_loaded = .{
            .base_address = image.base,
            .path = event_path,
        } });
    }

    // Gone since last time. Unlike Windows this is noticed at the next stop
    // rather than at the moment of unmapping, but reporting it late still beats
    // answering questions about a range that is no longer mapped.
    var gone: std.ArrayList([]const u8) = .empty;
    defer gone.deinit(self.allocator);
    var it = self.known_modules.iterator();
    while (it.next()) |entry| {
        if (seen.contains(entry.key_ptr.*)) continue;
        try gone.append(self.allocator, entry.key_ptr.*);
    }
    for (gone.items) |path| {
        const base = self.known_modules.get(path).?;
        const key = self.known_modules.getKey(path).?;
        _ = self.known_modules.remove(path);
        self.allocator.free(key);
        try self.pending.append(self.allocator, .{ .module_unloaded = .{ .base_address = base } });
    }
}

/// Where the main image is loaded. For a non-PIE executable this is its link
/// address; for a PIE it is wherever the kernel put it.
fn mainImageBase(self: *Self) !u64 {
    // Empty only if `resolveImagePath` was skipped, which no path does any more.
    // Checked anyway: with an empty path the comparison below matches nothing and
    // the error would name the wrong cause.
    if (self.image_path.len == 0) return error.ImagePathUnknown;

    const text = try self.readMaps();
    defer self.allocator.free(text);

    var images: std.ArrayList(MappedImage) = .empty;
    defer images.deinit(self.allocator);
    try parseMaps(self.allocator, text, &images);

    for (images.items) |image| {
        if (std.mem.eql(u8, image.path, self.image_path)) return image.base;
    }
    // Nothing matched the exe path, which cannot happen for a process that is
    // running it — so something is wrong that we do not understand.
    //
    // FOUND BY AUDIT: this returned 0, and 0 is an address. Every RVA was then
    // resolved against the wrong base, which does not fail: it produces a
    // complete set of plausible, uniformly wrong function names. Neither zero nor
    // "the first mapping" is an answer; the honest one is to refuse.
    return error.MainImageBaseUnknown;
}

/// Read `/proc/<pid>/exe`. **Fails by name**, and everything below depends on it.
///
/// FOUND BY AUDIT: this used to `return` on both failure paths without saying so,
/// and it is the only silent degradation left in this project. The consequences do
/// not look like a path problem from anywhere else:
///
///   - `mainImageBase` finds no mapping matching an empty path, so the image base
///     is unknown and nothing resolves against the right addresses;
///   - `scanModules`'s "skip the main image" test compares against that empty path
///     and never matches, so the exe is registered a second time as a library —
///     and the second entry wins address lookups.
///
/// The result was a session with no symbols at all and not one word about why. So:
/// refuse to build a target we know is blind.
fn resolveImagePath(self: *Self) !void {
    var buf: [64]u8 = undefined;
    const link = try std.fmt.bufPrintZ(&buf, "/proc/{d}/exe", .{self.process_id});
    var target: [4096]u8 = undefined;
    const n = linux.readlink(link.ptr, &target, target.len);
    if (linux.errno(n) != .SUCCESS) return error.ImagePathUnknown;
    // readlink does not terminate what it writes, and it does not truncate
    // silently either — a full buffer means the path was longer, and taking it
    // anyway would name a different file.
    if (n >= target.len) return error.ImagePathTooLong;
    if (n == 0) return error.ImagePathUnknown;
    if (self.image_path.len > 0) self.allocator.free(self.image_path);
    self.image_path = try self.allocator.dupe(u8, target[0..n]);
}

/// The debuggee's own image path, from the loader's point of view. On attach
/// there is no command line, so this is the only source for it.
pub fn mainImagePath(self: *Self) []const u8 {
    return self.image_path;
}

// ---------------------------------------------------------------------------
// Output and console
// ---------------------------------------------------------------------------

/// Drain whatever the debuggee has written. Never blocks: the pipe is read
/// non-blocking, because the debuggee sits stopped most of the time and would
/// never fill a blocking read.
pub fn readOutput(self: *Self, buffer: []u8) usize {
    const fd = self.output_pipe orelse return 0;
    if (buffer.len == 0) return 0;
    const rc = linux.read(fd, buffer.ptr, buffer.len);
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        else => 0, // EAGAIN on an empty pipe is the normal case, not a failure
    };
}

var console_interrupt_flag: ?*std.atomic.Value(bool) = null;

fn sigintHandler(_: linux.SIG) callconv(.c) void {
    if (console_interrupt_flag) |flag| flag.store(true, .release);
}

/// Route ^C to `flag` instead of killing the debugger.
///
/// Best effort, like the Windows one: a debugger driven over a pipe with no
/// terminal has nothing to install into, and that is not a reason to refuse to
/// start. Note that the debuggee does *not* get the SIGINT — it is in its own
/// process group only if the shell put it there, and the interrupt the user
/// wants is "stop the program", which the wait loop does through `interrupt`.
pub fn catchConsoleInterrupt(flag: *std.atomic.Value(bool)) void {
    console_interrupt_flag = flag;
    var action: linux.Sigaction = .{
        .handler = .{ .handler = sigintHandler },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    _ = linux.sigaction(@enumFromInt(Sig.INT), &action, null);
}

/// Linux has no minidumps. A core file is the equivalent, and reading one would
/// be a fourth kind of target rather than a variant of this — so this refuses by
/// name instead of writing something that is not a dump.
pub fn writeDump(self: *Self, path: []const u8) !void {
    _ = .{ self, path };
    return error.MinidumpsAreWindowsOnly;
}

// ---------------------------------------------------------------------------
// Tests
//
// Only the pure parts. Anything that traces a process needs a process, and that
// belongs in the integration suite — see TESTING.md. These run when the test
// binary is built for Linux; on Windows this file is not compiled at all.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "WaitStatus.decode separates the four shapes" {
    // Exited with code 3: 3 << 8.
    try testing.expectEqual(WaitStatus{ .exited = 3 }, WaitStatus.decode(3 << 8));
    // Exit code 0 is not "no status": the whole word is zero and it must still
    // decode as an exit, or a clean run looks like a signal 0.
    try testing.expectEqual(WaitStatus{ .exited = 0 }, WaitStatus.decode(0));
    // Killed by SIGKILL.
    try testing.expectEqual(WaitStatus{ .signalled = 9 }, WaitStatus.decode(9));
    // Stopped by SIGTRAP, no ptrace event.
    try testing.expectEqual(
        WaitStatus{ .stopped = .{ .signal = 5, .event = 0 } },
        WaitStatus.decode((5 << 8) | 0x7f),
    );
    // Stopped by SIGTRAP carrying PTRACE_EVENT_CLONE. Losing the event code here
    // is how a new thread ends up untraced and running.
    try testing.expectEqual(
        WaitStatus{ .stopped = .{ .signal = 5, .event = PTRACE_EVENT_CLONE } },
        WaitStatus.decode((PTRACE_EVENT_CLONE << 16) | (5 << 8) | 0x7f),
    );
    try testing.expectEqual(WaitStatus.continued, WaitStatus.decode(0xffff));
}

test "watchLength rounds up to a legal width, or refuses" {
    try testing.expectEqual(@as(?u8, 1), watchLength(0x1001, 1));
    try testing.expectEqual(@as(?u8, 2), watchLength(0x1002, 2));
    try testing.expectEqual(@as(?u8, 4), watchLength(0x1004, 4));
    try testing.expectEqual(@as(?u8, 8), watchLength(0x1008, 8));
    // Odd sizes round up: missing the write we were asked to catch is the
    // failure that costs an afternoon.
    try testing.expectEqual(@as(?u8, 4), watchLength(0x1004, 3));
    try testing.expectEqual(@as(?u8, 8), watchLength(0x1008, 5));
    // Alignment applies to the *rounded* width.
    try testing.expectEqual(@as(?u8, null), watchLength(0x1002, 3));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1001, 2));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1004, 8));
    // Hostile values: zero bytes and more than the hardware can express.
    try testing.expectEqual(@as(?u8, null), watchLength(0x1000, 0));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1000, 9));
    try testing.expectEqual(@as(?u8, null), watchLength(0x1000, 255));
    // Address 0 is aligned to everything, and maxInt is aligned to nothing.
    try testing.expectEqual(@as(?u8, 8), watchLength(0, 8));
    try testing.expectEqual(@as(?u8, null), watchLength(std.math.maxInt(u64), 2));
}

test "encodeDr7 touches only its own slot" {
    const w: iface.Watch = .{ .address = 0x1000, .size = 4, .kind = .write };
    const one = encodeDr7(0, 1, w).?;
    // L1 set, and the slot-1 field is RW=01 LEN=11 at bit 20.
    try testing.expectEqual(@as(u64, 1) << 2, one & 0b11111111);
    try testing.expectEqual(@as(u64, 0b1101), (one >> 20) & 0b1111);

    // Adding slot 3 leaves slot 1 exactly as it was.
    const both = encodeDr7(one, 3, .{ .address = 0x2000, .size = 8, .kind = .read_write }).?;
    try testing.expectEqual(@as(u64, 0b1101), (both >> 20) & 0b1111);
    try testing.expectEqual(@as(u64, 0b1011), (both >> 28) & 0b1111);
    try testing.expect(both & (1 << 2) != 0);
    try testing.expect(both & (1 << 6) != 0);

    // Clearing slot 1 leaves slot 3 alone.
    const cleared = encodeDr7(both, 1, null).?;
    try testing.expectEqual(@as(u64, 0), (cleared >> 20) & 0b1111);
    try testing.expect(cleared & (1 << 2) == 0);
    try testing.expect(cleared & (1 << 6) != 0);
    try testing.expectEqual(@as(u64, 0b1011), (cleared >> 28) & 0b1111);

    // A request the hardware cannot express is refused, not rounded into
    // something that watches the wrong bytes.
    try testing.expectEqual(
        @as(?u64, null),
        encodeDr7(0, 0, .{ .address = 0x1001, .size = 2, .kind = .write }),
    );
}

test "firedSlot reports the lowest set bit and ignores BS" {
    try testing.expectEqual(@as(?u2, null), firedSlot(0));
    try testing.expectEqual(@as(?u2, 0), firedSlot(1));
    try testing.expectEqual(@as(?u2, 2), firedSlot(0b100));
    try testing.expectEqual(@as(?u2, 3), firedSlot(0b1000));
    // Bit 14 is BS, an ordinary single step. Reporting it as slot 0 would turn
    // every step into a watchpoint hit.
    try testing.expectEqual(@as(?u2, null), firedSlot(1 << 14));
    try testing.expectEqual(@as(?u2, 1), firedSlot((1 << 14) | 0b10));
}

test "parseMaps takes the lowest mapping of each executable image" {
    const gpa = testing.allocator;
    // Real shape: several lines per ELF, the executable one not first, plus the
    // anonymous and pseudo-file mappings that must not become modules.
    const text =
        \\555555554000-555555555000 r--p 00000000 08:20 1234    /home/u/prog
        \\555555555000-555555556000 r-xp 00001000 08:20 1234    /home/u/prog
        \\555555556000-555555557000 rw-p 00002000 08:20 1234    /home/u/prog
        \\7ffff7d80000-7ffff7da8000 r--p 00000000 08:20 5678    /usr/lib/libc.so.6
        \\7ffff7da8000-7ffff7f35000 r-xp 00028000 08:20 5678    /usr/lib/libc.so.6
        \\7ffff7fbd000-7ffff7fbf000 rw-p 00000000 00:00 0
        \\7ffff7fc5000-7ffff7fc9000 r--p 00000000 00:00 0       [vvar]
        \\7ffff7fc9000-7ffff7fcb000 r-xp 00000000 00:00 0       [vdso]
        \\7ffffffde000-7ffffffff000 rw-p 00000000 00:00 0       [stack]
        \\7ffff0000000-7ffff0001000 r-xp 00000000 08:20 9999    /tmp/gone.so (deleted)
        \\
    ;
    var out: std.ArrayList(MappedImage) = .empty;
    defer out.deinit(gpa);
    try parseMaps(gpa, text, &out);

    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("/home/u/prog", out.items[0].path);
    // The lowest line, not the executable one: 0x...54000, not 0x...55000.
    try testing.expectEqual(@as(u64, 0x555555554000), out.items[0].base);
    try testing.expectEqualStrings("/usr/lib/libc.so.6", out.items[1].path);
    try testing.expectEqual(@as(u64, 0x7ffff7d80000), out.items[1].base);
}

test "parseMaps ignores files with no executable mapping" {
    const gpa = testing.allocator;
    // A mapped data file is not a module: there is nothing to disassemble and no
    // symbols to read, and registering it would claim an address range.
    const text =
        \\400000-401000 r--p 00000000 08:20 42    /var/data/table.bin
        \\401000-402000 rw-p 00001000 08:20 42    /var/data/table.bin
        \\
    ;
    var out: std.ArrayList(MappedImage) = .empty;
    defer out.deinit(gpa);
    try parseMaps(gpa, text, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "parseMaps survives truncated and empty input" {
    const gpa = testing.allocator;
    var out: std.ArrayList(MappedImage) = .empty;
    defer out.deinit(gpa);

    try parseMaps(gpa, "", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    // A line cut off mid-read of /proc: no crash, and nothing invented from it.
    try parseMaps(gpa, "555555554000-5555555", &out);
    try parseMaps(gpa, "555555554000-555555555000 r-xp 00000000 08:20", &out);
    try parseMaps(gpa, "not a maps line at all\n\n\n", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    // A range with no dash cannot be parsed; it must not become a module at 0.
    try parseMaps(gpa, "zzzz r-xp 0 0:0 0 /bin/x\n", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "exceptionCode keeps unknown signals visible" {
    try testing.expectEqual(@as(u32, 0xC0000005), exceptionCode(Sig.SEGV));
    try testing.expectEqual(@as(u32, 0xC000001D), exceptionCode(Sig.ILL));
    // An unmapped signal keeps its number rather than being flattened into a
    // generic code that would send someone looking at the wrong fault.
    try testing.expectEqual(@as(u32, 0xE0000000 | 31), exceptionCode(31));
    try testing.expectEqual(@as(u32, 0xE0000000), exceptionCode(0));
}
