//! The review pane: unified diffs rendered with a line-number gutter,
//! file headers and hunk bands, plus file previews. "Ask agent" sends a
//! question about what is shown to the running agent.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const adw = @import("adw");

const ui = @import("ui.zig");
const Agentic = @import("main.zig").Agentic;

const alloc = ui.alloc;

/// Files larger than this are truncated in the preview.
const max_preview_bytes = 2 * 1024 * 1024;

pub const Review = struct {
    ag: *Agentic,
    root: *gtk.Box,
    chip: *gtk.Label,
    title: *gtk.Label,
    path: *gtk.Label,
    adds: *gtk.Label,
    dels: *gtk.Label,
    content: *gtk.Stack,
    text_view: *gtk.TextView,
    buffer: *gtk.TextBuffer,
    picture: *gtk.Picture,
    editor_btn: *gtk.Button,
    ask_btn: *gtk.MenuButton,
    ask_entry: *gtk.Entry,
    /// Path of the file currently previewed, if any (absolute).
    file_path: ?[:0]u8 = null,
    /// What is shown, unformatted (for copy and for agent context).
    raw: ?[]u8 = null,
    /// Display name of what is shown ("src/main.zig", "All changes", ...).
    subject: ?[:0]u8 = null,

    pub fn create(ag: *Agentic) *Review {
        const self = alloc.create(Review) catch @panic("oom");

        const root = ui.vbox(0);
        const bar = ui.hbox(8);
        ui.w(bar).addCssClass("agentic-pane-toolbar");
        const chip = ui.chip(null, "Review");
        bar.append(ui.w(chip.box));
        const titles = ui.hbox(6);
        ui.w(titles).setHexpand(1);
        const title = ui.label("Nothing selected");
        ui.w(title).addCssClass("agentic-pane-title");
        titles.append(ui.w(title));
        const path = ui.mono("");
        ui.w(path).addCssClass("agentic-faint");
        path.setEllipsize(.start);
        ui.w(path).setHexpand(1);
        titles.append(ui.w(path));
        bar.append(ui.w(titles));
        const adds = ui.mono("");
        ui.w(adds).addCssClass("agentic-add-text");
        const dels = ui.mono("");
        ui.w(dels).addCssClass("agentic-del-text");
        bar.append(ui.w(adds));
        bar.append(ui.w(dels));

        // Ask agent: a small composer in a popover.
        const ask_btn = gtk.MenuButton.new();
        {
            const c = adw.ButtonContent.new();
            c.setIconName("agentic-sparkle-fill-symbolic");
            c.setLabel("Ask agent");
            ask_btn.setChild(ui.w(c));
        }
        ui.w(ask_btn).addCssClass("agentic-secondary");
        ui.w(ask_btn).addCssClass("agentic-compact");
        ui.w(ask_btn).setTooltipText("Ask the running agent about this");
        const pop = gtk.Popover.new();
        const pbox = ui.vbox(6);
        ui.margins(pbox, 8);
        ui.w(pbox).setSizeRequest(320, -1);
        const ask_entry = gtk.Entry.new();
        ask_entry.setPlaceholderText("e.g. “why is this change needed?”");
        ui.w(ask_entry).addCssClass("agentic-input");
        pbox.append(ui.w(ask_entry));
        pbox.append(ui.w(ui.hint("Pasted into the selected or most recent agent tab, with the file as context. Starts an agent if none is running.")));
        pop.setChild(ui.w(pbox));
        ask_btn.setPopover(pop);
        bar.append(ui.w(ask_btn));

        const editor_btn = ui.iconButton("agentic-pencil-symbolic", "Open in $EDITOR (new split)");
        ui.w(editor_btn).setVisible(0);
        bar.append(ui.w(editor_btn));
        const copy_btn = ui.iconButton("agentic-copy-symbolic", "Copy");
        bar.append(ui.w(copy_btn));
        root.append(ui.w(bar));

        const text_view = gtk.TextView.new();
        text_view.setEditable(0);
        text_view.setCursorVisible(0);
        text_view.setMonospace(1);
        text_view.setWrapMode(.none);
        text_view.setLeftMargin(4);
        text_view.setRightMargin(12);
        text_view.setTopMargin(4);
        text_view.setBottomMargin(16);
        text_view.setPixelsAboveLines(1);
        text_view.setPixelsBelowLines(1);
        ui.w(text_view).addCssClass("agentic-review");
        const buffer = text_view.getBuffer();
        const none = @as(?[*:0]const u8, null);
        _ = buffer.createTag("add", "paragraph-background", "rgba(63,185,80,0.14)", none);
        _ = buffer.createTag("del", "paragraph-background", "rgba(248,81,73,0.14)", none);
        _ = buffer.createTag("add-sign", "foreground", "#3fb950", "weight", @as(c_int, 700), none);
        _ = buffer.createTag("del-sign", "foreground", "#f85149", "weight", @as(c_int, 700), none);
        _ = buffer.createTag("gutter", "foreground", "rgba(128,128,128,0.75)", none);
        _ = buffer.createTag("hunk", "foreground", "rgba(110,168,232,0.95)", "paragraph-background", "rgba(110,168,232,0.08)", "pixels-above-lines", @as(c_int, 6), "pixels-below-lines", @as(c_int, 3), none);
        _ = buffer.createTag("meta", "foreground", "rgba(128,128,128,0.9)", "style", @as(c_int, 2), none);
        _ = buffer.createTag("file", "weight", @as(c_int, 700), "scale", @as(f64, 1.05), "paragraph-background", "rgba(128,128,128,0.12)", "pixels-above-lines", @as(c_int, 14), "pixels-below-lines", @as(c_int, 6), none);
        _ = buffer.createTag("stat", "foreground", "rgba(128,128,128,0.95)", none);

        const text_scroll = gtk.ScrolledWindow.new();
        text_scroll.setChild(ui.w(text_view));
        ui.w(text_scroll).setVexpand(1);

        const picture = gtk.Picture.new();
        picture.setContentFit(.contain);
        ui.margins(picture, 16);

        const content = gtk.Stack.new();
        _ = content.addNamed(ui.w(text_scroll), "text");
        _ = content.addNamed(ui.w(picture), "image");
        _ = content.addNamed(ui.w(ui.status(
            "agentic-code-review-symbolic",
            "Nothing to review",
            "Pick a file in Source control or Files, or a pull request in GitHub.",
        )), "empty");
        content.setVisibleChildName("empty");
        ui.w(content).setVexpand(1);
        root.append(ui.w(content));

        self.* = .{
            .ag = ag,
            .root = root,
            .chip = chip.label,
            .title = title,
            .path = path,
            .adds = adds,
            .dels = dels,
            .content = content,
            .text_view = text_view,
            .buffer = buffer,
            .picture = picture,
            .editor_btn = editor_btn,
            .ask_btn = ask_btn,
            .ask_entry = ask_entry,
        };

        ui.onClickPtr(editor_btn, Review, self, openInEditor);
        ui.onClickPtr(copy_btn, Review, self, copyContents);
        ui.onActivate(ask_entry, Review, self, ask);
        return self;
    }

    pub fn destroy(self: *Review) void {
        ui.freeOpt(self.file_path);
        ui.freeOpt(self.subject);
        if (self.raw) |r| alloc.free(r);
        alloc.destroy(self);
    }

    pub fn widget(self: *Review) *gtk.Widget {
        return ui.w(self.root);
    }

    /// Header: `chip` (kind), then the subject split into name + dir.
    fn setHeader(self: *Review, subject: []const u8, chip: []const u8) void {
        ui.freeOpt(self.subject);
        self.subject = ui.dupeZ(subject);
        ui.setLabel(self.chip, chip);
        ui.setLabel(self.title, ui.basename(subject));
        const dir = std.fs.path.dirname(subject) orelse "";
        ui.setLabel(self.path, dir);
        ui.w(self.title).setTooltipText(self.subject.?);
        self.setStats(null);
    }

    fn setStats(self: *Review, stats: ?struct { usize, usize }) void {
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        const a, const d = stats orelse .{ 0, 0 };
        ui.setLabel(self.adds, std.fmt.bufPrint(&b1, "+{d}", .{a}) catch "");
        ui.setLabel(self.dels, std.fmt.bufPrint(&b2, "−{d}", .{d}) catch "");
        ui.w(self.adds).setVisible(@intFromBool(stats != null));
        ui.w(self.dels).setVisible(@intFromBool(stats != null));
    }

    fn setRaw(self: *Review, text: []const u8) void {
        if (self.raw) |r| alloc.free(r);
        self.raw = alloc.dupe(u8, text) catch null;
    }

    fn setFile(self: *Review, path: ?[]const u8) void {
        ui.freeOpt(self.file_path);
        self.file_path = if (path) |p| ui.dupeZ(p) else null;
        ui.w(self.editor_btn).setVisible(@intFromBool(path != null));
    }

    /// Show a unified diff. `subject` is a path or a description, `chip`
    /// the kind ("Working tree", "Staged", "PR #12", ...).
    pub fn showDiff(self: *Review, subject: []const u8, chip: []const u8, diff: []const u8, file: ?[]const u8) void {
        self.setHeader(subject, chip);
        self.setFile(file);
        self.setRaw(diff);
        self.buffer.setText("", 0);
        if (diff.len == 0) {
            self.buffer.setText("No differences.", -1);
            self.setStats(.{ 0, 0 });
        } else {
            self.setStats(self.insertDiff(diff));
        }
        self.content.setVisibleChildName("text");
        self.ag.showPane(.review);
    }

    fn append(self: *Review, text: []const u8, tag: ?[*:0]const u8) void {
        if (text.len == 0) return;
        var iter: gtk.TextIter = undefined;
        self.buffer.getEndIter(&iter);
        if (tag) |t| {
            self.buffer.insertWithTagsByName(&iter, @ptrCast(text.ptr), @intCast(text.len), t, @as(?[*:0]const u8, null));
        } else {
            self.buffer.insert(&iter, @ptrCast(text.ptr), @intCast(text.len));
        }
    }

    /// Insert `text` and tag the whole paragraph (line) with `line_tag`.
    fn appendLine(self: *Review, parts: []const struct { []const u8, ?[*:0]const u8 }, line_tag: ?[*:0]const u8) void {
        const start_off = self.buffer.getCharCount();
        for (parts) |p| self.append(p[0], p[1]);
        self.append("\n", null);
        if (line_tag) |t| {
            var s: gtk.TextIter = undefined;
            var e: gtk.TextIter = undefined;
            self.buffer.getIterAtOffset(&s, start_off);
            self.buffer.getEndIter(&e);
            self.buffer.applyTagByName(t, &s, &e);
        }
    }

    /// Render a unified diff; returns (additions, deletions).
    fn insertDiff(self: *Review, diff: []const u8) struct { usize, usize } {
        var adds: usize = 0;
        var dels: usize = 0;
        var old_ln: u32 = 0;
        var new_ln: u32 = 0;
        var in_hunk = false;
        var it = std.mem.splitScalar(u8, diff, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (std.mem.startsWith(u8, line, "diff --git ")) {
                in_hunk = false;
                const name = diffFileName(line);
                self.appendLine(&.{ .{ "  ", null }, .{ name, null } }, "file");
                continue;
            }
            if (std.mem.startsWith(u8, line, "@@")) {
                in_hunk = true;
                const h = parseHunk(line) orelse HunkStart{};
                old_ln = h.old;
                new_ln = h.new;
                // Show the enclosing context git prints after the header.
                const ctx = if (std.mem.indexOfPos(u8, line, 2, "@@")) |i| std.mem.trim(u8, line[i + 2 ..], " ") else "";
                var buf: [64]u8 = undefined;
                const range = std.fmt.bufPrint(&buf, "      ⋯  line {d}", .{h.new}) catch "";
                self.appendLine(&.{ .{ range, null }, .{ if (ctx.len > 0) "   " else "", null }, .{ ctx, null } }, "hunk");
                continue;
            }
            if (!in_hunk) {
                // Headers and --stat output.
                if (line.len == 0) continue;
                if (std.mem.startsWith(u8, line, "index ") or
                    std.mem.startsWith(u8, line, "--- ") or
                    std.mem.startsWith(u8, line, "+++ ")) continue;
                const is_meta = std.mem.startsWith(u8, line, "new file") or
                    std.mem.startsWith(u8, line, "deleted file") or
                    std.mem.startsWith(u8, line, "similarity") or
                    std.mem.startsWith(u8, line, "rename ") or
                    std.mem.startsWith(u8, line, "old mode") or
                    std.mem.startsWith(u8, line, "new mode") or
                    std.mem.startsWith(u8, line, "Binary files");
                self.appendLine(&.{ .{ "  ", null }, .{ line, null } }, if (is_meta) "meta" else "stat");
                continue;
            }
            if (line.len == 0 and it.peek() == null) break;
            var gbuf: [16]u8 = undefined;
            switch (if (line.len > 0) line[0] else ' ') {
                '+' => {
                    adds += 1;
                    const g = std.fmt.bufPrint(&gbuf, "{d: >5} ", .{new_ln}) catch "";
                    new_ln += 1;
                    self.appendLine(&.{ .{ g, "gutter" }, .{ "+ ", "add-sign" }, .{ line[1..], null } }, "add");
                },
                '-' => {
                    dels += 1;
                    const g = std.fmt.bufPrint(&gbuf, "{d: >5} ", .{old_ln}) catch "";
                    old_ln += 1;
                    self.appendLine(&.{ .{ g, "gutter" }, .{ "− ", "del-sign" }, .{ line[1..], null } }, "del");
                },
                '\\' => self.appendLine(&.{ .{ "        ", null }, .{ line, null } }, "meta"),
                else => {
                    const g = std.fmt.bufPrint(&gbuf, "{d: >5} ", .{new_ln}) catch "";
                    old_ln += 1;
                    new_ln += 1;
                    self.appendLine(&.{ .{ g, "gutter" }, .{ "  ", null }, .{ if (line.len > 0) line[1..] else "", null } }, null);
                },
            }
        }
        return .{ adds, dels };
    }

    /// Preview a file from disk (text or image).
    pub fn showFile(self: *Review, path: []const u8, display: []const u8) void {
        const path_z = ui.dupeZ(path);
        defer alloc.free(path_z);
        self.setFile(path);
        self.setHeader(display, "Preview");

        const file = gio.File.newForPath(path_z);
        defer file.unref();

        if (isImage(path)) {
            self.setRaw("");
            self.picture.setFilename(path_z);
            self.content.setVisibleChildName("image");
            self.ag.showPane(.review);
            return;
        }

        var contents: [*]u8 = undefined;
        var len: usize = 0;
        var err: ?*glib.Error = null;
        if (file.loadContents(null, &contents, &len, null, &err) == 0) {
            defer if (err) |e| e.free();
            ui.setLabel(self.chip, "Unreadable");
            self.setRaw("");
            self.buffer.setText("", 0);
            self.content.setVisibleChildName("text");
            self.ag.showPane(.review);
            return;
        }
        defer glib.free(contents);

        const data = contents[0..len];
        self.buffer.setText("", 0);
        if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8000)], 0) != null) {
            self.setRaw("");
            self.buffer.setText("Binary file.", -1);
        } else {
            const shown = data[0..@min(data.len, max_preview_bytes)];
            if (std.unicode.utf8ValidateSlice(shown)) {
                self.setRaw(shown);
                self.insertNumbered(shown);
            } else {
                self.setRaw("");
                self.buffer.setText("File is not valid UTF-8.", -1);
            }
        }
        self.content.setVisibleChildName("text");
        self.ag.showPane(.review);
    }

    fn insertNumbered(self: *Review, text: []const u8) void {
        var it = std.mem.splitScalar(u8, text, '\n');
        var n: u32 = 1;
        while (it.next()) |line| : (n += 1) {
            if (line.len == 0 and it.peek() == null) break;
            var gbuf: [16]u8 = undefined;
            const g = std.fmt.bufPrint(&gbuf, "{d: >5}  ", .{n}) catch "";
            self.appendLine(&.{ .{ g, "gutter" }, .{ line, null } }, null);
        }
    }

    /// Show plain text (e.g. command output).
    pub fn showText(self: *Review, subject: []const u8, chip: []const u8, text: []const u8) void {
        self.setHeader(subject, chip);
        self.setFile(null);
        self.setRaw(text);
        self.buffer.setText(@ptrCast(text.ptr), @intCast(text.len));
        self.content.setVisibleChildName("text");
        self.ag.showPane(.review);
    }

    fn openInEditor(self: *Review) void {
        const path = self.file_path orelse return;
        self.ag.openInEditor(path);
    }

    fn copyContents(self: *Review) void {
        const raw = self.raw orelse return;
        const z = ui.dupeZ(raw);
        defer alloc.free(z);
        ui.w(self.root).getClipboard().setText(z);
        self.ag.toast("Copied");
    }

    fn ask(self: *Review) void {
        const q = std.mem.trim(u8, ui.editableText(self.ask_entry), " \t");
        if (q.len == 0) return;
        const subject = self.subject orelse "the current changes";
        const chip = std.mem.span(self.chip.getText());
        const text = std.fmt.allocPrint(alloc, "Regarding {s} ({s}): {s}", .{ subject, chip, q }) catch return;
        defer alloc.free(text);
        ui.setEditableText(self.ask_entry, "");
        self.ask_btn.popdown();
        self.ag.agents.askAgent(text);
    }
};

