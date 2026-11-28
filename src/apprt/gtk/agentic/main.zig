//! Agentic workspace: per-window controller that owns the sidebar
//! (Agents, Files, Changes, GitHub, Usage) and the side pane (Review,
//! Browser), and follows the working directory of the focused terminal.
const std = @import("std");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const adw = @import("adw");

const ui = @import("ui.zig");
const proc = @import("proc.zig");
const Review = @import("review.zig").Review;
const Browser = @import("browser.zig").Browser;
const Files = @import("files.zig").Files;
const Changes = @import("changes.zig").Changes;
const GitHub = @import("github.zig").GitHub;
const Agents = @import("agents.zig").Agents;
const Usage = @import("usage.zig").Usage;
const Profile = @import("profile.zig").Profile;

const Window = @import("../class/window.zig").Window;
const Surface = @import("../class/surface.zig").Surface;
const Tab = @import("../class/tab.zig").Tab;
const Config = @import("../class/config.zig").Config;
const CoreConfig = @import("../../../config.zig").Config;

pub const browser = @import("browser.zig");

const alloc = ui.alloc;
const log = std.log.scoped(.agentic);

pub const PaneKind = enum { review, browser };

pub const Page = enum {
    agents,
    files,
    changes,
    github,
    usage,

    pub fn name(self: Page) [:0]const u8 {
        return @tagName(self);
    }

    fn title(self: Page) [:0]const u8 {
        return switch (self) {
            .agents => "Agents & tabs",
            .files => "Files",
            .changes => "Source control",
            .github => "GitHub",
            .usage => "Usage",
        };
    }

    fn icon(self: Page) [:0]const u8 {
        return switch (self) {
            .agents => "agentic-hubot-symbolic",
            .files => "agentic-file-directory-symbolic",
            .changes => "agentic-git-branch-symbolic",
            .github => "agentic-git-pull-request-symbolic",
            .usage => "agentic-graph-symbolic",
        };
    }
};

/// Bottom status bar widgets.
const StatusBar = struct {
    crumbs: *gtk.Label,
    branch_btn: *gtk.Widget,
    branch: *gtk.Label,
    adds: *gtk.Label,
    dels: *gtk.Label,
    working: *gtk.Widget,
    working_l: *gtk.Label,
    attention: *gtk.Widget,
    attention_l: *gtk.Label,
    idle: *gtk.Widget,
    idle_l: *gtk.Label,
    usage_btn: *gtk.Widget,
    usage: *gtk.Label,
};

/// Commands understood by `Agentic.command`, used by the `agentic:<cmd>`
/// keybind action and the window actions.
pub const Command = enum {
    sidebar,
    browser,
    review,
    pane,
    agents,
    files,
    changes,
    github,
    usage,
    @"new-agent",
    refresh,
};

/// Sidebar width when it floats over the terminal (overlay mode).
const overlay_sidebar_width = 320;

