//! Built-in browser pane backed by WebKitGTK 6.
//!
//! WebKit is loaded lazily with dlopen the first time the pane is shown,
//! so Ghostty has no hard dependency on it: without libwebkitgtk-6.0 the
//! pane shows an explanation and an "open externally" fallback.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const adw = @import("adw");

const ui = @import("ui.zig");
const Agentic = @import("main.zig").Agentic;

const alloc = ui.alloc;
const log = std.log.scoped(.agentic_browser);

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
const RTLD_NOW = 2;

/// The subset of the WebKitGTK 6 API we use.
const WebKit = struct {
    web_view_new: *const fn () callconv(.c) *gtk.Widget,
    load_uri: *const fn (*gtk.Widget, [*:0]const u8) callconv(.c) void,
    get_uri: *const fn (*gtk.Widget) callconv(.c) ?[*:0]const u8,
    get_title: *const fn (*gtk.Widget) callconv(.c) ?[*:0]const u8,
    go_back: *const fn (*gtk.Widget) callconv(.c) void,
    go_forward: *const fn (*gtk.Widget) callconv(.c) void,
    reload: *const fn (*gtk.Widget) callconv(.c) void,
    get_progress: *const fn (*gtk.Widget) callconv(.c) f64,
    get_settings: *const fn (*gtk.Widget) callconv(.c) *anyopaque,
    set_developer_extras: *const fn (*anyopaque, c_int) callconv(.c) void,

    var cached: ?WebKit = null;
    var tried = false;

    fn get() ?WebKit {
        if (tried) return cached;
        tried = true;
        const names = [_][*:0]const u8{ "libwebkitgtk-6.0.so.4", "libwebkitgtk-6.0.so" };
        const lib = for (names) |n| {
            if (dlopen(n, RTLD_NOW)) |h| break h;
        } else {
            log.info("WebKitGTK 6 not available, browser pane disabled", .{});
            return null;
        };
        var wk: WebKit = undefined;
        inline for (.{
            .{ "web_view_new", "webkit_web_view_new" },
            .{ "load_uri", "webkit_web_view_load_uri" },
            .{ "get_uri", "webkit_web_view_get_uri" },
            .{ "get_title", "webkit_web_view_get_title" },
            .{ "go_back", "webkit_web_view_go_back" },
            .{ "go_forward", "webkit_web_view_go_forward" },
            .{ "reload", "webkit_web_view_reload" },
            .{ "get_progress", "webkit_web_view_get_estimated_load_progress" },
            .{ "get_settings", "webkit_web_view_get_settings" },
            .{ "set_developer_extras", "webkit_settings_set_enable_developer_extras" },
        }) |pair| {
            const sym = dlsym(lib, pair[1]) orelse {
                log.warn("WebKit symbol missing: {s}", .{pair[1]});
                return null;
            };
            @field(wk, pair[0]) = @ptrCast(sym);
        }
        cached = wk;
        return cached;
    }
};

pub fn available() bool {
    return WebKit.get() != null;
}

