const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const CmdLineParser = @import("CmdLineParser.zig");
const input_parsing = @import("input_parsing.zig");

pub fn main(init: std.process.Init) !u8 {
    // Prints to stderr, unbuffered, ignoring potential errors.
    std.debug.print("Started Language Server for Zig\n", .{});

    // This is appropriate for anything that lives as long as the process.
    const arena: std.mem.Allocator = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    // Accessing command line arguments:
    const args = try init.minimal.args.toSlice(arena);
    _ = CmdLineParser.parse_args(args);

    var stdout_buffer: [16 * 1024]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    var stdin_buffer: [16 * 1024]u8 = undefined;
    var stdin_reader: Io.File.Reader = .init(.stdin(), io, &stdin_buffer);
    const in = &stdin_reader.interface;

    const ret: u8 = if (main_loop(in, out, gpa)) 0 else 1;
    return ret;
}

fn main_loop(reader: *std.Io.Reader, writer: *std.Io.Writer, gpa: Allocator) bool {
    var ls: LanguageServer = undefined;
    ls.init(gpa);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    while (true) {
        defer _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const msg_body = (input_parsing.parse(reader, arena) catch |err| switch (err) {
            error.EndOfStream => return false,
            // should actually do some error handling here
            error.ReadFailed => return false,
            else => return false,
        }) orelse break;
    
        const response = ls.handle(msg_body) catch { return false; };
        _ = writer.write(response) catch { return false; };
        if (ls.shutdown) return true;
    }

    return true;
}


const LanguageServer = struct {
    const Self = @This();

    gpa: Allocator,
    shutdown: bool,

    pub fn init(self: *Self, allocator: Allocator) void {
        self.gpa = allocator;
    }

    pub fn handle(self: *Self, msg_body: []u8) ![]u8 {
        _ = msg_body;
        self.shutdown = true;
        return try self.gpa.dupe(u8, "amongus");
    }
};

