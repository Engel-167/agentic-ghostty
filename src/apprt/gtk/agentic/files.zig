//! Files page: a lazily-loaded, live-updating tree of the project root.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");

const ui = @import("ui.zig");
const Agentic = @import("main.zig").Agentic;

const alloc = ui.alloc;

const attributes = "standard::name,standard::display-name,standard::type,standard::symbolic-icon,standard::is-hidden,standard::size";

/// Directory names never shown in the tree.
const ignored_dirs = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg", "__pycache__", ".venv", ".mypy_cache", ".pytest_cache", ".next", ".turbo" };

pub const Files = struct {
    ag: *Agentic,
    root_box: *gtk.Box,
    stack: *gtk.Stack,
    list_view: *gtk.ListView,
    filter_entry: *gtk.SearchEntry,
    tree: ?*gtk.TreeListModel = null,
    root_path: ?[:0]u8 = null,
    show_hidden: bool = false,

    pub fn create(ag: *Agentic) *Files {
        const self = alloc.create(Files) catch @panic("oom");

        const box = ui.vbox(0);
        const bar = ui.hbox(2);
        ui.w(bar).addCssClass("agentic-files-bar");
        const filter_entry = gtk.SearchEntry.new();
        filter_entry.setPlaceholderText("Go to file…");
        ui.w(filter_entry).addCssClass("agentic-search");
        ui.w(filter_entry).setHexpand(1);
        bar.append(ui.w(filter_entry));
        const hidden_btn = gtk.ToggleButton.new();
        hidden_btn.as(gtk.Button).setIconName("agentic-eye-symbolic");
        ui.w(hidden_btn).setTooltipText("Show hidden files");
        ui.w(hidden_btn).addCssClass("flat");
        ui.w(hidden_btn).addCssClass("agentic-icon-btn");
        bar.append(ui.w(hidden_btn));
        const collapse = ui.iconButton("agentic-fold-symbolic", "Collapse all");
        bar.append(ui.w(collapse));
        box.append(ui.w(bar));

        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, ?*anyopaque, onSetup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, ?*anyopaque, onBind, null, .{});
        const list_view = gtk.ListView.new(null, factory.as(gtk.ListItemFactory));
        ui.w(list_view).addCssClass("agentic-files");

        const stack = gtk.Stack.new();
        _ = stack.addNamed(ui.w(ui.scrolled(list_view)), "tree");
        _ = stack.addNamed(ui.w(ui.status("agentic-file-directory-symbolic", "No folder", "Focus a terminal to browse its project.")), "empty");
        stack.setVisibleChildName("empty");
        ui.w(stack).setVexpand(1);
        box.append(ui.w(stack));

        self.* = .{
            .ag = ag,
            .root_box = box,
            .stack = stack,
            .list_view = list_view,
            .filter_entry = filter_entry,
        };

        _ = gtk.ListView.signals.activate.connect(list_view, *Files, onActivate, self, .{});
        _ = gtk.SearchEntry.signals.activate.connect(filter_entry, *Files, onFindActivate, self, .{});
        _ = gtk.ToggleButton.signals.toggled.connect(hidden_btn, *Files, onHiddenToggled, self, .{});
        ui.onClickPtr(collapse, Files, self, rebuild);

        // Right-click context menu with file actions.
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(click, *Files, onRightClick, self, .{});
        ui.w(list_view).addController(click.as(gtk.EventController));

        return self;
    }

    pub fn destroy(self: *Files) void {
        if (self.tree) |t| t.unref();
        ui.freeOpt(self.root_path);
        alloc.destroy(self);
    }

    pub fn widget(self: *Files) *gtk.Widget {
        return ui.w(self.root_box);
    }

    pub fn setRoot(self: *Files, root: ?[]const u8) void {
        const r = root orelse return;
        if (self.root_path) |cur| if (std.mem.eql(u8, cur, r) and self.tree != null) return;
        ui.freeOpt(self.root_path);
        self.root_path = ui.dupeZ(r);
        self.rebuild();
    }

    fn rebuild(self: *Files) void {
        const root = self.root_path orelse return;
        const file = gio.File.newForPath(root);
        defer file.unref();
        const model = self.dirModel(file);
        const tree = gtk.TreeListModel.new(model, 0, 0, createChildModel, self, null);
        // SingleSelection takes ownership of `tree`; keep our own reference.
        _ = tree.as(gobject.Object).ref();
        const selection = gtk.SingleSelection.new(tree.as(gio.ListModel));
        selection.setAutoselect(0);
        selection.setCanUnselect(1);
        self.list_view.setModel(selection.as(gtk.SelectionModel));
        selection.unref();
        if (self.tree) |t| t.unref();
        self.tree = tree;
        self.stack.setVisibleChildName("tree");
    }

    /// Build a filtered, sorted, monitored model for one directory.
    /// Returns a new reference.
    fn dirModel(self: *Files, dir: *gio.File) *gio.ListModel {
        const list = gtk.DirectoryList.new(attributes, dir);
        list.setMonitored(1);
        const filter = gtk.CustomFilter.new(filterFunc, self, null);
        const filtered = gtk.FilterListModel.new(list.as(gio.ListModel), filter.as(gtk.Filter));
        const sorter = gtk.CustomSorter.new(sortFunc, null, null);
        const sorted = gtk.SortListModel.new(filtered.as(gio.ListModel), sorter.as(gtk.Sorter));
        return sorted.as(gio.ListModel);
    }

    fn createChildModel(item: *gobject.Object, data: ?*anyopaque) callconv(.c) ?*gio.ListModel {
        const self: *Files = @ptrCast(@alignCast(data.?));
        const info: *gio.FileInfo = @ptrCast(item);
        if (info.getFileType() != .directory) return null;
        const file = fileOf(info) orelse return null;
        return self.dirModel(file);
    }

    fn filterFunc(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Files = @ptrCast(@alignCast(data.?));
        const info: *gio.FileInfo = @ptrCast(item);
        const name = std.mem.span(info.getName());
        if (info.getFileType() == .directory) {
            for (ignored_dirs) |d| if (std.mem.eql(u8, name, d)) return 0;
        }
        if (!self.show_hidden and name.len > 0 and name[0] == '.') {
            // Keep a few dotfiles that matter for agentic work.
            const keep = [_][]const u8{ ".github", ".claude", ".env.example", ".gitignore", ".agents" };
            for (keep) |k| if (std.mem.eql(u8, name, k)) return 1;
            return 0;
        }
        return 1;
    }

    fn sortFunc(a: ?*const anyopaque, b: ?*const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const ia: *gio.FileInfo = @ptrCast(@constCast(a.?));
        const ib: *gio.FileInfo = @ptrCast(@constCast(b.?));
        const da = ia.getFileType() == .directory;
        const db = ib.getFileType() == .directory;
        if (da != db) return if (da) -1 else 1;
        const na = std.mem.span(ia.getName());
        const nb = std.mem.span(ib.getName());
        return switch (std.ascii.orderIgnoreCase(na, nb)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
    }

    fn onSetup(_: *gtk.SignalListItemFactory, obj: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(obj);
        const expander = gtk.TreeExpander.new();
        const row = ui.hbox(7);
        const icon = gtk.Image.new();
        icon.setPixelSize(14);
        const name = ui.label("");
        row.append(ui.w(icon));
        row.append(ui.w(name));
        expander.setChild(ui.w(row));
        item.setChild(ui.w(expander));
    }

    fn onBind(_: *gtk.SignalListItemFactory, obj: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(obj);
        const row: *gtk.TreeListRow = @ptrCast(item.getItem() orelse return);
        const expander: *gtk.TreeExpander = @ptrCast(item.getChild() orelse return);
        expander.setListRow(row);
        const info: *gio.FileInfo = @ptrCast(row.getItem() orelse return);
        defer info.unref();
        const box = expander.getChild() orelse return;
        const icon: *gtk.Image = @ptrCast(box.getFirstChild() orelse return);
        const name: *gtk.Label = @ptrCast(ui.w(icon).getNextSibling() orelse return);
        const display = std.mem.span(info.getDisplayName());
        const is_dir = info.getFileType() == .directory;
        ui.setFileIcon(icon, ui.fileIcon(display, is_dir));
        name.setText(info.getDisplayName());
    }

    fn infoAt(self: *Files, pos: c_uint) ?*gio.FileInfo {
        const tree = self.tree orelse return null;
        const row = tree.getRow(pos) orelse return null;
        defer row.unref();
        return @ptrCast(row.getItem() orelse return null);
    }

    fn onActivate(_: *gtk.ListView, pos: c_uint, self: *Files) callconv(.c) void {
        const tree = self.tree orelse return;
        const row = tree.getRow(pos) orelse return;
        defer row.unref();
        const info: *gio.FileInfo = @ptrCast(row.getItem() orelse return);
        defer info.unref();
        if (info.getFileType() == .directory) {
            row.setExpanded(@intFromBool(row.getExpanded() == 0));
            return;
        }
        self.previewInfo(info);
    }

    fn previewInfo(self: *Files, info: *gio.FileInfo) void {
        const file = fileOf(info) orelse return;
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const p = std.mem.span(path);
        self.ag.review.showFile(p, self.relative(p));
    }

    fn relative(self: *Files, path: []const u8) []const u8 {
        const root = self.root_path orelse return path;
        if (std.mem.startsWith(u8, path, root) and path.len > root.len + 1) return path[root.len + 1 ..];
        return path;
    }

    fn onHiddenToggled(btn: *gtk.ToggleButton, self: *Files) callconv(.c) void {
        self.show_hidden = btn.getActive() != 0;
        self.rebuild();
    }

    /// Quick find: run `git ls-files` (or find) and preview the best match.
    fn onFindActivate(_: *gtk.SearchEntry, self: *Files) callconv(.c) void {
        const q = ui.editableText(self.filter_entry);
        if (q.len == 0) return;
        const root = self.root_path orelse return;
        const proc = @import("proc.zig");
        proc.run(Files, self.ag.alive, root, &.{ "git", "ls-files", "--cached", "--others", "--exclude-standard" }, null, self, onFindResult);
    }

    fn onFindResult(self: *Files, r: @import("proc.zig").Result) void {
        const q = ui.editableText(self.filter_entry);
        const root = self.root_path orelse return;
        var best: ?[]const u8 = null;
        var best_score: usize = std.math.maxInt(usize);
        var it = std.mem.splitScalar(u8, r.stdout, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const score = fuzzyScore(line, q) orelse continue;
            if (score < best_score) {
                best_score = score;
                best = line;
            }
        }
        const rel = best orelse {
            self.ag.toast("No matching file");
            return;
        };
        const full = std.fs.path.join(alloc, &.{ root, rel }) catch return;
        defer alloc.free(full);
        self.ag.review.showFile(full, rel);
    }

    // Context menu -----------------------------------------------------

    fn onRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Files) callconv(.c) void {
        _ = gesture;
        // Find the row under the pointer by picking the widget.
        const picked = ui.w(self.list_view).pick(x, y, .{}) orelse return;
        var cur: ?*gtk.Widget = picked;
        const expander = while (cur) |c| : (cur = c.getParent()) {
            if (gobject.ext.cast(gtk.TreeExpander, c)) |e| break e;
        } else return;
        const row = expander.getListRow() orelse return;
        const info: *gio.FileInfo = @ptrCast(row.getItem() orelse return);
        defer info.unref();
        const file = fileOf(info) orelse return;
        const path_c = file.getPath() orelse return;
        defer glib.free(path_c);
        const path = std.mem.span(path_c);
        const is_dir = info.getFileType() == .directory;

        const pop = gtk.Popover.new();
        const box = ui.vbox(0);
        ui.margins(box, 4);
        pop.setChild(ui.w(box));
        ui.w(pop).setParent(ui.w(self.list_view));
        const rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
        pop.setPointingTo(&rect);
        pop.setHasArrow(0);

        const Action = enum { preview, editor, insert, copy, terminal, agent };
        const Data = struct {
            files: *Files,
            pop: *gtk.Popover,
            path: [:0]u8,
            action: Action,
            fn run(d: *@This()) void {
                const f = d.files;
                const rel = f.relative(d.path);
                switch (d.action) {
                    .preview => f.ag.review.showFile(d.path, rel),
                    .editor => f.ag.openInEditor(d.path),
                    .insert => {
                        const s = std.fmt.allocPrint(alloc, "@{s} ", .{rel}) catch return;
                        defer alloc.free(s);
                        f.ag.insertText(s);
                    },
                    .copy => ui.w(f.list_view).getClipboard().setText(d.path),
                    .terminal => _ = f.ag.newTab(null, d.path, null),
                    .agent => f.ag.agents.launchIn(d.path),
                }
                d.pop.popdown();
            }
            pub fn deinit(d: *@This()) void {
                alloc.free(d.path);
            }
        };
        const entries: []const struct { Action, [:0]const u8, bool } = &.{
            .{ .preview, "Preview", false },
            .{ .editor, "Open in editor", false },
            .{ .insert, "Insert @path into terminal", true },
            .{ .copy, "Copy absolute path", true },
            .{ .terminal, "Open terminal here", true },
            .{ .agent, "Start agent here", true },
        };
        for (entries) |e| {
            const action, const text, const for_dirs = e;
            if (is_dir and !for_dirs) continue;
            const b = gtk.Button.newWithLabel(text);
            ui.w(b).addCssClass("flat");
            if (b.getChild()) |c| if (gobject.ext.cast(gtk.Label, c)) |l| l.setXalign(0);
            ui.onClick(b, Data, .{ .files = self, .pop = pop, .path = ui.dupeZ(path), .action = action }, Data.run);
            box.append(ui.w(b));
        }
        _ = gtk.Popover.signals.closed.connect(pop, ?*anyopaque, onPopoverClosed, null, .{});
        pop.popup();
    }

    fn onPopoverClosed(pop: *gtk.Popover, _: ?*anyopaque) callconv(.c) void {
        // Defer unparenting until after the click handler ran.
        _ = glib.idleAdd(struct {
            fn f(data: ?*anyopaque) callconv(.c) c_int {
                const p: *gtk.Widget = @ptrCast(@alignCast(data.?));
                p.unparent();
                return 0;
            }
        }.f, pop);
    }
};

