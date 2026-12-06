const std = @import("std");
const simd = @import("hot");
const parser = @import("../core/parser.zig");
const layout = @import("../layout/viewport.zig");

/// Fully-wired render harness: reference definitions scanned cold plus
/// frame scratch for entities and cross-line joints, mirroring main.zig.
const FullStore = struct {
    defs: [16]simd.RefDef = undefined,
    def_count: usize = 0,
    entities: layout.EntityStore = .{},
    join: [layout.JOIN_BUF_LEN]u8 = undefined,
};

fn renderFull(doc: []const u8, lines: []simd.Line, n: usize, cmds: []layout.DrawCommand, st: *FullStore) usize {
    // NOTE: layout reserves 16 command slots of headroom; cmds must be
    // well over 16 entries or rendering stops after the background fill.
    std.debug.assert(cmds.len > 32);
    st.def_count = simd.scanRefDefs(doc, lines[0..n], &st.defs);
    st.entities.reset();
    const config = layout.ViewportConfig{
        .window_width = 1200.0,
        .window_height = 900.0,
        .scroll_y = 0.0,
        .ref_defs = st.defs[0..st.def_count],
        .entities = &st.entities,
        .join_buf = &st.join,
    };
    return layout.layoutViewport(doc, lines[0..n], config, cmds);
}

fn hasRun(cmds: []layout.DrawCommand, text: []const u8) bool {
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, text)) return true;
    }
    return false;
}

fn hasLink(cmds: []layout.DrawCommand, text: []const u8) bool {
    for (cmds) |c| {
        if (c.kind == .text_run and c.style.link and std.mem.eql(u8, c.text, text)) return true;
    }
    return false;
}

test "spec compliance: ATX headings h1 through h6 and trailing hashes" {
    const doc =
        \\# Heading 1
        \\## Heading 2 ##
        \\### Heading 3
        \\#### Heading 4
        \\##### Heading 5
        \\###### Heading 6
    ;

    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqual(simd.BlockType.heading1, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.heading2, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.heading3, lines[2].block_type);
    try std.testing.expectEqual(simd.BlockType.heading4, lines[3].block_type);
    try std.testing.expectEqual(simd.BlockType.heading5, lines[4].block_type);
    try std.testing.expectEqual(simd.BlockType.heading6, lines[5].block_type);
}

test "spec compliance: Setext headings h1 (===) and h2 (---)" {
    const doc =
        \\Header One Setext
        \\=================
        \\
        \\Header Two Setext
        \\-----------------
    ;

    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 5), n);

    var cmds: [64]layout.DrawCommand = undefined;
    const config = layout.ViewportConfig{
        .window_width = 800.0,
        .window_height = 800.0,
        .scroll_y = 0.0,
    };
    const cmd_count = layout.layoutViewport(doc, lines[0..n], config, &cmds);

    var found_h1 = false;
    var found_h2 = false;
    for (cmds[0..cmd_count]) |c| {
        if (c.kind == .text_run and c.style.heading and std.mem.eql(u8, c.text, "One")) {
            found_h1 = true;
            // H1 font size is 2.2x base font size
            try std.testing.expect(c.font_size >= config.base_font_size * 2.0);
        }
        if (c.kind == .text_run and c.style.heading and std.mem.eql(u8, c.text, "Two")) {
            found_h2 = true;
            // H2 font size is 1.7x base font size
            try std.testing.expect(c.font_size >= config.base_font_size * 1.5);
        }
    }
    try std.testing.expect(found_h1);
    try std.testing.expect(found_h2);
}

test "spec compliance: thematic breaks (horizontal rules ---, ***, ___)" {
    const doc =
        \\---
        \\***
        \\___
    ;

    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(simd.BlockType.hr, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.hr, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.hr, lines[2].block_type);
}

test "spec compliance: fenced code blocks (``` and ~~~)" {
    const doc =
        \\```zig
        \\pub fn main() void {}
        \\```
        \\~~~python
        \\print("hello")
        \\~~~
    ;

    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqual(simd.BlockType.code_fence_start, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.code_line, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.code_fence_end, lines[2].block_type);
    try std.testing.expectEqual(simd.BlockType.code_fence_start, lines[3].block_type);
    try std.testing.expectEqual(simd.BlockType.code_line, lines[4].block_type);
    try std.testing.expectEqual(simd.BlockType.code_fence_end, lines[5].block_type);
}

test "spec compliance: blockquotes and nested quotes" {
    const doc =
        \\> Single level quote
        \\>> Nested level quote
        \\> > Space separated nested quote
    ;

    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(simd.BlockType.quote, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.quote, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.quote, lines[2].block_type);

    var cmds: [64]layout.DrawCommand = undefined;
    const vp_cfg = layout.ViewportConfig{
        .window_width = 800,
        .window_height = 600,
        .scroll_y = 0,
        .content_max_width = 600,
    };
    const cmd_count = layout.layoutViewport(doc, lines[0..n], vp_cfg, &cmds);
    try std.testing.expect(cmd_count > 0);

    // Count fill_rect commands (the quote bars)
    var bar_count: usize = 0;
    for (cmds[0..cmd_count]) |cmd| {
        if (cmd.kind == .fill_rect and cmd.rect.w == 3.0) {
            bar_count += 1;
        }
    }
    // Line 0 (depth 1): 1 bar
    // Line 1 (depth 2): 2 bars
    // Line 2 (depth 2): 2 bars
    // Total = 5 bars
    try std.testing.expectEqual(@as(usize, 5), bar_count);
}

test "design #24: blank-separated quote bars connect with no seam" {
    const doc =
        \\> First paragraph here.
        \\
        \\> Second paragraph here.
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    try std.testing.expectEqual(@as(usize, 3), n);

    var cmds: [64]layout.DrawCommand = undefined;
    const vp_cfg = layout.ViewportConfig{
        .window_width = 800,
        .window_height = 600,
        .scroll_y = 0,
        .content_max_width = 600,
    };
    const cmd_count = layout.layoutViewport(doc, lines[0..n], vp_cfg, &cmds);

    // content_x = (800 - 600) / 2 = 100; depth-1 bar at 100 + 16 - 12 - 3.
    var bars: [4]layout.Rect = undefined;
    var nb: usize = 0;
    var first_x: f32 = -1;
    for (cmds[0..cmd_count]) |cmd| {
        if (cmd.kind == .fill_rect and cmd.rect.w == 3.0 and
            cmd.rect.x == 100.0 + 16.0 - 12.0 - 3.0 and nb < bars.len)
        {
            bars[nb] = cmd.rect;
            nb += 1;
        }
        if (cmd.kind == .text_run and std.mem.eql(u8, cmd.text, "First")) {
            first_x = cmd.rect.x;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), nb);
    // No seam: the first bar runs through the blank line, landing exactly
    // on the second bar's top (run continues, so no spacing yet).
    try std.testing.expectApproxEqAbs(bars[0].y + bars[0].h, bars[1].y, 0.01);
    // 12px of air between bar and text.
    try std.testing.expectApproxEqAbs(first_x, 100.0 + 16.0, 0.01);
    try std.testing.expectApproxEqAbs(first_x - (bars[0].x + 3.0), 12.0, 0.01);
    // 8px paragraph spacing after the run: the last bar covers its single
    // 29.75px text row plus the spacing.
    try std.testing.expectApproxEqAbs(bars[1].h, 29.75 + 8.0, 0.01);
}

test "design #26: hr is a full-column 1px rule on a 2em rhythm" {
    const doc = "Top\n\n---\n\nBottom\n";
    var lines: [8]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    try std.testing.expectEqual(@as(usize, 5), n);

    var cmds: [64]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    var y_top: f32 = -1;
    var y_bot: f32 = -1;
    var hr_y: f32 = -1;
    for (cmds[0..count]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "Top")) y_top = c.rect.y;
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "Bottom")) y_bot = c.rect.y;
        if (c.kind == .line) {
            try std.testing.expectApproxEqAbs(c.rect.h, 1.0, 0.001);
            try std.testing.expectApproxEqAbs(c.rect.x, 100.0, 0.01);
            try std.testing.expectApproxEqAbs(c.rect.w, 600.0, 0.01);
            try std.testing.expectEqual(layout.Theme.dark.hr, c.color);
            hr_y = c.rect.y;
        }
    }
    try std.testing.expect(y_top >= 0 and y_bot >= 0 and hr_y >= 0);
    // Top half: paragraph row + 4px trailing + blank + 1em pad.
    try std.testing.expectApproxEqAbs(hr_y - y_top, 29.75 + 4.0 + 29.75 * 0.75 + 17.0, 0.01);
    // Bottom half: 1em pad + blank. Both halves make the 2em rhythm.
    try std.testing.expectApproxEqAbs(y_bot - hr_y, 17.0 + 29.75 * 0.75, 0.01);
}

test "design #26: raw html lines render muted mono, never serif" {
    const doc = "<div>\n</div>\n";
    var lines: [8]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [64]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    var runs: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind != .text_run) continue;
        runs += 1;
        try std.testing.expect(c.style.code);
        try std.testing.expectEqual(layout.Theme.dark.muted, c.color);
    }
    try std.testing.expect(runs > 0);
}

test "design #26: autolink lines keep link rendering" {
    const doc = "<https://example.com>\n";
    var lines: [8]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [64]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    var linked: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind != .text_run or c.link_target == null) continue;
        linked += 1;
        try std.testing.expect(!c.style.code);
        try std.testing.expectEqual(layout.Theme.dark.accent, c.color);
    }
    try std.testing.expect(linked > 0);
}

test "spec compliance: unordered lists (*, -, +) and ordered lists (1., 1))" {
    const doc =
        \\* Star bullet
        \\- Hyphen bullet
        \\+ Plus bullet
        \\1. Dot ordered
        \\2) Paren ordered
    ;

    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqual(simd.BlockType.bullet_list, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.bullet_list, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.bullet_list, lines[2].block_type);
    try std.testing.expectEqual(simd.BlockType.ordered_list, lines[3].block_type);
    try std.testing.expectEqual(simd.BlockType.ordered_list, lines[4].block_type);
}

test "spec compliance: task lists (- [ ], - [x], * [X])" {
    const doc =
        \\- [ ] Incomplete task
        \\- [x] Complete task
        \\* [X] Capital complete task
    ;

    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(simd.BlockType.task_list, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.task_list, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.task_list, lines[2].block_type);
}

test "spec compliance: backslash escapes for markdown punctuation" {
    const line = "\\*not italic\\* and \\[not a link\\] and \\`not code\\`";
    var spans: [16]parser.InlineSpan = undefined;
    const count = parser.parseInlines(line, &spans);

    // None of the spans should have italic, link, or code styles set
    for (spans[0..count]) |s| {
        try std.testing.expect(!s.style.italic);
        try std.testing.expect(!s.style.link);
        try std.testing.expect(!s.style.code);
    }
}

test "spec compliance: autolinks (<https://...> and <email@...>) and images (![alt](url))" {
    const line = "Visit <https://commonmark.org> or email <developer@read.io> or see ![App Logo](logo.png)";
    var spans: [16]parser.InlineSpan = undefined;
    const count = parser.parseInlines(line, &spans);

    var found_web_autolink = false;
    var found_email_autolink = false;
    var found_image = false;

    for (spans[0..count]) |s| {
        if (s.style.link) {
            if (s.link_target) |t| {
                if (std.mem.eql(u8, t, "https://commonmark.org")) found_web_autolink = true;
                if (std.mem.eql(u8, t, "developer@read.io")) found_email_autolink = true;
                if (std.mem.eql(u8, t, "logo.png")) {
                    found_image = true;
                    try std.testing.expectEqualStrings("App Logo", s.text);
                }
            }
        }
    }

    try std.testing.expect(found_web_autolink);
    try std.testing.expect(found_email_autolink);
    try std.testing.expect(found_image);
}

