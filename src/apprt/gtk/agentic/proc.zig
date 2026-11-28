//! Asynchronous subprocess helper for the agentic panels.
//!
//! Everything here runs on the GTK main loop via GSubprocess, so callbacks
//! are always invoked on the main thread and may touch widgets directly.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");

const log = std.log.scoped(.agentic_proc);

pub const alloc = std.heap.c_allocator;

/// Result of a finished command. Slices are only valid for the duration
/// of the callback.
pub const Result = struct {
    /// True if the process ran and exited with status 0.
    ok: bool,
    /// True if the process could not be spawned at all (e.g. not installed).
    spawn_failed: bool = false,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

/// Callback signature. `ctx` is whatever was passed to `run`.
pub fn Callback(comptime T: type) type {
    return *const fn (ctx: *T, result: Result) void;
}

/// A reference-counted "liveness" token. Panels own one and pass it to
/// every async operation; when the panel is destroyed it marks the token
/// dead so late callbacks are dropped instead of touching freed memory.
pub const Alive = struct {
    refs: u32 = 1,
    alive: bool = true,

    pub fn create() *Alive {
        const a = alloc.create(Alive) catch @panic("oom");
        a.* = .{};
        return a;
    }

    pub fn ref(self: *Alive) *Alive {
        self.refs += 1;
        return self;
    }

    pub fn unref(self: *Alive) void {
        self.refs -= 1;
        if (self.refs == 0) alloc.destroy(self);
    }

    /// Mark dead and drop the owner's reference.
    pub fn kill(self: *Alive) void {
        self.alive = false;
        self.unref();
    }
};

fn Pending(comptime T: type) type {
    return struct {
        ctx: *T,
        alive: *Alive,
        cb: Callback(T),
    };
}

/// Run `argv` in `cwd` asynchronously, calling `cb(ctx, result)` on the
/// main thread when it exits. If `alive` is killed before the process
/// exits the callback is not called.
pub fn run(
    comptime T: type,
    alive: *Alive,
    cwd: ?[]const u8,
    argv: []const []const u8,
    stdin: ?[]const u8,
    ctx: *T,
    cb: Callback(T),
) void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const c_argv = arena.alloc(?[*:0]const u8, argv.len + 1) catch return;
    for (argv, 0..) |arg, i| {
        c_argv[i] = (arena.dupeSentinel(u8, arg, 0) catch return).ptr;
    }
    c_argv[argv.len] = null;

    const launcher = gio.SubprocessLauncher.new(.{
        .stdout_pipe = true,
        .stderr_pipe = true,
        .stdin_pipe = stdin != null,
    });
    defer launcher.unref();
    if (cwd) |dir| {
        const dir_z = arena.dupeSentinel(u8, dir, 0) catch return;
        launcher.setCwd(dir_z);
    }
    // Never let git/gh block on an interactive prompt or pager.
    launcher.setenv("GIT_TERMINAL_PROMPT", "0", 1);
    launcher.setenv("GIT_PAGER", "cat", 1);
    launcher.setenv("GH_PAGER", "cat", 1);
    launcher.setenv("GH_PROMPT_DISABLED", "1", 1);
    launcher.setenv("NO_COLOR", "1", 1);

    var err: ?*glib.Error = null;
    const proc = launcher.spawnv(@ptrCast(c_argv.ptr), &err) orelse {
        if (err) |e| {
            log.debug("spawn {s} failed: {s}", .{ argv[0], e.f_message orelse "?" });
            e.free();
        }
        cb(ctx, .{ .ok = false, .spawn_failed = true });
        return;
    };

    const P = Pending(T);
    const pending = alloc.create(P) catch return;
    pending.* = .{ .ctx = ctx, .alive = alive.ref(), .cb = cb };

    // Use the byte-buffer API (not the UTF-8 one): outputs like
    // `git status -z` contain NUL separators.
    const stdin_bytes: ?*glib.Bytes = if (stdin) |s| glib.Bytes.new(s.ptr, s.len) else null;
    defer if (stdin_bytes) |b| b.unref();

    proc.communicateAsync(stdin_bytes, null, &(struct {
        fn done(
            source: ?*gobject.Object,
            res: *gio.AsyncResult,
            data: ?*anyopaque,
        ) callconv(.c) void {
            const p: *P = @ptrCast(@alignCast(data.?));
            defer alloc.destroy(p);
            defer p.alive.unref();
            const sp: *gio.Subprocess = @ptrCast(source.?);
            defer sp.unref();

            var out: ?*glib.Bytes = null;
            var errout: ?*glib.Bytes = null;
            var gerr: ?*glib.Error = null;
            const ok = sp.communicateFinish(res, @ptrCast(&out), @ptrCast(&errout), &gerr) != 0;
            defer if (out) |b| b.unref();
            defer if (errout) |b| b.unref();
            if (gerr) |e| e.free();

            if (!p.alive.alive) return;
            p.cb(p.ctx, .{
                .ok = ok and sp.getSuccessful() != 0,
                .stdout = bytesSlice(out),
                .stderr = bytesSlice(errout),
            });
        }
    }).done, pending);
}

fn bytesSlice(b: ?*glib.Bytes) []const u8 {
    const bytes = b orelse return "";
    var len: usize = 0;
    const ptr = bytes.getData(&len) orelse return "";
    return ptr[0..len];
}

/// Fire-and-forget command; logs failures.
pub fn spawnDetached(cwd: ?[]const u8, argv: []const []const u8) void {
    const Dummy = struct {
        fn cb(_: *u8, r: Result) void {
            if (!r.ok) log.warn("command failed: {s}", .{r.stderr});
        }
    };
    const alive = Alive.create();
    defer alive.kill();
    var dummy: u8 = 0;
    // Note: `dummy` lives on the stack but the callback ignores ctx
    // content; we only need a stable non-null pointer type.
    run(u8, alive, cwd, argv, null, &dummy, Dummy.cb);
}

/// Returns true if `name` resolves to an executable in $PATH.
pub fn have(name: [:0]const u8) bool {
    const p = glib.findProgramInPath(name) orelse return false;
    glib.free(p);
    return true;
}

/// Iterate NUL- or newline-separated records.
pub fn lines(buf: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, buf, '\n');
}