pub const Browser = struct {
    ag: *Agentic,
    root: *gtk.Box,
    url_entry: *gtk.Entry,
    body: *gtk.Stack,
    ports_box: *gtk.Box,
    view: ?*gtk.Widget = null,
    /// URL requested before the web view was created.
    pending_url: ?[:0]u8 = null,

    pub fn create(ag: *Agentic) *Browser {
        const self = alloc.create(Browser) catch @panic("oom");
        const root = ui.vbox(0);

        const bar = ui.hbox(4);
        ui.w(bar).addCssClass("agentic-pane-toolbar");
        const back = ui.iconButton("go-previous-symbolic", "Back");
        const fwd = ui.iconButton("go-next-symbolic", "Forward");
        const reload = ui.iconButton("agentic-sync-symbolic", "Reload");
        const url_entry = gtk.Entry.new();
        ui.w(url_entry).setHexpand(1);
        url_entry.setPlaceholderText("localhost:3000 or https://…");
        url_entry.setInputPurpose(.url);
        url_entry.setIconFromIconName(.primary, "agentic-globe-symbolic");
        ui.w(url_entry).addCssClass("agentic-url");
        const ports = gtk.MenuButton.new();
        {
            const c = adw.ButtonContent.new();
            c.setIconName("agentic-server-symbolic");
            c.setLabel("Ports");
            ports.setChild(ui.w(c));
        }
        ui.w(ports).setTooltipText("Local dev servers");
        ui.w(ports).addCssClass("flat");
        ui.w(ports).addCssClass("agentic-toggle-chip");
        const external = ui.iconButton("agentic-link-external-symbolic", "Open in system browser");
        bar.append(ui.w(back));
        bar.append(ui.w(fwd));
        bar.append(ui.w(reload));
        bar.append(ui.w(ports));
        bar.append(ui.w(url_entry));
        bar.append(ui.w(external));
        root.append(ui.w(bar));

        // Popover listing listening TCP ports on localhost.
        const pop = gtk.Popover.new();
        const ports_box = ui.vbox(2);
        ui.margins(ports_box, 6);
        pop.setChild(ui.w(ports_box));
        ports.setPopover(pop);
        _ = gtk.Widget.signals.show.connect(pop.as(gtk.Widget), *Browser, onPortsShow, self, .{});

        const body = gtk.Stack.new();
        ui.w(body).setVexpand(1);
        _ = body.addNamed(ui.w(ui.status(
            "agentic-globe-symbolic",
            "Browser",
            "Enter a URL above, click a localhost link in the terminal, or pick a running dev server.",
        )), "empty");
        _ = body.addNamed(ui.w(ui.status(
            "dialog-warning-symbolic",
            "WebKitGTK not installed",
            "Install webkitgtk-6.0 to use the built-in browser. Links will open in your system browser.",
        )), "missing");
        body.setVisibleChildName("empty");
        root.append(ui.w(body));

        self.* = .{
            .ag = ag,
            .root = root,
            .url_entry = url_entry,
            .body = body,
            .ports_box = ports_box,
        };

        ui.onClickPtr(back, Browser, self, goBack);
        ui.onClickPtr(fwd, Browser, self, goForward);
        ui.onClickPtr(reload, Browser, self, doReload);
        ui.onClickPtr(external, Browser, self, openExternal);
        ui.onActivate(url_entry, Browser, self, onEntryActivate);
        return self;
    }

    pub fn destroy(self: *Browser) void {
        ui.freeOpt(self.pending_url);
        alloc.destroy(self);
    }

    pub fn widget(self: *Browser) *gtk.Widget {
        return ui.w(self.root);
    }

    fn ensureView(self: *Browser) ?*gtk.Widget {
        if (self.view) |v| return v;
        const wk = WebKit.get() orelse {
            self.body.setVisibleChildName("missing");
            return null;
        };
        const view = wk.web_view_new();
        wk.set_developer_extras(wk.get_settings(view), 1);
        view.setVexpand(1);
        view.setHexpand(1);
        _ = self.body.addNamed(view, "web");
        _ = gobject.Object.signals.notify.connect(
            @as(*gobject.Object, @ptrCast(view)),
            *Browser,
            onUriChanged,
            self,
            .{ .detail = "uri" },
        );
        self.view = view;
        return view;
    }

    /// Load a URL (normalising bare hosts) and show the pane.
    pub fn open(self: *Browser, raw: []const u8) void {
        const url = normalizeUrl(alloc, raw) catch return;
        defer alloc.free(url);
        ui.setEditableText(self.url_entry, url);
        self.ag.showPane(.browser);
        const view = self.ensureView() orelse return;
        const wk = WebKit.get().?;
        wk.load_uri(view, url.ptr);
        self.body.setVisibleChildName("web");
    }

    fn onEntryActivate(self: *Browser) void {
        const text = ui.editableText(self.url_entry);
        if (text.len == 0) return;
        const copy = alloc.dupe(u8, text) catch return;
        defer alloc.free(copy);
        self.open(copy);
    }

    fn goBack(self: *Browser) void {
        if (self.view) |v| WebKit.get().?.go_back(v);
    }

    fn goForward(self: *Browser) void {
        if (self.view) |v| WebKit.get().?.go_forward(v);
    }

    fn doReload(self: *Browser) void {
        if (self.view) |v| WebKit.get().?.reload(v);
    }

    fn openExternal(self: *Browser) void {
        const text = ui.editableText(self.url_entry);
        if (text.len == 0) return;
        const url = normalizeUrl(alloc, text) catch return;
        defer alloc.free(url);
        const launcher = gtk.UriLauncher.new(url.ptr);
        defer launcher.unref();
        launcher.launch(null, null, null, null);
    }

    fn onUriChanged(_: *gobject.Object, _: *gobject.ParamSpec, self: *Browser) callconv(.c) void {
        const v = self.view orelse return;
        const uri = WebKit.get().?.get_uri(v) orelse return;
        ui.setEditableText(self.url_entry, std.mem.span(uri));
    }

    fn onPortsShow(_: *gtk.Widget, self: *Browser) callconv(.c) void {
        ui.clearBox(self.ports_box);
        var ports_buf: [64]u16 = undefined;
        const ports = listeningPorts(&ports_buf);
        if (ports.len == 0) {
            self.ports_box.append(ui.w(ui.dimLabel("No local servers listening")));
            return;
        }
        self.ports_box.append(ui.w(ui.heading("Local servers")));
        for (ports) |port| {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "localhost:{d}", .{port}, 0) catch continue;
            const b = gtk.Button.newWithLabel(text);
            ui.w(b).addCssClass("flat");
            const Data = struct {
                br: *Browser,
                port: u16,
                fn go(d: *@This()) void {
                    var ub: [48]u8 = undefined;
                    const u = std.fmt.bufPrint(&ub, "http://localhost:{d}", .{d.port}) catch return;
                    d.br.open(u);
                }
            };
            ui.onClick(b, Data, .{ .br = self, .port = port }, Data.go);
            self.ports_box.append(ui.w(b));
        }
    }
};

