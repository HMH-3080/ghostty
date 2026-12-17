//! Unicode bidirectional helpers used by the RTL integration.

const std = @import("std");
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;
const c = if (build_options.fribidi) @cImport({
    @cInclude("fribidi.h");
}) else struct {};

pub const Level = u8;

pub const AnalysisResult = struct {
    levels: []Level,
    paragraph_level: Level,
    allocator: Allocator,

    pub fn deinit(self: *AnalysisResult) void {
        self.allocator.free(self.levels);
    }
};

pub const Script = enum {
    Latin,
    Arabic,
    Hebrew,
    Devanagari,
    Thai,
    Han,
    Cyrillic,
    Greek,
    Common,
};

pub fn detectScript(codepoint: u32) Script {
    if (codepoint >= 0x0600 and codepoint <= 0x06FF) return .Arabic;
    if (codepoint >= 0x0750 and codepoint <= 0x077F) return .Arabic;
    if (codepoint >= 0x08A0 and codepoint <= 0x08FF) return .Arabic;
    if (codepoint >= 0xFB50 and codepoint <= 0xFDFF) return .Arabic;
    if (codepoint >= 0xFE70 and codepoint <= 0xFEFF) return .Arabic;

    if (codepoint >= 0x0590 and codepoint <= 0x05FF) return .Hebrew;
    if (codepoint >= 0x0000 and codepoint <= 0x024F) return .Latin;
    if (codepoint >= 0x0400 and codepoint <= 0x04FF) return .Cyrillic;
    if (codepoint >= 0x0370 and codepoint <= 0x03FF) return .Greek;
    if (codepoint >= 0x4E00 and codepoint <= 0x9FFF) return .Han;
    if (codepoint >= 0x0900 and codepoint <= 0x097F) return .Devanagari;
    if (codepoint >= 0x0E00 and codepoint <= 0x0E7F) return .Thai;

    return .Common;
}

pub fn isComplexScript(script: Script) bool {
    return switch (script) {
        .Arabic, .Hebrew, .Devanagari, .Thai => true,
        else => false,
    };
}

pub fn isRtlScript(script: Script) bool {
    return switch (script) {
        .Arabic, .Hebrew => true,
        else => false,
    };
}

pub fn isStrongRtlCodepoint(cp: u32) ?bool {
    if (comptime build_options.fribidi) {
        const bidi_type = c.fribidi_get_bidi_type(cp);
        if (c.FRIBIDI_IS_STRONG(bidi_type) != 0) {
            return (bidi_type & c.FRIBIDI_MASK_RTL) != 0;
        }

        return null;
    }

    return switch (detectScript(cp)) {
        .Arabic, .Hebrew => true,
        .Latin, .Cyrillic, .Greek, .Devanagari, .Thai, .Han => false,
        .Common => null,
    };
}

pub fn analyzeBidi(allocator: Allocator, text: []const u8) !AnalysisResult {
    var codepoints = try std.ArrayList(u32).initCapacity(allocator, text.len);
    defer codepoints.deinit(allocator);

    var utf8_view = try std.unicode.Utf8View.init(text);
    var iter = utf8_view.iterator();
    while (iter.nextCodepoint()) |cp| {
        try codepoints.append(allocator, cp);
    }

    return analyzeBidiCodepoints(allocator, codepoints.items);
}

