//! Agents page: launch coding agents in tabs (optionally inside a fresh
//! git worktree), track their state, and manage worktrees.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const adw = @import("adw");

const ui = @import("ui.zig");
const proc = @import("proc.zig");
const Agentic = @import("main.zig").Agentic;
const Tab = @import("../class/tab.zig").Tab;
const Surface = @import("../class/surface.zig").Surface;

const alloc = ui.alloc;
const log = std.log.scoped(.agentic_agents);

/// A launchable agent CLI.
pub const Spec = struct {
    name: []const u8,
    /// Shell command to run.
    command: []const u8,
    /// How to pass an initial prompt. `{}` is replaced by the shell-quoted
    /// prompt. Null if the agent can't take one.
    prompt_fmt: ?[]const u8 = null,
    icon: [:0]const u8 = "utilities-terminal-symbolic",
    /// Binary to look up in PATH to decide availability.
    binary: [:0]const u8,
};

/// Well-known agent CLIs, shown when installed.
pub const builtin = [_]Spec{
    .{ .name = "Claude Code", .command = "claude", .prompt_fmt = "claude {}", .binary = "claude", .icon = "starred-symbolic" },
    .{ .name = "Codex", .command = "codex", .prompt_fmt = "codex {}", .binary = "codex" },
    .{ .name = "Antigravity", .command = "agy", .prompt_fmt = "agy -i {}", .binary = "agy" },
    .{ .name = "Gemini CLI", .command = "gemini", .prompt_fmt = "gemini -i {}", .binary = "gemini" },
    .{ .name = "OpenCode", .command = "opencode", .prompt_fmt = "opencode --prompt {}", .binary = "opencode" },
    .{ .name = "Amp", .command = "amp", .binary = "amp" },
    .{ .name = "Cursor Agent", .command = "cursor-agent", .prompt_fmt = "cursor-agent {}", .binary = "cursor-agent" },
    .{ .name = "Copilot CLI", .command = "copilot", .prompt_fmt = "copilot -i {}", .binary = "copilot" },
    .{ .name = "Aider", .command = "aider", .prompt_fmt = "aider --message {}", .binary = "aider" },
    .{ .name = "Goose", .command = "goose session", .binary = "goose" },
    .{ .name = "Crush", .command = "crush", .binary = "crush" },
    .{ .name = "Qwen Code", .command = "qwen", .prompt_fmt = "qwen -i {}", .binary = "qwen" },
};

pub const State = enum {
    starting,
    working,
    idle,
    attention,
    exited,

    fn label(self: State) [:0]const u8 {
        return switch (self) {
            .starting => "Starting",
            .working => "Working",
            .idle => "Idle",
            .attention => "Needs input",
            .exited => "Exited",
        };
    }

    fn badge(self: State) [:0]const u8 {
        return switch (self) {
            .starting, .working => "working",
            .idle => "done",
            .attention => "attention",
            .exited => "exited",
        };
    }

    fn css(self: State) [:0]const u8 {
        return switch (self) {
            .starting, .idle => "agentic-dot-idle",
            .working => "agentic-dot-working",
            .attention => "agentic-dot-attention",
            .exited => "agentic-dot-exited",
        };
    }
};

/// What an agent's terminal title says about its activity, from the
/// marker at its start:
/// - Claude Code (2.1+): "◐"/"◑" while a turn runs (alternating every
///   ~1s, or a static "◐" when it doesn't animate, e.g. unfocused), "✳"
///   when idle; "> " / "* " in its plain-ASCII mode.
/// - Gemini CLI, OpenCode, …: braille spinner frames while busy.
/// - Older Claude Code: animated ✢✶✻✽· frames, so those only count as busy
///   while the title keeps changing.
pub const TitleActivity = enum { busy, animated, idle, none };

pub fn titleActivity(title: []const u8) TitleActivity {
    if (std.mem.startsWith(u8, title, "> ")) return .busy;
    if (std.mem.startsWith(u8, title, "* ")) return .idle;
    const view = std.unicode.Utf8View.init(title) catch return .none;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return .none;
    return switch (cp) {
        0x2800...0x28FF, // braille spinner
        0x25D0...0x25D3, // ◐◑◒◓ Claude Code turn running
        => .busy,
        0x2733 => .idle, // ✳ Claude Code idle
        0x00B7, 0x2722, 0x2736, 0x273B, 0x273D => .animated,
        else => .none,
    };
}

/// Status-line hints agent TUIs show only while a turn runs: Claude Code
/// and Codex "esc to interrupt", Gemini CLI and Antigravity "esc to cancel".
pub fn screenLooksBusy(text: []const u8) bool {
    const hints = [_][]const u8{ "esc to interrupt", "esc to cancel", "esc interrupt" };
    for (hints) |h| if (std.ascii.findIgnoreCase(text, h) != null) return true;
    return false;
}

/// Whether the agent in `sf` is working: its title marker when it has one
/// (authoritative), otherwise an OSC 9;4 progress report or the status
/// line at the bottom of its screen.
fn sessionBusy(sf: *Surface, title: []const u8, ms_since_change: i64) bool {
    switch (titleActivity(title)) {
        .busy => return true,
        .idle => return false,
        .animated => return ms_since_change < 3000,
        .none => {},
    }
    if (sf.agenticProgressBusy()) return true;
    const tail = sf.agenticScreenTail(alloc, 12) orelse return false;
    defer alloc.free(tail);
    return screenLooksBusy(tail);
}

/// Busy now: an explicit busy marker, or an animated one that changed
/// within the last few seconds.
fn titleBusy(title: []const u8, ms_since_change: i64) bool {
    return switch (titleActivity(title)) {
        .busy => true,
        .animated => ms_since_change < 3000,
        .idle, .none => false,
    };
}

/// Which agent a tab is running, judging by its title (for tabs not
/// launched from the sidebar). Null for ordinary tabs.
pub fn agentFromTitle(title: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, title, " ");
    // Ghostty's shell integration titles the tab with the running command.
    const commands = [_]struct { []const u8, []const u8 }{
        .{ "agy", "Antigravity" },
        .{ "claude", "Claude Code" },
        .{ "codex", "Codex" },
        .{ "gemini", "Gemini CLI" },
        .{ "opencode", "OpenCode" },
    };
    for (commands) |c| {
        if (std.mem.eql(u8, t, c[0])) return c[1];
        if (t.len > c[0].len and std.mem.startsWith(u8, t, c[0]) and t[c[0].len] == ' ') return c[1];
    }
    const needles = [_][]const u8{ "Claude Code", "Antigravity", "Codex", "Gemini CLI", "OpenCode" };
    for (needles) |n| if (std.ascii.findIgnoreCase(t, n) != null) return n;
    // Unicode status markers only: "> " / "* " are too common in plain titles.
    if (std.mem.startsWith(u8, t, "> ") or std.mem.startsWith(u8, t, "* ")) return null;
    const view = std.unicode.Utf8View.init(t) catch return null;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return null;
    return switch (cp) {
        // Claude Code's own markers: ◐◑ busy, ✳ idle, older ✢✶✻✽·.
        0x25D0...0x25D3, 0x2733, 0x00B7, 0x2722, 0x2736, 0x273B, 0x273D => "Claude Code",
        0x2800...0x28FF => "Agent", // a spinner: some agent
        else => null,
    };
}

