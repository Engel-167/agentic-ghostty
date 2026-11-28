//! Small widget-construction helpers shared by the agentic panels.
//! Panels are built in code (not Blueprint) to keep the fork's footprint
//! on upstream build files minimal.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const adw = @import("adw");
const pango = @import("pango");

pub const alloc = std.heap.c_allocator;

pub fn w(widget: anytype) *gtk.Widget {
    return @ptrCast(@alignCast(widget));
}

pub fn vbox(spacing: c_int) *gtk.Box {
    return gtk.Box.new(.vertical, spacing);
}

pub fn hbox(spacing: c_int) *gtk.Box {
    return gtk.Box.new(.horizontal, spacing);
}

pub fn label(text: [:0]const u8) *gtk.Label {
    const l = gtk.Label.new(text);
    l.setXalign(0);
    l.setEllipsize(pango.EllipsizeMode.end);
    return l;
}

pub fn labelZ(text: []const u8) *gtk.Label {
    const z = alloc.dupeSentinel(u8, text, 0) catch return label("");
    defer alloc.free(z);
    return label(z);
}

pub fn setLabel(l: *gtk.Label, text: []const u8) void {
    const z = alloc.dupeSentinel(u8, text, 0) catch return;
    defer alloc.free(z);
    l.setText(z);
}

pub fn dimLabel(text: [:0]const u8) *gtk.Label {
    const l = label(text);
    w(l).addCssClass("dim-label");
    w(l).addCssClass("caption");
    return l;
}

/// A dim caption that wraps instead of ellipsizing.
pub fn hint(text: [:0]const u8) *gtk.Label {
    const l = dimLabel(text);
    l.setEllipsize(pango.EllipsizeMode.none);
    l.setWrap(1);
    l.setXalign(0);
    return l;
}

pub fn heading(text: [:0]const u8) *gtk.Label {
    const l = label(text);
    w(l).addCssClass("heading");
    return l;
}

pub fn iconButton(icon: [:0]const u8, tooltip: [:0]const u8) *gtk.Button {
    const b = gtk.Button.newFromIconName(icon);
    w(b).addCssClass("flat");
    w(b).addCssClass("agentic-icon-btn");
    w(b).setTooltipText(tooltip);
    w(b).setValign(.center);
    w(b).setFocusOnClick(0);
    return b;
}

/// An icon image at a fixed pixel size.
pub fn image(icon: [:0]const u8, size: c_int) *gtk.Image {
    const i = gtk.Image.newFromIconName(icon);
    i.setPixelSize(size);
    return i;
}

/// Monospace caption text (paths, branches, numbers).
pub fn mono(text: []const u8) *gtk.Label {
    const l = labelZ(text);
    w(l).addCssClass("agentic-mono");
    return l;
}

/// Small secondary text.
pub fn meta(text: []const u8) *gtk.Label {
    const l = labelZ(text);
    w(l).addCssClass("agentic-meta");
    return l;
}

/// A section header: "CHANGES  3" with room for trailing actions.
pub const Section = struct {
    box: *gtk.Box,
    count: *gtk.Label,

    pub fn setCount(self: Section, n: usize) void {
        var buf: [24]u8 = undefined;
        const t = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
        setLabel(self.count, t);
        w(self.count).setVisible(@intFromBool(n > 0));
    }

    /// Append a trailing (hover-revealed) action button.
    pub fn action(self: Section, icon: [:0]const u8, tooltip: [:0]const u8) *gtk.Button {
        const b = iconButton(icon, tooltip);
        self.box.append(w(b));
        return b;
    }
};

