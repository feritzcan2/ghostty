//! External implements a termio backend that performs IO on a
//! caller-supplied file descriptor instead of spawning a subprocess.
const External = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const global = @import("../global.zig");
const xev = global.xev;
const fastmem = @import("../fastmem.zig");
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const apprt = @import("../apprt.zig");
const internal_os = @import("../os/main.zig");

const log = std.log.scoped(.io_external);

/// Ghostty owns this duplicate until it is moved to ThreadData. The fd
/// supplied by the embedder always remains caller-owned.
fd: ?posix.fd_t,
consumed: ?*const fn (?*anyopaque, usize) callconv(.c) void,
userdata: ?*anyopaque,

pub const Config = struct {
    fd: posix.fd_t,
    consumed: ?*const fn (?*anyopaque, usize) callconv(.c) void = null,
    userdata: ?*anyopaque = null,
};

pub fn init(cfg: Config) !External {
    if (cfg.fd < 0) return error.InvalidExternalFd;
    const duplicate = std.c.dup(cfg.fd);
    if (posix.errno(duplicate) != .SUCCESS) return error.InvalidExternalFd;
    const fd: posix.fd_t = @intCast(duplicate);
    errdefer closeFd(fd);
    const flags = try fcntl(fd, posix.F.GETFD, 0);
    _ = try fcntl(fd, posix.F.SETFD, flags | posix.FD_CLOEXEC);
    return .{
        .fd = fd,
        .consumed = cfg.consumed,
        .userdata = cfg.userdata,
    };
}

pub fn deinit(self: *External) void {
    if (self.fd) |fd| closeFd(fd);
    self.fd = null;
}

pub fn initTerminal(self: *External, term: *terminal.Terminal) void {
    _ = self;
    _ = term;
}

pub fn threadEnter(
    self: *External,
    alloc: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    const fd = self.fd orelse return error.ExternalFdAlreadyMoved;

    const pipe = try internal_os.pipe();
    errdefer closeFd(pipe[0]);
    errdefer closeFd(pipe[1]);

    var stream = xev.Stream.initFd(fd);
    errdefer stream.deinit();

    const state = try alloc.create(State);
    errdefer alloc.destroy(state);
    state.* = .{
        .surface_mailbox = io.surface_mailbox,
        .consumed = self.consumed,
        .userdata = self.userdata,
    };

    const read_thread = try std.Thread.spawn(
        .{},
        if (builtin.os.tag == .windows) threadMainWindows else threadMainPosix,
        .{ fd, io, pipe[0], state },
    );
    read_thread.setName(global.io(), "io-reader") catch {};

    td.backend = .{ .external = .{
        .fd = fd,
        .write_stream = stream,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
        .state = state,
    } };
    self.fd = null;
}

pub fn threadExit(self: *External, td: *termio.Termio.ThreadData) void {
    _ = self;
    assert(td.backend == .external);
    const data = &td.backend.external;
    data.state.stopping.store(true, .release);

    switch (posix.errno(posix.system.write(data.read_thread_pipe, "x", 1))) {
        .SUCCESS, .PIPE => {},
        else => |e| log.warn("error writing read-thread quit pipe err=E{s}", .{@tagName(e)}),
    }

    if (comptime builtin.os.tag == .windows) {
        if (internal_os.windows.kernel32.CancelIoEx(data.fd, null) == 0) {
            switch (internal_os.windows.kernel32.GetLastError()) {
                .NOT_FOUND => {},
                else => |err| log.warn("error interrupting read thread err={}", .{err}),
            }
        }
    }

    data.read_thread.join();
    data.state.exited.store(true, .release);
}

pub fn focusGained(self: *External, td: *termio.Termio.ThreadData, focused: bool) !void {
    _ = self;
    _ = td;
    _ = focused;
}

pub fn resize(self: *External, grid_size: renderer.GridSize, screen_size: renderer.ScreenSize) !void {
    _ = self;
    _ = grid_size;
    _ = screen_size;
}

pub fn childExitedAbnormally(
    self: *External,
    gpa: Allocator,
    t: *terminal.Terminal,
    exit_code: u32,
    runtime_ms: u64,
) !void {
    _ = self;
    _ = gpa;
    _ = t;
    _ = exit_code;
    _ = runtime_ms;
}