fn titleLooksLikeAgent(title: []const u8) bool {
    return agentFromTitle(title) != null;
}

/// The title without a leading status marker ("◐ Fix tests" -> "Fix tests").
pub fn stripMarker(title: []const u8) []const u8 {
    const t = std.mem.trim(u8, title, " ");
    switch (titleActivity(t)) {
        .none => return t,
        else => {},
    }
    if (std.mem.startsWith(u8, t, "> ") or std.mem.startsWith(u8, t, "* ")) return std.mem.trimStart(u8, t[2..], " ");
    const n = std.unicode.utf8ByteSequenceLength(t[0]) catch return t;
    if (n > t.len) return t;
    return std.mem.trimStart(u8, t[n..], " ");
}

const Session = struct {
    page: *adw.TabPage,
    name: [:0]u8,
    cwd: ?[:0]u8,
    started: i64,
    state: State = .starting,
    last_title: ?[:0]u8 = null,
    last_change: i64 = 0,
    seen_notifications: u32 = 0,
    /// True if we launched it (vs detected from the title).
    launched: bool,

    fn deinit(self: *Session) void {
        self.page.as(gobject.Object).unref();
        alloc.free(self.name);
        ui.freeOpt(self.cwd);
        ui.freeOpt(self.last_title);
    }
};

/// Widgets of one row in the tab list, updated in place every tick.
const TabRow = struct {
    page: *adw.TabPage,
    title: *gtk.Label,
    state: *gtk.Label,
    branch_icon: *gtk.Widget,
    sub: *gtk.Label,
    time: *gtk.Label,
};

const BranchEntry = struct {
    branch: ?[:0]u8 = null,
    pending: bool = false,
    fetched: i64 = 0,
};

pub const Counts = struct { working: usize = 0, attention: usize = 0, idle: usize = 0 };