pub fn analyzeBidiCodepoints(
    allocator: Allocator,
    codepoints: []const u32,
) !AnalysisResult {
    if (comptime !build_options.fribidi) return analyzeFallback(allocator, codepoints);
    if (codepoints.len == 0) {
        return .{
            .levels = try allocator.alloc(Level, 0),
            .paragraph_level = 0,
            .allocator = allocator,
        };
    }

    const bidi_types = try allocator.alloc(c.FriBidiCharType, codepoints.len);
    defer allocator.free(bidi_types);

    const bracket_types = try allocator.alloc(c.FriBidiBracketType, codepoints.len);
    defer allocator.free(bracket_types);

    const levels = try allocator.alloc(c.FriBidiLevel, codepoints.len);
    defer allocator.free(levels);

    c.fribidi_get_bidi_types(
        codepoints.ptr,
        @intCast(codepoints.len),
        bidi_types.ptr,
    );
    c.fribidi_get_bracket_types(
        codepoints.ptr,
        @intCast(codepoints.len),
        bidi_types.ptr,
        bracket_types.ptr,
    );

    // Let FriBidi resolve the paragraph direction from the first strong
    // character (UBA P2/P3). Hardcoding LTR made Arabic-first lines use
    // LTR paragraph order, so full sentences with Arabic + English were
    // laid out as left-to-right blocks instead of RTL paragraphs.
    var paragraph_dir: c.FriBidiParType = c.FRIBIDI_PAR_ON;
    _ = c.fribidi_get_par_embedding_levels_ex(
        bidi_types.ptr,
        bracket_types.ptr,
        @intCast(codepoints.len),
        &paragraph_dir,
        levels.ptr,
    );

    const result_levels = try allocator.alloc(Level, codepoints.len);
    errdefer allocator.free(result_levels);
    for (levels, 0..) |level, i| result_levels[i] = @intCast(level);

    return .{
        .levels = result_levels,
        .paragraph_level = if (c.FRIBIDI_IS_RTL(paragraph_dir) != 0) 1 else 0,
        .allocator = allocator,
    };
}

pub fn reorderVisual(
    allocator: Allocator,
    analysis: *const AnalysisResult,
) ![]u32 {
    if (comptime !build_options.fribidi) {
        return identityMap(allocator, analysis.levels.len);
    }
    if (analysis.levels.len == 0) return identityMap(allocator, 0);

    const bidi_types = try allocator.alloc(c.FriBidiCharType, analysis.levels.len);
    defer allocator.free(bidi_types);

    const levels = try allocator.alloc(c.FriBidiLevel, analysis.levels.len);
    defer allocator.free(levels);
    for (analysis.levels, 0..) |level, i| levels[i] = @intCast(level);

    const map = try allocator.alloc(c.FriBidiStrIndex, analysis.levels.len);
    defer allocator.free(map);
    for (map, 0..) |*entry, i| entry.* = @intCast(i);

    const base_dir: c.FriBidiParType = if (analysis.paragraph_level % 2 == 1)
        c.FRIBIDI_PAR_RTL
    else
        c.FRIBIDI_PAR_LTR;

    _ = c.fribidi_reorder_line(
        c.FRIBIDI_FLAGS_DEFAULT | c.FRIBIDI_FLAGS_ARABIC,
        bidi_types.ptr,
        @intCast(analysis.levels.len),
        0,
        base_dir,
        levels.ptr,
        null,
        map.ptr,
    );

    const logical_to_visual = try allocator.alloc(u32, analysis.levels.len);
    errdefer allocator.free(logical_to_visual);
    for (map, 0..) |logical_index, visual_index| {
        logical_to_visual[@intCast(logical_index)] = @intCast(visual_index);
    }

    return logical_to_visual;
}

pub fn reorderVisualEx(
    allocator: Allocator,
    text: []const u8,
    analysis: *const AnalysisResult,
) ![]u32 {
    var codepoints = try std.ArrayList(u32).initCapacity(allocator, text.len);
    defer codepoints.deinit(allocator);

    var utf8_view = try std.unicode.Utf8View.init(text);
    var iter = utf8_view.iterator();
    while (iter.nextCodepoint()) |cp| {
        try codepoints.append(allocator, cp);
    }

    return reorderVisualCodepoints(allocator, codepoints.items, analysis);
}

/// Hard segment separators: box-drawing and block-element characters
/// (panel borders drawn by TUIs) and tabs never move and always split
/// independent spans of a row from each other.
fn isHardSeparator(cp: u32) bool {
    return (cp >= 0x2500 and cp <= 0x259F) or cp == 0x09;
}

fn endsWithSentencePunctuation(segment: []const u32) bool {
    var i = segment.len;
    while (i > 0) {
        i -= 1;
        const cp = segment[i];
        if (cp == 0) continue; // wide-cell spacer sentinel
        return switch (cp) {
            '.', '!', '?', ':', ';', 0x061F, 0x061B => true,
            else => false,
        };
    }
    return false;
}