test "spec compliance: triple emphasis (***bold and italic*** and ___bold and italic___)" {
    const line = "Text with ***triple emphasis*** and ___underscore triple___ formatting.";
    var spans: [16]parser.InlineSpan = undefined;
    const count = parser.parseInlines(line, &spans);

    var found_triple1 = false;
    var found_triple2 = false;

    for (spans[0..count]) |s| {
        if (s.style.bold and s.style.italic) {
            if (std.mem.eql(u8, s.text, "triple emphasis")) found_triple1 = true;
            if (std.mem.eql(u8, s.text, "underscore triple")) found_triple2 = true;
        }
    }

    try std.testing.expect(found_triple1);
    try std.testing.expect(found_triple2);
}

test "spec compliance: standalone image block parsing and viewport command generation" {
    const md =
        \\# Visual Gallery
        \\
        \\![PNG Example](assets/images/sample_png.png)
        \\![SVG Vector Graphic](assets/images/sample_svg.svg)
        \\![WebP Graphic](assets/images/sample_webp.webp)
        \\![GIF Animation](assets/images/sample_gif.gif)
        \\![JPEG Photographic](assets/images/sample_jpeg.jpg)
        \\![TIFF Archival](assets/images/sample_tiff.tiff)
        \\![BMP Bitmap](assets/images/sample_bmp.bmp)
        \\![HEIC Mobile](assets/images/sample_heic.heic)
    ;

    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const line_count = simd.scanLines(md, &lines, &fence);

    try std.testing.expectEqual(@as(usize, 10), line_count);
    try std.testing.expectEqual(simd.BlockType.heading1, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.blank, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[2].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[3].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[4].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[5].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[6].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[7].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[8].block_type);
    try std.testing.expectEqual(simd.BlockType.image, lines[9].block_type);

    const vp_config = layout.ViewportConfig{
        .window_width = 1000.0,
        .window_height = 800.0,
        .scroll_y = 0.0,
    };

    var commands: [64]layout.DrawCommand = undefined;
    const cmd_count = layout.layoutViewport(md, lines[0..line_count], vp_config, &commands);
    try std.testing.expect(cmd_count > 0);

    var img_cmd_count: usize = 0;
    for (commands[0..cmd_count]) |cmd| {
        if (cmd.kind == .image) {
            img_cmd_count += 1;
            try std.testing.expect(cmd.rect.w > 0.0);
            try std.testing.expect(cmd.rect.h > 0.0);
            try std.testing.expect(cmd.link_target != null);
        }
    }
    try std.testing.expect(img_cmd_count >= 1);
}

test "situation: mixed CRLF, LF, and trailing bare line endings" {
    const doc = "Line 1 CRLF\r\nLine 2 LF\nLine 3 CRLF\r\nLine 4 EOF no newline";
    var lines: [8]simd.Line = undefined;
    var in_fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &in_fence);

    try std.testing.expectEqual(@as(usize, 4), n);

    const l1 = doc[lines[0].offset..][0..lines[0].len];
    const l2 = doc[lines[1].offset..][0..lines[1].len];
    const l3 = doc[lines[2].offset..][0..lines[2].len];
    const l4 = doc[lines[3].offset..][0..lines[3].len];

    try std.testing.expectEqualStrings("Line 1 CRLF", l1);
    try std.testing.expectEqualStrings("Line 2 LF", l2);
    try std.testing.expectEqualStrings("Line 3 CRLF", l3);
    try std.testing.expectEqualStrings("Line 4 EOF no newline", l4);
}

test "situation: extreme and pathological line lengths" {
    const allocator = std.testing.allocator;
    var long_line: std.ArrayList(u8) = .empty;
    defer long_line.deinit(allocator);

    var i: usize = 0;
    while (i < 500) : (i += 1) {
        try long_line.appendSlice(allocator, "word_segment_");
    }
    try long_line.append(allocator, '\n');

    var lines: [4]simd.Line = undefined;
    var in_fence: simd.FenceState = .{};
    const n = simd.scanLines(long_line.items, &lines, &in_fence);

    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u20, @intCast(long_line.items.len - 1)), lines[0].len);

    var cmds: [256]layout.DrawCommand = undefined;
    const cfg = layout.ViewportConfig{
        .window_width = 600.0,
        .window_height = 800.0,
        .scroll_y = 0.0,
    };
    const cmd_count = layout.layoutViewport(long_line.items, lines[0..n], cfg, &cmds);
    try std.testing.expect(cmd_count > 0);
}

test "situation: deeply nested blockquotes (up to 8 levels)" {
    const doc =
        \\> Level 1
        \\>> Level 2
        \\>>> Level 3
        \\>>>> Level 4
        \\>>>>> Level 5
        \\>>>>>> Level 6
        \\>>>>>>> Level 7
        \\>>>>>>>> Level 8
    ;

    var lines: [16]simd.Line = undefined;
    var in_fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &in_fence);

    try std.testing.expectEqual(@as(usize, 8), n);
    for (lines[0..n]) |l| {
        try std.testing.expectEqual(simd.BlockType.quote, l.block_type);
    }

    var cmds: [128]layout.DrawCommand = undefined;
    const cfg = layout.ViewportConfig{
        .window_width = 800.0,
        .window_height = 1000.0,
        .scroll_y = 0.0,
    };
    const count = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);
    try std.testing.expect(count > 0);

    // Verify quote bars: 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8 = 36 bars total
    var bar_count: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind == .fill_rect and c.rect.w == 3.0) {
            bar_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 36), bar_count);
}

test "situation: unclosed code fence and malformed block elements" {
    const doc =
        \\```zig
        \\pub fn unclosed() void {
        \\    // This fence never closes before EOF
        \\
    ;

    var lines: [8]simd.Line = undefined;
    var in_fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &in_fence);

    try std.testing.expect(n >= 3);
    try std.testing.expectEqual(simd.BlockType.code_fence_start, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.code_line, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.code_line, lines[2].block_type);
    try std.testing.expect(in_fence.open);

    var cmds: [64]layout.DrawCommand = undefined;
    const cfg = layout.ViewportConfig{
        .window_width = 800.0,
        .window_height = 600.0,
        .scroll_y = 0.0,
    };
    const count = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);
    try std.testing.expect(count > 0);
}

test "situation: Unicode UTF-8 multi-byte robustness across headings and inlines" {
    const doc =
        \\# Überschrift mit Umlauten und Emojis 🚀
        \\
        \\Text with **fettgedruckten Äpfeln**, *kursiven Büchern*, and [Webseite](https://example.de/ökologie).
        \\
        \\- Item with Cyrillic: Привет, мир!
        \\- Item with CJK: こんにちは世界
    ;

    var lines: [16]simd.Line = undefined;
    var in_fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &in_fence);

    try std.testing.expectEqual(@as(usize, 6), n);
    try std.testing.expectEqual(simd.BlockType.heading1, lines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.blank, lines[1].block_type);
    try std.testing.expectEqual(simd.BlockType.paragraph, lines[2].block_type);
    try std.testing.expectEqual(simd.BlockType.blank, lines[3].block_type);
    try std.testing.expectEqual(simd.BlockType.bullet_list, lines[4].block_type);
    try std.testing.expectEqual(simd.BlockType.bullet_list, lines[5].block_type);

    var cmds: [128]layout.DrawCommand = undefined;
    const cfg = layout.ViewportConfig{
        .window_width = 800.0,
        .window_height = 800.0,
        .scroll_y = 0.0,
    };
    const count = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);
    try std.testing.expect(count > 0);
}

test "situation: extreme viewport dimensions and overscroll boundaries" {
    const doc =
        \\# Boundary Test
        \\Testing extreme layout dimensions.
        \\- Bullet one
        \\- Bullet two
    ;

    var lines: [8]simd.Line = undefined;
    var in_fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &in_fence);

    var cmds: [64]layout.DrawCommand = undefined;

    // 1. Tiny viewport (50x50)
    const cfg_tiny = layout.ViewportConfig{
        .window_width = 50.0,
        .window_height = 50.0,
        .scroll_y = 0.0,
    };
    const count_tiny = layout.layoutViewport(doc, lines[0..n], cfg_tiny, &cmds);
    try std.testing.expect(count_tiny > 0);

    // 2. 4K Ultra-wide viewport (3840x2160)
    const cfg_4k = layout.ViewportConfig{
        .window_width = 3840.0,
        .window_height = 2160.0,
        .scroll_y = 0.0,
    };
    const count_4k = layout.layoutViewport(doc, lines[0..n], cfg_4k, &cmds);
    try std.testing.expect(count_4k > 0);

    // 3. Negative scroll (overscroll bounce)
    const cfg_neg = layout.ViewportConfig{
        .window_width = 800.0,
        .window_height = 600.0,
        .scroll_y = -300.0,
    };
    const count_neg = layout.layoutViewport(doc, lines[0..n], cfg_neg, &cmds);
    try std.testing.expect(count_neg > 0);

    // 4. Past EOF scroll
    const cfg_eof = layout.ViewportConfig{
        .window_width = 800.0,
        .window_height = 600.0,
        .scroll_y = 100_000.0,
    };
    const count_eof = layout.layoutViewport(doc, lines[0..n], cfg_eof, &cmds);
    // Background fill command only
    try std.testing.expectEqual(@as(usize, 1), count_eof);
}

test "situation: arbitrary scroll position checkpoint invariance across rich document" {
    const allocator = std.testing.allocator;
    const chunk =
        \\# Section Heading
        \\Paragraph with some **bold** and *italic* styling.
        \\| Col A | Col B |
        \\| --- | --- |
        \\| Val 1 | Val 2 |
        \\```zig
        \\const x = 42;
        \\```
        \\> Quote text
        \\- [x] Task complete
        \\
    ;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    var i: usize = 0;
    while (i < 200) : (i += 1) {
        try buf.appendSlice(allocator, chunk);
    }

    const mem = buf.items;
    const lines = try allocator.alloc(simd.Line, 3000);
    defer allocator.free(lines);

    var in_fence: simd.FenceState = .{};
    const line_count = simd.scanLines(mem, lines, &in_fence);

    var checkpoints: [128]layout.Checkpoint = undefined;
    var cp_count: usize = 0;

    const base_cfg = layout.ViewportConfig{
        .window_width = 900.0,
        .window_height = 700.0,
        .scroll_y = 0.0,
    };

    const doc_h = layout.computeDocumentHeightEx(
        mem,
        lines[0..line_count],
        base_cfg,
        &checkpoints,
        &cp_count,
    );

    try std.testing.expect(cp_count > 0);

    // Test a sweep of diverse scroll positions
    const scroll_positions = [_]f32{ 0.0, 500.0, 1500.0, 3200.0, 6400.0, doc_h * 0.5, doc_h * 0.85 };

    for (scroll_positions) |s_y| {
        const cfg_no_cp = layout.ViewportConfig{
            .window_width = 900.0,
            .window_height = 700.0,
            .scroll_y = s_y,
        };
        const cfg_cp = layout.ViewportConfig{
            .window_width = 900.0,
            .window_height = 700.0,
            .scroll_y = s_y,
            .checkpoints = checkpoints[0..cp_count],
        };

        var cmds_a: [512]layout.DrawCommand = undefined;
        var cmds_b: [512]layout.DrawCommand = undefined;

        const count_a = layout.layoutViewport(mem, lines[0..line_count], cfg_no_cp, &cmds_a);
        const count_b = layout.layoutViewport(mem, lines[0..line_count], cfg_cp, &cmds_b);

        try std.testing.expectEqual(count_a, count_b);
        for (cmds_a[0..count_a], 0..) |ca, idx| {
            const cb = cmds_b[idx];
            try std.testing.expectEqual(ca.kind, cb.kind);
            try std.testing.expectApproxEqAbs(ca.rect.x, cb.rect.x, 0.01);
            try std.testing.expectApproxEqAbs(ca.rect.y, cb.rect.y, 0.1);
            try std.testing.expectApproxEqAbs(ca.rect.w, cb.rect.w, 0.01);
            try std.testing.expectApproxEqAbs(ca.rect.h, cb.rect.h, 0.01);
        }
    }
}

fn testCfg() layout.ViewportConfig {
    return layout.ViewportConfig{
        .window_width = 800,
        .window_height = 600,
        .scroll_y = 0,
        .content_max_width = 600,
    };
}

fn scanDoc(doc: []const u8, lines: []simd.Line) usize {
    var fence: simd.FenceState = .{};
    return simd.scanLines(doc, lines, &fence);
}

fn countBars(cmds: []layout.DrawCommand) usize {
    var bars: usize = 0;
    for (cmds) |c| {
        if (c.kind == .fill_rect and c.rect.w == 3.0) bars += 1;
    }
    return bars;
}

test "spec compliance: nested blockquote depths draw stacked bars" {
    const doc =
        \\> one
        \\>> two
        \\>>> three
    ;
    var lines: [8]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    try std.testing.expectEqual(@as(usize, 3), n);
    var cmds: [128]layout.DrawCommand = undefined;
    const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    // Depths 1 + 2 + 3 stack six bars; bodies stay literal text runs.
    try std.testing.expectEqual(@as(usize, 6), countBars(cmds[0..m]));
    try std.testing.expect(hasRun(cmds[0..m], "one"));
    try std.testing.expect(hasRun(cmds[0..m], "two"));
    try std.testing.expect(hasRun(cmds[0..m], "three"));
}

test "spec compliance: fenced code inside quotes stays literal" {
    const doc =
        \\> ```
        \\> code
        \\> ```
        \\
        \\after
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    try std.testing.expectEqual(@as(usize, 5), n);
    for (lines[0..3]) |ln| try std.testing.expectEqual(simd.BlockType.quote, ln.block_type);
    var cmds: [128]layout.DrawCommand = undefined;
    const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    // Quote bars survive, fence ticks render as text, and no code card
    // opens (the fence state never toggles inside a quote).
    try std.testing.expect(countBars(cmds[0..m]) >= 1);
    try std.testing.expect(hasRun(cmds[0..m], "```"));
    try std.testing.expect(hasRun(cmds[0..m], "code"));
    for (cmds[0..m]) |c| try std.testing.expect(c.kind != .code_block_bg);
    try std.testing.expect(hasRun(cmds[0..m], "after"));
}

