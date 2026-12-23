//! Sequence options, as a command carries them in `columns`: `owned_by orders.id`,
//! `increment by 5`, `no cycle`. The grammar is the one qail.rs accepts.

const std = @import("std");

pub const ColumnRef = struct {
    parts: [3][]const u8,
    len: usize,

    pub fn slice(self: *const ColumnRef) []const []const u8 {
        return self.parts[0..self.len];
    }
};

pub const SequenceOption = union(enum) {
    data_type: []const u8,
    start: i64,
    increment: i64,
    min_value: i64,
    max_value: i64,
    cache: i64,
    cycle,
    no_min_value,
    no_max_value,
    no_cycle,
    owned_by_none,
    owned_by: ColumnRef,
};

/// Longest form: OWNED BY schema table column.
const max_words = 5;

/// Returns null for anything outside the grammar.
pub fn parse(text: []const u8) ?SequenceOption {
    var buf: [max_words][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    while (it.next()) |word| {
        if (count == buf.len) return null;
        buf[count] = word;
        count += 1;
    }
    if (count == 0) return null;

    const head = buf[0];
    const rest = buf[1..count];

    if (same(head, "as")) return .{ .data_type = dataType(rest) orelse return null };
    if (same(head, "start")) return .{ .start = integerAfter(rest, "with") orelse return null };
    if (same(head, "increment")) return .{ .increment = integerAfter(rest, "by") orelse return null };
    if (same(head, "minvalue")) return .{ .min_value = integerAfter(rest, null) orelse return null };
    if (same(head, "maxvalue")) return .{ .max_value = integerAfter(rest, null) orelse return null };
    if (same(head, "cache")) return .{ .cache = integerAfter(rest, null) orelse return null };
    if (same(head, "cycle")) return if (rest.len == 0) .cycle else null;
    if (same(head, "owned_by")) return ownedBy(rest);
    if (same(head, "owned")) {
        if (rest.len == 0 or !same(rest[0], "by")) return null;
        return ownedBy(rest[1..]);
    }
    if (same(head, "no")) {
        if (rest.len != 1) return null;
        if (same(rest[0], "minvalue")) return .no_min_value;
        if (same(rest[0], "maxvalue")) return .no_max_value;
        if (same(rest[0], "cycle")) return .no_cycle;
    }
    return null;
}

fn same(word: []const u8, keyword: []const u8) bool {
    return std.ascii.eqlIgnoreCase(word, keyword);
}

fn dataType(words: []const []const u8) ?[]const u8 {
    if (words.len != 1) return null;
    const word = words[0];
    if (same(word, "smallint") or same(word, "int2")) return "SMALLINT";
    if (same(word, "integer") or same(word, "int") or same(word, "int4")) return "INTEGER";
    if (same(word, "bigint") or same(word, "int8")) return "BIGINT";
    return null;
}

/// `5`, or `<filler> 5` when the option has a filler word.
fn integerAfter(words: []const []const u8, filler: ?[]const u8) ?i64 {
    const value = switch (words.len) {
        1 => words[0],
        2 => if (filler != null and same(words[0], filler.?)) words[1] else return null,
        else => return null,
    };
    // parseInt takes digit separators, qail.rs does not.
    if (std.mem.indexOfScalar(u8, value, '_') != null) return null;
    return std.fmt.parseInt(i64, value, 10) catch null;
}

/// `none`, `table.column`, `schema.table.column`, or the same parts as separate words.
fn ownedBy(words: []const []const u8) ?SequenceOption {
    if (words.len == 1 and same(words[0], "none")) return .owned_by_none;

    var column = ColumnRef{ .parts = undefined, .len = 0 };
    if (words.len == 1) {
        var it = std.mem.splitScalar(u8, words[0], '.');
        while (it.next()) |part| {
            if (column.len == column.parts.len) return null;
            column.parts[column.len] = part;
            column.len += 1;
        }
    } else {
        if (words.len > column.parts.len) return null;
        for (words) |part| {
            column.parts[column.len] = part;
            column.len += 1;
        }
    }

    if (column.len < 2) return null;
    for (column.slice()) |part| {
        if (part.len == 0) return null;
    }
    return .{ .owned_by = column };
}