pub const Agentic = struct {
    window: *Window,
    alive: *proc.Alive,

    /// Working directory of the active terminal.
    cwd: ?[:0]u8 = null,
    /// Project root: git toplevel of `cwd`, or `cwd` itself.
    root: ?[:0]u8 = null,
    is_git: bool = false,
    branch: ?[:0]u8 = null,

    split: *adw.OverlaySplitView,
    paned: *gtk.Paned,
    pane_slot: *adw.Bin,

    status_slot: *adw.Bin,
    profile_slot: *adw.Bin,

    sidebar: *gtk.Box,
    project_label: *gtk.Label,
    branch_label: *gtk.Label,
    branch_row: *gtk.Widget,
    diff_adds: *gtk.Label,
    diff_dels: *gtk.Label,
    view_stack: *adw.ViewStack,
    activity: std.EnumArray(Page, *gtk.ToggleButton),
    badges: std.EnumArray(Page, *gtk.Label),
    syncing_activity: bool = false,
    status: StatusBar,
    /// `git diff HEAD --shortstat` of the project.
    diffstat: Shortstat = .{},

    pane: *gtk.Box,
    pane_stack: *gtk.Stack,
    pane_positioned: bool = false,

    review: *Review,
    web: *Browser,
    files: *Files,
    changes: *Changes,
    github: *GitHub,
    agents: *Agents,
    usage: *Usage,
    profile: *Profile,

    timer: c_uint = 0,

    /// Sidebar placement (`agentic-sidebar-mode`). While `sidebar_guard`
    /// is set, show-sidebar changes come from us and are ignored.
    sidebar_guard: bool = false,
    /// How much the window was widened for the sidebar (expand mode).
    sidebar_grew_by: c_int = 0,
    /// Split width before widening, to measure the actual growth.
    sidebar_base_width: c_int = 0,
    sidebar_pending: enum { none, show, shrink } = .none,
    sidebar_target: c_int = 0,
    sidebar_deadline: i64 = 0,
    sidebar_tick: c_uint = 0,
    /// The template's max sidebar width (side-by-side mode).
    sidebar_max_width: f64 = 420,
    ticks: u64 = 0,

    /// Create the agentic workspace for a window. `split`, `paned` and
    /// `pane_slot` come from the window template.
    pub fn create(
        window: *Window,
        split: *adw.OverlaySplitView,
        paned: *gtk.Paned,
        pane_slot: *adw.Bin,
        status_slot: *adw.Bin,
        profile_slot: *adw.Bin,
    ) *Agentic {
        const self = alloc.create(Agentic) catch @panic("oom");
        self.* = .{
            .window = window,
            .alive = proc.Alive.create(),
            .split = split,
            .paned = paned,
            .pane_slot = pane_slot,
            .status_slot = status_slot,
            .profile_slot = profile_slot,
            .sidebar = undefined,
            .project_label = undefined,
            .branch_label = undefined,
            .branch_row = undefined,
            .diff_adds = undefined,
            .diff_dels = undefined,
            .view_stack = undefined,
            .activity = undefined,
            .badges = undefined,
            .status = undefined,
            .pane = undefined,
            .pane_stack = undefined,
            .review = undefined,
            .web = undefined,
            .files = undefined,
            .changes = undefined,
            .github = undefined,
            .agents = undefined,
            .usage = undefined,
            .profile = undefined,
        };

        installCss(window);
        self.sidebar_max_width = split.getMaxSidebarWidth();
        if (window.getConfig()) |c| {
            if (c.get().@"agentic-chrome") ui.w(window).addCssClass("agentic-chrome");
        }
        self.buildPane();
        self.buildSidebar();
        self.buildStatusBar();
        self.profile = Profile.create(self);
        profile_slot.setChild(self.profile.widget());

        _ = gobject.Object.signals.notify.connect(
            split,
            *Agentic,
            onSidebarShown,
            self,
            .{ .detail = "show-sidebar" },
        );
        _ = gobject.Object.signals.notify.connect(
            self.view_stack,
            *Agentic,
            onPageChanged,
            self,
            .{ .detail = "visible-child-name" },
        );

        self.timer = glib.timeoutAdd(1000, onTick, self);
        @import("snapshot.zig").maybeStart(self);
        return self;
    }

    /// Load the workspace stylesheet (`agentic/style.css`, served from the
    /// gresource as `agentic.css`) once per process, next to libadwaita's
    /// automatically loaded `style.css`.
    fn installCss(window: *Window) void {
        const S = struct {
            var installed = false;
        };
        if (S.installed) return;
        S.installed = true;
        const app = gio.Application.getDefault() orelse return;
        const base = app.getResourceBasePath() orelse return;
        const path = ui.fmtZ("{s}/agentic.css", .{std.mem.span(base)});
        defer alloc.free(path);
        const provider = gtk.CssProvider.new();
        provider.loadFromResource(path);
        gtk.StyleContext.addProviderForDisplay(
            ui.w(window).getDisplay(),
            provider.as(gtk.StyleProvider),
            gtk.STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
    }

    pub fn destroy(self: *Agentic) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        if (self.sidebar_tick != 0) ui.w(self.split).removeTickCallback(self.sidebar_tick);
        self.sidebar_tick = 0;
        self.alive.kill();
        self.review.destroy();
        self.web.destroy();
        self.files.destroy();
        self.changes.destroy();
        self.github.destroy();
        self.agents.destroy();
        self.usage.destroy();
        self.profile.destroy();
        ui.freeOpt(self.cwd);
        ui.freeOpt(self.root);
        ui.freeOpt(self.branch);
        alloc.destroy(self);
    }

    // ---------------------------------------------------------------
    // Layout

    fn buildSidebar(self: *Agentic) void {
        const box = ui.vbox(0);
        ui.w(box).addCssClass("agentic-sidebar");
        ui.w(box).setSizeRequest(280, -1);

        // Project header: repo name, branch and diff stats.
        const header = ui.hbox(8);
        ui.w(header).addCssClass("agentic-sidebar-header");
        const repo_icon = ui.image("agentic-repo-symbolic", 16);
        ui.w(repo_icon).addCssClass("agentic-project-icon");
        ui.w(repo_icon).setValign(.start);
        header.append(ui.w(repo_icon));
        const titles = ui.vbox(2);
        ui.w(titles).setHexpand(1);
        self.project_label = ui.label("No project");
        ui.w(self.project_label).addCssClass("agentic-project");
        titles.append(ui.w(self.project_label));
        const brow = ui.hbox(4);
        brow.append(ui.w(ui.image("agentic-git-branch-symbolic", 12)));
        self.branch_label = ui.mono("");
        brow.append(ui.w(self.branch_label));
        self.diff_adds = ui.mono("");
        ui.w(self.diff_adds).addCssClass("agentic-add-text");
        self.diff_dels = ui.mono("");
        ui.w(self.diff_dels).addCssClass("agentic-del-text");
        brow.append(ui.w(self.diff_adds));
        brow.append(ui.w(self.diff_dels));
        ui.w(brow).addCssClass("agentic-branch-row");
        ui.w(brow).setVisible(0);
        self.branch_row = ui.w(brow);
        titles.append(ui.w(brow));
        header.append(ui.w(titles));
        const refresh = ui.iconButton("agentic-sync-symbolic", "Refresh");
        ui.w(refresh).setValign(.start);
        ui.onClickPtr(refresh, Agentic, self, refreshAll);
        header.append(ui.w(refresh));
        box.append(ui.w(header));

        const stack = adw.ViewStack.new();
        ui.w(stack).setVexpand(1);
        self.view_stack = stack;
        box.append(ui.w(stack));

        self.agents = Agents.create(self);
        self.files = Files.create(self);
        self.changes = Changes.create(self);
        self.github = GitHub.create(self);
        self.usage = Usage.create(self);

        _ = stack.addTitled(self.agents.widget(), "agents", "Agents");
        _ = stack.addTitled(self.files.widget(), "files", "Files");
        _ = stack.addTitled(self.changes.widget(), "changes", "Changes");
        _ = stack.addTitled(self.github.widget(), "github", "GitHub");
        _ = stack.addTitled(self.usage.widget(), "usage", "Usage");

        // Activity bar (bottom): one toggle per page, with a count badge.
        const bar = ui.hbox(2);
        ui.w(bar).addCssClass("agentic-activity");
        bar.setHomogeneous(1);
        var group: ?*gtk.ToggleButton = null;
        inline for (comptime std.enums.values(Page)) |page| {
            const t = gtk.ToggleButton.new();
            ui.w(t).setTooltipText(page.title());
            ui.w(t).setFocusOnClick(0);
            ui.w(t).addCssClass("flat");
            const ov = gtk.Overlay.new();
            const img = ui.image(page.icon(), 16);
            ov.setChild(ui.w(img));
            const badge = ui.label("");
            ui.w(badge).addCssClass("agentic-activity-badge");
            ui.w(badge).setHalign(.end);
            ui.w(badge).setValign(.start);
            ui.w(badge).setVisible(0);
            ov.addOverlay(ui.w(badge));
            t.as(gtk.Button).setChild(ui.w(ov));
            if (group) |g| t.setGroup(g) else group = t;
            if (page == .agents) t.setActive(1);
            const Data = struct {
                a: *Agentic,
                fn toggled(btn: *gtk.ToggleButton, d: *Agentic) callconv(.c) void {
                    if (btn.getActive() == 0 or d.syncing_activity) return;
                    d.view_stack.setVisibleChildName(page.name());
                }
            };
            _ = gtk.ToggleButton.signals.toggled.connect(t, *Agentic, Data.toggled, self, .{});
            self.activity.set(page, t);
            self.badges.set(page, badge);
            bar.append(ui.w(t));
        }
        box.append(ui.w(bar));

        self.sidebar = box;
        self.split.setSidebar(ui.w(box));
    }

    fn buildStatusBar(self: *Agentic) void {
        const bar = ui.hbox(2);
        ui.w(bar).addCssClass("agentic-statusbar");

        const Go = struct {
            a: *Agentic,
            page: ?Page = null,
            pane: ?PaneKind = null,
            fn go(d: *@This()) void {
                if (d.page) |p| d.a.showPage(p);
                if (d.pane) |p| d.a.togglePane(p);
            }
        };

        // cwd breadcrumbs
        const crumbs_box = ui.hbox(6);
        crumbs_box.append(ui.w(ui.image("agentic-home-symbolic", 12)));
        const crumbs = ui.label("");
        crumbs.setEllipsize(.start);
        crumbs.setMaxWidthChars(48);
        crumbs_box.append(ui.w(crumbs));
        const crumbs_btn = ui.rowButton(crumbs_box);
        ui.w(crumbs_btn).setHexpand(0);
        ui.w(crumbs_btn).setTooltipText("Browse files");
        ui.onClick(crumbs_btn, Go, .{ .a = self, .page = .files }, Go.go);
        bar.append(ui.w(crumbs_btn));

        // branch + diff stats
        const bbox = ui.hbox(5);
        bbox.append(ui.w(ui.image("agentic-git-branch-symbolic", 12)));
        const branch = ui.label("");
        bbox.append(ui.w(branch));
        const adds = ui.label("");
        ui.w(adds).addCssClass("agentic-add-text");
        const dels = ui.label("");
        ui.w(dels).addCssClass("agentic-del-text");
        bbox.append(ui.w(adds));
        bbox.append(ui.w(dels));
        const branch_btn = ui.rowButton(bbox);
        ui.w(branch_btn).setHexpand(0);
        ui.w(branch_btn).setTooltipText("Source control");
        ui.onClick(branch_btn, Go, .{ .a = self, .page = .changes }, Go.go);
        bar.append(ui.w(branch_btn));

        bar.append(ui.spacer());

        // agent state summary
        const agents_box = ui.hbox(10);
        const mk = struct {
            fn dot(parent: *gtk.Box, class: [:0]const u8) struct { *gtk.Widget, *gtk.Label } {
                const b = ui.hbox(5);
                const d = ui.label("●");
                ui.w(d).addCssClass(class);
                b.append(ui.w(d));
                const l = ui.label("");
                b.append(ui.w(l));
                ui.w(b).setVisible(0);
                parent.append(ui.w(b));
                return .{ ui.w(b), l };
            }
        };
        const working, const working_l = mk.dot(agents_box, "agentic-dot-working");
        const attention, const attention_l = mk.dot(agents_box, "agentic-dot-attention");
        const idle, const idle_l = mk.dot(agents_box, "agentic-dot-idle");
        const agents_btn = ui.rowButton(agents_box);
        ui.w(agents_btn).setHexpand(0);
        ui.w(agents_btn).setTooltipText("Agents");
        ui.onClick(agents_btn, Go, .{ .a = self, .page = .agents }, Go.go);
        bar.append(ui.w(agents_btn));

        // spend today
        const ubox = ui.hbox(5);
        ubox.append(ui.w(ui.image("agentic-graph-symbolic", 12)));
        const usage = ui.label("");
        ubox.append(ui.w(usage));
        const usage_btn = ui.rowButton(ubox);
        ui.w(usage_btn).setHexpand(0);
        ui.w(usage_btn).setTooltipText("Claude Code spend today (API list prices)");
        ui.w(usage_btn).setVisible(0);
        ui.onClick(usage_btn, Go, .{ .a = self, .page = .usage }, Go.go);
        bar.append(ui.w(usage_btn));

        const review_btn = ui.iconButton("agentic-code-review-symbolic", "Review pane");
        ui.onClick(review_btn, Go, .{ .a = self, .pane = .review }, Go.go);
        bar.append(ui.w(review_btn));
        const browser_btn = ui.iconButton("agentic-globe-symbolic", "Browser pane");
        ui.onClick(browser_btn, Go, .{ .a = self, .pane = .browser }, Go.go);
        bar.append(ui.w(browser_btn));

        self.status = .{
            .crumbs = crumbs,
            .branch_btn = ui.w(branch_btn),
            .branch = branch,
            .adds = adds,
            .dels = dels,
            .working = working,
            .working_l = working_l,
            .attention = attention,
            .attention_l = attention_l,
            .idle = idle,
            .idle_l = idle_l,
            .usage_btn = ui.w(usage_btn),
            .usage = usage,
        };
        ui.w(branch_btn).setVisible(0);
        self.status_slot.setChild(ui.w(bar));
    }

    fn updateStatusBar(self: *Agentic) void {
        const st = &self.status;
        // Breadcrumbs: ~ › dir › dir
        if (self.cwd) |cwd| {
            var buf: [512]u8 = undefined;
            ui.setLabel(st.crumbs, breadcrumbs(&buf, cwd, std.c.getenv("HOME")));
            ui.w(st.crumbs).setTooltipText(cwd);
        }

        ui.w(st.branch_btn).setVisible(@intFromBool(self.branch != null));
        if (self.branch) |b| ui.setLabel(st.branch, b);
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        const ds = self.diffstat;
        const adds = if (ds.insertions > 0) std.fmt.bufPrint(&b1, "+{d}", .{ds.insertions}) catch "" else "";
        const dels = if (ds.deletions > 0) std.fmt.bufPrint(&b2, "−{d}", .{ds.deletions}) catch "" else "";
        for ([_]*gtk.Label{ st.adds, self.diff_adds }) |l| {
            ui.setLabel(l, adds);
            ui.w(l).setVisible(@intFromBool(adds.len > 0));
        }
        for ([_]*gtk.Label{ st.dels, self.diff_dels }) |l| {
            ui.setLabel(l, dels);
            ui.w(l).setVisible(@intFromBool(dels.len > 0));
        }

        const c = self.agents.counts();
        const rows = [_]struct { *gtk.Widget, *gtk.Label, usize, []const u8 }{
            .{ st.working, st.working_l, c.working, "working" },
            .{ st.attention, st.attention_l, c.attention, "needs input" },
            .{ st.idle, st.idle_l, c.idle, "idle" },
        };
        for (rows) |r| {
            const box, const l, const n, const what = r;
            ui.w(box).setVisible(@intFromBool(n > 0));
            var buf: [48]u8 = undefined;
            ui.setLabel(l, std.fmt.bufPrint(&buf, "{d} {s}", .{ n, what }) catch "");
        }

        if (self.usage.todayCost()) |cost| {
            var buf: [48]u8 = undefined;
            ui.setLabel(st.usage, std.fmt.bufPrint(&buf, "${d:.2} today", .{cost}) catch "");
            ui.w(st.usage_btn).setVisible(1);
        }
    }

    fn refreshDiffstat(self: *Agentic) void {
        if (!self.is_git) {
            self.diffstat = .{};
            return;
        }
        const root = self.root orelse return;
        proc.run(Agentic, self.alive, root, &.{ "git", "diff", "HEAD", "--shortstat" }, null, self, onDiffstat);
    }

    fn onDiffstat(self: *Agentic, r: proc.Result) void {
        self.diffstat = if (r.ok) parseShortstat(r.stdout) else .{};
        self.updateStatusBar();
    }

    fn buildPane(self: *Agentic) void {
        const box = ui.vbox(0);
        ui.w(box).addCssClass("agentic-pane");
        ui.w(box).setSizeRequest(320, -1);

        const bar = ui.hbox(6);
        ui.w(bar).addCssClass("agentic-pane-header");
        const stack = gtk.Stack.new();
        stack.setTransitionType(.crossfade);
        ui.w(stack).setVexpand(1);
        const switcher = gtk.StackSwitcher.new();
        switcher.setStack(stack);
        ui.w(switcher).addCssClass("agentic-segmented");
        bar.append(ui.w(switcher));
        bar.append(ui.spacer());
        const close = ui.iconButton("agentic-x-symbolic", "Close pane");
        ui.onClickPtr(close, Agentic, self, hidePane);
        bar.append(ui.w(close));
        box.append(ui.w(bar));
        box.append(ui.w(stack));

        self.review = Review.create(self);
        self.web = Browser.create(self);
        _ = stack.addTitled(self.review.widget(), "review", "Review");
        _ = stack.addTitled(self.web.widget(), "browser", "Browser");

        self.pane = box;
        self.pane_stack = stack;
        self.pane_slot.setChild(ui.w(box));
    }

    // ---------------------------------------------------------------
    // Visibility

    pub fn toggleSidebar(self: *Agentic) void {
        const shown = self.split.getShowSidebar() != 0;
        self.split.setShowSidebar(@intFromBool(!shown));
    }

    pub fn showPage(self: *Agentic, page: Page) void {
        self.split.setShowSidebar(1);
        self.view_stack.setVisibleChildName(page.name());
    }

    pub fn showPane(self: *Agentic, kind: PaneKind) void {
        self.pane_stack.setVisibleChildName(@tagName(kind));
        if (ui.w(self.pane_slot).getVisible() == 0) {
            ui.w(self.pane_slot).setVisible(1);
        }
        if (!self.pane_positioned) {
            self.pane_positioned = true;
            const width = ui.w(self.paned).getWidth();
            if (width > 0) self.paned.setPosition(@divTrunc(width * 11, 20));
        }
    }

    pub fn hidePane(self: *Agentic) void {
        ui.w(self.pane_slot).setVisible(0);
        // Return focus to the terminal.
        if (self.window.getActiveSurface()) |s| s.grabFocus();
    }

    pub fn togglePane(self: *Agentic, kind: PaneKind) void {
        const visible = ui.w(self.pane_slot).getVisible() != 0;
        const current = std.mem.span(self.pane_stack.getVisibleChildName() orelse "");
        if (visible and std.mem.eql(u8, current, @tagName(kind))) {
            self.hidePane();
        } else {
            self.showPane(kind);
        }
    }

    /// Execute a named command (from a keybind or menu).
    pub fn command(self: *Agentic, name: []const u8) bool {
        const cmd = std.meta.stringToEnum(Command, name) orelse {
            log.warn("unknown agentic command: {s}", .{name});
            return false;
        };
        switch (cmd) {
            .sidebar => self.toggleSidebar(),
            .browser => self.togglePane(.browser),
            .review => self.togglePane(.review),
            .pane => if (ui.w(self.pane_slot).getVisible() != 0) self.hidePane() else self.showPane(.review),
            .agents => self.showPage(.agents),
            .files => self.showPage(.files),
            .changes => self.showPage(.changes),
            .github => self.showPage(.github),
            .usage => self.showPage(.usage),
            .@"new-agent" => self.agents.launchDefault(),
            .refresh => self.refreshAll(),
        }
        return true;
    }

    pub fn openUrl(self: *Agentic, url: []const u8) void {
        self.web.open(url);
    }

    // ---------------------------------------------------------------
    // Terminal integration

    pub fn config(self: *Agentic) ?*Config {
        return self.window.getConfig();
    }

    /// Open a new tab running `cmd` (through the shell) in `cwd`.
    pub fn newTab(self: *Agentic, cmd: ?[]const u8, cwd: ?[]const u8, title: ?[]const u8) ?*adw.TabPage {
        const cmd_z = if (cmd) |c| ui.dupeZ(c) else null;
        defer ui.freeOpt(cmd_z);
        const cwd_z = if (cwd) |c| ui.dupeZ(c) else null;
        defer ui.freeOpt(cwd_z);
        const title_z = if (title) |t| ui.dupeZ(t) else null;
        defer ui.freeOpt(title_z);
        return self.window.agenticNewTab(cmd_z, cwd_z, title_z);
    }

    /// Open a split to the right of the active terminal running `cmd`.
    pub fn newSplit(self: *Agentic, cmd: []const u8, cwd: ?[]const u8) void {
        const cmd_z = ui.dupeZ(cmd);
        defer alloc.free(cmd_z);
        const cwd_z = if (cwd) |c| ui.dupeZ(c) else null;
        defer ui.freeOpt(cwd_z);
        if (!self.window.agenticNewSplit(cmd_z, cwd_z)) {
            _ = self.newTab(cmd, cwd, null);
        }
    }

    pub fn openInEditor(self: *Agentic, path: []const u8) void {
        const editor = editorCommand();
        const quoted = ui.shellQuote(alloc, path) catch return;
        defer alloc.free(quoted);
        const cmd = std.fmt.allocPrint(alloc, "{s} {s}", .{ editor, quoted }) catch return;
        defer alloc.free(cmd);
        self.newSplit(cmd, self.root);
    }

    /// Type text into the active terminal (bracketed-paste aware).
    pub fn insertText(self: *Agentic, text: []const u8) void {
        const surface = self.window.getActiveSurface() orelse return;
        const core = surface.core() orelse return;
        core.textCallback(text) catch |err| {
            log.warn("unable to insert text: {}", .{err});
            return;
        };
        surface.grabFocus();
    }

    pub fn toast(self: *Agentic, msg: []const u8) void {
        const z = ui.dupeZ(msg);
        defer alloc.free(z);
        self.window.agenticToast(z);
    }

    // ---------------------------------------------------------------
    // Project tracking

    fn onTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Agentic = @ptrCast(@alignCast(data.?));
        self.ticks += 1;
        self.syncCwd();
        self.agents.tick();
        if (self.ticks % 5 == 1) self.refreshDiffstat();
        // Warm the usage report for the status bar, then keep it fresh.
        if (self.ticks == 6 or self.ticks % 300 == 0) self.usage.ensureLoaded();
        self.updateStatusBar();
        const sidebar_open = self.split.getShowSidebar() != 0;
        if (sidebar_open and self.ticks % 3 == 0) {
            const page = std.mem.span(self.view_stack.getVisibleChildName() orelse "");
            if (std.mem.eql(u8, page, "changes")) self.changes.refresh();
        }
        return 1;
    }

    fn syncCwd(self: *Agentic) void {
        const surface = self.window.getActiveSurface() orelse return;
        const pwd = surface.getPwd() orelse return;
        if (self.cwd) |cur| if (std.mem.eql(u8, cur, pwd)) return;
        ui.freeOpt(self.cwd);
        self.cwd = ui.dupeZ(pwd);
        proc.run(Agentic, self.alive, pwd, &.{ "git", "rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD" }, null, self, onRootResolved);
    }

    fn onRootResolved(self: *Agentic, r: proc.Result) void {
        const cwd = self.cwd orelse return;
        var new_root: []const u8 = cwd;
        var branch: ?[]const u8 = null;
        var is_git = false;
        if (r.ok) {
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.stdout, "\n"), '\n');
            if (it.next()) |top| if (top.len > 0) {
                new_root = top;
                is_git = true;
            };
            branch = it.next();
        }

        ui.freeOpt(self.branch);
        self.branch = if (branch) |b| ui.dupeZ(b) else null;
        if (self.root) |cur| if (std.mem.eql(u8, cur, new_root)) {
            self.updateHeader();
            return;
        };
        ui.freeOpt(self.root);
        self.root = ui.dupeZ(new_root);
        self.is_git = is_git;
        self.updateHeader();
        self.rootChanged();
    }

    fn updateHeader(self: *Agentic) void {
        const root = self.root orelse return;
        ui.setLabel(self.project_label, ui.basename(root));
        ui.w(self.branch_row).setVisible(@intFromBool(self.branch != null));
        if (self.branch) |b| ui.setLabel(self.branch_label, b);
        ui.w(self.project_label).setTooltipText(root);
        self.updateStatusBar();
    }

    fn rootChanged(self: *Agentic) void {
        self.refreshDiffstat();
        self.files.setRoot(self.root);
        self.changes.refresh();
        self.agents.rootChanged();
        if (self.isPageVisible(.github)) self.github.refresh();
    }

    pub fn isPageVisible(self: *Agentic, page: Page) bool {
        if (self.split.getShowSidebar() == 0) return false;
        const cur = std.mem.span(self.view_stack.getVisibleChildName() orelse "");
        return std.mem.eql(u8, cur, page.name());
    }

    pub fn setBadge(self: *Agentic, page: Page, n: usize) void {
        const l = self.badges.get(page);
        var buf: [16]u8 = undefined;
        const t = if (n > 99) "99+" else std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
        ui.setLabel(l, t);
        ui.w(l).setVisible(@intFromBool(n > 0));
    }

    pub fn setNeedsAttention(self: *Agentic, page: Page, v: bool) void {
        const l = ui.w(self.badges.get(page));
        if (v) l.addCssClass("attention") else l.removeCssClass("attention");
    }

    fn refreshAll(self: *Agentic) void {
        self.files.setRoot(self.root);
        self.changes.refresh();
        self.github.refresh();
        self.usage.refresh();
        self.agents.rootChanged();
    }

    fn onSidebarShown(_: *adw.OverlaySplitView, _: *gobject.ParamSpec, self: *Agentic) callconv(.c) void {
        if (self.sidebar_guard) return;
        const shown = self.split.getShowSidebar() != 0;
        // Our own "hide until the window has grown" can be notified after
        // the guard is released; it isn't a user hide.
        if (!shown and self.sidebar_pending == .show) return;
        if (shown) {
            // Expand mode: widen the window first, reveal once it has grown.
            if (self.placeSidebar()) return;
        } else self.shrinkAfterHide();
        self.sidebarVisibilityChanged(shown);
    }

    fn sidebarVisibilityChanged(self: *Agentic, shown: bool) void {
        self.window.agenticSidebarShown(shown);
        if (shown) self.pageShown();
    }

    fn setShowSidebarQuiet(self: *Agentic, show: bool) void {
        self.sidebar_guard = true;
        defer self.sidebar_guard = false;
        self.split.setShowSidebar(@intFromBool(show));
    }

    // ---------------------------------------------------------------
    // Sidebar placement: keep the terminal's width when the sidebar opens
    // (narrowing it re-wraps wide output like fastfetch).

    /// Choose how the sidebar makes room for itself. Returns true if
    /// revealing it was deferred until the window has been widened.
    fn placeSidebar(self: *Agentic) bool {
        const mode: CoreConfig.AgenticSidebarMode = if (self.config()) |c| c.get().@"agentic-sidebar-mode" else .push;
        switch (mode) {
            .push => {
                self.setCollapsed(false);
                return false;
            },
            .overlay => {
                self.setCollapsed(true);
                return false;
            },
            .expand => {},
        }
        const win = ui.w(self.window);
        // At startup there is no output to re-wrap yet: just push.
        if (win.getMapped() == 0) {
            self.setCollapsed(false);
            return false;
        }
        // Still widened (shown again before the shrink happened).
        if (self.sidebar_grew_by > 0) {
            if (self.sidebar_pending == .shrink) self.sidebar_pending = .none;
            self.setCollapsed(false);
            return false;
        }
        const split_w = ui.w(self.split).getWidth();
        const sw = self.expandWidth(split_w);
        if (!self.canGrowTo(win.getWidth() + sw)) {
            self.setCollapsed(true);
            return false;
        }
        self.setCollapsed(false);
        self.setShowSidebarQuiet(false);
        self.sidebar_base_width = split_w;
        self.sidebar_grew_by = sw;
        log.debug("sidebar expand: window {d} -> {d}", .{ win.getWidth(), win.getWidth() + sw });
        self.window.as(gtk.Window).setDefaultSize(win.getWidth() + sw, win.getHeight());
        self.waitFor(.show, split_w + sw);
        return true;
    }

    /// Switch between overlay (collapsed) and side-by-side. Changing it
    /// while the sidebar is being shown leaves it unmapped, so hide it
    /// around the change.
    fn setCollapsed(self: *Agentic, collapsed: bool) void {
        if ((self.split.getCollapsed() != 0) == collapsed) return;
        const shown = self.split.getShowSidebar() != 0;
        if (shown) self.setShowSidebarQuiet(false);
        self.split.setCollapsed(@intFromBool(collapsed));
        // Floating over the terminal: keep it narrow.
        self.split.setMaxSidebarWidth(if (collapsed) @min(overlay_sidebar_width, self.sidebar_max_width) else self.sidebar_max_width);
        if (shown) self.setShowSidebarQuiet(true);
    }

    /// Sidebar width once the split is `split_w + result` wide.
    fn expandWidth(self: *Agentic, split_w: c_int) c_int {
        const frac = self.split.getSidebarWidthFraction();
        const w: f64 = @floatFromInt(split_w);
        var sw = if (frac < 1) frac * w / (1 - frac) else w;
        sw = std.math.clamp(sw, self.split.getMinSidebarWidth(), self.split.getMaxSidebarWidth());
        var req_w: c_int = 0;
        ui.w(self.sidebar).getSizeRequest(&req_w, null);
        return @max(@as(c_int, @intFromFloat(@ceil(sw))), req_w);
    }

    /// Whether the window can be widened to `width` (floating, and it
    /// fits on its monitor).
    fn canGrowTo(self: *Agentic, width: c_int) bool {
        const gw = self.window.as(gtk.Window);
        if (gw.isMaximized() != 0 or gw.isFullscreen() != 0) return false;
        const native: *gtk.Native = @ptrCast(self.window);
        const surface = native.getSurface() orelse return false;
        const st = @as(*gdk.Toplevel, @ptrCast(surface)).getState();
        if (st.maximized or st.fullscreen or st.tiled or st.left_tiled or
            st.right_tiled or st.top_tiled or st.bottom_tiled) return false;
        const monitor = ui.w(self.window).getDisplay().getMonitorAtSurface(surface) orelse return true;
        var geo: gdk.Rectangle = undefined;
        monitor.getGeometry(&geo);
        return width <= geo.f_width;
    }

    fn shrinkAfterHide(self: *Agentic) void {
        if (self.sidebar_grew_by <= 0) return;
        // Shrink once the hide animation is done, so the terminal never
        // gets narrower than it was before the sidebar opened.
        self.waitFor(.shrink, 0);
    }

    fn waitFor(self: *Agentic, kind: @TypeOf(self.sidebar_pending), target: c_int) void {
        self.sidebar_pending = kind;
        self.sidebar_target = target;
        self.sidebar_deadline = glib.getMonotonicTime() + 600 * std.time.us_per_ms;
        if (self.sidebar_tick == 0) self.sidebar_tick = ui.w(self.split).addTickCallback(onSidebarTick, self, null);
    }

    fn onSidebarTick(_: *gtk.Widget, _: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Agentic = @ptrCast(@alignCast(data.?));
        const timed_out = glib.getMonotonicTime() > self.sidebar_deadline;
        const split_w = ui.w(self.split).getWidth();
        switch (self.sidebar_pending) {
            .none => {},
            .show => {
                if (split_w < self.sidebar_target - 1 and !timed_out) return 1;
                self.sidebar_pending = .none;
                // Remember what we actually got (the compositor may refuse).
                self.sidebar_grew_by = @max(0, split_w - self.sidebar_base_width);
                log.debug("sidebar expand: grew by {d}", .{self.sidebar_grew_by});
                self.setShowSidebarQuiet(true);
                self.sidebarVisibilityChanged(true);
            },
            .shrink => {
                if (ui.w(self.paned).getWidth() < split_w - 1 and !timed_out) return 1;
                self.sidebar_pending = .none;
                const by = self.sidebar_grew_by;
                self.sidebar_grew_by = 0;
                const win = ui.w(self.window);
                if (by > 0 and self.canGrowTo(0)) {
                    log.debug("sidebar shrink: window {d} -> {d}", .{ win.getWidth(), win.getWidth() - by });
                    self.window.as(gtk.Window).setDefaultSize(win.getWidth() - by, win.getHeight());
                }
            },
        }
        self.sidebar_tick = 0;
        return 0;
    }

    fn onPageChanged(_: *adw.ViewStack, _: *gobject.ParamSpec, self: *Agentic) callconv(.c) void {
        // Keep the activity bar in sync when the page changes from code.
        const cur = std.mem.span(self.view_stack.getVisibleChildName() orelse "");
        if (std.meta.stringToEnum(Page, cur)) |page| {
            self.syncing_activity = true;
            self.activity.get(page).setActive(1);
            self.syncing_activity = false;
        }
        self.pageShown();
    }

    /// Lazy-load data for the page the user is looking at.
    fn pageShown(self: *Agentic) void {
        if (self.isPageVisible(.github)) self.github.ensureLoaded();
        if (self.isPageVisible(.usage)) self.usage.ensureLoaded();
        if (self.isPageVisible(.changes)) self.changes.refresh();
    }
};