test "spec compliance: tab-nested sublists stay lists, not code" {
    // A single tab is 4 columns: inside an ordered item it nests a bullet
    // list (mdtest_ordered_and_unordered_lists), never an 8-column code row.
    // (Regular string: the sublist indent is a real tab character.)
    const doc = "1. First\n2. Second:\n\t* Fee\n\t* Fie\n3. Third\n";
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [256]layout.DrawCommand = undefined;
    const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    try std.testing.expect(hasRun(cmds[0..m], "Fee"));
    try std.testing.expect(hasRun(cmds[0..m], "Fie"));
    for (cmds[0..m]) |c| try std.testing.expect(c.kind != .code_block_bg);
}

test "spec compliance: tabs expand to multiples of 4 before block detection" {
    // One tab, or 1-3 spaces plus a tab reaching column 4, is indented
    // code after a blank boundary (CommonMark tab stops).
    const variants = [_][]const u8{
        "Para.\n\n\tcode\n",
        "Para.\n\n \tcode\n",
        "Para.\n\n  \tcode\n",
        "Para.\n\n   \tcode\n",
    };
    for (variants) |doc| {
        var lines: [8]simd.Line = undefined;
        const n = scanDoc(doc, &lines);
        var cmds: [128]layout.DrawCommand = undefined;
        const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
        var saw_bg = false;
        for (cmds[0..m]) |c| {
            if (c.kind == .code_block_bg) saw_bg = true;
        }
        try std.testing.expect(saw_bg);
        try std.testing.expect(hasRun(cmds[0..m], "code"));
    }
    // Inside quotes the same stops apply: mixed indent is quoted code.
    // (Regular string: multiline `\\` literals keep `\t` unexpanded.)
    const qdoc = ">   \tcode";
    var qlines: [8]simd.Line = undefined;
    const qn = scanDoc(qdoc, &qlines);
    var qcmds: [128]layout.DrawCommand = undefined;
    const qm = layout.layoutViewport(qdoc, qlines[0..qn], testCfg(), &qcmds);
    try std.testing.expect(countBars(qcmds[0..qm]) >= 1);
    var qmono = false;
    for (qcmds[0..qm]) |c| {
        if (c.kind == .text_run and c.style.code and std.mem.eql(u8, c.text, "code")) qmono = true;
    }
    try std.testing.expect(qmono);
}

fn runY(cmds: []layout.DrawCommand, text: []const u8) ?f32 {
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, text)) return c.rect.y;
    }
    return null;
}

fn runColor(cmds: []layout.DrawCommand, text: []const u8) ?layout.Color {
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, text)) return c.color;
    }
    return null;
}

fn countRuns(cmds: []layout.DrawCommand, text: []const u8) usize {
    var k: usize = 0;
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, text)) k += 1;
    }
    return k;
}

fn countLines(cmds: []layout.DrawCommand) usize {
    var k: usize = 0;
    for (cmds) |c| {
        if (c.kind == .line) k += 1;
    }
    return k;
}

test "spec compliance: tight lists stay compact, loose lists breathe" {
    // The blank-line rule separates tight from loose; loose item gaps
    // must exceed tight ones under the same config.
    const tight_doc = "- a\n- b\n";
    const loose_doc = "- a\n\n- b\n";
    var tlines: [8]simd.Line = undefined;
    const tn = scanDoc(tight_doc, &tlines);
    var tcmds: [128]layout.DrawCommand = undefined;
    const tm = layout.layoutViewport(tight_doc, tlines[0..tn], testCfg(), &tcmds);
    var llines: [8]simd.Line = undefined;
    const ln = scanDoc(loose_doc, &llines);
    var lcmds: [128]layout.DrawCommand = undefined;
    const lm = layout.layoutViewport(loose_doc, llines[0..ln], testCfg(), &lcmds);
    const tight_gap = (runY(tcmds[0..tm], "b") orelse return error.MissingRun) -
        (runY(tcmds[0..tm], "a") orelse return error.MissingRun);
    const loose_gap = (runY(lcmds[0..lm], "b") orelse return error.MissingRun) -
        (runY(lcmds[0..lm], "a") orelse return error.MissingRun);
    try std.testing.expect(loose_gap > tight_gap);
}

test "spec compliance: task items check boxes, mute when done" {
    const doc =
        \\- [ ] todo
        \\- [x] done
        \\- [X] DONE
    ;
    var lines: [8]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    try std.testing.expectEqual(@as(usize, 3), n);
    for (lines[0..n]) |l| {
        try std.testing.expectEqual(simd.BlockType.task_list, l.block_type);
    }
    var cmds: [256]layout.DrawCommand = undefined;
    const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    try std.testing.expect(hasRun(cmds[0..m], "todo"));
    try std.testing.expect(hasRun(cmds[0..m], "done"));
    try std.testing.expect(hasRun(cmds[0..m], "DONE"));
    // Both checked forms draw a tick; only the open item keeps full text.
    try std.testing.expectEqual(@as(usize, 2), countRuns(cmds[0..m], "✓"));
    try std.testing.expectEqual(layout.Theme.dark.text, runColor(cmds[0..m], "todo") orelse return error.MissingRun);
    try std.testing.expectEqual(layout.Theme.dark.muted, runColor(cmds[0..m], "done") orelse return error.MissingRun);
    try std.testing.expectEqual(layout.Theme.dark.muted, runColor(cmds[0..m], "DONE") orelse return error.MissingRun);
}

test "spec compliance: --- after a paragraph is setext H2, never hr" {
    // The disambiguation: exactly three dashes underline H2 when text
    // precedes, and draw a rule only when standing alone.
    const doc =
        \\Title
        \\---
    ;
    var lines: [8]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [128]layout.DrawCommand = undefined;
    const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    var headed = false;
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "Title")) {
            headed = c.style.heading;
            try std.testing.expect(c.font_size > testCfg().base_font_size);
        }
    }
    try std.testing.expect(headed);
    try std.testing.expectEqual(@as(usize, 0), countLines(cmds[0..m]));

    const hr_doc = "---\n";
    var hlines: [8]simd.Line = undefined;
    const hn = scanDoc(hr_doc, &hlines);
    try std.testing.expectEqual(simd.BlockType.hr, hlines[0].block_type);
    var hcmds: [128]layout.DrawCommand = undefined;
    const hm = layout.layoutViewport(hr_doc, hlines[0..hn], testCfg(), &hcmds);
    try std.testing.expectEqual(@as(usize, 1), countLines(hcmds[0..hm]));
}

test "spec compliance: inline HTML renders as literal text" {
    // Full HTML rendering is unsupported by design; the blessed subset
    // (issue #40: br/kbd/sub/sup/mark/del render, comments/details strip)
    // applies, and everything else stays visible muted-mono runs — never
    // links, images, or hidden blocks (inline_html_* fixtures).
    const doc =
        \\<div>hi</div>
        \\
        \\text with <span>x</span> inline
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    // Tag-led line with content is an HTML block (CommonMark type 6), not
    // a paragraph; it still lays out through the muted-mono fallback.
    try std.testing.expectEqual(simd.BlockType.html_block, lines[0].block_type);
    var cmds: [128]layout.DrawCommand = undefined;
    const m = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    // The html_block line emits one whole-line muted-mono run; the
    // inline line splits tags out of the text but every source byte stays
    // visible across the runs.
    try std.testing.expect(hasRun(cmds[0..m], "<div>hi</div>"));
    try std.testing.expect(hasRun(cmds[0..m], "<span>"));
    try std.testing.expect(hasRun(cmds[0..m], "x"));
    try std.testing.expect(hasRun(cmds[0..m], "</span>"));
    for (cmds[0..m]) |c| {
        if (c.kind != .text_run) continue;
        try std.testing.expect(!c.style.link);
        try std.testing.expect(!c.style.image);
        // Out-of-subset tags render muted mono (code-styled html_tag);
        // the block line content takes the same fallback (issue #26).
        if (std.mem.eql(u8, c.text, "<div>hi</div>")) {
            // Whole-line block fallback: muted mono, no tag flags.
            try std.testing.expect(c.style.code and !c.style.html_tag);
            try std.testing.expectEqual(layout.Theme.dark.muted, c.color);
        } else if (std.mem.eql(u8, c.text, "<span>") or
            std.mem.eql(u8, c.text, "</span>"))
        {
            try std.testing.expect(c.style.code and c.style.html_tag);
            try std.testing.expectEqual(layout.Theme.dark.muted, c.color);
        } else {
            try std.testing.expect(!c.style.code);
        }
    }
}