pub const Agents = struct {
    ag: *Agentic,
    root: *gtk.Box,
    prompt: *gtk.Entry,
    agent_dd: *gtk.DropDown,
    worktree_toggle: *gtk.ToggleButton,
    composer: *gtk.Widget,
    no_agents: *gtk.Widget,
    tabs_section: ui.Section,
    tabs_box: *gtk.ListBox,
    new_menu: *gtk.Box,
    new_btn: *gtk.MenuButton,
    worktrees_section: ui.Section,
    worktrees_box: *gtk.ListBox,
    sessions: std.ArrayList(Session) = .empty,
    specs: std.ArrayList(Spec) = .empty,
    /// Owned strings for specs that came from config.
    spec_strings: std.ArrayList([]u8) = .empty,
    rows: std.ArrayList(TabRow) = .empty,
    /// Structure signature of the tab list; rebuilt when it changes.
    sig: u64 = 0,
    /// git branch per working directory, for tab subtitles.
    branches: std.StringHashMapUnmanaged(BranchEntry) = .empty,

    pub fn create(ag: *Agentic) *Agents {
        const self = alloc.create(Agents) catch @panic("oom");
        const root = ui.vbox(0);

        // Composer: "Ask <agent> to…" + agent picker + worktree toggle.
        const composer = ui.vbox(6);
        ui.w(composer).addCssClass("agentic-composer");
        const prompt = gtk.Entry.new();
        prompt.setHasFrame(0);
        prompt.setPlaceholderText("Ask an agent to…");
        ui.w(prompt).addCssClass("agentic-composer-input");
        composer.append(ui.w(prompt));
        const crow = ui.hbox(6);
        const agent_dd = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{null}));
        ui.w(agent_dd).addCssClass("agentic-agent-picker");
        ui.w(agent_dd).setTooltipText("Agent");
        crow.append(ui.w(agent_dd));
        const worktree_toggle = gtk.ToggleButton.new();
        {
            const c = adw.ButtonContent.new();
            c.setIconName("agentic-git-branch-symbolic");
            c.setLabel("Worktree");
            worktree_toggle.as(gtk.Button).setChild(ui.w(c));
        }
        ui.w(worktree_toggle).addCssClass("agentic-toggle-chip");
        ui.w(worktree_toggle).setTooltipText("Run in a new git worktree (../<repo>.worktrees/<task>, branch agent/<task>) so agents can work in parallel");
        crow.append(ui.w(worktree_toggle));
        crow.append(ui.spacer());
        const send = gtk.Button.newFromIconName("agentic-arrow-up-symbolic");
        ui.w(send).addCssClass("agentic-send");
        ui.w(send).setTooltipText("Start agent (Enter)");
        ui.w(send).setValign(.center);
        crow.append(ui.w(send));
        composer.append(ui.w(crow));
        root.append(ui.w(composer));

        const no_agents = ui.hint("No agent CLIs found in PATH. Install Claude Code, Codex, Gemini CLI, OpenCode… or add `agent = Name=command` to your config.");
        ui.margins(no_agents, 12);
        ui.w(no_agents).setVisible(0);
        root.append(ui.w(no_agents));

        // Tabs (all tabs of the window, agent tabs with live status).
        const tabs_section = ui.section("Tabs");
        const new_btn = gtk.MenuButton.new();
        new_btn.setIconName("agentic-plus-symbolic");
        ui.w(new_btn).addCssClass("flat");
        ui.w(new_btn).addCssClass("agentic-icon-btn");
        ui.w(new_btn).setTooltipText("New tab");
        const pop = gtk.Popover.new();
        ui.w(pop).addCssClass("menu");
        const new_menu = ui.vbox(0);
        ui.margins(new_menu, 4);
        pop.setChild(ui.w(new_menu));
        new_btn.setPopover(pop);
        tabs_section.box.append(ui.w(new_btn));
        root.append(ui.w(tabs_section.box));
        const tabs_box = ui.listBox();
        root.append(ui.w(tabs_box));

        const worktrees_section = ui.section("Worktrees");
        root.append(ui.w(worktrees_section.box));
        const worktrees_box = ui.listBox();
        root.append(ui.w(worktrees_box));

        self.* = .{
            .ag = ag,
            .root = root,
            .prompt = prompt,
            .agent_dd = agent_dd,
            .worktree_toggle = worktree_toggle,
            .composer = ui.w(composer),
            .no_agents = ui.w(no_agents),
            .tabs_section = tabs_section,
            .tabs_box = tabs_box,
            .new_menu = new_menu,
            .new_btn = new_btn,
            .worktrees_section = worktrees_section,
            .worktrees_box = worktrees_box,
        };
        ui.onActivate(prompt, Agents, self, launchDefault);
        ui.onClickPtr(send, Agents, self, launchDefault);
        _ = gobject.Object.signals.notify.connect(agent_dd, *Agents, onAgentPicked, self, .{ .detail = "selected" });
        self.loadSpecs();
        self.buildLaunchers();
        return self;
    }

    pub fn destroy(self: *Agents) void {
        for (self.sessions.items) |*s| s.deinit();
        self.sessions.deinit(alloc);
        self.specs.deinit(alloc);
        for (self.spec_strings.items) |s| alloc.free(s);
        self.spec_strings.deinit(alloc);
        self.rows.deinit(alloc);
        var it = self.branches.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            ui.freeOpt(e.value_ptr.branch);
        }
        self.branches.deinit(alloc);
        alloc.destroy(self);
    }

    pub fn widget(self: *Agents) *gtk.Widget {
        return ui.w(ui.scrolled(self.root));
    }

    /// Agent sessions by state, for the status bar.
    pub fn counts(self: *Agents) Counts {
        var c: Counts = .{};
        for (self.sessions.items) |s| switch (s.state) {
            .working, .starting => c.working += 1,
            .attention => c.attention += 1,
            .idle => c.idle += 1,
            .exited => {},
        };
        return c;
    }

    /// Collect launchers: `agent = Name=command` config entries first,
    /// then installed well-known agents.
    fn loadSpecs(self: *Agents) void {
        if (self.ag.config()) |cfg| {
            for (cfg.get().agent.list.items) |entry| {
                const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
                const name = std.mem.trim(u8, entry[0..eq], " ");
                const cmd = std.mem.trim(u8, entry[eq + 1 ..], " ");
                if (name.len == 0 or cmd.len == 0) continue;
                const n = alloc.dupe(u8, name) catch continue;
                const c = alloc.dupe(u8, cmd) catch continue;
                self.spec_strings.append(alloc, n) catch {};
                self.spec_strings.append(alloc, c) catch {};
                self.specs.append(alloc, .{ .name = n, .command = c, .binary = "" }) catch {};
            }
        }
        for (builtin) |spec| {
            if (proc.have(spec.binary)) self.specs.append(alloc, spec) catch {};
        }
    }

    fn buildLaunchers(self: *Agents) void {
        const have = self.specs.items.len > 0;
        ui.w(self.composer).setVisible(@intFromBool(have));
        ui.w(self.no_agents).setVisible(@intFromBool(!have));

        // Agent picker
        var names: std.ArrayList(?[*:0]const u8) = .empty;
        defer {
            for (names.items) |n| if (n) |z| alloc.free(std.mem.span(z));
            names.deinit(alloc);
        }
        for (self.specs.items) |spec| names.append(alloc, ui.dupeZ(spec.name).ptr) catch {};
        names.append(alloc, null) catch {};
        const model = gtk.StringList.new(@ptrCast(names.items.ptr));
        self.agent_dd.setModel(model.as(gio.ListModel));
        model.unref();
        self.updatePlaceholder();

        // "+" menu: new terminal, then one entry per agent.
        const Item = struct {
            a: *Agents,
            spec: ?usize,
            fn go(d: *@This()) void {
                d.a.new_btn.popdown();
                if (d.spec) |i| {
                    d.a.launch(d.a.specs.items[i], d.a.ag.root, null, false);
                } else {
                    _ = d.a.ag.newTab(null, d.a.ag.root, null);
                }
            }
        };
        const term = menuItem("agentic-terminal-symbolic", "Terminal");
        ui.onClick(term, Item, .{ .a = self, .spec = null }, Item.go);
        self.new_menu.append(ui.w(term));
        for (self.specs.items, 0..) |spec, i| {
            const name_z = ui.dupeZ(spec.name);
            defer alloc.free(name_z);
            const b = menuItem("agentic-hubot-symbolic", name_z);
            const tip = ui.dupeZ(spec.command);
            defer alloc.free(tip);
            ui.w(b).setTooltipText(tip);
            ui.onClick(b, Item, .{ .a = self, .spec = i }, Item.go);
            self.new_menu.append(ui.w(b));
        }
    }

    fn selectedSpec(self: *Agents) ?Spec {
        if (self.specs.items.len == 0) return null;
        const i = self.agent_dd.getSelected();
        return self.specs.items[if (i < self.specs.items.len) i else 0];
    }

    fn updatePlaceholder(self: *Agents) void {
        const spec = self.selectedSpec() orelse return;
        const t = ui.fmtZ("Ask {s} to…", .{spec.name});
        defer alloc.free(t);
        self.prompt.setPlaceholderText(t);
    }

    fn onAgentPicked(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Agents) callconv(.c) void {
        self.updatePlaceholder();
    }

    /// Paste a request into the most relevant running agent (the selected
    /// tab if it is one, else the most recent), or start the picked agent
    /// with it. Used by the review pane's "Ask agent".
    pub fn askAgent(self: *Agents, text: []const u8) void {
        const tv = self.ag.window.getTabView();
        const selected = tv.getSelectedPage();
        var target: ?*Session = null;
        for (self.sessions.items) |*s| {
            if (s.page == selected and s.state != .exited) target = s;
        }
        if (target == null) {
            var i = self.sessions.items.len;
            while (i > 0) {
                i -= 1;
                if (self.sessions.items[i].state != .exited) {
                    target = &self.sessions.items[i];
                    break;
                }
            }
        }
        const s = target orelse {
            const spec = self.selectedSpec() orelse {
                self.ag.toast("No agent CLI found in PATH");
                return;
            };
            self.launch(spec, self.ag.root, text, false);
            return;
        };
        tv.setSelectedPage(s.page);
        const sf = surfaceOf(s.page) orelse return;
        const core = sf.core() orelse return;
        core.textCallback(text) catch return;
        sf.grabFocus();
        const msg = ui.fmtZ("Sent to {s}. Press Enter to submit.", .{s.name});
        defer alloc.free(msg);
        self.ag.toast(msg);
    }

    /// Launch the first available agent with the current prompt/options.
    pub fn launchDefault(self: *Agents) void {
        const spec = self.selectedSpec() orelse {
            self.ag.toast("No agent CLI found in PATH");
            return;
        };
        self.launchSpec(spec, null);
    }

    /// Start the default agent in a specific directory (from Files).
    pub fn launchIn(self: *Agents, dir: []const u8) void {
        const spec = self.selectedSpec() orelse {
            self.ag.toast("No agent CLI found in PATH");
            return;
        };
        self.launch(spec, dir, null, false);
    }

    fn launchSpec(self: *Agents, spec: Spec, cwd: ?[]const u8) void {
        const prompt = std.mem.trim(u8, ui.editableText(self.prompt), " \t");
        const wt = self.worktree_toggle.getActive() != 0;
        self.launch(spec, cwd orelse self.ag.root, if (prompt.len > 0) prompt else null, wt);
        ui.setEditableText(self.prompt, "");
    }

    /// Launch an agent, optionally with an initial prompt and inside a
    /// fresh worktree. Used by other pages (e.g. GitHub "fix issue").
    pub fn launch(self: *Agents, spec: Spec, cwd: ?[]const u8, prompt: ?[]const u8, worktree: bool) void {
        if (worktree) {
            if (!self.ag.is_git) {
                self.ag.toast("Worktrees need a git repository");
                return;
            }
            const pending = PendingLaunch.create(self, spec, prompt);
            const root = self.ag.root.?;
            const slug = slugify(alloc, prompt orelse spec.name) catch return;
            defer alloc.free(slug);
            var ts_buf: [16]u8 = undefined;
            const ts = std.fmt.bufPrint(&ts_buf, "{d}", .{@mod(nowSec(), 100000)}) catch "0";
            const wt_path = std.fmt.allocPrintSentinel(alloc, "{s}.worktrees/{s}-{s}", .{ root, slug, ts }, 0) catch return;
            const branch = std.fmt.allocPrint(alloc, "agent/{s}-{s}", .{ slug, ts }) catch return;
            defer alloc.free(branch);
            pending.wt_path = wt_path;
            proc.run(PendingLaunch, self.ag.alive, root, &.{ "git", "worktree", "add", "-b", branch, wt_path }, null, pending, PendingLaunch.done);
            return;
        }
        self.startTab(spec, cwd, prompt);
    }

    fn startTab(self: *Agents, spec: Spec, cwd: ?[]const u8, prompt: ?[]const u8) void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const cmd: []const u8 = cmd: {
            const p = prompt orelse break :cmd spec.command;
            const fmt = spec.prompt_fmt orelse break :cmd spec.command;
            const q = ui.shellQuote(a, p) catch break :cmd spec.command;
            break :cmd std.mem.replaceOwned(u8, a, fmt, "{}", q) catch spec.command;
        };
        const title = if (prompt) |p|
            std.fmt.allocPrint(a, "{s}: {s}", .{ spec.name, p[0..@min(p.len, 40)] }) catch spec.name
        else
            spec.name;
        const page = self.ag.newTab(cmd, cwd, title) orelse return;
        self.track(page, spec.name, cwd, true);
    }

    fn track(self: *Agents, page: *adw.TabPage, name: []const u8, cwd: ?[]const u8, launched: bool) void {
        _ = page.as(gobject.Object).ref();
        self.sessions.append(alloc, .{
            .page = page,
            .name = ui.dupeZ(name),
            .cwd = if (cwd) |c| ui.dupeZ(c) else null,
            .started = nowSec(),
            .launched = launched,
            .last_change = nowMs(),
        }) catch return;
        self.rebuildSessions();
    }

    fn isTracked(self: *Agents, page: *adw.TabPage) bool {
        for (self.sessions.items) |s| if (s.page == page) return true;
        return false;
    }

    /// Called every second by the controller: update session states,
    /// detect agent tabs, and reflect state on the tab itself.
    pub fn tick(self: *Agents) void {
        const tab_view = self.ag.window.getTabView();
        const n: usize = @intCast(tab_view.getNPages());
        const now = nowMs();
        const selected = tab_view.getSelectedPage();
        var changed = false;

        // Detect untracked agent tabs by title.
        for (0..n) |i| {
            const page = tab_view.getNthPage(@intCast(i));
            if (self.isTracked(page)) continue;
            const surface = surfaceOf(page) orelse continue;
            const title = surface.getTitle() orelse continue;
            if (agentFromTitle(title)) |name| {
                self.track(page, name, surface.getPwd(), false);
                changed = true;
            }
        }

        var attention: usize = 0;
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const s = &self.sessions.items[i];
            const alive = for (0..n) |j| {
                if (tab_view.getNthPage(@intCast(j)) == s.page) break true;
            } else false;
            if (!alive) {
                s.deinit();
                _ = self.sessions.orderedRemove(i);
                changed = true;
                continue;
            }
            i += 1;

            const prev = s.state;
            const surface = surfaceOf(s.page);
            const title: []const u8 = if (surface) |sf| (sf.getTitle() orelse "") else "";
            const title_changed = if (s.last_title) |lt| !std.mem.eql(u8, lt, title) else title.len > 0;
            if (title_changed) {
                log.debug("agent tab {s}: title \"{s}\"", .{ s.name, title });
                ui.freeOpt(s.last_title);
                s.last_title = ui.dupeZ(title);
                s.last_change = now;
            }

            var next: State = .idle;
            if (surface) |sf| {
                const notes = sf.agenticNotificationCount();
                if (sf.getChildExited()) {
                    next = .exited;
                } else if (notes != s.seen_notifications or sf.getBellRinging()) {
                    next = .attention;
                } else if (sessionBusy(sf, title, now - s.last_change)) {
                    next = .working;
                } else if (s.state == .attention) {
                    next = .attention; // sticky until the tab is viewed
                } else if (s.state == .starting and now - s.last_change < 4000) {
                    next = .starting;
                }
                if (selected == s.page and next == .attention and self.windowActive()) {
                    // The user is looking at it: acknowledge.
                    s.seen_notifications = notes;
                    next = if (sessionBusy(sf, title, now - s.last_change)) .working else .idle;
                }
            } else next = .starting;

            if (prev != next) log.debug("agent tab {s}: {s} -> {s} (progress={})", .{ s.name, @tagName(prev), @tagName(next), if (surface) |sf| sf.agenticProgressBusy() else false });
            s.state = next;
            if (next == .attention) attention += 1;
            if (prev != next) {
                changed = true;
                s.page.setLoading(@intFromBool(next == .working));
                if (next == .attention and selected != s.page) s.page.setNeedsAttention(1);
                if (next != .attention) s.page.setNeedsAttention(0);
                setIndicator(s.page, switch (next) {
                    .attention => "dialog-question-symbolic",
                    .exited => "process-stop-symbolic",
                    else => null,
                });
            }
        }

        self.ag.setNeedsAttention(.agents, attention > 0);
        self.ag.setBadge(.agents, if (attention > 0) attention else self.sessions.items.len);
        self.syncTabs(changed);
    }

    fn windowActive(self: *Agents) bool {
        return ui.w(self.ag.window).getMapped() != 0 and
            @as(*gtk.Window, @ptrCast(self.ag.window)).isActive() != 0;
    }

    fn rebuildSessions(self: *Agents) void {
        self.syncTabs(true);
    }

    fn sessionFor(self: *Agents, page: *adw.TabPage) ?*Session {
        for (self.sessions.items) |*s| if (s.page == page) return s;
        return null;
    }

    /// Rebuild the tab list when tabs, selection or agent states change;
    /// otherwise update titles, subtitles and times in place.
    fn syncTabs(self: *Agents, force: bool) void {
        const tv = self.ag.window.getTabView();
        const n: usize = @intCast(tv.getNPages());
        const selected = tv.getSelectedPage();
        var h = std.hash.Wyhash.init(n);
        for (0..n) |i| {
            const page = tv.getNthPage(@intCast(i));
            h.update(std.mem.asBytes(&page));
            h.update(&.{@intFromBool(page == selected)});
            if (self.sessionFor(page)) |s| h.update(&.{@backingInt(s.state)});
        }
        const sig = h.final();
        if (force or sig != self.sig or self.rows.items.len != n) {
            self.sig = sig;
            self.rebuildTabs();
        } else {
            for (self.rows.items) |r| self.updateRow(r);
        }
        self.tabs_section.setCount(n);
    }

    fn rebuildTabs(self: *Agents) void {
        self.tabs_box.removeAll();
        self.rows.clearRetainingCapacity();
        const tv = self.ag.window.getTabView();
        const n: usize = @intCast(tv.getNPages());
        const selected = tv.getSelectedPage();
        for (0..n) |i| {
            const page = tv.getNthPage(@intCast(i));
            const sess = self.sessionFor(page);

            const row = ui.hbox(10);
            ui.w(row).addCssClass("agentic-tab-row");

            // Avatar with a status badge.
            const ov = gtk.Overlay.new();
            ui.w(ov).setHexpand(0);
            ui.w(ov).setValign(.center);
            const av = avatar(if (sess) |s| s.name else null, std.mem.span(page.getTitle()));
            ov.setChild(av);
            if (sess) |s| {
                const badge = ui.hbox(0);
                ui.w(badge).addCssClass("agentic-badge");
                ui.w(badge).addCssClass(s.state.badge());
                ui.w(badge).setHalign(.end);
                ui.w(badge).setValign(.end);
                if (s.state == .idle) badge.append(ui.w(ui.image("agentic-check-symbolic", 8)));
                ov.addOverlay(ui.w(badge));
            }
            row.append(ui.w(ov));

            const texts = ui.vbox(1);
            ui.w(texts).setHexpand(1);
            ui.w(texts).setValign(.center);
            const top = ui.hbox(6);
            const title = ui.label("");
            ui.w(title).addCssClass("agentic-tab-title");
            ui.w(title).setHexpand(1);
            top.append(ui.w(title));
            const time = ui.meta("");
            ui.w(time).addCssClass("agentic-tnum");
            top.append(ui.w(time));
            texts.append(ui.w(top));
            const bottom = ui.hbox(4);
            const state = ui.meta("");
            if (sess) |s| ui.w(state).addCssClass(s.state.css());
            bottom.append(ui.w(state));
            const bicon = ui.image("agentic-git-branch-symbolic", 11);
            ui.w(bicon).addCssClass("agentic-faint");
            bottom.append(ui.w(bicon));
            const sub = ui.mono("");
            ui.w(sub).addCssClass("agentic-faint");
            ui.w(sub).setHexpand(1);
            bottom.append(ui.w(sub));
            texts.append(ui.w(bottom));
            row.append(ui.w(texts));

            const open = ui.rowButton(row);
            const Data = struct {
                a: *Agents,
                page: *adw.TabPage,
                close: bool,
                fn go(d: *@This()) void {
                    const tv2 = d.a.ag.window.getTabView();
                    if (tv2.getPagePosition(d.page) < 0) return;
                    if (d.close) {
                        tv2.closePage(d.page);
                    } else {
                        tv2.setSelectedPage(d.page);
                        if (surfaceOf(d.page)) |sf| sf.grabFocus();
                    }
                }
            };
            ui.onClick(open, Data, .{ .a = self, .page = page, .close = false }, Data.go);

            const outer = ui.hbox(0);
            outer.append(ui.w(open));
            const hover = ui.hoverBox();
            const close = ui.iconButton("agentic-x-symbolic", "Close tab");
            ui.onClick(close, Data, .{ .a = self, .page = page, .close = true }, Data.go);
            hover.append(ui.w(close));
            outer.append(ui.w(hover));
            if (sess) |s| if (s.state == .attention and page != selected) {
                const dot = ui.label("●");
                ui.w(dot).addCssClass("agentic-unread");
                ui.w(dot).setValign(.center);
                outer.append(ui.w(dot));
            };

            self.tabs_box.append(ui.w(outer));
            if (self.tabs_box.getRowAtIndex(@intCast(i))) |lrow| {
                if (page == selected) ui.w(lrow).addCssClass("selected-tab");
            }
            const r: TabRow = .{
                .page = page,
                .title = title,
                .state = state,
                .branch_icon = ui.w(bicon),
                .sub = sub,
                .time = time,
            };
            self.updateRow(r);
            self.rows.append(alloc, r) catch {};
        }
    }

    fn updateRow(self: *Agents, r: TabRow) void {
        ui.setLabel(r.title, prettyTitle(std.mem.span(r.page.getTitle())));
        r.title.as(gtk.Widget).setTooltipText(r.page.getTitle());
        const sess = self.sessionFor(r.page);
        const surface = surfaceOf(r.page);
        const cwd: ?[]const u8 = if (surface) |sf| (if (sf.getPwd()) |p| @as([]const u8, p) else null) else null;
        const dir_src = cwd orelse if (sess) |s| (if (s.cwd) |c| @as([]const u8, c) else null) else null;
        const branch = if (dir_src) |d| self.branchFor(d) else null;
        ui.w(r.branch_icon).setVisible(@intFromBool(branch != null));
        var buf: [256]u8 = undefined;
        const dir = if (dir_src) |d| ui.basename(d) else "";
        const sub = if (branch) |b|
            std.fmt.bufPrint(&buf, "{s} · {s}", .{ b, dir }) catch dir
        else
            dir;
        ui.setLabel(r.sub, sub);

        if (sess) |s| {
            ui.setLabel(r.state, s.state.label());
            ui.w(r.state).setVisible(1);
            var tb: [32]u8 = undefined;
            ui.setLabel(r.time, elapsed(&tb, nowSec() - s.started));
        } else {
            ui.w(r.state).setVisible(0);
            ui.setLabel(r.time, "");
        }
    }

    /// Cached `git rev-parse --abbrev-ref HEAD` for a directory.
    fn branchFor(self: *Agents, dir: []const u8) ?[]const u8 {
        const gop = self.branches.getOrPut(alloc, dir) catch return null;
        if (!gop.found_existing) {
            gop.key_ptr.* = alloc.dupe(u8, dir) catch {
                _ = self.branches.remove(dir);
                return null;
            };
            gop.value_ptr.* = .{};
        }
        const e = gop.value_ptr;
        const now = nowSec();
        if (!e.pending and now - e.fetched > 15) {
            e.pending = true;
            const Ctx = struct {
                a: *Agents,
                key: []const u8,
                fn done(c: *@This(), r: proc.Result) void {
                    defer alloc.destroy(c);
                    const ent = c.a.branches.getPtr(c.key) orelse return;
                    ent.pending = false;
                    ent.fetched = nowSec();
                    const b = std.mem.trim(u8, r.stdout, " \n");
                    const new: ?[]const u8 = if (r.ok and b.len > 0) b else null;
                    const same = if (ent.branch) |old| (new != null and std.mem.eql(u8, old, new.?)) else new == null;
                    if (same) return;
                    ui.freeOpt(ent.branch);
                    ent.branch = if (new) |v| ui.dupeZ(v) else null;
                    c.a.sig = 0; // rebuild with the new subtitle
                }
            };
            const ctx = alloc.create(Ctx) catch return e.branch;
            ctx.* = .{ .a = self, .key = gop.key_ptr.* };
            proc.run(Ctx, self.ag.alive, dir, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }, null, ctx, Ctx.done);
        }
        return if (e.branch) |b| b else null;
    }

    // Worktrees ---------------------------------------------------------

    pub fn rootChanged(self: *Agents) void {
        self.worktrees_box.removeAll();
        ui.w(self.worktrees_section.box).setVisible(@intFromBool(self.ag.is_git));
        ui.w(self.worktrees_box).setVisible(@intFromBool(self.ag.is_git));
        if (!self.ag.is_git) return;
        const root = self.ag.root orelse return;
        proc.run(Agents, self.ag.alive, root, &.{ "git", "worktree", "list", "--porcelain" }, null, self, onWorktrees);
    }

    fn onWorktrees(self: *Agents, r: proc.Result) void {
        self.worktrees_box.removeAll();
        if (!r.ok) return;
        var wts = parseWorktrees(alloc, r.stdout) catch return;
        defer wts.deinit(alloc);
        self.worktrees_section.setCount(wts.items.len);
        for (wts.items, 0..) |wt, i| {
            const row = ui.hbox(8);
            ui.w(row).addCssClass("agentic-file-row");
            const wt_icon = ui.image(if (i == 0) "agentic-repo-symbolic" else "agentic-git-branch-symbolic", 14);
            ui.w(wt_icon).addCssClass("agentic-faint");
            row.append(ui.w(wt_icon));
            const name = if (wt.branch) |b|
                (if (std.mem.startsWith(u8, b, "refs/heads/")) b["refs/heads/".len..] else b)
            else
                "(detached)";
            const texts = ui.hbox(6);
            ui.w(texts).setHexpand(1);
            const nl = ui.labelZ(name);
            texts.append(ui.w(nl));
            const sub = ui.meta(if (i == 0) "main" else ui.basename(wt.path));
            ui.w(sub).setHexpand(1);
            texts.append(ui.w(sub));
            const tip = ui.dupeZ(wt.path);
            defer alloc.free(tip);
            ui.w(texts).setTooltipText(tip);
            row.append(ui.w(texts));
            const hover = ui.hoverBox();
            row.append(ui.w(hover));

            const Act = enum { terminal, agent, diff, remove };
            const Data = struct {
                a: *Agents,
                path: [:0]u8,
                branch: ?[:0]u8,
                act: Act,
                fn go(d: *@This()) void {
                    switch (d.act) {
                        .terminal => _ = d.a.ag.newTab(null, d.path, null),
                        .agent => d.a.launchIn(d.path),
                        .diff => d.a.diffWorktree(d.path),
                        .remove => d.a.confirmRemove(d.path, d.branch),
                    }
                }
                pub fn deinit(d: *@This()) void {
                    alloc.free(d.path);
                    ui.freeOpt(d.branch);
                }
            };
            const buttons: []const struct { Act, [:0]const u8, [:0]const u8 } = &.{
                .{ .terminal, "agentic-terminal-symbolic", "Open terminal in worktree" },
                .{ .agent, "agentic-hubot-symbolic", "Start agent in worktree" },
                .{ .diff, "agentic-diff-symbolic", "Review worktree changes" },
                .{ .remove, "agentic-trash-symbolic", "Remove worktree" },
            };
            for (buttons) |bd| {
                const act, const icon, const tip_s = bd;
                if (i == 0 and (act == .remove or act == .diff)) continue;
                const b = ui.iconButton(icon, tip_s);
                ui.onClick(b, Data, .{
                    .a = self,
                    .path = ui.dupeZ(wt.path),
                    .branch = if (wt.branch) |br| ui.dupeZ(br) else null,
                    .act = act,
                }, Data.go);
                hover.append(ui.w(b));
            }
            self.worktrees_box.append(ui.w(row));
        }
    }

    fn diffWorktree(self: *Agents, path: []const u8) void {
        const Ctx = struct {
            a: *Agents,
            path: [:0]u8,
            fn done(c: *@This(), r: proc.Result) void {
                defer {
                    alloc.free(c.path);
                    alloc.destroy(c);
                }
                c.a.ag.review.showDiff(ui.basename(c.path), "Worktree vs base", r.stdout, null);
            }
        };
        const ctx = alloc.create(Ctx) catch return;
        ctx.* = .{ .a = self, .path = ui.dupeZ(path) };
        // Changes relative to where the branch forked from the main HEAD,
        // including uncommitted work in the worktree.
        const main_branch = self.ag.branch orelse "HEAD";
        const base = std.fmt.allocPrint(alloc, "{s}", .{main_branch}) catch return;
        defer alloc.free(base);
        proc.run(Ctx, self.ag.alive, path, &.{ "sh", "-c", "git diff \"$(git merge-base HEAD \"$1\")\" --stat --patch", "sh", base }, null, ctx, Ctx.done);
    }

    fn confirmRemove(self: *Agents, path: []const u8, branch: ?[]const u8) void {
        const body = ui.fmtZ("Remove the worktree at {s}? Uncommitted changes in it will be lost. The branch is kept.", .{path});
        defer alloc.free(body);
        const dialog = adw.AlertDialog.new("Remove worktree?", body);
        dialog.addResponse("cancel", "Cancel");
        dialog.addResponse("remove", "Remove");
        dialog.setResponseAppearance("remove", .destructive);
        dialog.setCloseResponse("cancel");
        _ = branch;
        const Ctx = struct {
            a: *Agents,
            alive: *proc.Alive,
            path: [:0]u8,
            fn done(src: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
                const c: *@This() = @ptrCast(@alignCast(data.?));
                defer {
                    alloc.free(c.path);
                    c.alive.unref();
                    alloc.destroy(c);
                }
                const dlg: *adw.AlertDialog = @ptrCast(src.?);
                if (!c.alive.alive) return;
                if (!std.mem.eql(u8, std.mem.span(dlg.chooseFinish(res)), "remove")) return;
                const root = c.a.ag.root orelse return;
                proc.run(Agents, c.a.ag.alive, root, &.{ "git", "worktree", "remove", "--force", c.path }, null, c.a, onRemoved);
            }
        };
        const ctx = alloc.create(Ctx) catch return;
        ctx.* = .{ .a = self, .alive = self.ag.alive.ref(), .path = ui.dupeZ(path) };
        dialog.choose(ui.w(self.root), null, Ctx.done, ctx);
    }

    fn onRemoved(self: *Agents, r: proc.Result) void {
        if (!r.ok) self.ag.toast(std.mem.trim(u8, r.stderr, " \n"));
        self.rootChanged();
    }
};