const HunkStart = struct { old: u32 = 1, new: u32 = 1 };

/// "@@ -12,6 +14,7 @@ fn x" -> old 12, new 14.
fn parseHunk(line: []const u8) ?HunkStart {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next() orelse return null; // @@
    const o = it.next() orelse return null;
    const n = it.next() orelse return null;
    if (o.len < 2 or o[0] != '-' or n.len < 2 or n[0] != '+') return null;
    const num = struct {
        fn f(s: []const u8) u32 {
            const end = std.mem.indexOfScalar(u8, s, ',') orelse s.len;
            return std.fmt.parseInt(u32, s[0..end], 10) catch 1;
        }
    }.f;
    return .{ .old = num(o[1..]), .new = num(n[1..]) };
}

/// "diff --git a/src/x.zig b/src/x.zig" -> "src/x.zig".
fn diffFileName(line: []const u8) []const u8 {
    const rest = line["diff --git ".len..];
    if (std.mem.lastIndexOf(u8, rest, " b/")) |i| return rest[i + 3 ..];
    return rest;
}

fn isImage(path: []const u8) bool {
    const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".bmp", ".ico" };
    for (exts) |e| {
        if (std.ascii.endsWithIgnoreCase(path, e)) return true;
    }
    return false;
}

test parseHunk {
    const h = parseHunk("@@ -12,6 +14,7 @@ fn main() {").?;
    try std.testing.expectEqual(@as(u32, 12), h.old);
    try std.testing.expectEqual(@as(u32, 14), h.new);
    const h2 = parseHunk("@@ -0,0 +1 @@").?;
    try std.testing.expectEqual(@as(u32, 1), h2.new);
    try std.testing.expect(parseHunk("@@ bogus") == null);
}

test diffFileName {
    try std.testing.expectEqualStrings("src/x.zig", diffFileName("diff --git a/src/x.zig b/src/x.zig"));
}