test "regression: lazy blockquote continuation keeps quote styling and bar" {
    const doc =
        \\> This is a blockquote with two paragraphs. Lorem ipsum dolor sit amet,
        \\consectetuer adipiscing elit. Aliquam hendrerit mi posuere lectus.
        \\Vestibulum enim wisi, viverra nec, fringilla in, laoreet vitae, risus.
        \\
        \\> Donec sit amet nisl. Aliquam semper ipsum sit amet velit. Suspendisse
        \\id sem consectetuer libero luctus adipiscing.
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    try std.testing.expectEqual(@as(usize, 6), n);

    var cmds: [256]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);

    const muted = layout.Theme.dark.muted;
    var vest_y: f32 = -1;
    var text_runs: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind != .text_run) continue;
        text_runs += 1;
        // No white intruding paragraph text; everything stays quoted.
        try std.testing.expectEqual(muted, c.color);
        // No text runs through the bar column (bar at content_x + 4).
        try std.testing.expect(c.rect.x >= 100.0 + 16.0 - 0.01);
        if (std.mem.eql(u8, c.text, "Vestibulum")) vest_y = c.rect.y;
    }
    try std.testing.expect(text_runs > 0);
    try std.testing.expect(vest_y >= 0);

    // Two bars (one per `>` line); the first spans leader + lazy tail.
    var bars: [4]layout.DrawCommand = undefined;
    var nb: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind == .fill_rect and c.rect.w == 3.0) {
            bars[nb] = c;
            nb += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), nb);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), bars[0].rect.y, 0.01);
    try std.testing.expect(bars[0].rect.y + bars[0].rect.h >= vest_y + 29.75 - 0.5);
    // No seam (#24): the first bar runs through the blank line and lands
    // exactly on the second bar's top (run continues, so no spacing yet).
    try std.testing.expectApproxEqAbs(bars[0].rect.y + bars[0].rect.h, bars[1].rect.y, 0.01);

    // Height parity with the fully-marked form.
    const explicit_doc =
        \\> This is a blockquote with two paragraphs. Lorem ipsum dolor sit amet,
        \\> consectetuer adipiscing elit. Aliquam hendrerit mi posuere lectus.
        \\> Vestibulum enim wisi, viverra nec, fringilla in, laoreet vitae, risus.
        \\
        \\> Donec sit amet nisl. Aliquam semper ipsum sit amet velit. Suspendisse
        \\> id sem consectetuer libero luctus adipiscing.
    ;
    var lines2: [16]simd.Line = undefined;
    const n2 = scanDoc(explicit_doc, &lines2);
    const h_lazy = layout.computeDocumentHeightEx(doc, lines[0..n], testCfg(), null, null);
    const h_exp = layout.computeDocumentHeightEx(explicit_doc, lines2[0..n2], testCfg(), null, null);
    try std.testing.expectApproxEqAbs(h_lazy, h_exp, 0.01);
}

test "regression: hard-wrapped paragraph lines flow as one paragraph" {
    const wrapped =
        \\alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu
        \\xi omicron pi rho sigma tau upsilon phi chi psi omega second line here
    ;
    const joined =
        \\alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega second line here
    ;
    var l1: [8]simd.Line = undefined;
    var l2: [8]simd.Line = undefined;
    const n1 = scanDoc(wrapped, &l1);
    const n2 = scanDoc(joined, &l2);
    try std.testing.expectEqual(@as(usize, 2), n1);
    try std.testing.expectEqual(@as(usize, 1), n2);

    const h1 = layout.computeDocumentHeightEx(wrapped, l1[0..n1], testCfg(), null, null);
    const h2 = layout.computeDocumentHeightEx(joined, l2[0..n2], testCfg(), null, null);
    try std.testing.expectApproxEqAbs(h1, h2, 0.01);

    // Identical word streams: the soft break behaves like a space.
    var ca: [128]layout.DrawCommand = undefined;
    var cb: [128]layout.DrawCommand = undefined;
    const na = layout.layoutViewport(wrapped, l1[0..n1], testCfg(), &ca);
    const nb = layout.layoutViewport(joined, l2[0..n2], testCfg(), &cb);
    try std.testing.expectEqual(na, nb);
    for (ca[0..na], 0..) |c, k| {
        try std.testing.expectEqual(c.kind, cb[k].kind);
        try std.testing.expectEqualStrings(c.text, cb[k].text);
        try std.testing.expectApproxEqAbs(c.rect.x, cb[k].rect.x, 0.01);
        try std.testing.expectApproxEqAbs(c.rect.y, cb[k].rect.y, 0.01);
    }
}

test "regression: headers, lists, tasks, and code render inside blockquotes" {
    const doc =
        \\> ## Quoted Head
        \\> 1. First quoted item
        \\> 1. Second quoted item
        \\> - Quoted bullet
        \\> - [x] Quoted task done
        \\>     quotedCode()
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);

    var store = layout.OrderedMarkerStore{};
    var cfg = testCfg();
    cfg.ordered_markers = &store;
    var cmds: [256]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);

    var saw_heading = false;
    var saw_bullet = false;
    var saw_code = false;
    var saw_num1 = false;
    var saw_num2 = false;
    var bars: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind == .fill_rect and c.rect.w == 3.0) bars += 1;
        if (c.kind != .text_run) continue;
        // No literal markers leak into quoted output.
        try std.testing.expect(c.text.len == 0 or c.text[0] != '#');
        if (c.style.heading and c.font_size > 17.0) {
            if (!saw_heading) try std.testing.expectEqualStrings("Quoted", c.text);
            saw_heading = true;
        }
        if (std.mem.eql(u8, c.text, "•")) saw_bullet = true;
        if (c.style.code and std.mem.eql(u8, c.text, "quotedCode()")) saw_code = true;
        if (!c.style.code and !c.style.heading and c.font_size < 17.0) {
            if (std.mem.eql(u8, c.text, "1.")) saw_num1 = true;
            if (std.mem.eql(u8, c.text, "2.")) saw_num2 = true;
        }
    }
    try std.testing.expect(saw_heading);
    try std.testing.expect(saw_bullet);
    try std.testing.expect(saw_code);
    try std.testing.expect(saw_num1 and saw_num2);
    try std.testing.expectEqual(@as(usize, 6), bars);

    // Checkbox box for the checked quoted task.
    var box = false;
    for (cmds[0..count]) |c| {
        if (c.kind == .fill_rect and c.rect.w == 16.0 and c.rect.h == 16.0) box = true;
    }
    try std.testing.expect(box);
}

test "regression: ordered list markers renumber per CommonMark" {
    const doc =
        \\1. Bird
        \\1. McHale
        \\1. Parish
    ;
    const doc2 =
        \\3. Bird
        \\1. McHale
        \\8. Parish
    ;
    var l1: [8]simd.Line = undefined;
    var l2: [8]simd.Line = undefined;
    const n1 = scanDoc(doc, &l1);
    const n2 = scanDoc(doc2, &l2);

    var store = layout.OrderedMarkerStore{};
    var cfg = testCfg();
    cfg.ordered_markers = &store;
    var cmds: [64]layout.DrawCommand = undefined;
    const c1 = layout.layoutViewport(doc, l1[0..n1], cfg, &cmds);
    var got1: [3][]const u8 = undefined;
    var k: usize = 0;
    for (cmds[0..c1]) |c| {
        if (c.kind == .text_run and c.font_size < 17.0 and c.rect.w == 18.0 and k < 3) {
            got1[k] = c.text;
            k += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), k);
    try std.testing.expectEqualStrings("1.", got1[0]);
    try std.testing.expectEqualStrings("2.", got1[1]);
    try std.testing.expectEqualStrings("3.", got1[2]);

    var store2 = layout.OrderedMarkerStore{};
    cfg.ordered_markers = &store2;
    var cmds2: [64]layout.DrawCommand = undefined;
    const c2 = layout.layoutViewport(doc2, l2[0..n2], cfg, &cmds2);
    var got2: [3][]const u8 = undefined;
    k = 0;
    for (cmds2[0..c2]) |c| {
        if (c.kind == .text_run and c.font_size < 17.0 and c.rect.w == 18.0 and k < 3) {
            got2[k] = c.text;
            k += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), k);
    try std.testing.expectEqualStrings("3.", got2[0]);
    try std.testing.expectEqualStrings("4.", got2[1]);
    try std.testing.expectEqualStrings("5.", got2[2]);

    // Without a store the source markers echo verbatim (fallback).
    var cmds3: [64]layout.DrawCommand = undefined;
    const c3 = layout.layoutViewport(doc, l1[0..n1], testCfg(), &cmds3);
    k = 0;
    for (cmds3[0..c3]) |c| {
        if (c.kind == .text_run and c.font_size < 17.0 and c.rect.w == 18.0 and k < 3) {
            try std.testing.expectEqualStrings("1. ", c.text);
            k += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), k);
}

test "regression: lazy list continuations match hanging indents" {
    const indented =
        \\*   Lorem ipsum dolor sit amet, consectetuer adipiscing elit.
        \\    Aliquam hendrerit mi posuere lectus. Vestibulum enim wisi,
        \\    viverra nec, fringilla in, laoreet vitae, risus.
    ;
    const lazy =
        \\*   Lorem ipsum dolor sit amet, consectetuer adipiscing elit.
        \\Aliquam hendrerit mi posuere lectus. Vestibulum enim wisi,
        \\viverra nec, fringilla in, laoreet vitae, risus.
    ;
    var l1: [8]simd.Line = undefined;
    var l2: [8]simd.Line = undefined;
    const n1 = scanDoc(indented, &l1);
    const n2 = scanDoc(lazy, &l2);
    var ca: [128]layout.DrawCommand = undefined;
    var cb: [128]layout.DrawCommand = undefined;
    const na = layout.layoutViewport(indented, l1[0..n1], testCfg(), &ca);
    const nb = layout.layoutViewport(lazy, l2[0..n2], testCfg(), &cb);
    try std.testing.expectEqual(na, nb);
    for (ca[0..na], 0..) |c, k| {
        try std.testing.expectEqual(c.kind, cb[k].kind);
        try std.testing.expectEqualStrings(c.text, cb[k].text);
        try std.testing.expectApproxEqAbs(c.rect.x, cb[k].rect.x, 0.01);
        try std.testing.expectApproxEqAbs(c.rect.y, cb[k].rect.y, 0.01);
    }
    // Continuation rows keep the item indent (no full-bleed text).
    for (cb[0..nb]) |c| {
        if (c.kind == .text_run and !std.mem.eql(u8, c.text, "•")) {
            try std.testing.expect(c.rect.x >= 100.0 + 18.0 - 0.01);
        }
    }
}

test "regression: list multi-paragraph items keep indent; bare lines end them" {
    const doc =
        \\1.  First paragraph one here.
        \\
        \\    Second paragraph two here.
        \\
        \\2.  Next item here.
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [128]layout.DrawCommand = undefined;
    var store = layout.OrderedMarkerStore{};
    var cfg = testCfg();
    cfg.ordered_markers = &store;
    const count = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);
    var second_x: f32 = -1;
    var saw_2 = false;
    for (cmds[0..count]) |c| {
        if (c.kind != .text_run) continue;
        if (std.mem.eql(u8, c.text, "Second")) second_x = c.rect.x;
        if (std.mem.eql(u8, c.text, "2.")) saw_2 = true;
    }
    try std.testing.expect(saw_2);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0 + 30.0), second_x, 0.5);

    // A col-0 paragraph after a blank ends the item instead.
    const doc2 =
        \\1.  First here.
        \\
        \\Second col zero here.
    ;
    var l2: [8]simd.Line = undefined;
    const n2 = scanDoc(doc2, &l2);
    var cmds2: [64]layout.DrawCommand = undefined;
    const c2 = layout.layoutViewport(doc2, l2[0..n2], testCfg(), &cmds2);
    var sx: f32 = -1;
    for (cmds2[0..c2]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "Second")) sx = c.rect.x;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), sx, 0.5);
}