/// Reorder one span of cells in place. Leading LTR prefix cells (line
/// numbers, prompts, labels such as "CONTROL:") stay fixed at the left of
/// the span; everything after the first strong RTL character is analysed
/// as a forced RTL paragraph so mixed Arabic/English sentences read
/// right-to-left even when they start with Latin text. Trailing spaces
/// stay fixed at the right of the span instead of pushing the text to
/// the terminal edge.
fn reorderSegmentInto(
    allocator: Allocator,
    segment: []const u32,
    out: []u32,
    base: usize,
    out_draw_codepoints: ?[]u32,
) !void {
    std.debug.assert(segment.len == out.len);
    for (out, 0..) |*entry, i| entry.* = @intCast(base + i);
    if (out_draw_codepoints) |od| {
        std.debug.assert(segment.len == od.len);
        @memcpy(od, segment);
    }
    if (segment.len == 0) return;

    var prefix_len: usize = 0;
    while (prefix_len < segment.len) : (prefix_len += 1) {
        if (isStrongRtlCodepoint(segment[prefix_len]) orelse false) break;
    }
    if (prefix_len == segment.len) return;

    var suffix_end = segment.len;
    while (suffix_end > prefix_len and
        (segment[suffix_end - 1] == 0x20 or segment[suffix_end - 1] == 0))
    {
        suffix_end -= 1;
    }
    if (suffix_end == prefix_len) return;

    const suffix = segment[prefix_len..suffix_end];

    const bidi_types = try allocator.alloc(c.FriBidiCharType, suffix.len);
    defer allocator.free(bidi_types);
    c.fribidi_get_bidi_types(suffix.ptr, @intCast(suffix.len), bidi_types.ptr);

    const bracket_types = try allocator.alloc(c.FriBidiBracketType, suffix.len);
    defer allocator.free(bracket_types);
    c.fribidi_get_bracket_types(
        suffix.ptr,
        @intCast(suffix.len),
        bidi_types.ptr,
        bracket_types.ptr,
    );

    const levels = try allocator.alloc(c.FriBidiLevel, suffix.len);
    defer allocator.free(levels);

    var paragraph_dir: c.FriBidiParType = c.FRIBIDI_PAR_RTL;
    _ = c.fribidi_get_par_embedding_levels_ex(
        bidi_types.ptr,
        bracket_types.ptr,
        @intCast(suffix.len),
        &paragraph_dir,
        levels.ptr,
    );

    // FriBidi writes map[visual] = logical; invert below for the renderer.
    const map = try allocator.alloc(c.FriBidiStrIndex, suffix.len);
    defer allocator.free(map);
    for (map, 0..) |*entry, i| entry.* = @intCast(i);

    _ = c.fribidi_reorder_line(
        c.FRIBIDI_FLAGS_DEFAULT | c.FRIBIDI_FLAGS_ARABIC,
        bidi_types.ptr,
        @intCast(suffix.len),
        0,
        c.FRIBIDI_PAR_RTL,
        levels.ptr,
        null,
        map.ptr,
    );

    for (map, 0..) |logical_index, visual_index| {
        out[prefix_len + @as(usize, @intCast(logical_index))] =
            @intCast(base + prefix_len + @as(usize, @intCast(visual_index)));
    }

    // UAX #9 L4 mirroring: a bracket's glyph must be replaced by its
    // mirrored counterpart when its resolved embedding level is odd.
    // Levels are computed for the whole segment as an RTL paragraph,
    // matching the paragraph the reorder above emulates.
    if (out_draw_codepoints) |od| {
        const seg_types = try allocator.alloc(c.FriBidiCharType, segment.len);
        defer allocator.free(seg_types);
        c.fribidi_get_bidi_types(segment.ptr, @intCast(segment.len), seg_types.ptr);

        const seg_brackets = try allocator.alloc(c.FriBidiBracketType, segment.len);
        defer allocator.free(seg_brackets);
        c.fribidi_get_bracket_types(
            segment.ptr,
            @intCast(segment.len),
            seg_types.ptr,
            seg_brackets.ptr,
        );

        const seg_levels = try allocator.alloc(c.FriBidiLevel, segment.len);
        defer allocator.free(seg_levels);
        var seg_par: c.FriBidiParType = c.FRIBIDI_PAR_RTL;
        _ = c.fribidi_get_par_embedding_levels_ex(
            seg_types.ptr,
            seg_brackets.ptr,
            @intCast(segment.len),
            &seg_par,
            seg_levels.ptr,
        );

        for (segment, 0..) |cp, i| {
            if (seg_levels[i] & 1 == 0) continue;
            var mirrored: c.FriBidiChar = 0;
            if (c.fribidi_get_mirror_char(cp, &mirrored) != 0) {
                od[i] = mirrored;
            }
        }
    }
}