pub const Shortstat = struct { insertions: u32 = 0, deletions: u32 = 0 };

/// Parse `git diff --shortstat`: " 3 files changed, 10 insertions(+), 2 deletions(-)".
pub fn parseShortstat(out: []const u8) Shortstat {
    var st: Shortstat = .{};
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, out, " \n"), ',');
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " ");
        const sp = std.mem.indexOfScalar(u8, p, ' ') orelse continue;
        const n = std.fmt.parseInt(u32, p[0..sp], 10) catch continue;
        if (std.mem.indexOf(u8, p, "insertion") != null) st.insertions = n;
        if (std.mem.indexOf(u8, p, "deletion") != null) st.deletions = n;
    }
    return st;
}

/// "~ › Dev › project" from an absolute path (last three components).
pub fn breadcrumbs(buf: []u8, path: []const u8, home_c: ?[*:0]const u8) []const u8 {
    var p = path;
    var tilde = false;
    if (home_c) |h| {
        const home = std.mem.span(h);
        if (home.len > 1 and std.mem.startsWith(u8, p, home) and (p.len == home.len or p[home.len] == '/')) {
            p = p[home.len..];
            tilde = true;
        }
    }
    var parts: [64][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |c| {
        if (n < parts.len) {
            parts[n] = c;
            n += 1;
        }
    }
    var w: std.Io.Writer = .fixed(buf);
    const first = if (n > 3) n - 3 else 0;
    if (tilde) w.writeAll("~") catch {} else if (first == 0) w.writeAll("/") catch {};
    if (first > 0) w.writeAll(if (tilde) " › …" else "…") catch {};
    for (parts[first..n], 0..) |c, i| {
        _ = i;
        if (w.buffered().len > 0) w.writeAll(" › ") catch {};
        w.writeAll(c) catch {};
    }
    return w.buffered();
}

test parseShortstat {
    const s = parseShortstat(" 3 files changed, 10 insertions(+), 2 deletions(-)\n");
    try std.testing.expectEqual(@as(u32, 10), s.insertions);
    try std.testing.expectEqual(@as(u32, 2), s.deletions);
    const t = parseShortstat(" 1 file changed, 1 deletion(-)\n");
    try std.testing.expectEqual(@as(u32, 0), t.insertions);
    try std.testing.expectEqual(@as(u32, 1), t.deletions);
}

test breadcrumbs {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("~ › Dev › app", breadcrumbs(&buf, "/home/u/Dev/app", "/home/u"));
    try std.testing.expectEqualStrings("~ › … › b › c › d", breadcrumbs(&buf, "/home/u/a/b/c/d", "/home/u"));
    try std.testing.expectEqualStrings("~", breadcrumbs(&buf, "/home/u", "/home/u"));
    try std.testing.expectEqualStrings("/ › etc", breadcrumbs(&buf, "/etc", "/home/u"));
}

fn editorCommand() []const u8 {
    if (std.c.getenv("VISUAL")) |v| return std.mem.span(v);
    if (std.c.getenv("EDITOR")) |v| return std.mem.span(v);
    for ([_][:0]const u8{ "nvim", "vim", "hx", "nano" }) |e| {
        if (proc.have(e)) return e;
    }
    return "vi";
}

test {
    _ = @import("ui.zig");
    _ = @import("browser.zig");
    _ = @import("changes.zig");
    _ = @import("usage.zig");
    _ = @import("agents.zig");
    _ = @import("github.zig");
    _ = @import("files.zig");
    _ = @import("profile.zig");
    // Force semantic analysis of every declaration (Zig is lazy).
    inline for (.{
        Agentic,                 Review,            Browser,                Files,                  Changes,               GitHub,                Agents,               Usage,
        @import("proc.zig"),     @import("ui.zig"), @import("browser.zig"), @import("changes.zig"), @import("agents.zig"), @import("github.zig"), @import("usage.zig"), @import("files.zig"),
        @import("snapshot.zig"), Profile,           @import("profile.zig"),
    }) |T| std.testing.refAllDecls(T);
}
