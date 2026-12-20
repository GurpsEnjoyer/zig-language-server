const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// If the message is skipped, why?
pub const Reject = enum { content_too_large, unsupported_content_type };

pub const ParseResult = union(enum) {
    /// Complete body, owned by body_allocator
    message: []u8,
    /// Header was valid but rejected, body discarded.
    skipped: Reject,
    /// Client closed stream between messages
    closed,
};

/// Uses mem_buffer as a bump allocator, overriding any bytes in it, give it a good number of bytes, like 1024 or something.
/// Error => fatal
/// closed => client closed stream
/// skipped => bad message skipped successfully
/// message => got message, message copied and owned by body_allocator
pub fn parseMessageFromReader(reader: *Io.Reader, mem_buffer: []u8, body_allocator: Allocator) !ParseResult {
    const length_field_name = "Content-Length";
    const type_field_name = "Content-Type";
    const max_header_size: usize = 4 * 1024;
    const max_content_size: usize = 64 * 1024 * 1024;

    // where in mem_buffer we are.
    var mem_idx: usize = 0;

    var state: State = .idle;
    var field_name: []u8 = undefined;

    var content_length: ?usize = null;

    // whether we should read the content, whether we should just skip it and return null.
    var rejection: ?Reject = null;
    // Number of bytes in header.
    var count: usize = 0;

    while (reader.takeByte()) |byte| {
        count += 1;
        if (count > max_header_size) return error.HeaderError;

        const event: Event = switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '_' => .name_char,
            ':' => .colon,
            ' ', '\t' => .whitespace,
            '\r' => .cr,
            '\n' => .lf,
            else => if (byte > 0x20 and byte < 0x7F) .ascii_other else .ascii_invalid,
        };

        const state_result = try processEvent(state, event);

        state = state_result.new_state;

        switch (state_result.action) {
            .none => {},
            .append_to_name => {
                if (mem_idx >= mem_buffer.len) return error.InsufficientBufferSize;
                mem_buffer[mem_idx] = byte;
                mem_idx += 1;
            },
            .finalise_name => {
                field_name = mem_buffer[0..mem_idx];
            },
            .append_to_value => {
                if (mem_idx >= mem_buffer.len) return error.InsufficientBufferSize;
                mem_buffer[mem_idx] = byte;
                mem_idx += 1;
            },
            .finalise_value => {
                const field_val = mem_buffer[field_name.len..mem_idx];

                if (std.ascii.eqlIgnoreCase(length_field_name, field_name)) {
                    if (content_length != null) return error.ManyContentLengths;
                    const cl: usize = parseContentLength(field_val);
                    content_length = cl;
                    
                    if (cl > max_content_size) {
                        rejection = .content_too_large;
                    }
                } else if (std.ascii.eqlIgnoreCase(type_field_name, field_name)) {
                    if (!isSupportedContentType(field_val)) {
                        rejection = .unsupported_content_type;
                    }
                }

                mem_idx = 0;
                field_name = undefined;
                field_val = undefined;
            },
            .read_content => {
                const len = content_length orelse return error.MissingContentLength;

                if (rejection) |r| {
                    reader.discardAll(len) catch |err| switch (err) {
                        error.EndOfStream => return error.UnexpectedEof,
                        else => return err,
                    };
                    
                    return .{ .skipped = r };
                }

                return .{ .message = reader.readAlloc(body_allocator, len) catch |err| switch (err) {
                    error.EndOfStream => return error.UnexpectedEof,
                    else => return err,
                } };
            },
        }
    } else |err| switch (err) {
        error.EndOfStream => return if (count == 0) .closed else error.UnexpectedEof,
        else => return err,
    }
}

const ContentLengthError = error{ InvalidContentLength, ContentLengthOverflow };

/// Assumes that there is no preceding whitespace but may be proceeding whitespace.
/// Parses a `Content-Length` field value. Requires all digits.
/// Returns `error.InvalidContentLength` if non-digits or only whitespace is found and
/// `error.ContentLengthOverflow` if the number does not fit in a `usize`.
fn parseContentLength(value: []const u8) ContentLengthError!usize {
    std.mem.trimEnd(u8, value, " \t");
    if (value.len == 0) return error.InvalidContentLength;

    var n: usize = 0;

    for (value) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidContentLength;
        n = std.math.mul(usize, n, 10) catch return error.ContentLengthOverflow;
        n = std.math.add(usize, n, c - '0') catch return error.ContentLengthOverflow;
    }

    return n;
}

