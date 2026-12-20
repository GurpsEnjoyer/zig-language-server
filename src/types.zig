const std = @import("std");
const Allocator = std.mem.Allocator;

/// Namespace for all structs relating to managing workload/message passing between threads.
pub const Workload = struct {

    pub const Message = struct {
        id: u64,
        payload: []u8,

        pub fn deinit(m: Message, gpa: Allocator) void {
            gpa.free(m.payload);
        }
    };

    pub const OutMessage = struct {
        id: u64,
        payload: []u8,

        pub fn deinit(m: OutMessage, gpa: Allocator) void {
            gpa.free(m.payload);
        }
    };
};