/// Build the logical-to-visual column map for a full terminal row.
///
/// The row is split into independent spans before reordering: hard
/// separators (box-drawing borders, tabs) and gaps of two or more spaces
/// (column gaps between panes/widgets, unless the gap follows sentence
/// punctuation) end a span. Each span is reordered in place, so text
/// keeps the columns the application placed it in and can no longer be
/// pushed across panel borders or into neighbouring panes the way a
/// single whole-row RTL paragraph did. Separator and gap cells map to
/// themselves. Note this means a pure-Arabic line in a shell is no
/// longer right-aligned to the terminal edge; it reads RTL in place.
pub fn reorderVisualCodepoints(
    allocator: Allocator,
    codepoints: []const u32,
    analysis: *const AnalysisResult,
) ![]u32 {
    return reorderVisualCodepointsEx(allocator, codepoints, analysis, null);
}

/// Like `reorderVisualCodepoints`, but when `out_draw_codepoints` is
/// non-null (same length as `codepoints`) it is filled with the
/// codepoint to draw for each logical cell: the original codepoint,
/// except brackets at odd embedding levels, which are replaced by
/// their mirrored counterparts per UAX #9 L4. The shaper must shape
/// these codepoints for bracket glyphs to display correctly.
pub fn reorderVisualCodepointsEx(
    allocator: Allocator,
    codepoints: []const u32,
    analysis: *const AnalysisResult,
    out_draw_codepoints: ?[]u32,
) ![]u32 {
    if (comptime !build_options.fribidi) {
        _ = analysis.paragraph_level;
        if (out_draw_codepoints) |od| {
            std.debug.assert(codepoints.len == od.len);
            @memcpy(od, codepoints);
        }
        return identityMap(allocator, codepoints.len);
    }
    if (out_draw_codepoints) |od| {
        std.debug.assert(codepoints.len == od.len);
        @memcpy(od, codepoints);
    }
    if (codepoints.len == 0) return identityMap(allocator, 0);

    const logical_to_visual = try allocator.alloc(u32, codepoints.len);
    errdefer allocator.free(logical_to_visual);
    for (logical_to_visual, 0..) |*entry, i| entry.* = @intCast(i);

    var seg_start: usize = 0;
    while (seg_start < codepoints.len) {
        const first = codepoints[seg_start];
        if (first == 0x20 or isHardSeparator(first)) {
            seg_start += 1;
            continue;
        }

        var seg_end = seg_start + 1;
        while (seg_end < codepoints.len) {
            const cp = codepoints[seg_end];
            if (isHardSeparator(cp)) break;
            if (cp == 0x20) {
                var run_end = seg_end + 1;
                while (run_end < codepoints.len and
                    codepoints[run_end] == 0x20) : (run_end += 1)
                {}
                if (run_end >= codepoints.len) break;
                if (run_end - seg_end >= 2 and
                    !endsWithSentencePunctuation(codepoints[seg_start..seg_end]))
                {
                    break;
                }
                seg_end = run_end;
                continue;
            }
            seg_end += 1;
        }

        try reorderSegmentInto(
            allocator,
            codepoints[seg_start..seg_end],
            logical_to_visual[seg_start..seg_end],
            seg_start,
            if (out_draw_codepoints) |od| od[seg_start..seg_end] else null,
        );
        seg_start = seg_end;
    }

    return logical_to_visual;
}

