const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const bp_parsing = @import("base_protocol_parsing.zig");

const types = @import("types.zig");
const Message = types.Workload.Message;
const OutMessage = types.Workload.OutMessage;

const Self = @This();

/// Shared information, all data available to all workers
pub const Shared = struct {
    io: Io,
    gpa: Allocator,

    /// parser -> server
    msg_queue: Io.Queue(Message),
    /// worker -> server. Element here means worker i is free and work can be dispatched.
    idle_queue: Io.Queue(usize),
    /// server -> worker i.
    work_queues: []Io.Queue(Message),
    /// worker i -> out
    response_queue: Io.Queue(OutMessage),
};

threadsafe_gpa: Allocator,
io: Io,

pub fn init(self: *Self, io: Io, threadsafe_gpa: Allocator) void {
    self.io = io;
    self.threadsafe_gpa = threadsafe_gpa;
}

/// Blocking
pub fn start(self: *Self, reader: *Io.Reader, writer: *Io.Writer) !void {
    return self.mainThread(reader, writer);
}

// PARSING TASK

fn parsingThread(s: *Shared, reader: *Io.Reader) Io.Cancelable!void {
    defer s.msg_queue.close(s.io); // Close msg_queue when no more work to do.
    
    var next_id: u64 = 0;

    var parse_buffer: [2048]u8 = undefined;

    while (true) {
        const raw = bp_parsing.parseMessageFromReader(reader, &parse_buffer, s.gpa) catch |err| {
            std.debug.print("parser: read error: {t}\n", .{err});
            return;
        };

        switch (raw) {
            .message => |body| {
                const msg: Message = .{ .id = next_id, .payload = body };
                next_id += 1;

                s.msg_queue.putOne(s.io, msg) catch |err| {
                    msg.deinit(s.gpa);
                    switch (err) {
                        error.Closed => return,
                        error.Canceled => return error.Canceled,
                    }
                };
            },
            .skipped => |reason| {
                std.debug.print("parser: skipped message: {t}\n", .{reason});
            },
            .closed => {
                std.debug.print("parser: client closed connection", .{});
                return;
            },
        }
    }
}

// REQUEST TASK

fn requestThread(s: *Shared, id: usize) Io.Cancelable!void {
    const in = &s.work_queues[id];

    while (true) {
        // Announce availability and wait for job
        s.idle_queue.putOne(s.io, id) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };

        const msg = in.getOne(s.io) catch |err| switch (err) {
            error.Closed => return, // dispatcher shutting down
            error.Canceled => return error.Canceled,
        };

        try handleRequest(s, msg);
    }
}

// stub for now
fn handleRequest(s: *Shared, msg: Message) Io.Cancelable!void {
    s.response_queue.putOne(s.io, .{ .id = msg.id, .payload = msg.payload }) catch |err| {
        msg.deinit(s.gpa);
        switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        }
    };
}

// OUTPUT THREAD

fn outputThread(s: *Shared, writer: *Io.Writer) Io.Cancelable!void {
    const in = &s.response_queue;

    while (true) {
        const body = in.getOne(s.io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };

        defer body.deinit(s.gpa);
        handleResponse(writer, body) catch |err| {
            // Writer fails => nothing more can be sent. Close response queue thread and clean up remaining values.
            std.debug.print("output: write failed: {t}\n", .{ err });

            in.close(s.io);
            while (in.getOne(s.io)) |remaining| remaining.deinit(s.gpa) else |_| {}
            return;
        };
    }
}

fn handleResponse(w: *Io.Writer, msg: OutMessage) Io.Writer.Error!void {
    // Need to add a header back iirc :)
    try w.writeAll(msg.payload);
    try w.flush();
}

// MAIN SERVER THREAD

fn mainThread(self: *Self, reader: *Io.Reader, writer: *Io.Writer) !void {
    const gpa = self.threadsafe_gpa;
    const io = self.io;

    const n_workers: usize = @max(1, (std.Thread.getCpuCount() catch 3) -| 2);
    const input_queue_buffer_size: usize = 64;
    const output_queue_buffer_size: usize = 64;

    var parsed_buf: [input_queue_buffer_size]Message = undefined;
    var out_buf: [output_queue_buffer_size]OutMessage = undefined;

    const idle_buf = try gpa.alloc(usize, n_workers);
    defer gpa.free(idle_buf);

    const workqueue_bufs = try gpa.alloc([1]Message, n_workers);
    defer gpa.free(workqueue_bufs);

    const workqueues = try gpa.alloc(Io.Queue(Message), n_workers);
    defer gpa.free(workqueues);

    for (workqueue_bufs, workqueues) |*buf, *queue| queue.* = .init(buf);

    var shared: Shared = .{
        .io = self.io,
        .gpa = self.threadsafe_gpa,
        .msg_queue = .init(&parsed_buf),
        .idle_queue = .init(idle_buf),
        .work_queues = workqueues,
        .response_queue = .init(&out_buf),
    };

    var workers: Io.Group = .init;
    defer workers.cancel(io);
    var pipeline: Io.Group = .init;
    defer pipeline.cancel(io);

    for (0..n_workers) |i| try workers.concurrent(io, requestThread, .{ &shared, i });
    try pipeline.concurrent(io, parsingThread, .{ &shared, reader });
    try pipeline.concurrent(io, outputThread, .{ &shared, writer });

    var dispatched: u64 = 0;
    while (true) {
        const msg = shared.msg_queue.getOne(io) catch |err| switch (err) {
            error.Closed => break, // parser hit EOF and queue is empty
            error.Canceled => return err,
        };

        const worker_id = shared.idle_queue.getOne(io) catch |err| {
            msg.deinit(gpa);
            return err;
        };

        shared.work_queues[worker_id].putOne(io, msg) catch |err| {
            msg.deinit(gpa);
            return err;
        };

        dispatched += 1;
    }

    // Only reach here if msg_queue is already closed, so no need to close it.
    for (shared.work_queues) |*queue| queue.close(io);
    shared.idle_queue.close(io);
    try workers.await(io);

    shared.response_queue.close(io);
    try pipeline.await(io);

    std.debug.print("dispatched {d} messages to {d} workers\n", .{ dispatched, n_workers });
}