test "regression: quotes and code indent inside list items" {
    const doc =
        \\*   A list item with a blockquote:
        \\
        \\    > This is a blockquote
        \\    > inside a list item.
        \\
        \\*   A list item with a code block:
        \\
        \\        <code goes here>
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [256]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);

    // Quote bar sits at the item column, not the left margin.
    var bar_x: f32 = -1;
    var quote_x: f32 = -1;
    for (cmds[0..count]) |c| {
        if (c.kind == .fill_rect and c.rect.w == 3.0) bar_x = c.rect.x;
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "This")) quote_x = c.rect.x;
    }
    // Bar hugs the text with a 12px gap (single source; see #24).
    try std.testing.expectApproxEqAbs(@as(f32, 100.0 + 30.0 + 16.0) - layout.quote_bar_gap - layout.quote_bar_w, bar_x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0 + 30.0 + 16.0), quote_x, 0.5);

    // Code card sits at the item column with mono rows.
    var bg_x: f32 = -1;
    var code_mono = false;
    for (cmds[0..count]) |c| {
        if (c.kind == .code_block_bg) bg_x = c.rect.x;
        if (c.kind == .text_run and c.style.code and std.mem.indexOf(u8, c.text, "<code") != null) code_mono = true;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 100.0 + 30.0), bg_x, 0.5);
    try std.testing.expect(code_mono);
}

test "regression: indented code blocks render as code cards" {
    const doc =
        \\This is a normal paragraph:
        \\
        \\    This is a code block.
        \\
        \\Here is an example of AppleScript:
        \\
        \\    tell application "Foo"
        \\        beep
        \\    end tell
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [256]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);

    var bgs: usize = 0;
    var copy_ok = false;
    var mono_rows: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind == .code_block_bg) {
            bgs += 1;
            if (std.mem.indexOf(u8, c.text, "This is a code block.") != null) copy_ok = true;
        }
        if (c.kind == .text_run and c.style.code) mono_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), bgs);
    try std.testing.expect(copy_ok);
    try std.testing.expectEqual(@as(usize, 4), mono_rows);

    // Blank line inside the code stays in the same card.
    const doc2 =
        \\    first line here
        \\
        \\    second line here
    ;
    var l2: [8]simd.Line = undefined;
    const n2 = scanDoc(doc2, &l2);
    var cmds2: [64]layout.DrawCommand = undefined;
    const c2 = layout.layoutViewport(doc2, l2[0..n2], testCfg(), &cmds2);
    var bgs2: usize = 0;
    for (cmds2[0..c2]) |c| {
        if (c.kind == .code_block_bg) {
            bgs2 += 1;
            try std.testing.expect(std.mem.indexOf(u8, c.text, "first") != null);
            try std.testing.expect(std.mem.indexOf(u8, c.text, "second") != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), bgs2);

    // Indented `===` is code, never a setext heading.
    const doc3 =
        \\Para here.
        \\
        \\    ===
    ;
    var l3: [8]simd.Line = undefined;
    const n3 = scanDoc(doc3, &l3);
    var cmds3: [64]layout.DrawCommand = undefined;
    const c3 = layout.layoutViewport(doc3, l3[0..n3], testCfg(), &cmds3);
    var code_eq = false;
    var head_eq = false;
    for (cmds3[0..c3]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "===")) {
            if (c.style.code) code_eq = true;
            if (c.style.heading) head_eq = true;
        }
    }
    try std.testing.expect(code_eq);
    try std.testing.expect(!head_eq);
}

test "regression: section-link anchors resolve to headings" {
    var sbuf: [128]u8 = undefined;
    const slug = struct {
        fn run(text: []const u8, buf: []u8) []const u8 {
            return buf[0..layout.slugifyHeading(text, buf)];
        }
    }.run;
    try std.testing.expectEqualStrings("overview", slug("Overview", &sbuf));
    try std.testing.expectEqualStrings("inline-html", slug("Inline HTML", &sbuf));
    try std.testing.expectEqualStrings("block-elements", slug("Block Elements", &sbuf));

    const cases = [_][2][]const u8{
        .{ "overview", "overview" },
        .{ "philosophy", "philosophy" },
        .{ "html", "inline-html" },
        .{ "autoescape", "automatic-escaping-for-special-characters" },
        .{ "block", "block-elements" },
        .{ "p", "paragraphs-and-line-breaks" },
        .{ "header", "headers" },
        .{ "blockquote", "blockquotes" },
        .{ "list", "lists" },
        .{ "precode", "code-blocks" },
        .{ "hr", "horizontal-rules" },
        .{ "span", "span-elements" },
        .{ "link", "links" },
        .{ "em", "emphasis" },
        .{ "code", "code" },
        .{ "img", "images" },
        .{ "misc", "miscellaneous" },
        .{ "backslash", "backslash-escapes" },
        .{ "autolink", "automatic-links" },
    };
    for (cases) |c| {
        try std.testing.expect(layout.anchorMatchesSlug(c[0], c[1]));
    }
    try std.testing.expect(!layout.anchorMatchesSlug("zzz", "overview"));

    const doc =
        \\# Top Title
        \\
        \\Some intro text here.
        \\
        \\### Blockquotes
        \\
        \\Quoted text below.
        \\
        \\## Lists
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    const y_bq = layout.anchorScrollY(doc, lines[0..n], testCfg(), "blockquote");
    const y_lists = layout.anchorScrollY(doc, lines[0..n], testCfg(), "list");
    const y_none = layout.anchorScrollY(doc, lines[0..n], testCfg(), "nope");
    const y_top = layout.anchorScrollY(doc, lines[0..n], testCfg(), "");
    try std.testing.expect(y_bq != null);
    try std.testing.expect(y_lists != null);
    try std.testing.expect(y_lists.? > y_bq.?);
    try std.testing.expect(y_none == null);
    try std.testing.expectEqual(@as(f32, 0.0), y_top.?);

    // Anchor y matches the rendered heading geometry (unit start + margin).
    var cmds: [128]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    var head_y: f32 = -1;
    for (cmds[0..count]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "Blockquotes")) head_y = c.rect.y;
    }
    try std.testing.expect(head_y >= 0);
    // h3 margin_top = 17 * headingScale(3) * 2.5 (single source; see #22)
    try std.testing.expectApproxEqAbs(head_y, y_bq.? + 17.0 * layout.headingScale(3) * 2.5, 1.0);
}

test "regression: trailing whitespace terminates layout" {
    // Trailing spaces/tabs after text, headings, and closing hashes must
    // be trimmed, never spin: the trailing-trim slice drops the last byte.
    const doc = "<!-- foo -->   \nPara with trailing spaces   \n### Heading with trailing   \n## Closed ##   \n";
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    var cmds: [128]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    try std.testing.expect(count > 0);
    // Trimmed heading text keeps its slug (anchor still resolves).
    const y = layout.anchorScrollY(doc, lines[0..n], testCfg(), "heading-with-trailing");
    try std.testing.expect(y != null);
}

test "regression: exact slug wins over earlier fuzzy anchor match" {
    // `#code` must target "Code", not the earlier prefix match
    // "Code Blocks"; `#precode` still resolves to "Code Blocks".
    const doc =
        \\### Code Blocks
        \\
        \\Some code block docs here.
        \\
        \\### Code
        \\
        \\Some code span docs here.
    ;
    var lines: [16]simd.Line = undefined;
    const n = scanDoc(doc, &lines);
    const y_blocks = layout.anchorScrollY(doc, lines[0..n], testCfg(), "precode");
    const y_code = layout.anchorScrollY(doc, lines[0..n], testCfg(), "code");
    try std.testing.expect(y_blocks != null);
    try std.testing.expect(y_code != null);
    try std.testing.expect(y_code.? > y_blocks.?);

    // Both ys match rendered heading geometry (multi-word headings emit
    // per-word runs, so collect the "Code" runs in document order).
    var cmds: [128]layout.DrawCommand = undefined;
    const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
    var hy: [2]f32 = .{ -1, -1 };
    var hn: usize = 0;
    for (cmds[0..count]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "Code") and hn < 2) {
            hy[hn] = c.rect.y;
            hn += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), hn);
    try std.testing.expectApproxEqAbs(hy[0], y_blocks.? + 17.0 * layout.headingScale(3) * 2.5, 1.0);
    try std.testing.expectApproxEqAbs(hy[1], y_code.? + 17.0 * layout.headingScale(3) * 2.5, 1.0);

    // Tiered resolution: `#blockquote` targets "Blockquotes", not the
    // earlier affix match "Block Elements"; `#link` targets "Links", not
    // the earlier subsequence match "Paragraphs and Line Breaks".
    const doc2 =
        \\## Block Elements
        \\
        \\### Paragraphs and Line Breaks
        \\
        \\### Blockquotes
        \\
        \\### Links
    ;
    var lines2: [16]simd.Line = undefined;
    const n2 = scanDoc(doc2, &lines2);
    const y_bq = layout.anchorScrollY(doc2, lines2[0..n2], testCfg(), "blockquote");
    const y_link = layout.anchorScrollY(doc2, lines2[0..n2], testCfg(), "link");
    const y_blk = layout.anchorScrollY(doc2, lines2[0..n2], testCfg(), "block");
    try std.testing.expect(y_bq != null and y_link != null and y_blk != null);
    try std.testing.expect(y_bq.? > y_blk.?);
    try std.testing.expect(y_link.? > y_bq.?);
}

test "regression: hanging indent parity for padded and lazy list items" {
    // Marker padding (`*   `, `1.  `) must not shift the first visual
    // line: every flowed line starts exactly at the item text column.
    const docs = [_][]const u8{
        "*   Lorem ipsum dolor sit amet, consectetuer adipiscing elit.\n    Aliquam hendrerit mi posuere lectus. Vestibulum enim wisi,\n    viverra nec, fringilla in, laoreet vitae, risus.\n",
        "*   Lorem ipsum dolor sit amet, consectetuer adipiscing elit.\nAliquam hendrerit mi posuere lectus. Vestibulum enim wisi,\nviverra nec, fringilla in, laoreet vitae, risus.\n",
        "1.  This is a list item with two paragraphs. Lorem ipsum dolor\n    sit amet, consectetuer adipiscing elit. Aliquam hendrerit\n    mi posuere lectus.\n",
    };
    for (docs) |doc| {
        var lines: [16]simd.Line = undefined;
        const n = scanDoc(doc, &lines);
        var cmds: [256]layout.DrawCommand = undefined;
        const count = layout.layoutViewport(doc, lines[0..n], testCfg(), &cmds);
        // Every visual line starts at the same x (marker runs skipped).
        var first_x: f32 = -1;
        var last_y: f32 = -1;
        for (cmds[0..count]) |c| {
            if (c.kind != .text_run) continue;
            // Skip marker adornments ("•", "1.", "1. " echo) first so
            // the marker's own line still contributes a reference x.
            var t = c.text;
            if (t.len > 0 and t[t.len - 1] == ' ') t = t[0 .. t.len - 1];
            if (std.mem.eql(u8, t, "•")) continue;
            var digits = t.len > 1 and
                (t[t.len - 1] == '.' or t[t.len - 1] == ')');
            var k: usize = 0;
            while (digits and k < t.len - 1) : (k += 1) {
                if (t[k] < '0' or t[k] > '9') digits = false;
            }
            if (digits) continue;
            if (c.rect.y == last_y) continue;
            last_y = c.rect.y;
            if (first_x < 0) {
                first_x = c.rect.x;
            } else {
                try std.testing.expectApproxEqAbs(first_x, c.rect.x, 0.5);
            }
        }
        try std.testing.expect(first_x >= 0);
    }
}

