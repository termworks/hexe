//! Private OSC 44401 extensible pane event bus.
//!
//! Format:
//!   - `\x1b]44401;have\x1b\\` (or `ask`)          -> replies `\x1b]44401;have;1\x1b\\`
//!   - `\x1b]44401;event;<topic>;<json>\x1b\\`     -> queues an event for external overlays/renderers

const std = @import("std");

pub const OSC: u32 = 44401;
pub const MAX_TOPIC_BYTES: usize = 64;
pub const MAX_PAYLOAD_BYTES: usize = 4096;

pub const Parsed = union(enum) {
    ignore,
    have,
    event: struct {
        topic: []const u8,
        payload: []const u8,
    },
};

/// Parse OSC 44401 parameters (everything after `44401;`).
pub fn parseOsc(params: []const u8) Parsed {
    if (params.len == 0) return .ignore;
    if (std.ascii.eqlIgnoreCase(params, "have") or std.ascii.eqlIgnoreCase(params, "ask")) {
        return .have;
    }
    const first_semi = std.mem.indexOfScalar(u8, params, ';') orelse return .ignore;
    const verb = params[0..first_semi];
    if (!std.ascii.eqlIgnoreCase(verb, "event")) return .ignore;

    const rest = params[first_semi + 1 ..];
    const second_semi = std.mem.indexOfScalar(u8, rest, ';') orelse return .ignore;
    const topic = rest[0..second_semi];
    const payload = rest[second_semi + 1 ..];

    if (!isValidTopic(topic)) return .ignore;
    if (payload.len == 0 or payload.len > MAX_PAYLOAD_BYTES) return .ignore;
    if (payload[0] != '{' or payload[payload.len - 1] != '}') return .ignore;

    return .{ .event = .{ .topic = topic, .payload = payload } };
}

fn isValidTopic(topic: []const u8) bool {
    if (topic.len == 0 or topic.len > MAX_TOPIC_BYTES) return false;
    for (topic) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '_' or c == '-' or c == '.';
        if (!ok) return false;
    }
    return true;
}

test "OSC 44401 parses capability query and topic/json events" {
    try std.testing.expectEqual(Parsed.have, parseOsc("have"));
    try std.testing.expectEqual(Parsed.have, parseOsc("ask"));
    try std.testing.expectEqual(Parsed.ignore, parseOsc(""));
    try std.testing.expectEqual(Parsed.ignore, parseOsc("event;bad topic;{}"));
    try std.testing.expectEqual(Parsed.ignore, parseOsc("event;edit;not-json"));

    const res = parseOsc("event;edit;{\"action\":\"type\",\"ch\":\"a\"}");
    switch (res) {
        .event => |ev| {
            try std.testing.expectEqualStrings("edit", ev.topic);
            try std.testing.expectEqualStrings("{\"action\":\"type\",\"ch\":\"a\"}", ev.payload);
        },
        else => return error.TestUnexpectedResult,
    }
}
