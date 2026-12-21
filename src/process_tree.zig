//! Ends a harness together with the processes it started. On POSIX the
//! harness leads its own process group (`pgid` 0 at spawn). On Windows it runs
//! in a Job Object that kills every process in it when the job is terminated
//! or its last handle closes, so the tree also ends when the host crashes.
//! Processes that leave the group (`setsid`) or the job are not tracked.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.agent);

const is_windows = builtin.os.tag == .windows;
const win = std.os.windows;

/// How long the rest of the group may take to exit after SIGTERM before it
/// is killed.
const group_term_grace_ms = 2000;

/// Spawn the harness suspended so it joins the job before it can start
/// children; `Tree.attach` resumes it.
pub const start_suspended = is_windows;

pub const Signal = enum { terminate, kill };

pub const Tree = struct {
    /// The job the harness runs in, or null when it could not join one;
    /// `taskkill /T` then ends its tree instead.
    job: if (is_windows) ?win.HANDLE else void,

    /// Prepares the tree for a harness about to start.
    pub fn create(provider: []const u8) Tree {
        if (!is_windows) return .{ .job = {} };
        return .{ .job = createJob() catch |e| blk: {
            log.warn("{s}: cannot create a job object ({t}: {t}); its processes are stopped with taskkill", .{ provider, e, win.GetLastError() });
            break :blk null;
        } };
    }

    /// Adds the spawned harness to the tree and lets it run. On failure the
    /// harness is killed and reaped, and the tree is closed.
    pub fn attach(t: *Tree, io: Io, child: *std.process.Child, provider: []const u8) error{ResumeFailed}!void {
        if (!is_windows) return;
        const process = child.id.?;
        if (t.job) |job| if (!AssignProcessToJobObject(job, process).toBool()) {
            log.warn("{s}: cannot add the harness to a job object ({t}); its processes are stopped with taskkill", .{ provider, win.GetLastError() });
            t.close();
        };
        if (win.ntdll.NtResumeThread(child.thread_handle, null) != .SUCCESS) {
            _ = win.ntdll.NtTerminateProcess(process, @fromBackingInt(1));
            if (child.wait(io)) |_| {} else |_| {}
            t.close();
            return error.ResumeFailed;
        }
    }

    /// Signals the harness and its descendants while the harness runs.
    pub fn signal(t: *Tree, io: Io, gpa: Allocator, pid: std.process.Child.Id, how: Signal) void {
        if (is_windows) {
            if (t.job) |job| if (TerminateJobObject(job, 1).toBool()) return;
            if (windowsPid(pid)) |id_number| {
                var buf: [24]u8 = undefined;
                const id = std.fmt.bufPrint(&buf, "{d}", .{id_number}) catch unreachable;
                const argv: []const []const u8 = switch (how) {
                    .terminate => &.{ "taskkill", "/T", "/PID", id },
                    .kill => &.{ "taskkill", "/F", "/T", "/PID", id },
                };
                if (std.process.run(gpa, io, .{ .argv = argv })) |res| {
                    gpa.free(res.stdout);
                    gpa.free(res.stderr);
                    if (res.term == .exited and res.term.exited == 0) return;
                } else |_| {}
            }
            if (how == .kill) _ = win.ntdll.NtTerminateProcess(pid, @fromBackingInt(1));
            return;
        }
        std.posix.kill(-pid, switch (how) {
            .terminate => .TERM,
            .kill => .KILL,
        }) catch {};
    }

    /// Ends the processes the harness left behind once it exited. On POSIX
    /// the group gets SIGTERM, and SIGKILL when members remain after
    /// `group_term_grace_ms`; this waits only while members remain. On
    /// Windows the job is terminated.
    pub fn endRest(t: *Tree, io: Io, pid: std.process.Child.Id) void {
        if (is_windows) {
            if (t.job) |job| _ = TerminateJobObject(job, 1);
            return;
        }
        std.posix.kill(-pid, .TERM) catch return;
        const poll_ms = 20;
        for (0..group_term_grace_ms / poll_ms) |_| {
            std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch return;
            io.sleep(.fromMilliseconds(poll_ms), .awake) catch {
                std.posix.kill(-pid, .KILL) catch {};
                io.recancel();
                return;
            };
        }
        std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch return;
        std.posix.kill(-pid, .KILL) catch {};
    }

    /// Releases the tree. On Windows this ends processes still in the job.
    pub fn close(t: *Tree) void {
        if (!is_windows) return;
        if (t.job) |job| win.CloseHandle(job);
        t.job = null;
    }
};