/// Map a logical cursor column to its visual column for a reordered row.
///
/// A cursor over a reordered cell maps directly. A cursor over an
/// identity-mapped cell just past a reordered run is the insertion point
/// after that run: after an RTL run it is the empty cell immediately
/// left of the run's visual start; after an LTR run (descending logical
/// order placed within an RTL segment) it is the cell immediately right
/// of the run's last visual cell. The run direction is read from the
/// visual step between the previous two logical cells.
pub fn cursorVisualX(map: []const u32, cursor_logical: u32) u32 {
    if (cursor_logical >= map.len) return cursor_logical;
    const direct = map[cursor_logical];
    if (direct != cursor_logical) return direct;
    if (cursor_logical == 0) return direct;
    const prev = cursor_logical - 1;
    const prev_visual = map[prev];
    if (prev_visual == prev) return direct;
    if (cursor_logical >= 2 and map[prev - 1] + 1 == prev_visual) {
        // Ascending visual step: prev is the last char of an LTR run.
        return if (prev_visual + 1 < map.len) prev_visual + 1 else prev_visual;
    }
    return if (prev_visual > 0) prev_visual - 1 else prev_visual;
}

pub fn getBaseDirection(text: []const u8) !Level {
    var utf8_view = try std.unicode.Utf8View.init(text);
    var iter = utf8_view.iterator();
    while (iter.nextCodepoint()) |cp| {
        if (isStrongRtlCodepoint(cp)) |rtl| return if (rtl) 1 else 0;
    }

    return 0;
}

fn analyzeFallback(allocator: Allocator, codepoints: []const u32) !AnalysisResult {
    // Limited fallback: assigns levels based on first strong directional character.
    // Does not implement full Unicode Bidirectional Algorithm (no bracket pairs,
    // no isolated glyph handling, no mirroring). Sufficient for basic RTL detection
    // but will produce incorrect results for complex scenarios (nested embeddings,
    // numbers, paired punctuation). When FriBidi is available, it is used instead.
    const levels = try allocator.alloc(Level, codepoints.len);
    errdefer allocator.free(levels);

    var paragraph_level: Level = 0;
    var saw_direction = false;
    for (codepoints) |cp| {
        if (isStrongRtlCodepoint(cp)) |rtl| {
            paragraph_level = if (rtl) 1 else 0;
            saw_direction = true;
            break;
        }
    }

    for (codepoints, 0..) |cp, i| {
        levels[i] = if (isStrongRtlCodepoint(cp)) |rtl|
            if (rtl) 1 else 0
        else if (saw_direction)
            paragraph_level
        else
            0;
    }

    return .{
        .levels = levels,
        .paragraph_level = paragraph_level,
        .allocator = allocator,
    };
}

fn identityMap(allocator: Allocator, len: usize) ![]u32 {
    const map = try allocator.alloc(u32, len);
    errdefer allocator.free(map);
    for (map, 0..) |*entry, i| entry.* = @intCast(i);
    return map;
}

test "detect script: arabic" {
    try std.testing.expectEqual(Script.Arabic, detectScript(0x0628));
}

test "detect script: hebrew" {
    try std.testing.expectEqual(Script.Hebrew, detectScript(0x05D0));
}

test "detect script: latin" {
    try std.testing.expectEqual(Script.Latin, detectScript('A'));
}

test "get base direction: arabic" {
    const text = "\xd9\x85\xd8\xb1\xd8\xad\xd8\xa8\xd8\xa7";
    try std.testing.expectEqual(@as(Level, 1), try getBaseDirection(text));
}

test "get base direction: latin" {
    try std.testing.expectEqual(@as(Level, 0), try getBaseDirection("hello"));
}

test "analyze bidi: latin text" {
    var result = try analyzeBidi(std.testing.allocator, "hello");
    defer result.deinit();

    try std.testing.expectEqual(@as(Level, 0), result.paragraph_level);
    try std.testing.expectEqual(@as(usize, 5), result.levels.len);
}

test "analyze bidi: arabic text" {
    const text = "\xd9\x85\xd8\xb1\xd8\xad\xd8\xa8\xd8\xa7";
    var result = try analyzeBidi(std.testing.allocator, text);
    defer result.deinit();

    try std.testing.expectEqual(@as(Level, 1), result.paragraph_level);
    try std.testing.expectEqual(@as(usize, 5), result.levels.len);
}