pub fn section(title: []const u8) Section {
    const box = hbox(2);
    w(box).addCssClass("agentic-section");
    var buf: [64]u8 = undefined;
    const n = @min(title.len, buf.len);
    for (title[0..n], 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    const l = labelZ(buf[0..n]);
    l.setEllipsize(pango.EllipsizeMode.none);
    w(l).addCssClass("agentic-section-title");
    box.append(w(l));
    const count = label("");
    w(count).addCssClass("agentic-section-count");
    w(count).setVisible(0);
    box.append(w(count));
    box.append(spacer());
    return .{ .box = box, .count = count };
}

/// A rounded pill with an optional icon.
pub fn chip(icon: ?[:0]const u8, text: []const u8) struct { box: *gtk.Box, label: *gtk.Label } {
    const box = hbox(4);
    w(box).addCssClass("agentic-chip");
    w(box).setValign(.center);
    if (icon) |i| box.append(w(image(i, 12)));
    const l = labelZ(text);
    box.append(w(l));
    return .{ .box = box, .label = l };
}

/// Container whose children only show while the row is hovered.
pub fn hoverBox() *gtk.Box {
    const b = hbox(0);
    w(b).addCssClass("agentic-hover");
    w(b).setValign(.center);
    return b;
}

/// Primary (inverted) and secondary buttons with icon + label.
pub fn primaryButton(icon: [:0]const u8, text: [:0]const u8) *gtk.Button {
    const b = pillButton(icon, text);
    w(b).addCssClass("agentic-primary");
    return b;
}

pub fn secondaryButton(icon: [:0]const u8, text: [:0]const u8) *gtk.Button {
    const b = pillButton(icon, text);
    w(b).addCssClass("agentic-secondary");
    return b;
}

/// A borderless button wrapping row content (whole-row click target).
pub fn rowButton(child: anytype) *gtk.Button {
    const b = gtk.Button.new();
    b.setChild(w(child));
    w(b).addCssClass("flat");
    w(b).addCssClass("agentic-row-btn");
    w(b).setHexpand(1);
    w(b).setFocusOnClick(0);
    return b;
}

pub const FileIcon = struct { icon: [:0]const u8, class: [:0]const u8 };

/// CSS classes used to tint file icons (kept in sync with style.css).
pub const file_icon_classes = [_][:0]const u8{
    "ft-dir",    "ft-ts",  "ft-js",    "ft-py",    "ft-zig",  "ft-rs", "ft-go", "ft-c", "ft-md",
    "ft-config", "ft-web", "ft-media", "ft-shell", "ft-file",
};

/// Icon and tint for a file name, by extension.
pub fn fileIcon(name: []const u8, is_dir: bool) FileIcon {
    if (is_dir) return .{ .icon = "agentic-file-directory-symbolic", .class = "ft-dir" };
    const ext = std.fs.path.extension(name);
    const Map = struct { exts: []const []const u8, icon: [:0]const u8, class: [:0]const u8 };
    const code = "agentic-file-code-symbolic";
    const maps = [_]Map{
        .{ .exts = &.{ ".ts", ".tsx", ".mts", ".cts" }, .icon = code, .class = "ft-ts" },
        .{ .exts = &.{ ".js", ".jsx", ".mjs", ".cjs" }, .icon = code, .class = "ft-js" },
        .{ .exts = &.{ ".py", ".pyi" }, .icon = code, .class = "ft-py" },
        .{ .exts = &.{ ".zig", ".zon" }, .icon = code, .class = "ft-zig" },
        .{ .exts = &.{ ".rs", ".swift", ".kt", ".java", ".rb" }, .icon = code, .class = "ft-rs" },
        .{ .exts = &.{ ".go", ".dart", ".lua" }, .icon = code, .class = "ft-go" },
        .{ .exts = &.{ ".c", ".h", ".cc", ".cpp", ".hpp", ".m", ".mm", ".cs" }, .icon = code, .class = "ft-c" },
        .{ .exts = &.{ ".md", ".mdx", ".rst", ".txt" }, .icon = "agentic-markdown-symbolic", .class = "ft-md" },
        .{ .exts = &.{ ".json", ".jsonc", ".yaml", ".yml", ".toml", ".ini", ".conf", ".lock", ".nix", ".env", ".xml" }, .icon = "agentic-file-symbolic", .class = "ft-config" },
        .{ .exts = &.{ ".html", ".css", ".scss", ".vue", ".svelte", ".astro", ".blp" }, .icon = code, .class = "ft-web" },
        .{ .exts = &.{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".ico", ".bmp", ".mp4", ".webm", ".pdf" }, .icon = "agentic-file-media-symbolic", .class = "ft-media" },
        .{ .exts = &.{ ".sh", ".bash", ".zsh", ".fish", ".ps1" }, .icon = "agentic-terminal-symbolic", .class = "ft-shell" },
    };
    for (maps) |m| for (m.exts) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return .{ .icon = m.icon, .class = m.class };
    };
    return .{ .icon = "agentic-file-symbolic", .class = "ft-file" };
}

/// Apply a file icon to an image, replacing any previous tint class.
pub fn setFileIcon(img: *gtk.Image, fi: FileIcon) void {
    img.setFromIconName(fi.icon);
    for (file_icon_classes) |c| w(img).removeCssClass(c);
    w(img).addCssClass(fi.class);
}

pub fn textButton(text: [:0]const u8) *gtk.Button {
    const b = gtk.Button.newWithLabel(text);
    w(b).setValign(.center);
    return b;
}

pub fn pillButton(icon: [:0]const u8, text: [:0]const u8) *gtk.Button {
    const b = gtk.Button.new();
    const content = adw.ButtonContent.new();
    content.setIconName(icon);
    content.setLabel(text);
    b.setChild(w(content));
    return b;
}

pub fn scrolled(child: anytype) *gtk.ScrolledWindow {
    const s = gtk.ScrolledWindow.new();
    s.setPolicy(.never, .automatic);
    s.setChild(w(child));
    w(s).setVexpand(1);
    return s;
}

pub fn spacer() *gtk.Widget {
    const s = gtk.Box.new(.horizontal, 0);
    w(s).setHexpand(1);
    return w(s);
}

pub fn margins(widget: anytype, m: c_int) void {
    const x = w(widget);
    x.setMarginStart(m);
    x.setMarginEnd(m);
    x.setMarginTop(m);
    x.setMarginBottom(m);
}

/// Remove all children from a Gtk.Box.
pub fn clearBox(box: *gtk.Box) void {
    while (w(box).getFirstChild()) |child| box.remove(child);
}