/// A launch waiting for `git worktree add` to finish.
const PendingLaunch = struct {
    agents: *Agents,
    spec: Spec,
    prompt: ?[]u8,
    wt_path: [:0]u8 = undefined,

    fn create(a: *Agents, spec: Spec, prompt: ?[]const u8) *PendingLaunch {
        const p = alloc.create(PendingLaunch) catch @panic("oom");
        p.* = .{ .agents = a, .spec = spec, .prompt = if (prompt) |s| alloc.dupe(u8, s) catch null else null };
        return p;
    }

    fn done(self: *PendingLaunch, r: proc.Result) void {
        defer {
            if (self.prompt) |s| alloc.free(s);
            alloc.free(self.wt_path);
            alloc.destroy(self);
        }
        if (!r.ok) {
            self.agents.ag.toast(std.mem.trim(u8, r.stderr, " \n"));
            return;
        }
        self.agents.startTab(self.spec, self.wt_path, self.prompt);
        self.agents.rootChanged();
    }
};

fn setIndicator(page: *adw.TabPage, name: ?[:0]const u8) void {
    const n = name orelse {
        page.setIndicatorIcon(null);
        return;
    };
    const icon = gio.ThemedIcon.new(n);
    defer icon.as(gobject.Object).unref();
    page.setIndicatorIcon(icon.as(gio.Icon));
}