/// A job that kills its processes when its last handle closes. Its handle
/// is not inherited, and it never lets a process break away.
fn createJob() error{ CreateJobFailed, SetLimitFailed }!win.HANDLE {
    const job = CreateJobObjectW(null, null) orelse return error.CreateJobFailed;
    const info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{ .BasicLimitInformation = .{ .LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE } };
    if (!SetInformationJobObject(job, .ExtendedLimitInformation, &info, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)).toBool()) {
        win.CloseHandle(job);
        return error.SetLimitFailed;
    }
    return job;
}

/// The process ID behind a Windows process handle.
fn windowsPid(handle: std.process.Child.Id) ?usize {
    var info: win.PROCESS.BASIC_INFORMATION = undefined;
    const status = win.ntdll.NtQueryInformationProcess(handle, .BasicInformation, &info, @sizeOf(win.PROCESS.BASIC_INFORMATION), null);
    if (status != .SUCCESS) return null;
    return info.UniqueProcessId;
}

// Job Object bindings missing from `std.os.windows.kernel32`.

const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: win.DWORD = 0x2000;

const JOBOBJECTINFOCLASS = enum(c_int) {
    ExtendedLimitInformation = 9,
    _,
};

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: win.LARGE_INTEGER = 0,
    PerJobUserTimeLimit: win.LARGE_INTEGER = 0,
    LimitFlags: win.DWORD,
    MinimumWorkingSetSize: win.SIZE_T = 0,
    MaximumWorkingSetSize: win.SIZE_T = 0,
    ActiveProcessLimit: win.DWORD = 0,
    Affinity: win.ULONG_PTR = 0,
    PriorityClass: win.DWORD = 0,
    SchedulingClass: win.DWORD = 0,
};

const IO_COUNTERS = extern struct {
    ReadOperationCount: win.ULONGLONG = 0,
    WriteOperationCount: win.ULONGLONG = 0,
    OtherOperationCount: win.ULONGLONG = 0,
    ReadTransferCount: win.ULONGLONG = 0,
    WriteTransferCount: win.ULONGLONG = 0,
    OtherTransferCount: win.ULONGLONG = 0,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: IO_COUNTERS = .{},
    ProcessMemoryLimit: win.SIZE_T = 0,
    JobMemoryLimit: win.SIZE_T = 0,
    PeakProcessMemoryUsed: win.SIZE_T = 0,
    PeakJobMemoryUsed: win.SIZE_T = 0,
};

comptime {
    // The documented x64 size.
    if (is_windows and @sizeOf(usize) == 8) std.debug.assert(@sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == 144);
}

extern "kernel32" fn CreateJobObjectW(
    lpJobAttributes: ?*win.SECURITY_ATTRIBUTES,
    lpName: ?win.LPCWSTR,
) callconv(.winapi) ?win.HANDLE;

extern "kernel32" fn SetInformationJobObject(
    hJob: win.HANDLE,
    JobObjectInformationClass: JOBOBJECTINFOCLASS,
    lpJobObjectInformation: *const anyopaque,
    cbJobObjectInformationLength: win.DWORD,
) callconv(.winapi) win.BOOL;

extern "kernel32" fn AssignProcessToJobObject(
    hJob: win.HANDLE,
    hProcess: win.HANDLE,
) callconv(.winapi) win.BOOL;

extern "kernel32" fn TerminateJobObject(
    hJob: win.HANDLE,
    uExitCode: win.UINT,
) callconv(.winapi) win.BOOL;