fn testCodepoints(allocator: Allocator, text: []const u8) ![]u32 {
    var list: std.ArrayList(u32) = .empty;
    errdefer list.deinit(allocator);
    var view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| try list.append(allocator, cp);
    return list.toOwnedSlice(allocator);
}

test "reorder: latin prefix stays left, arabic suffix is RTL" {
    // "1: أنا" — the number and colon must stay at the left, the Arabic
    // word is laid out right-to-left after the prefix.
    const cps = try testCodepoints(std.testing.allocator, "1: \xd8\xa3\xd9\x86\xd8\xa7");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(u32, 0), map[0]);
    try std.testing.expectEqual(@as(u32, 1), map[1]);
    try std.testing.expectEqual(@as(u32, 2), map[2]);
    try std.testing.expectEqual(@as(u32, 5), map[3]);
    try std.testing.expectEqual(@as(u32, 4), map[4]);
    try std.testing.expectEqual(@as(u32, 3), map[5]);
}

test "reorder: trailing padding stays right for prefixed rows" {
    // "1: أنا   " — the spaces after the text must not push the Arabic
    // sentence to the right margin.
    const cps = try testCodepoints(std.testing.allocator, "1: \xd8\xa3\xd9\x86\xd8\xa7   ");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(u32, 0), map[0]);
    try std.testing.expectEqual(@as(u32, 1), map[1]);
    try std.testing.expectEqual(@as(u32, 2), map[2]);
    try std.testing.expectEqual(@as(u32, 5), map[3]);
    try std.testing.expectEqual(@as(u32, 4), map[4]);
    try std.testing.expectEqual(@as(u32, 3), map[5]);
    try std.testing.expectEqual(@as(u32, 6), map[6]);
    try std.testing.expectEqual(@as(u32, 7), map[7]);
    try std.testing.expectEqual(@as(u32, 8), map[8]);
}

test "reorder: ltr-only row is identity" {
    const cps = try testCodepoints(std.testing.allocator, "CONTROL: hello");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    for (cps, 0..) |_, i| try std.testing.expectEqual(@as(u32, @intCast(i)), map[i]);
}

test "reorder: box borders stay fixed, span reorders between them" {
    // "│ أنا │" — both borders are hard separators and must not move into
    // the text span.
    const cps = try testCodepoints(std.testing.allocator, "\xe2\x94\x82 \xd8\xa3\xd9\x86\xd8\xa7 \xe2\x94\x82");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(u32, 0), map[0]);
    try std.testing.expectEqual(@as(u32, 6), map[6]);
    try std.testing.expectEqual(@as(u32, 4), map[2]);
    try std.testing.expectEqual(@as(u32, 2), map[4]);
}

test "reorder: wide column gap keeps spans separate" {
    // Arabic span, 4-space column gap, English span: each span stays in
    // its own columns.
    const cps = try testCodepoints(
        std.testing.allocator,
        "\xd8\xa3\xd9\x86\xd8\xa7 \xd9\x87\xd9\x86\xd8\xa7    Connected",
    );
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(usize, 20), cps.len);
    try std.testing.expectEqual(@as(u32, 6), map[0]);
    try std.testing.expectEqual(@as(u32, 0), map[6]);
    try std.testing.expectEqual(@as(u32, 11), map[11]);
    try std.testing.expectEqual(@as(u32, 19), map[19]);
}

test "reorder: pure arabic with trailing padding stays in place" {
    // "أنا   " — trailing padding must not push the text to the row end.
    const cps = try testCodepoints(std.testing.allocator, "\xd8\xa3\xd9\x86\xd8\xa7   ");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(u32, 2), map[0]);
    try std.testing.expectEqual(@as(u32, 0), map[2]);
    try std.testing.expectEqual(@as(u32, 3), map[3]);
    try std.testing.expectEqual(@as(u32, 5), map[5]);
}

test "reorder: double space after sentence punctuation stays one span" {
    // "أنا بخير؟  الحمد لله" — the double space after ؟ is sentence
    // spacing, not a column gap, so the whole sentence is one RTL span
    // and the first logical char lands at the far visual end.
    const cps = try testCodepoints(
        std.testing.allocator,
        "\xd8\xa3\xd9\x86\xd8\xa7 \xd8\xa8\xd8\xae\xd9\x8a\xd8\xb1\xd8\x9f  \xd8\xa7\xd9\x84\xd8\xad\xd9\x85\xd8\xaf \xd9\x84\xd9\x84\xd9\x87",
    );
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const map = try reorderVisualCodepoints(std.testing.allocator, cps, &analysis);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(usize, 20), cps.len);
    try std.testing.expectEqual(@as(u32, 19), map[0]);
}