fn nowMs() i64 {
    return @divTrunc(glib.getRealTime(), 1000);
}

fn nowSec() i64 {
    return @divTrunc(glib.getRealTime(), 1_000_000);
}

/// The surface to watch for a tab: the active one, or (for tabs that were
/// never focused) the first surface of its split tree.
fn surfaceOf(page: *adw.TabPage) ?*Surface {
    const tab = gobject.ext.cast(Tab, page.getChild()) orelse return null;
    if (tab.getActiveSurface()) |s| return s;
    const tree = tab.getSurfaceTree() orelse return null;
    var it = tree.iterator();
    if (it.next()) |entry| return entry.view;
    return null;
}

/// Tab titles that are just a path (shell integration sets the cwd) are
/// shown as their last component, like the project name.
pub fn prettyTitle(title: []const u8) []const u8 {
    const t = stripMarker(title);
    const pathy = std.mem.startsWith(u8, t, "/") or std.mem.startsWith(u8, t, "~") or
        std.mem.startsWith(u8, t, ".../") or std.mem.startsWith(u8, t, "…/");
    if (!pathy or std.mem.indexOfScalar(u8, t, ' ') != null) return t;
    const b = ui.basename(t);
    return if (b.len > 0) b else t;
}

fn elapsed(buf: []u8, secs_: i64) []const u8 {
    const secs: u64 = @intCast(@max(0, secs_));
    return (if (secs < 60)
        std.fmt.bufPrint(buf, "{d}s", .{secs})
    else if (secs < 3600)
        std.fmt.bufPrint(buf, "{d}m", .{secs / 60})
    else
        std.fmt.bufPrint(buf, "{d}h {d}m", .{ secs / 3600, (secs / 60) % 60 })) catch "";
}