pub fn listBox() *gtk.ListBox {
    const l = gtk.ListBox.new();
    l.setSelectionMode(.none);
    w(l).addCssClass("agentic-list");
    return l;
}

/// A placeholder shown when a list is empty or a feature is unavailable.
pub fn status(icon: [:0]const u8, title: [:0]const u8, description: ?[:0]const u8) *adw.StatusPage {
    const s = adw.StatusPage.new();
    s.setIconName(icon);
    s.setTitle(title);
    if (description) |d| s.setDescription(d);
    w(s).addCssClass("compact");
    w(s).addCssClass("agentic-empty");
    w(s).setVexpand(1);
    return s;
}

/// Connect a click handler with an owned, typed payload. The payload is
/// destroyed (calling `deinit` if it has one) along with the button.
pub fn onClick(
    btn: *gtk.Button,
    comptime T: type,
    data: T,
    comptime f: fn (*T) void,
) void {
    const Holder = struct {
        v: T,
        fn clicked(_: *gtk.Button, h: *@This()) callconv(.c) void {
            f(&h.v);
        }
        fn destroy(h: *@This()) callconv(.c) void {
            if (comptime @hasDecl(T, "deinit")) h.v.deinit();
            alloc.destroy(h);
        }
    };
    const h = alloc.create(Holder) catch return;
    h.* = .{ .v = data };
    _ = gtk.Button.signals.clicked.connect(btn, *Holder, Holder.clicked, h, .{
        .destroyData = Holder.destroy,
    });
}

/// Convenience for handlers whose payload is just a pointer.
pub fn onClickPtr(btn: *gtk.Button, comptime P: type, ptr: *P, comptime f: fn (*P) void) void {
    const Data = struct {
        p: *P,
        fn call(d: *@This()) void {
            f(d.p);
        }
    };
    onClick(btn, Data, .{ .p = ptr }, Data.call);
}

/// Activation handler (Enter) for entries.
pub fn onActivate(entry: *gtk.Entry, comptime P: type, ptr: *P, comptime f: fn (*P) void) void {
    const Holder = struct {
        fn activate(_: *gtk.Entry, p: *P) callconv(.c) void {
            f(p);
        }
    };
    _ = gtk.Entry.signals.activate.connect(entry, *P, Holder.activate, ptr, .{});
}

pub fn editableText(e: anytype) []const u8 {
    const ed: *gtk.Editable = @ptrCast(@alignCast(e));
    return std.mem.span(ed.getText());
}

pub fn setEditableText(e: anytype, text: []const u8) void {
    const ed: *gtk.Editable = @ptrCast(@alignCast(e));
    const z = alloc.dupeSentinel(u8, text, 0) catch return;
    defer alloc.free(z);
    ed.setText(z);
}

/// Owned, NUL-terminated string helper.
pub fn dupeZ(s: []const u8) [:0]u8 {
    return alloc.dupeSentinel(u8, s, 0) catch @panic("oom");
}

pub fn fmtZ(comptime f: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, f, args, 0) catch @panic("oom");
}

/// Format into a caller buffer as a C string ("" if it doesn't fit).
pub fn fmtZBuf(buf: []u8, comptime f: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, f, args, 0) catch "";
}

pub fn freeOpt(s: ?[:0]u8) void {
    if (s) |v| alloc.free(v);
}

/// Quote a string for POSIX sh.
pub fn shellQuote(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(a, "'\\''");
        } else {
            try out.append(a, c);
        }
    }
    try out.append(a, '\'');
    return out.toOwnedSlice(a);
}

pub fn basename(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |i| return trimmed[i + 1 ..];
    return trimmed;
}

/// Format a token count compactly: 1234 -> "1.2K", 3_400_000 -> "3.4M".
pub fn compactNum(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1_000_000_000)
        std.fmt.bufPrint(buf, "{d:.2}B", .{f / 1e9})
    else if (n >= 1_000_000)
        std.fmt.bufPrint(buf, "{d:.1}M", .{f / 1e6})
    else if (n >= 1_000)
        std.fmt.bufPrint(buf, "{d:.1}K", .{f / 1e3})
    else
        std.fmt.bufPrint(buf, "{d}", .{n})) catch "?";
}

test shellQuote {
    const q = try shellQuote(std.testing.allocator, "it's");
    defer std.testing.allocator.free(q);
    try std.testing.expectEqualStrings("'it'\\''s'", q);
}

test fileIcon {
    try std.testing.expectEqualStrings("ft-zig", fileIcon("main.zig", false).class);
    try std.testing.expectEqualStrings("ft-md", fileIcon("README.MD", false).class);
    try std.testing.expectEqualStrings("ft-dir", fileIcon("src", true).class);
    try std.testing.expectEqualStrings("ft-file", fileIcon("LICENSE", false).class);
}

test basename {
    try std.testing.expectEqualStrings("ghostty", basename("/home/u/ghostty/"));
    try std.testing.expectEqualStrings("a.zig", basename("src/a.zig"));
}