test "cursorVisualX: insertion point after RTL run" {
    // Map for "1: أنا" padded with identity cells to width 10.
    const map = [_]u32{ 0, 1, 2, 5, 4, 3, 6, 7, 8, 9 };
    // Cursor over a reordered cell maps directly.
    try std.testing.expectEqual(@as(u32, 5), cursorVisualX(&map, 3));
    // Cursor in the empty cell after the text: left of the run.
    try std.testing.expectEqual(@as(u32, 2), cursorVisualX(&map, 6));
    // Cursor over an LTR prefix cell is unchanged.
    try std.testing.expectEqual(@as(u32, 0), cursorVisualX(&map, 0));
    try std.testing.expectEqual(@as(u32, 2), cursorVisualX(&map, 2));
    // Cursor far past the text stays where the app put it.
    try std.testing.expectEqual(@as(u32, 9), cursorVisualX(&map, 9));
}

test "cursorVisualX: insertion point after LTR tail" {
    // Arabic run reversed to the left, LTR tail ascending after it,
    // identity padding. Cursor after the last LTR char (index 8)
    // is the cell right after that char, not one left of it.
    const map = [_]u32{ 3, 2, 1, 0, 4, 5, 6, 7, 8, 9 };
    try std.testing.expectEqual(@as(u32, 8), cursorVisualX(&map, 8));
}

test "mirror: brackets around RTL text swap glyphs" {
    // "(مرحبا)" in an RTL paragraph: both brackets sit at odd
    // embedding levels, so the drawn glyphs must be mirrored.
    const cps = try testCodepoints(std.testing.allocator, "(\xd9\x85\xd8\xb1\xd8\xad\xd8\xa8\xd8\xa7)");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const draw = try std.testing.allocator.alloc(u32, cps.len);
    defer std.testing.allocator.free(draw);
    const map = try reorderVisualCodepointsEx(std.testing.allocator, cps, &analysis, draw);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqual(@as(u32, ')'), draw[0]);
    try std.testing.expectEqual(@as(u32, '('), draw[cps.len - 1]);
    // Non-bracket codepoints pass through unchanged.
    try std.testing.expectEqual(cps[1], draw[1]);
}

test "mirror: brackets around LTR island in RTL sentence swap glyphs" {
    // "أنا (test) هنا" — the parens around the Latin word take the
    // paragraph (odd) level, so they mirror.
    const cps = try testCodepoints(
        std.testing.allocator,
        "\xd8\xa3\xd9\x86\xd8\xa7 (test) \xd9\x87\xd9\x86\xd8\xa7",
    );
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const draw = try std.testing.allocator.alloc(u32, cps.len);
    defer std.testing.allocator.free(draw);
    const map = try reorderVisualCodepointsEx(std.testing.allocator, cps, &analysis, draw);
    defer std.testing.allocator.free(map);

    const open_idx: usize = 4; // space at 3, '(' at 4
    try std.testing.expectEqual(@as(u32, ')'), draw[open_idx]);
    try std.testing.expectEqual(@as(u32, '('), draw[open_idx + 5]);
    try std.testing.expectEqual(@as(u32, 't'), draw[open_idx + 1]);
}

test "mirror: brackets in LTR-only text are unchanged" {
    const cps = try testCodepoints(std.testing.allocator, "hello (test) [x]");
    defer std.testing.allocator.free(cps);
    var analysis = try analyzeBidiCodepoints(std.testing.allocator, cps);
    defer analysis.deinit();

    const draw = try std.testing.allocator.alloc(u32, cps.len);
    defer std.testing.allocator.free(draw);
    const map = try reorderVisualCodepointsEx(std.testing.allocator, cps, &analysis, draw);
    defer std.testing.allocator.free(map);

    try std.testing.expectEqualSlices(u32, cps, draw);
}