test "regression: checkpoints agree on continuation-heavy documents" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const chunk =
        \\# Chunk Title
        \\Lead paragraph first line here
        \\second line of the same paragraph here
        \\> Quote line one here
        \\lazy quote tail here
        \\* Bullet item one here
        \\lazy bullet tail here
        \\1. Ordered item one here
        \\1. Ordered item two here
        \\
    ;
    var rep: usize = 0;
    while (rep < 60) : (rep += 1) {
        buf.appendSlice(std.testing.allocator, chunk) catch unreachable;
    }
    const mem = buf.items;
    const lines = std.testing.allocator.alloc(simd.Line, 1200) catch unreachable;
    defer std.testing.allocator.free(lines);
    var fence: simd.FenceState = .{};
    const line_count = simd.scanLines(mem, lines, &fence);

    var checkpoints: [64]layout.Checkpoint = undefined;
    var cp_count: usize = 0;
    const cfg = layout.ViewportConfig{ .window_width = 900.0, .window_height = 700.0, .scroll_y = 0.0 };
    _ = layout.computeDocumentHeightEx(mem, lines[0..line_count], cfg, &checkpoints, &cp_count);
    try std.testing.expect(cp_count > 0);

    const scrolls = [_]f32{ 0.0, 900.0, 2500.0, 9000.0 };
    for (scrolls) |s_y| {
        const cfg_plain = layout.ViewportConfig{ .window_width = 900.0, .window_height = 700.0, .scroll_y = s_y };
        const cfg_cp = layout.ViewportConfig{ .window_width = 900.0, .window_height = 700.0, .scroll_y = s_y, .checkpoints = checkpoints[0..cp_count] };
        var ca: [512]layout.DrawCommand = undefined;
        var cb: [512]layout.DrawCommand = undefined;
        const na = layout.layoutViewport(mem, lines[0..line_count], cfg_plain, &ca);
        const nb = layout.layoutViewport(mem, lines[0..line_count], cfg_cp, &cb);
        try std.testing.expectEqual(na, nb);
        for (ca[0..na], 0..) |c, k| {
            try std.testing.expectEqual(c.kind, cb[k].kind);
            try std.testing.expectApproxEqAbs(c.rect.x, cb[k].rect.x, 0.01);
            try std.testing.expectApproxEqAbs(c.rect.y, cb[k].rect.y, 0.1);
            try std.testing.expectEqualStrings(c.text, cb[k].text);
        }
    }
}

test "regression: entities decode inline, bare amps stay literal" {
    const doc =
        \\AT&amp;T and fish & chips
    ;
    var lines: [4]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    try std.testing.expect(hasRun(cmds[0..m], "AT&T"));
    try std.testing.expect(hasRun(cmds[0..m], "&"));
}

test "spec compliance: autolinks validate URI and email forms, else literal" {
    const doc =
        \\See <https://ok.example> and <user@host.example> but <foo bar> and <> and <a:b> stay.
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    // Valid URI and email autolinks resolve; everything else is plain text.
    try std.testing.expect(hasLink(cmds[0..m], "https://ok.example"));
    try std.testing.expect(hasLink(cmds[0..m], "user@host.example"));
    var link_runs: usize = 0;
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run and c.style.link) link_runs += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), link_runs);
    try std.testing.expect(hasRun(cmds[0..m], "<foo"));
    try std.testing.expect(hasRun(cmds[0..m], "<>"));
    try std.testing.expect(hasRun(cmds[0..m], "<a:b>"));
}

test "spec compliance: bare URLs linkify with trailing punctuation stripped" {
    // GFM bare-URL linkification (issue #332): the acceptance gate is
    // trailing-punctuation stripping — the period stays literal text.
    const doc = "See https://example.com/foo. next";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    try std.testing.expect(hasLink(cmds[0..m], "https://example.com/foo"));
    try std.testing.expect(hasRun(cmds[0..m], "."));
    var link_runs: usize = 0;
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run and c.style.link) link_runs += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), link_runs);
}

test "spec compliance: linkify yields to code spans and formed links" {
    // Code spans and formed-link destinations never linkify inside.
    const doc = "`https://example.com` and [t](https://example.com) end";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    var link_runs: usize = 0;
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run and c.style.link) link_runs += 1;
    }
    // One link (the formed one, text "t"); the code span stays a plain
    // code run (hasLink matches run text, like its neighbours above).
    try std.testing.expectEqual(@as(usize, 1), link_runs);
    try std.testing.expect(hasLink(cmds[0..m], "t"));
}

test "spec compliance: backslash escapes win over emphasis and autolinks" {
    const doc = "A \\*b\\* plus \\<https://x.example> stays.";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    // Escaped stars and angles render literally; nothing links or slants.
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run) {
            try std.testing.expect(!c.style.link);
            try std.testing.expect(!c.style.italic);
        }
    }
    try std.testing.expect(hasRun(cmds[0..m], "*"));
    // The escaped angle survives as its own run, detached from the URL text.
    try std.testing.expect(hasRun(cmds[0..m], "<"));
    try std.testing.expect(hasRun(cmds[0..m], "https://x.example>"));
}

test "spec compliance: entities decode exactly once" {
    // `&amp;amp;` decodes its outer reference only; the inner survivor is
    // never rescanned. Unknown names stay literal text.
    const doc = "A &amp;amp; B &bogus; C";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    try std.testing.expect(hasRun(cmds[0..m], "&amp;"));
    try std.testing.expect(hasRun(cmds[0..m], "&bogus;"));
}

test "regression: reference links resolve and defs are hidden" {
    const doc =
        \\Foo [bar][1].
        \\
        \\[1]: /url/  "Title"
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    try std.testing.expect(hasLink(cmds[0..m], "bar"));
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run) try std.testing.expect(std.mem.indexOf(u8, c.text, "[1]") == null);
    }
}

test "regression: cross-line reference joints follow CommonMark" {
    // `[bar]` has no definition so it stays literal text; the next line's
    // `[1]` resolves as its own shortcut link (CommonMark has no
    // space/newline-separated `[text] [label]` form).
    const doc =
        \\Foo [bar]
        \\[1].
        \\
        \\[1]: /url/
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    try std.testing.expect(!hasLink(cmds[0..m], "bar"));
    try std.testing.expect(hasLink(cmds[0..m], "1"));
}

test "regression: indented ref-like lines stay code, not defs" {
    const doc =
        \\    [four]: /url
    ;
    var lines: [4]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    var saw_code = false;
    for (cmds[0..m]) |c| {
        if (c.kind == .code_block_bg) saw_code = true;
    }
    try std.testing.expect(saw_code);
    try std.testing.expect(hasRun(cmds[0..m], "[four]: /url"));
}

test "regression: html comments are hidden" {
    const doc =
        \\before
        \\<!-- hidden -->
        \\<!--
        \\also hidden
        \\-->
        \\after
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    try std.testing.expect(hasRun(cmds[0..m], "before"));
    try std.testing.expect(hasRun(cmds[0..m], "after"));
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run) try std.testing.expect(std.mem.indexOf(u8, c.text, "<!--") == null);
    }
}

test "regression: hard wrap never starts a list" {
    const doc =
        \\Version
        \\8. stays text
        \\
        \\* criminey
        \\2. stays text
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    // Hard-wrapped continuation lines stay text even when they look like
    // ordered markers; `* criminey` after a blank line is a genuine list
    // (Markdown 1.0), so exactly one bullet exists and `2.` stays text.
    try std.testing.expect(hasRun(cmds[0..m], "8."));
    try std.testing.expect(hasRun(cmds[0..m], "criminey"));
    // `2.` stays literal text: echoed with its trailing space when no
    // marker store is wired, corrected to `2.` in production.
    var saw_2 = false;
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run and std.mem.startsWith(u8, c.text, "2.")) saw_2 = true;
    }
    try std.testing.expect(saw_2);
    var bullets: usize = 0;
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, "•")) bullets += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), bullets);
}

test "regression: spaced hr and tab bullets with ordered tabs" {
    const doc = "- - -\n\n*\ttabbed\n\n1.\ttabbed\n";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [48]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    try std.testing.expectEqual(simd.BlockType.hr, lines[0].block_type);
    try std.testing.expect(!hasRun(cmds[0..m], "-"));
    try std.testing.expect(hasRun(cmds[0..m], "•"));
    try std.testing.expect(hasRun(cmds[0..m], "tabbed"));
}

test "regression: quoted titles fall back to referral def" {
    // First-close titles (CommonMark): the inline tail is malformed, so the
    // `[bar]` resolves as a shortcut reference instead and the tail stays
    // literal text.
    const doc =
        \\Foo [bar](/url/ "Title with "quotes" inside").
        \\
        \\[bar]: /url/
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    try std.testing.expect(hasLink(cmds[0..m], "bar"));
}

test "regression: autolinks stay literal in code spans and indented code" {
    // Backtick span must be code, never a link (mdtest_auto_links).
    const line = "Auto-links should not occur here: `<http://example.com/>`";
    var spans: [16]parser.InlineSpan = undefined;
    const count = parser.parseInlines(line, &spans);
    var found_code = false;
    for (spans[0..count]) |s| {
        if (std.mem.eql(u8, s.text, "<http://example.com/>")) {
            try std.testing.expect(s.style.code);
            try std.testing.expect(!s.style.link);
            found_code = true;
        }
    }
    try std.testing.expect(found_code);

    // Tab-indented autolink line is an indented code block, not a link.
    const doc = "Para.\n\n\tor here: <http://example.com/>\n";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    try std.testing.expectEqual(@as(usize, 3), n);
    // `indent` counts whitespace characters (a tab is 1), so assert the
    // renderer treatment instead: the tab-indented line becomes a code card.
    try std.testing.expectEqual(@as(u7, 1), lines[2].indent);
    var cmds: [64]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    var saw_bg = false;
    for (cmds[0..m]) |c| {
        if (c.kind == .code_block_bg) saw_bg = true;
        if (c.kind == .text_run and c.style.link) {
            try std.testing.expect(std.mem.indexOf(u8, c.text, "example.com") == null);
        }
    }
    try std.testing.expect(saw_bg);
}

test "regression: empty urls, tab titles, and bracketed reference text" {
    // `[Empty]()` links with an empty target; tab between URL and title
    // still resolves (mdtest_links_inline_style).
    const empty_line = "[Empty]().";
    var spans: [8]parser.InlineSpan = undefined;
    const en = parser.parseInlines(empty_line, &spans);
    var found_empty = false;
    for (spans[0..en]) |s| {
        if (s.style.link and std.mem.eql(u8, s.text, "Empty")) {
            found_empty = true;
            try std.testing.expectEqualStrings("", s.link_target.?);
        }
    }
    try std.testing.expect(found_empty);

    const tab_title = "[URL and title](/url/\t\"title preceded by a tab\").";
    var tspans: [8]parser.InlineSpan = undefined;
    const tn = parser.parseInlines(tab_title, &tspans);
    var found_tabbed = false;
    for (tspans[0..tn]) |s| {
        if (s.style.link and std.mem.eql(u8, s.text, "URL and title")) found_tabbed = true;
    }
    try std.testing.expect(found_tabbed);

    // A space before the label is not a full reference (CommonMark): the
    // brackets stay literal and only the trailing `[b]` links.
    const bline = "With [embedded [brackets]] [b].";
    const defs = [_]simd.RefDef{.{ .label = "b", .url = "/url/", .line_idx = 0 }};
    var bspans: [16]parser.InlineSpan = undefined;
    const bn = parser.parseInlinesWithDefs(bline, &bspans, defs[0..]);
    var found_brackets = false;
    for (bspans[0..bn]) |s| {
        if (s.style.link and std.mem.eql(u8, s.text, "b")) found_brackets = true;
    }
    try std.testing.expect(found_brackets);
}