/// Brand tint class + monogram for an agent, from its name or tab title.
pub const AvatarKind = struct {
    class: [:0]const u8,
    mono: []const u8,
    /// Shown instead of the monogram when `mono` is empty.
    icon: [:0]const u8 = "agentic-sparkle-fill-symbolic",
};

pub fn avatarKind(name: []const u8) AvatarKind {
    const kinds = [_]struct { []const u8, [:0]const u8, []const u8 }{
        .{ "claude", "agentic-av-claude", "" },
        .{ "codex", "agentic-av-codex", "Cx" },
        .{ "gemini", "agentic-av-gemini", "G" },
        .{ "opencode", "agentic-av-opencode", "OC" },
        .{ "cursor", "agentic-av-cursor", "Cu" },
        .{ "copilot", "agentic-av-copilot", "Co" },
        .{ "aider", "agentic-av-aider", "Ai" },
        .{ "amp", "agentic-av-amp", "A" },
        .{ "goose", "agentic-av-goose", "Go" },
        .{ "crush", "agentic-av-crush", "Cr" },
        .{ "qwen", "agentic-av-qwen", "Q" },
    };
    for ([_][]const u8{ "antigravity", "agy" }) |n| if (std.ascii.findIgnoreCase(name, n) != null)
        return .{ .class = "agentic-av-antigravity", .mono = "", .icon = "agentic-rocket-symbolic" };
    for (kinds) |k| if (std.ascii.findIgnoreCase(name, k[0]) != null) return .{ .class = k[1], .mono = k[2] };
    // First ASCII letter or digit (never half a multi-byte character).
    const pretty = stripMarker(name);
    for (pretty, 0..) |c, i| if (std.ascii.isAlphanumeric(c)) return .{ .class = "agentic-av-custom", .mono = pretty[i .. i + 1] };
    return .{ .class = "agentic-av-custom", .mono = "?" };
}

