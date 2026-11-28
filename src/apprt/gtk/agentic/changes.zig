//! Changes page: live `git status`, per-file diff review, stage/unstage,
//! discard, commit (optionally with an agent-written message) and push.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const adw = @import("adw");

const ui = @import("ui.zig");
const proc = @import("proc.zig");
const Agentic = @import("main.zig").Agentic;

const alloc = ui.alloc;

pub const Entry = struct {
    /// Index (staged) status, porcelain X.
    x: u8,
    /// Worktree status, porcelain Y.
    y: u8,
    path: []const u8,
    orig: ?[]const u8 = null,

    pub fn untracked(self: Entry) bool {
        return self.x == '?' and self.y == '?';
    }
    pub fn staged(self: Entry) bool {
        return self.x != ' ' and self.x != '?' and self.x != '!';
    }
    pub fn unstaged(self: Entry) bool {
        return self.y != ' ' and self.y != '!';
    }
};

pub const Branch = struct {
    name: []const u8 = "",
    upstream: ?[]const u8 = null,
    ahead: u32 = 0,
    behind: u32 = 0,
};

pub const Status = struct {
    branch: Branch = .{},
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Status, a: std.mem.Allocator) void {
        self.entries.deinit(a);
    }
};

/// Parse `git status --porcelain=v1 -z -b` output. Slices point into `buf`.
pub fn parseStatus(a: std.mem.Allocator, buf: []const u8) !Status {
    var st: Status = .{};
    errdefer st.deinit(a);
    var it = std.mem.splitScalar(u8, buf, 0);
    while (it.next()) |rec| {
        if (rec.len < 3) continue;
        if (std.mem.startsWith(u8, rec, "## ")) {
            st.branch = parseBranch(rec[3..]);
            continue;
        }
        var e: Entry = .{ .x = rec[0], .y = rec[1], .path = rec[3..] };
        if (e.x == 'R' or e.x == 'C') e.orig = it.next();
        try st.entries.append(a, e);
    }
    return st;
}

fn parseBranch(s: []const u8) Branch {
    var b: Branch = .{};
    // "main...origin/main [ahead 1, behind 2]" or "No commits yet on main"
    var head = s;
    var rest: []const u8 = "";
    if (std.mem.indexOf(u8, s, " [")) |i| {
        head = s[0..i];
        rest = s[i + 2 ..];
    }
    if (std.mem.indexOf(u8, head, "...")) |i| {
        b.name = head[0..i];
        b.upstream = head[i + 3 ..];
    } else {
        b.name = head;
    }
    if (std.mem.indexOf(u8, rest, "ahead ")) |i| {
        b.ahead = leadingInt(rest[i + 6 ..]);
    }
    if (std.mem.indexOf(u8, rest, "behind ")) |i| {
        b.behind = leadingInt(rest[i + 7 ..]);
    }
    return b;
}

fn leadingInt(s: []const u8) u32 {
    var end: usize = 0;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    return std.fmt.parseInt(u32, s[0..end], 10) catch 0;
}