test "regression: amps in urls stay single and bare amps stay literal" {
    const line = "Here's an inline [link](/script?foo=1&bar=2).";
    var spans: [16]parser.InlineSpan = undefined;
    const n = parser.parseInlines(line, &spans);
    var found = false;
    for (spans[0..n]) |s| {
        if (s.style.link and std.mem.eql(u8, s.text, "link")) {
            found = true;
            try std.testing.expectEqualStrings("/script?foo=1&bar=2", s.link_target.?);
        }
    }
    try std.testing.expect(found);
}

test "regression: multi-line quoted indented code renders mono with bars" {
    // mdtest_blockquotes_with_code_blocks: `> ` blank separators plus
    // 4-space indented bodies inside quotes are code, keeping quote bars.
    const doc =
        \\> Example:
        \\>
        \\>     sub status {
        \\>         print "working";
        \\>     }
    ;
    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, &lines, n, &cmds, &st);
    var bars: usize = 0;
    var mono: usize = 0;
    for (cmds[0..m]) |c| {
        if (c.kind == .fill_rect and c.rect.w == 3.0) bars += 1;
        if (c.kind == .text_run and c.style.code) mono += 1;
    }
    try std.testing.expect(bars >= 1);
    try std.testing.expect(mono >= 1);
    try std.testing.expect(hasRun(cmds[0..m], "Example:"));
}

fn runX(cmds: []layout.DrawCommand, text: []const u8) ?f32 {
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, text)) return c.rect.x;
    }
    return null;
}

fn countKind(cmds: []layout.DrawCommand, kind: @TypeOf(@as(layout.DrawCommand, undefined).kind)) usize {
    var k: usize = 0;
    for (cmds) |c| {
        if (c.kind == kind) k += 1;
    }
    return k;
}

test "spec compliance: GFM tables align columns per delimiter" {
    // Same content under left, center, and right delimiters: the body
    // cell must step right as alignment tightens to the column edge.
    const rows = [_][]const u8{ "| --- |\n", "| :--: |\n", "| ---: |\n" };
    var xs: [3]f32 = undefined;
    for (rows, 0..) |delim, k| {
        var doc_buf: [64]u8 = undefined;
        const doc = try std.fmt.bufPrint(&doc_buf, "| H |\n{s}| ab |\n", .{delim});
        var lines: [8]simd.Line = undefined;
        var fence: simd.FenceState = .{};
        const n = simd.scanLines(doc, &lines, &fence);
        try std.testing.expectEqual(simd.BlockType.table_row, lines[0].block_type);
        var cmds: [128]layout.DrawCommand = undefined;
        var st = FullStore{};
        const m = renderFull(doc, lines[0..n], n, &cmds, &st);
        xs[k] = runX(cmds[0..m], "ab") orelse return error.MissingCell;
        // Header keeps its bold accent run; the delimiter draws a rule.
        try std.testing.expect(hasRun(cmds[0..m], "H"));
        try std.testing.expect(countKind(cmds[0..m], .line) >= 1);
    }
    try std.testing.expect(xs[0] < xs[1]);
    try std.testing.expect(xs[1] < xs[2]);
}

test "spec compliance: GFM table rows pad and truncate to header count" {
    const doc =
        \\| A | B |
        \\| --- | --- |
        \\| only |
        \\| x | y | ZZZ |
    ;
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    try std.testing.expectEqual(@as(usize, 4), n);
    for (lines[0..n]) |ln| try std.testing.expectEqual(simd.BlockType.table_row, ln.block_type);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    // Short row renders its one cell; the over-wide row drops its third.
    try std.testing.expect(hasRun(cmds[0..m], "only"));
    try std.testing.expect(hasRun(cmds[0..m], "x"));
    try std.testing.expect(hasRun(cmds[0..m], "y"));
    try std.testing.expect(!hasRun(cmds[0..m], "ZZZ"));
}

test "spec compliance: GFM tables honor escaped pipes, reject bad delimiters" {
    // `\|` stays inside its cell and renders as a literal pipe run.
    const esc_doc =
        \\| A |
        \\| --- |
        \\| p \| q |
    ;
    var elines: [8]simd.Line = undefined;
    var efence: simd.FenceState = .{};
    const en = simd.scanLines(esc_doc, &elines, &efence);
    try std.testing.expectEqual(simd.BlockType.table_row, elines[2].block_type);
    var eCmds: [128]layout.DrawCommand = undefined;
    var est = FullStore{};
    const em = renderFull(esc_doc, elines[0..en], en, &eCmds, &est);
    try std.testing.expect(hasRun(eCmds[0..em], "|"));

    // An invalid delimiter row is not a table: plain paragraph text, and
    // no table rule lines are emitted.
    const bad_doc =
        \\| A |
        \\| oops |
    ;
    var blines: [8]simd.Line = undefined;
    var bfence: simd.FenceState = .{};
    const bn = simd.scanLines(bad_doc, &blines, &bfence);
    try std.testing.expectEqual(simd.BlockType.paragraph, blines[0].block_type);
    try std.testing.expectEqual(simd.BlockType.paragraph, blines[1].block_type);
    var bCmds: [128]layout.DrawCommand = undefined;
    var bst = FullStore{};
    const bm = renderFull(bad_doc, blines[0..bn], bn, &bCmds, &bst);
    // Word flow emits each pipe as its own run; no table rule lines appear.
    try std.testing.expect(hasRun(bCmds[0..bm], "|"));
    try std.testing.expect(hasRun(bCmds[0..bm], "A"));
    try std.testing.expect(hasRun(bCmds[0..bm], "oops"));
    try std.testing.expectEqual(@as(usize, 0), countKind(bCmds[0..bm], .line));
}

test "spec compliance: reference images resolve in full, collapsed, shortcut forms" {
    const doc =
        \\See ![Logo][l] and ![Icon][] and ![Mark] here.
        \\
        \\[l]: /logo.png
        \\[icon]: /icon.png "Icon"
        \\[mark]: /mark.png
    ;
    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    // Alt text renders as linked runs; definition lines stay hidden.
    try std.testing.expect(hasLink(cmds[0..m], "Logo"));
    try std.testing.expect(hasLink(cmds[0..m], "Icon"));
    try std.testing.expect(hasLink(cmds[0..m], "Mark"));
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run) {
            try std.testing.expect(std.mem.indexOf(u8, c.text, "[l]:") == null);
            try std.testing.expect(std.mem.indexOf(u8, c.text, "[icon]:") == null);
        }
    }
    // Parser level: image flag set with zero-copy targets from the table.
    var defs: [8]simd.RefDef = undefined;
    const dn = simd.scanRefDefs(doc, lines[0..n], &defs);
    var spans: [8]parser.InlineSpan = undefined;
    const sn = parser.parseInlinesWithDefs("![Logo][l]", &spans, defs[0..dn]);
    var found_img = false;
    for (spans[0..sn]) |s| {
        if (s.style.image and std.mem.eql(u8, s.text, "Logo")) {
            found_img = true;
            try std.testing.expectEqualStrings("/logo.png", s.link_target.?);
        }
    }
    try std.testing.expect(found_img);
}

test "spec compliance: reference labels match case-insensitively, titles validate" {
    // `[A]` resolves against a lowercase definition; titles in all three
    // quote forms validate on inline links and definitions alike.
    const doc =
        \\Read [Manual][A] now.
        \\
        \\[a]: /manual
    ;
    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    try std.testing.expect(hasLink(cmds[0..m], "Manual"));

    var spans: [8]parser.InlineSpan = undefined;
    const sq = parser.parseInlines("[t](/u 'sq')", &spans);
    var found_sq = false;
    for (spans[0..sq]) |s| {
        if (s.style.link and std.mem.eql(u8, s.text, "t")) {
            found_sq = true;
            try std.testing.expectEqualStrings("/u", s.link_target.?);
        }
    }
    try std.testing.expect(found_sq);
    const pq = parser.parseInlines("[t](/u (pq))", &spans);
    var found_pq = false;
    for (spans[0..pq]) |s| {
        if (s.style.link and std.mem.eql(u8, s.text, "t")) found_pq = true;
    }
    try std.testing.expect(found_pq);
    try std.testing.expect(simd.parseRefDefLine("[a]: /u (pt)") != null);
}

test "spec compliance: undefined reference labels stay literal" {
    const doc =
        \\See [missing] and ![gone][x] here.
        \\
        \\[other]: /url
    ;
    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    // No link runs at all; the bracket syntax renders as plain text.
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run) try std.testing.expect(!c.style.link);
    }
    try std.testing.expect(hasRun(cmds[0..m], "[missing]"));
}

test "spec compliance: reference links resolve inside table cells" {
    const doc =
        \\| Name | Link |
        \\| --- | --- |
        \\| Manual | [read][m] |
        \\
        \\[m]: /manual
    ;
    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    try std.testing.expectEqual(simd.BlockType.table_row, lines[0].block_type);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    try std.testing.expect(hasLink(cmds[0..m], "read"));
}

fn hasEmRun(cmds: []layout.DrawCommand, text: []const u8, bold: bool, italic: bool) bool {
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.eql(u8, c.text, text) and
            c.style.bold == bold and c.style.italic == italic) return true;
    }
    return false;
}

test "spec compliance: intra-word underscore stays literal, star emphasizes" {
    // `_` cannot open/close inside a word (CommonMark rule 12); `*` can
    // (rules 8-9). The `_` line must survive as one unstyled span.
    var spans: [8]parser.InlineSpan = undefined;
    const n = parser.parseInlines("foo_bar_baz", &spans);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(!spans[0].style.italic);
    try std.testing.expect(!spans[0].style.bold);

    const doc = "foo_bar_baz and foo*bar*baz";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const ln = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..ln], ln, &cmds, &st);
    try std.testing.expect(hasEmRun(cmds[0..m], "foo_bar_baz", false, false));
    try std.testing.expect(hasEmRun(cmds[0..m], "bar", false, true));
}

test "spec compliance: triple emphasis nests bold inside italic" {
    const doc = "Text with ***triple*** plus ___under___ here.";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    try std.testing.expect(hasEmRun(cmds[0..m], "triple", true, true));
    try std.testing.expect(hasEmRun(cmds[0..m], "under", true, true));
}

test "spec compliance: unmatched emphasis delimiters stay literal" {
    const doc = "A *a plus **b plus _c stays.";
    var lines: [8]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var cmds: [128]layout.DrawCommand = undefined;
    var st = FullStore{};
    const m = renderFull(doc, lines[0..n], n, &cmds, &st);
    // No bold/italic runs anywhere; every delimiter renders as text.
    for (cmds[0..m]) |c| {
        if (c.kind == .text_run) {
            try std.testing.expect(!c.style.bold);
            try std.testing.expect(!c.style.italic);
        }
    }
    try std.testing.expect(hasRun(cmds[0..m], "*a"));
    try std.testing.expect(hasRun(cmds[0..m], "**b"));
    try std.testing.expect(hasRun(cmds[0..m], "_c"));
}

