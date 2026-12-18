const std = @import("std");

const Atom = struct {
    kind: enum { literal, any, class },
    literal: u8 = 0,
    class: []const u8 = "",
    negate: bool = false,
    next: usize = 0,
};

fn parseAtom(pattern: []const u8) Atom {
    if (pattern[0] == '\\' and pattern.len >= 2) {
        return .{ .kind = .literal, .literal = pattern[1], .next = 2 };
    }
    if (pattern[0] == '.') return .{ .kind = .any, .next = 1 };
    if (pattern[0] == '[') {
        var i: usize = 1;
        var negate = false;
        if (i < pattern.len and pattern[i] == '^') {
            negate = true;
            i += 1;
        }
        const start = i;
        while (i < pattern.len and pattern[i] != ']') : (i += 1) {}
        return .{
            .kind = .class,
            .class = pattern[start..i],
            .negate = negate,
            .next = @min(i + 1, pattern.len),
        };
    }
    return .{ .kind = .literal, .literal = pattern[0], .next = 1 };
}

fn classMatches(class: []const u8, b: u8) bool {
    var i: usize = 0;
    const lower = std.ascii.toLower(b);
    const upper = std.ascii.toUpper(b);
    while (i < class.len) : (i += 1) {
        if (i + 2 < class.len and class[i + 1] == '-') {
            const lo = std.ascii.toLower(class[i]);
            const hi = std.ascii.toLower(class[i + 2]);
            if ((lower >= lo and lower <= hi) or (upper >= lo and upper <= hi)) return true;
            i += 2;
        } else if (std.ascii.toLower(class[i]) == lower) {
            return true;
        }
    }
    return false;
}

fn atomMatches(atom: Atom, b: u8) bool {
    return switch (atom.kind) {
        .literal => std.ascii.toLower(atom.literal) == std.ascii.toLower(b),
        .any => true,
        .class => classMatches(atom.class, b) != atom.negate,
    };
}

fn matchHere(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return true;
    if (pattern[0] == '$' and pattern.len == 1) return text.len == 0;

    const atom = parseAtom(pattern);
    const quant: u8 = if (atom.next < pattern.len) pattern[atom.next] else 0;

    switch (quant) {
        '*' => {
            var i: usize = 0;
            while (i < text.len and atomMatches(atom, text[i])) : (i += 1) {}
            while (true) {
                if (matchHere(pattern[atom.next + 1 ..], text[i..])) return true;
                if (i == 0) return false;
                i -= 1;
            }
        },
        '+' => {
            if (text.len == 0 or !atomMatches(atom, text[0])) return false;
            var i: usize = 1;
            while (i < text.len and atomMatches(atom, text[i])) : (i += 1) {}
            while (true) {
                if (matchHere(pattern[atom.next + 1 ..], text[i..])) return true;
                if (i == 1) return false;
                i -= 1;
            }
        },
        '?' => {
            if (text.len > 0 and atomMatches(atom, text[0]) and matchHere(pattern[atom.next + 1 ..], text[1..])) return true;
            return matchHere(pattern[atom.next + 1 ..], text);
        },
        else => {
            if (text.len == 0 or !atomMatches(atom, text[0])) return false;
            return matchHere(pattern[atom.next..], text[1..]);
        },
    }
}

/// Case-insensitive regex match over bytes. Supports literals, `.`, `*`,
/// `+`, `?`, `[...]` (with ranges and `^` negation), `^`/`$` anchors and
/// `\` escaping. No groups or alternation.
pub fn matches(pattern: []const u8, text: []const u8) bool {
    var p = pattern;
    var anchored = false;
    if (p.len > 0 and p[0] == '^') {
        anchored = true;
        p = p[1..];
    }
    var start: usize = 0;
    while (true) {
        if (matchHere(p, text[start..])) return true;
        if (anchored or start >= text.len) return false;
        start += 1;
    }
}

test "literals match case-insensitively" {
    try std.testing.expect(matches("fat", "ENABLE_FAT32"));
    try std.testing.expect(matches("FAT", "enable_fat32"));
    try std.testing.expect(!matches("fat", "ENABLE_SMP"));
    try std.testing.expect(matches("", "anything"));
}

test "anchors bind to the start and end" {
    try std.testing.expect(matches("^ENABLE", "ENABLE_SMP"));
    try std.testing.expect(!matches("^SMP", "ENABLE_SMP"));
    try std.testing.expect(matches("SMP$", "ENABLE_SMP"));
    try std.testing.expect(!matches("ENABLE$", "ENABLE_SMP"));
    try std.testing.expect(matches("^enable_smp$", "ENABLE_SMP"));
}

test "wildcards, classes and quantifiers" {
    try std.testing.expect(matches("EN.BLE", "ENABLE"));
    try std.testing.expect(matches("FAT[123]", "FAT32"));
    try std.testing.expect(!matches("FAT[12]", "FAT32"));
    try std.testing.expect(matches("[a-c]", "B"));
    try std.testing.expect(matches("ab*c", "abbbc"));
    try std.testing.expect(matches("ab*c", "ac"));
    try std.testing.expect(matches("ab+c", "abc"));
    try std.testing.expect(!matches("ab+c", "ac"));
    try std.testing.expect(matches("ab?c", "ac"));
    try std.testing.expect(matches("ab?c", "abc"));
    try std.testing.expect(matches("a\\*b", "a*b"));
    try std.testing.expect(!matches("a\\*b", "axb"));
}

test "negated classes" {
    try std.testing.expect(matches("[^0-9]", "x"));
    try std.testing.expect(!matches("[^0-9]", "5"));
}