pub fn queueWrite(
    self: *External,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    const external = &td.backend.external;
    if (external.state.exited.load(.acquire)) return error.ExternalIoClosed;

    var i: usize = 0;
    while (i < data.len) {
        const w = try external.write_pool.create(alloc);
        w.td = external;
        const buf = &w.buf;
        const slice = slice: {
            const max = @min(data.len, i + buf.len);
            if (!linefeed) {
                fastmem.copy(u8, buf, data[i..max]);
                const len = max - i;
                i = max;
                break :slice buf[0..len];
            }

            var buf_i: usize = 0;
            while (i < data.len and buf_i < buf.len - 1) {
                const ch = data[i];
                i += 1;
                if (ch != '\r') {
                    buf[buf_i] = ch;
                    buf_i += 1;
                    continue;
                }
                buf[buf_i] = '\r';
                buf[buf_i + 1] = '\n';
                buf_i += 2;
            }
            break :slice buf[0..buf_i];
        };

        external.write_stream.queueWrite(
            td.loop,
            &external.write_queue,
            &w.req,
            .{ .slice = slice },
            ThreadData.Write,
            w,
            fdWrite,
        );
    }
}

fn fdWrite(
    w_: ?*ThreadData.Write,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const w = w_.?;
    const td = w.td;
    td.write_pool.destroy(w);
    _ = r catch |err| {
        log.err("external write error: {}", .{err});
        notifyExited(td.state);
        return .disarm;
    };
    return .disarm;
}

fn closeFd(fd: posix.fd_t) void {
    _ = posix.system.close(fd);
}

fn fcntl(fd: posix.fd_t, cmd: i32, arg: usize) !usize {
    const rc = posix.system.fcntl(fd, cmd, arg);
    return switch (posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .BADF => error.InvalidExternalFd,
        else => |e| posix.unexpectedErrno(e),
    };
}

fn writeByte(fd: posix.fd_t) !void {
    switch (posix.errno(posix.system.write(fd, "x", 1))) {
        .SUCCESS => {},
        else => |e| return posix.unexpectedErrno(e),
    }
}

const State = struct {
    surface_mailbox: apprt.surface.Mailbox,
    consumed: ?*const fn (?*anyopaque, usize) callconv(.c) void,
    userdata: ?*anyopaque,
    exited: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    notified: std.atomic.Value(bool) = .init(false),
};

fn markExited(state: *State) void {
    state.exited.store(true, .release);
}

fn notifyExited(state: *State) void {
    markExited(state);
    if (state.stopping.load(.acquire)) return;
    if (state.notified.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
        _ = state.surface_mailbox.push(.{ .close = {} }, .{ .instant = {} });
    }
}

const ReadResult = enum { stopped, eof, failed };
const ReadContext = struct {
    io: *termio.Termio,
    state: *State,
};

fn processRead(ctx: *ReadContext, bytes: []const u8) void {
    ctx.io.processOutput(bytes);
    notifyConsumed(ctx.state, bytes.len);
}

fn notifyConsumed(state: *State, bytes: usize) void {
    if (state.consumed) |callback| callback(state.userdata, bytes);
}

/// POSIX read loop with a bounded read budget. Checking the quit pipe after
/// at most 64 KiB prevents sustained output from starving surface teardown.
fn readLoopPosix(
    fd: posix.fd_t,
    quit: posix.fd_t,
    ctx: anytype,
    comptime consume: fn (@TypeOf(ctx), []const u8) void,
) ReadResult {
    const flags = fcntl(fd, posix.F.GETFL, 0) catch return .failed;
    _ = fcntl(
        fd,
        posix.F.SETFL,
        flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })),
    ) catch return .failed;
    var pollfds: [2]posix.pollfd = .{
        .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = quit, .events = posix.POLL.IN, .revents = 0 },
    };
    var buf: [1024]u8 = undefined;
    while (true) {
        _ = posix.poll(&pollfds, -1) catch return .failed;
        if (pollfds[1].revents & (posix.POLL.IN | posix.POLL.HUP) != 0) return .stopped;

        var reads: usize = 0;
        while (reads < 64) : (reads += 1) {
            const n = posix.read(fd, &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                error.NotOpenForReading, error.InputOutput => return .eof,
                else => return .failed,
            };
            if (n == 0) return .eof;
            consume(ctx, buf[0..n]);
        }

        pollfds[0].revents = 0;
        pollfds[1].revents = 0;
        _ = posix.poll(&pollfds, 0) catch return .failed;
        if (pollfds[1].revents & (posix.POLL.IN | posix.POLL.HUP) != 0) return .stopped;
        if (pollfds[0].revents & posix.POLL.HUP != 0 and pollfds[0].revents & posix.POLL.IN == 0) return .eof;
    }
}