/// 26px rounded avatar: brand tint + monogram for agents, a terminal
/// glyph for plain tabs.
fn avatar(session_name: ?[]const u8, title: []const u8) *gtk.Widget {
    const box = ui.hbox(0);
    ui.w(box).addCssClass("agentic-avatar");
    ui.w(box).setValign(.center);
    ui.w(box).setHalign(.center);
    const name = session_name orelse {
        ui.w(box).addCssClass("agentic-av-term");
        const img = ui.image("agentic-terminal-symbolic", 14);
        ui.w(img).setHalign(.center);
        ui.w(img).setSizeRequest(26, 26);
        box.append(ui.w(img));
        return ui.w(box);
    };
    const k = avatarKind(if (std.mem.eql(u8, name, "Agent")) title else name);
    ui.w(box).addCssClass(k.class);
    if (k.mono.len == 0) {
        const img = ui.image(k.icon, 14);
        ui.w(img).setSizeRequest(26, 26);
        box.append(ui.w(img));
    } else {
        const l = ui.labelZ(k.mono);
        l.setXalign(0.5);
        ui.w(l).setSizeRequest(26, 26);
        box.append(ui.w(l));
    }
    return ui.w(box);
}

fn menuItem(icon: [:0]const u8, text: [:0]const u8) *gtk.Button {
    const b = gtk.Button.new();
    const row = ui.hbox(8);
    row.append(ui.w(ui.image(icon, 14)));
    row.append(ui.w(ui.label(text)));
    b.setChild(ui.w(row));
    ui.w(b).addCssClass("flat");
    ui.w(b).addCssClass("agentic-menu-item");
    return b;
}