fn fileOf(info: *gio.FileInfo) ?*gio.File {
    const obj = info.getAttributeObject("standard::file") orelse return null;
    return @ptrCast(obj);
}

/// Simple subsequence match score: lower is better, null for no match.
/// Prefers matches in the basename and shorter paths.
pub fn fuzzyScore(path: []const u8, query: []const u8) ?usize {
    var qi: usize = 0;
    var gaps: usize = 0;
    var last: ?usize = null;
    for (path, 0..) |c, i| {
        if (qi == query.len) break;
        if (std.ascii.toLower(c) == std.ascii.toLower(query[qi])) {
            if (last) |l| gaps += i - l - 1;
            last = i;
            qi += 1;
        }
    }
    if (qi != query.len) return null;
    const base = @import("ui.zig").basename(path);
    const in_base = std.ascii.findIgnoreCase(base, query) != null;
    return gaps * 4 + path.len + (if (in_base) @as(usize, 0) else 1000);
}

test fuzzyScore {
    try std.testing.expect(fuzzyScore("src/main.zig", "main") != null);
    try std.testing.expect(fuzzyScore("src/main.zig", "xyz") == null);
    try std.testing.expect(fuzzyScore("src/main.zig", "main").? < fuzzyScore("src/m/a/i/n.zig", "main").?);
}