/// Reports whether a `Content-Type` field value is one this server can decode.
///
/// `value` is `media-type *( OWS ";" OWS name "=" value )`, as in RFC 9110.
/// The media type is not enforced: the LSP spec names
/// `application/vscode-jsonrpc`, but its only effect is advisory. The
/// `charset` parameter, if present, must be `utf-8` or `utf8` (the LSP spec
/// asks servers to accept `utf8` for backward compatibility), compared
/// case-insensitively and optionally double-quoted. A missing `charset`
/// means UTF-8.
///
/// Returns false for an empty media type, a parameter without `=`, or any
/// other charset.
fn isSupportedContentType(value: []const u8) bool {
    var params = std.mem.splitScalar(u8, value, ';');
    const media_type = std.mem.trim(u8, params.first(), " \t");
    if (media_type.len == 0) return false;

    while (params.next()) |raw| {
        const param = std.mem.trim(u8, raw, " \t");

        if (param.len == 0) continue; // tolerate a trailing ";"
                                      //
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse return false;
        const name = std.mem.trim(u8, param[0..eq], " \t");

        if (!std.ascii.eqlIgnoreCase(name, "charset")) continue;
        if (!isUtf8Charset(unquote(std.mem.trim(u8, param[eq + 1 ..], " \t")))) return false;
    }
    return true;
}

fn isUtf8Charset(charset: []const u8) bool {
    return std.ascii.eqlIgnoreCase(charset, "utf-8") or std.ascii.eqlIgnoreCase(charset, "utf8");
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

const State = enum(u8) {
    /// Parser is between messages. The next octet must start a field name.
    idle,
    /// Parser is reading a field name.
    name,
    /// Parser has read `field_name:` and is awaiting beginning of value.
    pre_value,
    /// Parse is reading a field value.
    value,
    /// CR found at the end of a field line, awaiting LF immediately.
    field_cr,
    /// CR found at the start of a line, awaiting LF immediately.
    end_cr,
    /// LF found at the end of a field line. Awaiting field line or newline to signify content.
    line_start,
};

const StateError = error {
    /// Invalid character in the header
    InvalidByte,
    /// Some sort of syntactic error with the header parsing
    Syntax,
    /// Line ending incorrectly formatted (CR not followed by LF)
    LineEnding,
};

const Event = enum(u8) {
    /// Received a character that is legal to be used in a field-name, limited to ['A'..'Z', 'a'..'z', '0'..'9', '-_']    
    name_char,
    /// Received a ':'
    colon,
    /// Received whitespace (0x20 ' ' and 0x09 '\t' qualify)
    whitespace,
    /// Received a carriage return
    cr,
    /// Received a line feed
    lf,
    /// Received an ascii character in range [0x21-0x7E] that doesn't match the other options
    ascii_other,
    /// Received an ascii character that doesn't match the other options
    ascii_invalid,
};

const Action = enum(u8) {
    /// Do nothing
    none,
    /// Append the char to field name.
    append_to_name,
    /// Stop processing name
    finalise_name,
    /// Append the char to the field value.
    append_to_value,
    /// Attempt to parse the field name and value, reset any input to go to new name/value fields.
    finalise_value,
    /// Read bytes until you have content length.
    read_content,
};

const StateResult = struct {
    new_state: State,
    action: Action,
};

fn processEvent(current: State, event: Event) StateError!StateResult {
    var result: StateResult = .{ .new_state = current, .action = .none, };
    switch (event) {
        .name_char => {
            switch (current) {
                .idle, .line_start => {
                    result.action = .append_to_name;
                    result.new_state = .name;
                },
                .name => {
                    result.action = .append_to_name;
                },
                .pre_value => {
                    result.action = .append_to_value;
                    result.new_state = .value;
                },
                .value => {
                    result.action = .append_to_value;
                },
                .field_cr, .end_cr => {
                    return error.LineEnding;
                },
            }
        },
        .colon => {
            switch (current) {
                .idle, .line_start => {
                    return error.Syntax;
                },
                .name => {
                    result.action = .finalise_name;
                    result.new_state = .pre_value;
                },
                .pre_value => {
                    result.action = .append_to_value;
                    result.new_state = .value;
                },
                .value => {
                    result.action = .append_to_value;
                },
                .field_cr, .end_cr => {
                    return error.LineEnding;
                },
            }
        },
        .whitespace => {
            switch (current) {
                .pre_value => {},
                .idle, .line_start, .name => {
                    return error.Syntax;
                },
                .value => {
                    result.action = .append_to_value;
                },
                .field_cr, .end_cr => {
                    return error.LineEnding;
                },
            }
        },
        .cr => {
            switch (current) {
                .idle, .name => {
                    return error.Syntax;
                },
                .pre_value, .value => {
                    result.action = .finalise_value;
                    result.new_state = .field_cr;
                },
                .field_cr, .end_cr => {
                    return error.LineEnding;
                },
                .line_start => {
                    result.new_state = .end_cr;
                },
            }
        },
        .lf => {
            switch (current) {
                .idle, .name, .pre_value, .line_start, .value => {
                    return error.Syntax;
                },
                .field_cr => {
                    result.new_state = .line_start;
                },
                .end_cr => {
                    result.action = .read_content;
                    result.new_state = .idle;
                },
            }
        },
        .ascii_other => {
            switch (current) {
                .idle, .name, .line_start => {
                    return error.Syntax;
                },
                .pre_value => {
                    result.action = .append_to_value;
                    result.new_state = .value;
                },
                .value => {
                    result.action = .append_to_value;
                },
                .field_cr, .end_cr => {
                    return error.LineEnding;
                },
            }
        },
        .ascii_invalid => {
            return error.InvalidByte;
        },
    }
    return result;
}