fn threadMainPosix(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t, state: *State) void {
    defer closeFd(quit);
    if (builtin.os.tag.isDarwin()) internal_os.macos.pthread_setname_np(&"io-reader".*);
    var ctx: ReadContext = .{ .io = io, .state = state };
    const result = readLoopPosix(fd, quit, &ctx, processRead);
    if (result != .stopped and !state.stopping.load(.acquire)) {
        notifyExited(state);
    }
}

fn threadMainWindows(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t, state: *State) void {
    // The external C ABI is currently supported only for POSIX fds. Keep the
    // existing Windows reader available so non-Darwin builds continue to typecheck.
    termio.Exec.ReadThread.threadMainWindows(fd, io, quit);
    notifyExited(state);
}

pub const ThreadData = struct {
    /// One queued fd write. The request and its buffer must stay
    /// pointer-stable until the write completes, so they are pooled
    /// together and checked out per write (mirrors Exec.ThreadData.Write).
    pub const Write = struct {
        td: *ThreadData,
        req: xev.WriteRequest,
        buf: [64]u8,
    };

    fd: posix.fd_t,
    write_stream: xev.Stream,
    write_pool: std.heap.MemoryPool(Write) = .empty,
    write_queue: xev.WriteQueue = .{},
    read_thread: std.Thread,
    read_thread_pipe: posix.fd_t,
    state: *State,

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        closeFd(self.read_thread_pipe);
        self.write_pool.deinit(alloc);
        self.write_stream.deinit();
        closeFd(self.fd);
        alloc.destroy(self.state);
    }
};

fn testSocketPair() ![2]posix.fd_t {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fds: [2]posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    return fds;
}

test "external duplicates fd with cloexec and deinit closes only duplicate" {
    const fds = try testSocketPair();
    defer closeFd(fds[0]);
    defer closeFd(fds[1]);
    var external = try External.init(.{ .fd = fds[0] });
    const owned = external.fd.?;
    try std.testing.expect(owned != fds[0]);
    const flags = try fcntl(owned, posix.F.GETFD, 0);
    try std.testing.expect(flags & posix.FD_CLOEXEC != 0);
    external.deinit();
    try writeByte(fds[0]);
}

test "external rejects invalid fd" {
    try std.testing.expectError(error.InvalidExternalFd, External.init(.{ .fd = -1 }));

    const pipe = try internal_os.pipe();
    closeFd(pipe[0]);
    defer closeFd(pipe[1]);
    var unexpectedly_open = false;
    if (External.init(.{ .fd = pipe[0] })) |value| {
        var external = value;
        external.deinit();
        unexpectedly_open = true;
    } else |_| {}
    try std.testing.expect(!unexpectedly_open);
}

test "external read loop observes eof" {
    const fds = try testSocketPair();
    const quit = try internal_os.pipe();
    defer closeFd(quit[1]);
    closeFd(fds[1]);
    const Counter = struct {
        fn consume(_: *@This(), _: []const u8) void {}
    };
    var counter: Counter = .{};
    try std.testing.expectEqual(ReadResult.eof, readLoopPosix(fds[0], quit[0], &counter, Counter.consume));
    closeFd(fds[0]);
    closeFd(quit[0]);
}

test "external read loop shutdown is bounded under sustained output" {
    const fds = try testSocketPair();
    defer closeFd(fds[0]);
    defer closeFd(fds[1]);
    const quit = try internal_os.pipe();
    defer closeFd(quit[1]);
    const Context = struct {
        bytes: std.atomic.Value(usize) = .init(0),
        fn consume(self: *@This(), data: []const u8) void {
            _ = self.bytes.fetchAdd(data.len, .monotonic);
        }
    };
    var ctx: Context = .{};
    const Runner = struct {
        fn run(fd: posix.fd_t, q: posix.fd_t, c: *Context) void {
            const result = readLoopPosix(fd, q, c, Context.consume);
            std.debug.assert(result == .stopped);
            closeFd(q);
        }
    };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ fds[0], quit[0], &ctx });
    var payload: [4096]u8 = @splat('x');
    for (0..64) |_| if (posix.system.write(fds[1], &payload, payload.len) < 0) break;
    try writeByte(quit[1]);
    thread.join();
    try std.testing.expect(ctx.bytes.load(.acquire) > 0);
}

test "external consumed callback reports exact processed byte counts" {
    const Counter = struct {
        value: usize = 0,
        fn callback(userdata: ?*anyopaque, bytes: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.value += bytes;
        }
    };
    var counter: Counter = .{};
    var state: State = .{
        .surface_mailbox = undefined,
        .consumed = Counter.callback,
        .userdata = &counter,
    };
    notifyConsumed(&state, 17);
    notifyConsumed(&state, 29);
    try std.testing.expectEqual(@as(usize, 46), counter.value);
}