pub const Worktree = struct {
    path: []const u8,
    branch: ?[]const u8 = null,
};

pub fn parseWorktrees(a: std.mem.Allocator, out: []const u8) !std.ArrayList(Worktree) {
    var list: std.ArrayList(Worktree) = .empty;
    errdefer list.deinit(a);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "worktree ")) {
            try list.append(a, .{ .path = line[9..] });
        } else if (std.mem.startsWith(u8, line, "branch ")) {
            if (list.items.len > 0) list.items[list.items.len - 1].branch = line[7..];
        }
    }
    return list;
}

/// Lowercase, dash-separated, max 32 chars.
pub fn slugify(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var dash = false;
    for (s) |c| {
        if (out.items.len >= 32) break;
        if (std.ascii.isAlphanumeric(c)) {
            if (dash and out.items.len > 0) try out.append(a, '-');
            dash = false;
            try out.append(a, std.ascii.toLower(c));
        } else dash = true;
    }
    if (out.items.len == 0) try out.appendSlice(a, "task");
    return out.toOwnedSlice(a);
}

test slugify {
    const a = std.testing.allocator;
    const s = try slugify(a, "Fix #42: the failing Tests!");
    defer a.free(s);
    try std.testing.expectEqualStrings("fix-42-the-failing-tests", s);
}

test parseWorktrees {
    const a = std.testing.allocator;
    var l = try parseWorktrees(a, "worktree /a\nHEAD abc\nbranch refs/heads/main\n\nworktree /b\nHEAD def\ndetached\n");
    defer l.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), l.items.len);
    try std.testing.expectEqualStrings("refs/heads/main", l.items[0].branch.?);
    try std.testing.expect(l.items[1].branch == null);
}

test avatarKind {
    try std.testing.expectEqualStrings("agentic-av-claude", avatarKind("Claude Code").class);
    try std.testing.expectEqualStrings("agentic-av-gemini", avatarKind("✳ gemini cli").class);
    try std.testing.expectEqualStrings("agentic-av-custom", avatarKind("Fake Agent").class);
    try std.testing.expectEqualStrings("F", avatarKind("Fake Agent").mono);
}

test prettyTitle {
    try std.testing.expectEqualStrings("demo-repo", prettyTitle(".../scratchpad/demo-repo"));
    try std.testing.expectEqualStrings("ghostty", prettyTitle("~/Desktop/ghostty"));
    try std.testing.expectEqualStrings("vim main.zig", prettyTitle("vim main.zig"));
    try std.testing.expectEqualStrings("~", prettyTitle("~"));
}

test elapsed {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("5s", elapsed(&b, 5));
    try std.testing.expectEqualStrings("2m", elapsed(&b, 125));
    try std.testing.expectEqualStrings("1h 1m", elapsed(&b, 3660));
}

test titleActivity {
    // Claude Code 2.1+
    try std.testing.expectEqual(.busy, titleActivity("◐ Fix the status dot"));
    try std.testing.expectEqual(.busy, titleActivity("◑ Fix the status dot"));
    try std.testing.expectEqual(.idle, titleActivity("✳ Fix the status dot"));
    try std.testing.expectEqual(.busy, titleActivity("> Fix the status dot"));
    try std.testing.expectEqual(.idle, titleActivity("* Fix the status dot"));
    // Spinners
    try std.testing.expectEqual(.busy, titleActivity("⠋ Working"));
    try std.testing.expectEqual(.animated, titleActivity("✻ Refactor"));
    try std.testing.expectEqual(.none, titleActivity("zsh"));
    try std.testing.expectEqual(.none, titleActivity(""));

    try std.testing.expect(titleBusy("◐ x", 60_000)); // static frame still busy
    try std.testing.expect(!titleBusy("✳ x", 0));
    try std.testing.expect(titleBusy("✻ x", 500));
    try std.testing.expect(!titleBusy("✻ x", 10_000));
}

test screenLooksBusy {
    try std.testing.expect(screenLooksBusy("⣻  Generating...\n esc to cancel  auto · Claude Sonnet"));
    try std.testing.expect(screenLooksBusy("✻ Thinking… (esc to interrupt)"));
    try std.testing.expect(!screenLooksBusy("? for shortcuts  auto · Claude Sonnet"));
}

test agentFromTitle {
    try std.testing.expectEqualStrings("Antigravity", agentFromTitle("agy").?);
    try std.testing.expectEqualStrings("Antigravity", agentFromTitle("agy -c").?);
    try std.testing.expectEqualStrings("Claude Code", agentFromTitle("◑ Ghostty fork for agentic workflows").?);
    try std.testing.expectEqualStrings("Claude Code", agentFromTitle("✳ Fix tests").?);
    try std.testing.expectEqualStrings("Agent", agentFromTitle("⠋ Working").?);
    try std.testing.expect(agentFromTitle("agyle") == null);
    try std.testing.expect(agentFromTitle("~/src") == null);
}

test stripMarker {
    try std.testing.expectEqualStrings("Ghostty fork", stripMarker("◑ Ghostty fork"));
    try std.testing.expectEqualStrings("Fix tests", stripMarker("✳ Fix tests"));
    try std.testing.expectEqualStrings("Working", stripMarker("⠋ Working"));
    try std.testing.expectEqualStrings("zsh", stripMarker("zsh"));
    try std.testing.expectEqualStrings("Ghostty fork", prettyTitle("◐ Ghostty fork"));
}

test "avatar monogram never splits a character" {
    try std.testing.expectEqualStrings("G", avatarKind("◑ Ghostty fork").mono);
    try std.testing.expectEqualStrings("?", avatarKind("◑").mono);
    try std.testing.expectEqualStrings("agentic-av-antigravity", avatarKind("Antigravity").class);
}

test titleLooksLikeAgent {
    try std.testing.expect(titleLooksLikeAgent("✳ Claude Code"));
    try std.testing.expect(titleLooksLikeAgent("◐ Fix tests"));
    try std.testing.expect(titleLooksLikeAgent("Gemini CLI"));
    try std.testing.expect(!titleLooksLikeAgent("> make"));
    try std.testing.expect(!titleLooksLikeAgent("~/src"));
}