/// Turn user input into a loadable URL.
pub fn normalizeUrl(a: std.mem.Allocator, raw_in: []const u8) ![:0]u8 {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (std.mem.indexOf(u8, raw, "://") != null or
        std.mem.startsWith(u8, raw, "about:") or
        std.mem.startsWith(u8, raw, "file:"))
        return a.dupeSentinel(u8, raw, 0);
    if (std.mem.startsWith(u8, raw, "localhost") or
        std.mem.startsWith(u8, raw, "127.0.0.1") or
        std.mem.startsWith(u8, raw, "0.0.0.0") or
        std.mem.startsWith(u8, raw, "[::1]") or
        (raw.len > 0 and raw[0] == ':'))
    {
        if (raw.len > 0 and raw[0] == ':') return std.fmt.allocPrintSentinel(a, "http://localhost{s}", .{raw}, 0);
        return std.fmt.allocPrintSentinel(a, "http://{s}", .{raw}, 0);
    }
    // Bare port number.
    if (raw.len > 0 and raw.len <= 5) {
        if (std.fmt.parseInt(u16, raw, 10)) |_| {
            return std.fmt.allocPrintSentinel(a, "http://localhost:{s}", .{raw}, 0);
        } else |_| {}
    }
    return std.fmt.allocPrintSentinel(a, "https://{s}", .{raw}, 0);
}

/// Whether a URL points at the local machine (used for link routing).
pub fn isLocalUrl(url: []const u8) bool {
    const rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else return false;
    if (!std.mem.startsWith(u8, url, "http")) return false;
    const hosts = [_][]const u8{ "localhost", "127.0.0.1", "0.0.0.0", "[::1]" };
    for (hosts) |h| {
        if (std.mem.startsWith(u8, rest, h)) {
            if (rest.len == h.len) return true;
            const c = rest[h.len];
            if (c == ':' or c == '/' or c == '?' or c == '#') return true;
        }
    }
    return false;
}

/// Read listening TCP ports from /proc/net/tcp{,6}. Returns a sorted,
/// deduplicated slice of `buf`, skipping well-known system ports.
fn listeningPorts(buf: []u16) []u16 {
    var n: usize = 0;
    for ([_][*:0]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |path| {
        const file = gio.File.newForPath(path);
        defer file.unref();
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        if (file.loadContents(null, &contents, &len, null, null) == 0) continue;
        defer glib.free(contents);
        var lines = std.mem.splitScalar(u8, contents[0..len], '\n');
        _ = lines.next(); // header
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            _ = fields.next() orelse continue; // sl
            const local = fields.next() orelse continue;
            _ = fields.next() orelse continue; // remote
            const st = fields.next() orelse continue;
            if (!std.mem.eql(u8, st, "0A")) continue; // LISTEN
            const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse continue;
            const port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch continue;
            if (port < 1024) continue;
            // Skip ports bound to non-loopback-only well-known daemons? Keep all.
            if (std.mem.indexOfScalar(u16, buf[0..n], port) != null) continue;
            if (n < buf.len) {
                buf[n] = port;
                n += 1;
            }
        }
    }
    std.mem.sort(u16, buf[0..n], {}, std.sort.asc(u16));
    return buf[0..n];
}

test normalizeUrl {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "localhost:3000", "http://localhost:3000" },
        .{ "3000", "http://localhost:3000" },
        .{ ":8080/x", "http://localhost:8080/x" },
        .{ "github.com", "https://github.com" },
        .{ "https://x.dev", "https://x.dev" },
    };
    for (cases) |c| {
        const got = try normalizeUrl(a, c[0]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test isLocalUrl {
    try std.testing.expect(isLocalUrl("http://localhost:5173/"));
    try std.testing.expect(isLocalUrl("http://127.0.0.1:8000"));
    try std.testing.expect(!isLocalUrl("https://localhost.evil.com"));
    try std.testing.expect(!isLocalUrl("https://github.com"));
}
