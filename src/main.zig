const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const CmdLineParser = @import("CmdLineParser.zig");
const LanguageServer = @import("LanguageServer.zig");

pub fn main(init: std.process.Init) !void {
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

    var s: LanguageServer = undefined;
    s.init(io, gpa);
    return s.start(in, out);
}