fn hasTextContaining(cmds: []const layout.DrawCommand, needle: []const u8) bool {
    for (cmds) |c| {
        if (c.kind == .text_run and std.mem.indexOf(u8, c.text, needle) != null) return true;
    }
    return false;
}

fn countTextRuns(cmds: []const layout.DrawCommand) usize {
    var count: usize = 0;
    for (cmds) |c| {
        if (c.kind == .text_run and c.text.len > 0) count += 1;
    }
    return count;
}

test "regression: downward and upward scroll sweeps never drop visible text" {
    const doc =
        \\# HeadingAlpha Overview
        \\
        \\ParagraphOneSentinel introduces **bold** prose with inline math $E = mc^2$ and UTF-8 Überschrift.
        \\
        \\- BulletAlpha item with *emphasis*
        \\- BulletBeta item with Привет мир
        \\1. OrderedGamma first entry
        \\2. OrderedDelta second entry
        \\
        \\## HeadingBeta Data Table
        \\
        \\ParagraphTwoSentinel precedes a GFM table with inline math $\alpha + \beta = \gamma$ and CJK こんにちは世界.
        \\
        \\| ColumnHeader | MetricValue |
        \\| --- | --- |
        \\| TableCellSentinel | 42 |
        \\| SecondRowCell | 99 |
        \\
        \\### HeadingGamma Code Example
        \\
        \\ParagraphThreeSentinel introduces a fenced code block below.
        \\
        \\```zig
        \\const code_sentinel: usize = 12345;
        \\pub fn computeValue(x: usize) usize { return x + code_sentinel; }
        \\```
        \\
        \\## HeadingDelta Closing Section
        \\
        \\ParagraphFourSentinel wraps up the multi-paragraph document with café résumé and $x^2 + y^2 = z^2$.
        \\
        \\ParagraphFiveSentinel ensures enough vertical height for multiple scroll steps down and back up.
        \\
    ;

    var lines: [64]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    try std.testing.expect(n > 20);

    var st = FullStore{};
    st.def_count = simd.scanRefDefs(doc, lines[0..n], &st.defs);

    const vp_h: f32 = 300.0;
    var checkpoints: [32]layout.Checkpoint = undefined;
    var cp_count: usize = 0;
    const base_cfg = layout.ViewportConfig{
        .window_width = 900.0,
        .window_height = vp_h,
        .scroll_y = 0.0,
        .content_max_width = 600.0,
        .ref_defs = st.defs[0..st.def_count],
        .entities = &st.entities,
        .join_buf = &st.join,
    };
    const doc_h = layout.computeDocumentHeightEx(doc, lines[0..n], base_cfg, &checkpoints, &cp_count);
    try std.testing.expect(doc_h > vp_h * 2.0);

    const sentinels = [_][]const u8{
        "HeadingAlpha",
        "ParagraphOneSentinel",
        "Überschrift",
        "BulletAlpha",
        "Привет",
        "OrderedGamma",
        "HeadingBeta",
        "ParagraphTwoSentinel",
        "こんにちは世界",
        "TableCellSentinel",
        "HeadingGamma",
        "ParagraphThreeSentinel",
        "code_sentinel",
        "HeadingDelta",
        "ParagraphFourSentinel",
        "ParagraphFiveSentinel",
    };
    var seen_down = [_]bool{false} ** sentinels.len;
    var seen_up = [_]bool{false} ** sentinels.len;

    const max_scroll = @max(0.0, doc_h - vp_h);
    const num_steps: usize = 12;
    var down_text_counts: [num_steps + 1]usize = undefined;

    // Downward scroll sweep: 0 -> max_scroll
    var step: usize = 0;
    while (step <= num_steps) : (step += 1) {
        const sy = max_scroll * (@as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(num_steps)));
        st.entities.reset();
        var cfg = base_cfg;
        cfg.scroll_y = sy;
        cfg.checkpoints = checkpoints[0..cp_count];
        var cmds: [512]layout.DrawCommand = undefined;
        const m = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);
        const text_runs = countTextRuns(cmds[0..m]);
        try std.testing.expect(text_runs > 0);
        down_text_counts[step] = text_runs;

        for (sentinels, 0..) |needle, idx| {
            if (hasTextContaining(cmds[0..m], needle)) seen_down[idx] = true;
        }
    }

    // Upward scroll sweep: max_scroll -> 0
    step = num_steps + 1;
    while (step > 0) {
        step -= 1;
        const sy = max_scroll * (@as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(num_steps)));
        st.entities.reset();
        var cfg = base_cfg;
        cfg.scroll_y = sy;
        cfg.checkpoints = checkpoints[0..cp_count];
        var cmds: [512]layout.DrawCommand = undefined;
        const m = layout.layoutViewport(doc, lines[0..n], cfg, &cmds);
        const text_runs = countTextRuns(cmds[0..m]);
        try std.testing.expect(text_runs > 0);
        // Identical scroll position must emit the exact same number of text runs
        // regardless of whether we arrived scrolling downward or upward.
        try std.testing.expectEqual(down_text_counts[step], text_runs);

        for (sentinels, 0..) |needle, idx| {
            if (hasTextContaining(cmds[0..m], needle)) seen_up[idx] = true;
        }
    }

    for (sentinels, 0..) |_, idx| {
        try std.testing.expect(seen_down[idx]);
        try std.testing.expect(seen_up[idx]);
    }
}

test "regression: horizontal scroll shifts code block and table text by -scroll_x without dropping text" {
    const scroll_steps = [_]f32{ 0.0, 120.0, 300.0, 0.0 };

    // 1. Wide fenced code block
    {
        const code_doc =
            \\```
            \\alpha_0000000000_beta_1111111111_gamma_2222222222_delta_3333333333_epsilon_4444444444_zeta_5555555555_eta_6666666666_theta_7777777777_iota_8888888888_kappa_9999999999
            \\second_wide_line_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
            \\```
            \\
        ;
        var lines: [8]simd.Line = undefined;
        const n = scanDoc(code_doc, &lines);

        const base_cfg = layout.ViewportConfig{
            .window_width = 800.0,
            .window_height = 600.0,
            .scroll_y = 0.0,
            .content_max_width = 600.0,
        };
        var base_cmds: [256]layout.DrawCommand = undefined;
        const base_m = layout.layoutViewport(code_doc, lines[0..n], base_cfg, &base_cmds);

        var block_id: ?usize = null;
        var max_scroll_x: f32 = 0.0;
        var base_x: [32]f32 = undefined;
        var base_text: [32][]const u8 = undefined;
        var base_runs: usize = 0;
        var in_clip = false;
        for (base_cmds[0..base_m]) |c| {
            if (c.kind == .register_scrollable_block) {
                block_id = @intCast(c.scrollable_id);
                max_scroll_x = c.max_scroll_x;
            } else if (c.kind == .begin_clip) {
                in_clip = true;
            } else if (c.kind == .end_clip) {
                in_clip = false;
            } else if (in_clip and c.kind == .text_run and c.text.len > 0) {
                try std.testing.expect(base_runs < base_x.len);
                base_x[base_runs] = c.rect.x;
                base_text[base_runs] = c.text;
                base_runs += 1;
            }
        }
        try std.testing.expect(block_id != null);
        try std.testing.expect(max_scroll_x >= 300.0);
        try std.testing.expect(base_runs >= 2);

        const bid = block_id.?;
        for (scroll_steps) |sx| {
            var cfg = base_cfg;
            cfg.block_scroll_x[bid] = sx;
            var cmds: [256]layout.DrawCommand = undefined;
            const m = layout.layoutViewport(code_doc, lines[0..n], cfg, &cmds);

            var run_idx: usize = 0;
            in_clip = false;
            for (cmds[0..m]) |c| {
                if (c.kind == .begin_clip) {
                    in_clip = true;
                } else if (c.kind == .end_clip) {
                    in_clip = false;
                } else if (in_clip and c.kind == .text_run and c.text.len > 0) {
                    try std.testing.expect(run_idx < base_runs);
                    try std.testing.expectEqualStrings(base_text[run_idx], c.text);
                    try std.testing.expectApproxEqAbs(base_x[run_idx] - sx, c.rect.x, 0.05);
                    run_idx += 1;
                }
            }
            try std.testing.expectEqual(base_runs, run_idx);
        }
    }

    // 2. Wide GFM table
    {
        const table_doc =
            \\| WideColumnOneHeader | WideColumnTwoHeader | WideColumnThreeHeader | WideColumnFourHeader | WideColumnFiveHeader | WideColumnSixHeader |
            \\| --- | --- | --- | --- | --- | --- |
            \\| CellAlphaValue0001 | CellBetaValue00002 | CellGammaValue0003 | CellDeltaValue0004 | CellEpsilonValue05 | CellZetaValue00006 |
            \\| RowTwoAlpha0000001 | RowTwoBeta00000002 | RowTwoGamma0000003 | RowTwoDelta0000004 | RowTwoEpsilon00005 | RowTwoZeta00000006 |
            \\
        ;
        var lines: [8]simd.Line = undefined;
        const n = scanDoc(table_doc, &lines);

        const base_cfg = layout.ViewportConfig{
            .window_width = 800.0,
            .window_height = 600.0,
            .scroll_y = 0.0,
            .content_max_width = 600.0,
        };
        var base_cmds: [256]layout.DrawCommand = undefined;
        const base_m = layout.layoutViewport(table_doc, lines[0..n], base_cfg, &base_cmds);

        var block_id: ?usize = null;
        var max_scroll_x: f32 = 0.0;
        var base_x: [64]f32 = undefined;
        var base_text: [64][]const u8 = undefined;
        var base_runs: usize = 0;
        var in_clip = false;
        for (base_cmds[0..base_m]) |c| {
            if (c.kind == .register_scrollable_block) {
                block_id = @intCast(c.scrollable_id);
                max_scroll_x = c.max_scroll_x;
            } else if (c.kind == .begin_clip) {
                in_clip = true;
            } else if (c.kind == .end_clip) {
                in_clip = false;
            } else if (in_clip and c.kind == .text_run and c.text.len > 0) {
                try std.testing.expect(base_runs < base_x.len);
                base_x[base_runs] = c.rect.x;
                base_text[base_runs] = c.text;
                base_runs += 1;
            }
        }
        try std.testing.expect(block_id != null);
        try std.testing.expect(max_scroll_x >= 300.0);
        try std.testing.expect(base_runs >= 18);

        const bid = block_id.?;
        for (scroll_steps) |sx| {
            var cfg = base_cfg;
            cfg.block_scroll_x[bid] = sx;
            var cmds: [256]layout.DrawCommand = undefined;
            const m = layout.layoutViewport(table_doc, lines[0..n], cfg, &cmds);

            var run_idx: usize = 0;
            in_clip = false;
            for (cmds[0..m]) |c| {
                if (c.kind == .begin_clip) {
                    in_clip = true;
                } else if (c.kind == .end_clip) {
                    in_clip = false;
                } else if (in_clip and c.kind == .text_run and c.text.len > 0) {
                    try std.testing.expect(run_idx < base_runs);
                    try std.testing.expectEqualStrings(base_text[run_idx], c.text);
                    try std.testing.expectApproxEqAbs(base_x[run_idx] - sx, c.rect.x, 0.05);
                    run_idx += 1;
                }
            }
            try std.testing.expectEqual(base_runs, run_idx);
        }
    }
}
