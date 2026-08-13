//! External implements a termio backend that performs IO on a
//! caller-supplied file descriptor instead of spawning a subprocess
//! with a pty. The embedder owns the other end of the fd (typically a
//! socketpair) and is responsible for bridging bytes to whatever is
//! producing/consuming them (e.g. a remote pty owned by another
//! process). This backend never spawns a process and never allocates
//! a pty; as a result there is no child lifecycle: EOF handling,
//! resize propagation to the real pty, and process exit semantics are
//! all the embedder's responsibility.
const External = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const xev = @import("../global.zig").xev;
const fastmem = @import("../fastmem.zig");
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const internal_os = @import("../os/main.zig");
const SegmentedPool = @import("../datastruct/main.zig").SegmentedPool;

const log = std.log.scoped(.io_external);

/// The file descriptor we read output from and write input to. Owned
/// by this backend after init: it is closed on thread data deinit.
fd: posix.fd_t,

pub const Config = struct {
    /// The fd used for all IO. Ownership transfers to the backend.
    fd: posix.fd_t,
};

pub fn init(cfg: Config) External {
    return .{ .fd = cfg.fd };
}

pub fn deinit(self: *External) void {
    _ = self;
    // The fd is closed by ThreadData.deinit since IO may still be
    // in flight until the termio thread exits. If threadEnter was
    // never reached the fd leaks; callers must not init this backend
    // without starting termio.
}

/// See Exec.initTerminal: called before termio begins.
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
    _ = alloc;

    // Create our pipe that we'll use to kill our read thread.
    // pipe[0] is the read end, pipe[1] is the write end.
    const pipe = try internal_os.pipe();
    errdefer posix.close(pipe[0]);
    errdefer posix.close(pipe[1]);

    // Setup our stream so that we can write.
    var stream = xev.Stream.initFd(self.fd);
    errdefer stream.deinit();

    // Start our read thread. We reuse the exec backend's read thread
    // implementation since it is already fd-generic.
    const read_thread = try std.Thread.spawn(
        .{},
        if (builtin.os.tag == .windows)
            termio.Exec.ReadThread.threadMainWindows
        else
            termio.Exec.ReadThread.threadMainPosix,
        .{ self.fd, io, pipe[0] },
    );
    read_thread.setName("io-reader") catch {};

    // Setup our threaddata backend state to be our own
    td.backend = .{ .external = .{
        .fd = self.fd,
        .write_stream = stream,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
    } };
}

pub fn threadExit(self: *External, td: *termio.Termio.ThreadData) void {
    _ = self;
    assert(td.backend == .external);
    const data = &td.backend.external;

    // Quit our read thread.
    _ = posix.write(data.read_thread_pipe, "x") catch |err| switch (err) {
        error.BrokenPipe => {},
        else => log.warn(
            "error writing to read thread quit pipe err={}",
            .{err},
        ),
    };

    if (comptime builtin.os.tag == .windows) {
        // Interrupt the blocking read so the thread can see the quit
        // message.
        if (internal_os.windows.kernel32.CancelIoEx(data.fd, null) == 0) {
            switch (internal_os.windows.kernel32.GetLastError()) {
                .NOT_FOUND => {},
                else => |err| log.warn(
                    "error interrupting read thread err={}",
                    .{err},
                ),
            }
        }
    }

    data.read_thread.join();
}

pub fn focusGained(
    self: *External,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;
    _ = td;
    _ = focused;
}

/// The terminal grid changed. There is no local pty to notify; the
/// embedder observes size changes through the apprt surface and is
/// responsible for propagating them to the real pty owner.
pub fn resize(
    self: *External,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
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

    // We go through and chunk the data if necessary to fit into
    // our cached buffers that we can queue to the stream.
    var i: usize = 0;
    while (i < data.len) {
        const req = try external.write_req_pool.getGrow(alloc);
        const buf = try external.write_buf_pool.getGrow(alloc);
        const slice = slice: {
            // The maximum end index is either the end of our data or
            // the end of our buffer, whichever is smaller.
            const max = @min(data.len, i + buf.len);

            // Fast
            if (!linefeed) {
                fastmem.copy(u8, buf, data[i..max]);
                const len = max - i;
                i = max;
                break :slice buf[0..len];
            }

            // Slow, have to replace \r with \r\n
            var buf_i: usize = 0;
            while (i < data.len and buf_i < buf.len - 1) {
                const ch = data[i];
                i += 1;

                if (ch != '\r') {
                    buf[buf_i] = ch;
                    buf_i += 1;
                    continue;
                }

                // CRLF
                buf[buf_i] = '\r';
                buf[buf_i + 1] = '\n';
                buf_i += 2;
            }

            break :slice buf[0..buf_i];
        };

        external.write_stream.queueWrite(
            td.loop,
            &external.write_queue,
            req,
            .{ .slice = slice },
            External.ThreadData,
            external,
            fdWrite,
        );
    }
}

fn fdWrite(
    td_: ?*ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const td = td_.?;
    td.write_req_pool.put();
    td.write_buf_pool.put();

    _ = r catch |err| {
        log.err("write error: {}", .{err});
        return .disarm;
    };

    return .disarm;
}

/// The thread local data for the external implementation.
pub const ThreadData = struct {
    // The preallocation size for the write request pool. This should be
    // big enough to satisfy most write requests. It must be a power of 2.
    const WRITE_REQ_PREALLOC = std.math.pow(usize, 2, 5);

    /// The IO fd. Owned by us; closed on deinit.
    fd: posix.fd_t,

    /// The data stream is the main IO for the fd.
    write_stream: xev.Stream,

    /// This is the pool of available (unused) write requests. If you
    /// grab one from the pool, you must put it back when you're done!
    write_req_pool: SegmentedPool(xev.WriteRequest, WRITE_REQ_PREALLOC) = .{},

    /// The pool of available buffers for writing to the fd.
    write_buf_pool: SegmentedPool([64]u8, WRITE_REQ_PREALLOC) = .{},

    /// The write queue for the data stream.
    write_queue: xev.WriteQueue = .{},

    /// Reader thread state
    read_thread: std.Thread,
    read_thread_pipe: posix.fd_t,

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        posix.close(self.read_thread_pipe);

        // Clear our write pools. We know we aren't ever going to do
        // any more IO since we stop our data stream below so we can
        // just drop this.
        self.write_req_pool.deinit(alloc);
        self.write_buf_pool.deinit(alloc);

        // Stop our write stream
        self.write_stream.deinit();

        // Close the IO fd. The read thread has already been joined by
        // threadExit so nothing else references it.
        posix.close(self.fd);
    }
};