pub const Changes = struct {
    ag: *Agentic,
    root: *gtk.Box,
    stack: *gtk.Stack,
    summary: *gtk.Label,
    list: *gtk.Box,
    message: *gtk.Entry,
    commit_btn: *gtk.Button,
    push_btn: *gtk.Button,
    push_content: *adw.ButtonContent,
    /// Raw output of the last status, to avoid needless rebuilds.
    last: ?[]u8 = null,
    in_flight: bool = false,
    ahead: u32 = 0,

    pub fn create(ag: *Agentic) *Changes {
        const self = alloc.create(Changes) catch @panic("oom");
        const root = ui.vbox(0);

        // Commit card (Terax-style): message, summary, Commit / Push.
        const card = ui.vbox(8);
        ui.w(card).addCssClass("agentic-commit-card");
        const message = gtk.Entry.new();
        message.setPlaceholderText("Commit message");
        message.setIconFromIconName(.secondary, "agentic-sparkle-fill-symbolic");
        message.setIconTooltipText(.secondary, "Write message with Claude from the staged diff");
        ui.w(message).addCssClass("agentic-input");
        card.append(ui.w(message));
        const meta_row = ui.hbox(6);
        const summary = ui.meta("");
        ui.w(summary).addCssClass("agentic-tnum");
        ui.w(summary).setHexpand(1);
        meta_row.append(ui.w(summary));
        const review_all = ui.iconButton("agentic-diff-symbolic", "Review all changes (diff vs HEAD)");
        meta_row.append(ui.w(review_all));
        card.append(ui.w(meta_row));
        const brow = ui.hbox(6);
        brow.setHomogeneous(1);
        const commit_btn = ui.primaryButton("agentic-check-symbolic", "Commit");
        const push_btn = gtk.Button.new();
        const push_content = adw.ButtonContent.new();
        push_content.setIconName("agentic-upload-symbolic");
        push_content.setLabel("Push");
        push_btn.setChild(ui.w(push_content));
        ui.w(push_btn).addCssClass("agentic-secondary");
        brow.append(ui.w(commit_btn));
        brow.append(ui.w(push_btn));
        card.append(ui.w(brow));
        root.append(ui.w(card));

        const list = ui.vbox(0);
        const stack = gtk.Stack.new();
        _ = stack.addNamed(ui.w(ui.scrolled(list)), "list");
        _ = stack.addNamed(ui.w(ui.status("agentic-check-circle-fill-symbolic", "Working tree clean", "Changes made by you or your agents show up here live.")), "clean");
        _ = stack.addNamed(ui.w(ui.status("agentic-repo-symbolic", "Not a git repository", "Run git init or cd into a repository.")), "nogit");
        stack.setVisibleChildName("nogit");
        ui.w(stack).setVexpand(1);
        root.append(ui.w(stack));

        self.* = .{
            .ag = ag,
            .root = root,
            .stack = stack,
            .summary = summary,
            .list = list,
            .message = message,
            .commit_btn = commit_btn,
            .push_btn = push_btn,
            .push_content = push_content,
        };

        ui.onClickPtr(review_all, Changes, self, reviewAll);
        ui.onClickPtr(commit_btn, Changes, self, commit);
        ui.onClickPtr(push_btn, Changes, self, push);
        ui.onActivate(message, Changes, self, commit);
        _ = gtk.Entry.signals.icon_press.connect(message, *Changes, onIconPress, self, .{});
        return self;
    }

    pub fn destroy(self: *Changes) void {
        if (self.last) |l| alloc.free(l);
        alloc.destroy(self);
    }

    pub fn widget(self: *Changes) *gtk.Widget {
        return ui.w(self.root);
    }

    pub fn refresh(self: *Changes) void {
        if (self.in_flight) return;
        if (!self.ag.is_git) {
            self.stack.setVisibleChildName("nogit");
            self.ag.setBadge(.changes, 0);
            return;
        }
        const root = self.ag.root orelse return;
        self.in_flight = true;
        proc.run(Changes, self.ag.alive, root, &.{ "git", "status", "--porcelain=v1", "-z", "-b", "--untracked-files=all" }, null, self, onStatus);
    }

    fn onStatus(self: *Changes, r: proc.Result) void {
        self.in_flight = false;
        if (!r.ok) {
            self.stack.setVisibleChildName("nogit");
            return;
        }
        if (self.last) |l| {
            if (std.mem.eql(u8, l, r.stdout)) return;
            alloc.free(l);
        }
        self.last = alloc.dupe(u8, r.stdout) catch null;
        const buf = self.last orelse return;

        var st = parseStatus(alloc, buf) catch return;
        defer st.deinit(alloc);
        self.ahead = st.branch.ahead;

        var n_staged: usize = 0;
        var n_unstaged: usize = 0;
        for (st.entries.items) |e| {
            if (e.staged()) n_staged += 1;
            if (e.unstaged()) n_unstaged += 1;
        }

        var sb: [200]u8 = undefined;
        const upstream = st.branch.upstream orelse "no upstream";
        const summary = std.fmt.bufPrint(&sb, "{d} staged · {d} changed · {s} ↑{d} ↓{d}", .{
            n_staged, n_unstaged, upstream, st.branch.ahead, st.branch.behind,
        }) catch "";
        ui.setLabel(self.summary, summary);
        self.ag.setBadge(.changes, st.entries.items.len);
        {
            var pb: [32]u8 = undefined;
            const pl = if (st.branch.ahead > 0) std.fmt.bufPrintSentinel(&pb, "Push ↑{d}", .{st.branch.ahead}, 0) catch "Push" else "Push";
            self.push_content.setLabel(pl);
        }
        ui.w(self.commit_btn).setSensitive(@intFromBool(n_staged > 0));

        ui.clearBox(self.list);
        if (st.entries.items.len == 0) {
            self.stack.setVisibleChildName("clean");
            return;
        }
        self.stack.setVisibleChildName("list");

        if (n_staged > 0) {
            const sec = ui.section("Staged changes");
            sec.setCount(n_staged);
            ui.onClickPtr(sec.action("agentic-dash-symbolic", "Unstage all"), Changes, self, unstageAll);
            self.list.append(ui.w(sec.box));
            const lb = ui.listBox();
            for (st.entries.items) |e| if (e.staged()) lb.append(self.row(e, true));
            self.list.append(ui.w(lb));
        }
        if (n_unstaged > 0) {
            const sec = ui.section("Changes");
            sec.setCount(n_unstaged);
            ui.onClickPtr(sec.action("agentic-plus-symbolic", "Stage all"), Changes, self, stageAll);
            self.list.append(ui.w(sec.box));
            const lb = ui.listBox();
            for (st.entries.items) |e| if (e.unstaged()) lb.append(self.row(e, false));
            self.list.append(ui.w(lb));
        }
    }

    const RowAction = enum { diff, stage, unstage, discard, editor };
    const RowData = struct {
        ch: *Changes,
        path: [:0]u8,
        staged: bool,
        untracked: bool,
        action: RowAction,
        fn run(d: *@This()) void {
            d.ch.rowAction(d);
        }
        pub fn deinit(d: *@This()) void {
            alloc.free(d.path);
        }
    };

    fn row(self: *Changes, e: Entry, staged: bool) *gtk.Widget {
        const status_char: u8 = if (staged) e.x else if (e.untracked()) 'U' else e.y;
        const outer = ui.hbox(4);
        ui.w(outer).addCssClass("agentic-file-row");

        // icon + name + dir: click opens the diff.
        const main = ui.hbox(6);
        const img = gtk.Image.new();
        img.setPixelSize(14);
        ui.setFileIcon(img, ui.fileIcon(e.path, false));
        main.append(ui.w(img));
        const base = ui.labelZ(ui.basename(e.path));
        base.setEllipsize(.middle);
        if (status_char == 'D') ui.w(base).addCssClass("agentic-strike");
        main.append(ui.w(base));
        const dir = std.fs.path.dirname(e.path) orelse "";
        const dl = ui.meta(dir);
        dl.setEllipsize(.start);
        ui.w(dl).setHexpand(1);
        main.append(ui.w(dl));
        {
            const tip = ui.dupeZ(e.path);
            defer alloc.free(tip);
            ui.w(main).setTooltipText(tip);
        }
        const open = ui.rowButton(main);
        outer.append(ui.w(open));
        self.bind(open, e, staged, .diff);

        const hover = ui.hoverBox();
        if (!staged and status_char != 'D') {
            const ed = ui.iconButton("agentic-pencil-symbolic", "Open in editor");
            self.bind(ed, e, staged, .editor);
            hover.append(ui.w(ed));
        }
        if (staged) {
            const b = ui.iconButton("agentic-dash-symbolic", "Unstage");
            self.bind(b, e, staged, .unstage);
            hover.append(ui.w(b));
        } else {
            const d = ui.iconButton("agentic-undo-symbolic", "Discard changes");
            self.bind(d, e, staged, .discard);
            hover.append(ui.w(d));
            const b = ui.iconButton("agentic-plus-symbolic", "Stage");
            self.bind(b, e, staged, .stage);
            hover.append(ui.w(b));
        }
        outer.append(ui.w(hover));

        var cbuf: [2:0]u8 = .{ status_char, 0 };
        const badge = gtk.Label.new(&cbuf);
        ui.w(badge).addCssClass("agentic-status");
        ui.w(badge).addCssClass(switch (status_char) {
            'A', 'U' => "agentic-added",
            'D' => "agentic-deleted",
            'R', 'C' => "agentic-renamed",
            else => "agentic-modified",
        });
        ui.w(badge).setTooltipText(switch (status_char) {
            'A' => "Added",
            'U' => "Untracked",
            'D' => "Deleted",
            'R' => "Renamed",
            'C' => "Copied",
            else => "Modified",
        });
        outer.append(ui.w(badge));
        return ui.w(outer);
    }

    fn bind(self: *Changes, btn: *gtk.Button, e: Entry, staged: bool, action: RowAction) void {
        ui.onClick(btn, RowData, .{
            .ch = self,
            .path = ui.dupeZ(e.path),
            .staged = staged,
            .untracked = e.untracked(),
            .action = action,
        }, RowData.run);
    }

    fn rowAction(self: *Changes, d: *RowData) void {
        const root = self.ag.root orelse return;
        switch (d.action) {
            .diff => {
                const Ctx = DiffCtx;
                const ctx = Ctx.create(self, d.path, d.staged);
                if (d.untracked) {
                    proc.run(Ctx, self.ag.alive, root, &.{ "git", "diff", "--no-index", "--", "/dev/null", d.path }, null, ctx, Ctx.done);
                } else if (d.staged) {
                    proc.run(Ctx, self.ag.alive, root, &.{ "git", "diff", "--cached", "--", d.path }, null, ctx, Ctx.done);
                } else {
                    proc.run(Ctx, self.ag.alive, root, &.{ "git", "diff", "--", d.path }, null, ctx, Ctx.done);
                }
            },
            .stage => self.git(&.{ "git", "add", "--", d.path }),
            .unstage => self.git(&.{ "git", "restore", "--staged", "--", d.path }),
            .editor => {
                const full = std.fs.path.join(alloc, &.{ root, d.path }) catch return;
                defer alloc.free(full);
                self.ag.openInEditor(full);
            },
            .discard => self.confirmDiscard(d.path, d.untracked),
        }
    }

    /// Run a mutating git command, then refresh.
    fn git(self: *Changes, argv: []const []const u8) void {
        const root = self.ag.root orelse return;
        proc.run(Changes, self.ag.alive, root, argv, null, self, onMutated);
    }

    fn onMutated(self: *Changes, r: proc.Result) void {
        if (!r.ok) {
            const msg = std.mem.trim(u8, if (r.stderr.len > 0) r.stderr else r.stdout, " \n");
            self.ag.toast(if (msg.len > 0) firstLine(msg) else "git command failed");
        }
        self.refresh();
    }

    fn reviewAll(self: *Changes) void {
        const root = self.ag.root orelse return;
        const ctx = DiffCtx.create(self, "All changes", false);
        ctx.chip = "vs HEAD";
        proc.run(DiffCtx, self.ag.alive, root, &.{ "git", "diff", "HEAD", "--stat", "--patch" }, null, ctx, DiffCtx.done);
    }

    pub fn reviewAllPublic(self: *Changes) void {
        self.reviewAll();
    }

    fn stageAll(self: *Changes) void {
        self.git(&.{ "git", "add", "-A" });
    }

    fn unstageAll(self: *Changes) void {
        self.git(&.{ "git", "reset", "-q" });
    }

    fn commit(self: *Changes) void {
        const msg = ui.editableText(self.message);
        if (std.mem.trim(u8, msg, " \t").len == 0) {
            self.ag.toast("Enter a commit message");
            return;
        }
        const root = self.ag.root orelse return;
        const copy = alloc.dupe(u8, msg) catch return;
        defer alloc.free(copy);
        proc.run(Changes, self.ag.alive, root, &.{ "git", "commit", "-F", "-" }, copy, self, onCommitted);
    }

    fn onCommitted(self: *Changes, r: proc.Result) void {
        if (r.ok) {
            ui.setEditableText(self.message, "");
            self.ag.toast(firstLine(std.mem.trim(u8, r.stdout, " \n")));
        } else {
            const msg = std.mem.trim(u8, if (r.stderr.len > 0) r.stderr else r.stdout, " \n");
            self.ag.toast(if (msg.len > 0) firstLine(msg) else "Commit failed");
        }
        self.refresh();
    }

    fn push(self: *Changes) void {
        const root = self.ag.root orelse return;
        self.ag.toast("Pushing…");
        proc.run(Changes, self.ag.alive, root, &.{ "git", "push" }, null, self, onPushed);
    }

    fn onPushed(self: *Changes, r: proc.Result) void {
        if (r.ok) {
            self.ag.toast("Pushed");
        } else if (std.mem.indexOf(u8, r.stderr, "no upstream") != null or
            std.mem.indexOf(u8, r.stderr, "set-upstream") != null)
        {
            // First push of a branch: set upstream.
            const root = self.ag.root orelse return;
            const branch = self.ag.branch orelse return;
            proc.run(Changes, self.ag.alive, root, &.{ "git", "push", "-u", "origin", branch }, null, self, onPushed);
            return;
        } else {
            self.ag.toast(firstLine(std.mem.trim(u8, r.stderr, " \n")));
        }
        self.refresh();
    }

    fn onIconPress(_: *gtk.Entry, _: gtk.EntryIconPosition, self: *Changes) callconv(.c) void {
        self.generateMessage();
    }

    const commit_prompt = "Write a git commit message for the staged diff below. Use a short imperative subject line (max 72 chars), optionally followed by a blank line and a brief body. Output only the message, no code fences or commentary.";

    /// Ask a headless agent for a commit message from the staged diff:
    /// Claude Code (`claude -p`, diff on stdin) or the Antigravity CLI
    /// (`agy -p`, diff in the prompt).
    fn generateMessage(self: *Changes) void {
        if (!proc.have("claude") and !proc.have("agy")) {
            self.ag.toast("Install Claude Code (claude) or the Antigravity CLI (agy) to generate messages");
            return;
        }
        const root = self.ag.root orelse return;
        self.message.setPlaceholderText(if (proc.have("claude")) "Asking Claude…" else "Asking Antigravity…");
        proc.run(Changes, self.ag.alive, root, &.{ "git", "diff", "--cached", "--stat", "--patch", "--no-color" }, null, self, onStagedDiff);
    }

    fn onStagedDiff(self: *Changes, r: proc.Result) void {
        const root = self.ag.root orelse return;
        if (std.mem.trim(u8, r.stdout, " \n").len == 0) {
            self.message.setPlaceholderText("Commit message");
            self.ag.toast("Stage some changes first");
            return;
        }
        if (proc.have("claude")) {
            const limit = @min(r.stdout.len, 120_000);
            proc.run(Changes, self.ag.alive, root, &.{ "claude", "-p", commit_prompt }, r.stdout[0..limit], self, onMessage);
            return;
        }
        // A single argv string is limited to 128 KiB on Linux.
        const limit = @min(r.stdout.len, 100_000);
        const prompt = std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ commit_prompt, r.stdout[0..limit] }) catch return;
        defer alloc.free(prompt);
        proc.run(Changes, self.ag.alive, root, &.{ "agy", "-p", prompt, "--output-format", "text", "--print-timeout", "90s" }, null, self, onMessage);
    }

    fn onMessage(self: *Changes, r: proc.Result) void {
        self.message.setPlaceholderText("Commit message");
        if (!r.ok) {
            self.ag.toast("The agent could not generate a message");
            return;
        }
        // Entries are single-line: keep the subject, the body goes via -F
        // only if typed; most agents produce a good subject anyway.
        const msg = std.mem.trim(u8, r.stdout, " \n`");
        ui.setEditableText(self.message, firstLine(msg));
        _ = ui.w(self.message).grabFocus();
    }

    fn confirmDiscard(self: *Changes, path: []const u8, untracked: bool) void {
        const body = ui.fmtZ("{s} will be {s}. This cannot be undone from Ghostty.", .{
            path, if (untracked) "moved to the trash" else "restored to the last commit",
        });
        defer alloc.free(body);
        const dialog = adw.AlertDialog.new("Discard changes?", body);
        dialog.addResponse("cancel", "Cancel");
        dialog.addResponse("discard", "Discard");
        dialog.setResponseAppearance("discard", .destructive);
        dialog.setDefaultResponse("cancel");
        dialog.setCloseResponse("cancel");

        const Ctx = struct {
            ch: *Changes,
            alive: *proc.Alive,
            path: [:0]u8,
            untracked: bool,
            fn done(src: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
                const c: *@This() = @ptrCast(@alignCast(data.?));
                defer {
                    alloc.free(c.path);
                    c.alive.unref();
                    alloc.destroy(c);
                }
                const dlg: *adw.AlertDialog = @ptrCast(src.?);
                const resp = std.mem.span(dlg.chooseFinish(res));
                if (!c.alive.alive or !std.mem.eql(u8, resp, "discard")) return;
                const root = c.ch.ag.root orelse return;
                if (c.untracked) {
                    const full = std.fs.path.joinZ(alloc, &.{ root, c.path }) catch return;
                    defer alloc.free(full);
                    const f = gio.File.newForPath(full);
                    defer f.unref();
                    _ = f.trash(null, null);
                    c.ch.refresh();
                } else {
                    c.ch.git(&.{ "git", "restore", "--worktree", "--", c.path });
                }
            }
        };
        const ctx = alloc.create(Ctx) catch return;
        ctx.* = .{ .ch = self, .alive = self.ag.alive.ref(), .path = ui.dupeZ(path), .untracked = untracked };
        dialog.choose(ui.w(self.root), null, Ctx.done, ctx);
    }
};

/// Context for an async diff request.
const DiffCtx = struct {
    ch: *Changes,
    title: [:0]u8,
    staged: bool,
    chip: ?[]const u8 = null,

    fn create(ch: *Changes, title: []const u8, staged: bool) *DiffCtx {
        const c = alloc.create(DiffCtx) catch @panic("oom");
        c.* = .{ .ch = ch, .title = ui.dupeZ(title), .staged = staged };
        return c;
    }

    fn done(self: *DiffCtx, r: proc.Result) void {
        defer {
            alloc.free(self.title);
            alloc.destroy(self);
        }
        const root = self.ch.ag.root orelse return;
        const file = if (std.mem.eql(u8, self.title, "All changes")) null else std.fs.path.join(alloc, &.{ root, self.title }) catch null;
        defer if (file) |f| alloc.free(f);
        self.ch.ag.review.showDiff(
            self.title,
            self.chip orelse if (self.staged) "Staged" else "Working tree",
            r.stdout,
            file,
        );
    }
};

fn firstLine(s: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, s, '\n')) |i| s[0..i] else s;
}

test parseStatus {
    const a = std.testing.allocator;
    const out = "## main...origin/main [ahead 2, behind 1]\x00 M src/a.zig\x00A  new.txt\x00R  b.zig\x00old/b.zig\x00?? untracked.md\x00";
    var st = try parseStatus(a, out);
    defer st.deinit(a);
    try std.testing.expectEqualStrings("main", st.branch.name);
    try std.testing.expectEqualStrings("origin/main", st.branch.upstream.?);
    try std.testing.expectEqual(@as(u32, 2), st.branch.ahead);
    try std.testing.expectEqual(@as(u32, 1), st.branch.behind);
    try std.testing.expectEqual(@as(usize, 4), st.entries.items.len);
    try std.testing.expect(st.entries.items[0].unstaged());
    try std.testing.expect(!st.entries.items[0].staged());
    try std.testing.expect(st.entries.items[1].staged());
    try std.testing.expectEqualStrings("old/b.zig", st.entries.items[2].orig.?);
    try std.testing.expect(st.entries.items[3].untracked());
    try std.testing.expect(st.entries.items[3].unstaged());
}
