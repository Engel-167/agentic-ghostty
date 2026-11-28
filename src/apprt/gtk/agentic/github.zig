//! GitHub page, powered by the `gh` CLI (which handles OAuth via
//! `gh auth login --web`). Shows the current branch's PR and checks,
//! open PRs and issues, and hands them to agents.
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
const json_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

const Author = struct { login: []const u8 = "" };
const Label = struct { name: []const u8 = "" };

pub const Pr = struct {
    number: u32 = 0,
    title: []const u8 = "",
    url: []const u8 = "",
    headRefName: []const u8 = "",
    isDraft: bool = false,
    author: Author = .{},
};

pub const Issue = struct {
    number: u32 = 0,
    title: []const u8 = "",
    url: []const u8 = "",
    author: Author = .{},
    labels: []const Label = &.{},
};

const Check = struct {
    // CheckRun fields
    name: ?[]const u8 = null,
    status: ?[]const u8 = null,
    conclusion: ?[]const u8 = null,
    // StatusContext fields
    context: ?[]const u8 = null,
    state: ?[]const u8 = null,
};

const CurrentPr = struct {
    number: u32 = 0,
    title: []const u8 = "",
    url: []const u8 = "",
    state: []const u8 = "",
    isDraft: bool = false,
    reviewDecision: ?[]const u8 = null,
    statusCheckRollup: []const Check = &.{},
};

const Repo = struct {
    nameWithOwner: []const u8 = "",
    url: []const u8 = "",
};

pub const CheckSummary = struct { passed: usize = 0, failed: usize = 0, pending: usize = 0 };

pub fn summarizeChecks(checks: []const Check) CheckSummary {
    var s: CheckSummary = .{};
    for (checks) |c| {
        const outcome = c.conclusion orelse c.state orelse "";
        const status = c.status orelse "";
        if (std.ascii.eqlIgnoreCase(outcome, "SUCCESS") or
            std.ascii.eqlIgnoreCase(outcome, "NEUTRAL") or
            std.ascii.eqlIgnoreCase(outcome, "SKIPPED"))
        {
            s.passed += 1;
        } else if (std.ascii.eqlIgnoreCase(outcome, "FAILURE") or
            std.ascii.eqlIgnoreCase(outcome, "ERROR") or
            std.ascii.eqlIgnoreCase(outcome, "TIMED_OUT") or
            std.ascii.eqlIgnoreCase(outcome, "CANCELLED") or
            std.ascii.eqlIgnoreCase(outcome, "ACTION_REQUIRED"))
        {
            s.failed += 1;
        } else if (outcome.len == 0 or std.ascii.eqlIgnoreCase(status, "IN_PROGRESS") or
            std.ascii.eqlIgnoreCase(status, "QUEUED") or std.ascii.eqlIgnoreCase(outcome, "PENDING"))
        {
            s.pending += 1;
        } else s.passed += 1;
    }
    return s;
}

pub const GitHub = struct {
    ag: *Agentic,
    root: *gtk.Box,
    stack: *gtk.Stack,
    account: *gtk.Label,
    repo_label: *gtk.Label,
    current_box: *gtk.Box,
    prs: *gtk.ListBox,
    issues: *gtk.ListBox,
    loaded_root: ?[:0]u8 = null,
    repo_url: ?[:0]u8 = null,

    pub fn create(ag: *Agentic) *GitHub {
        const self = alloc.create(GitHub) catch @panic("oom");
        const root = ui.vbox(0);
        const stack = gtk.Stack.new();
        ui.w(stack).setVexpand(1);
        root.append(ui.w(stack));

        // Missing gh
        const missing = ui.status("dialog-information-symbolic", "GitHub CLI not found", "Install `gh` (pacman -S github-cli, brew install gh, …) to browse PRs, issues and checks and to sign in with GitHub.");
        _ = stack.addNamed(ui.w(missing), "missing");

        // Logged out
        const login_page = ui.status("system-users-symbolic", "Sign in to GitHub", "Uses `gh auth login --web`: a browser opens for the OAuth device flow and the token is stored by gh.");
        const login_box = ui.vbox(6);
        ui.w(login_box).setHalign(.center);
        const login_btn = ui.pillButton("system-users-symbolic", "Sign in with GitHub");
        ui.w(login_btn).addCssClass("suggested-action");
        ui.w(login_btn).addCssClass("pill");
        const recheck = gtk.Button.newWithLabel("I've signed in — check again");
        ui.w(recheck).addCssClass("flat");
        login_box.append(ui.w(login_btn));
        login_box.append(ui.w(recheck));
        login_page.setChild(ui.w(login_box));
        _ = stack.addNamed(ui.w(login_page), "login");

        _ = stack.addNamed(ui.w(ui.status("folder-remote-symbolic", "No GitHub repository", "This project has no GitHub remote.")), "norepo");
        const spinner = adw.Spinner.new();
        ui.w(spinner).setSizeRequest(32, 32);
        ui.w(spinner).setHalign(.center);
        ui.w(spinner).setValign(.center);
        _ = stack.addNamed(ui.w(spinner), "loading");

        // Main view
        const main = ui.vbox(6);
        ui.margins(main, 8);
        const head = ui.hbox(6);
        const htexts = ui.vbox(0);
        ui.w(htexts).setHexpand(1);
        const repo_label = ui.heading("");
        const account = ui.dimLabel("");
        htexts.append(ui.w(repo_label));
        htexts.append(ui.w(account));
        head.append(ui.w(htexts));
        const open_repo = ui.iconButton("agentic-link-external-symbolic", "Open repository");
        const refresh_btn = ui.iconButton("agentic-sync-symbolic", "Refresh");
        head.append(ui.w(open_repo));
        head.append(ui.w(refresh_btn));
        main.append(ui.w(head));

        const current_box = ui.vbox(4);
        ui.w(current_box).addCssClass("agentic-card");
        main.append(ui.w(current_box));

        const vs = adw.ViewStack.new();
        const sw = adw.InlineViewSwitcher.new();
        sw.setStack(vs);
        ui.w(sw).setMarginTop(6);
        ui.w(sw).addCssClass("agentic-segmented");
        main.append(ui.w(sw));
        const prs = ui.listBox();
        const issues = ui.listBox();
        _ = vs.addTitled(ui.w(prs), "prs", "Pull requests");
        _ = vs.addTitled(ui.w(issues), "issues", "Issues");
        main.append(ui.w(vs));

        _ = stack.addNamed(ui.w(ui.scrolled(main)), "main");
        stack.setVisibleChildName("loading");

        self.* = .{
            .ag = ag,
            .root = root,
            .stack = stack,
            .account = account,
            .repo_label = repo_label,
            .current_box = current_box,
            .prs = prs,
            .issues = issues,
        };
        ui.onClickPtr(login_btn, GitHub, self, login);
        ui.onClickPtr(recheck, GitHub, self, refresh);
        ui.onClickPtr(refresh_btn, GitHub, self, refresh);
        ui.onClickPtr(open_repo, GitHub, self, openRepo);
        return self;
    }

    pub fn destroy(self: *GitHub) void {
        ui.freeOpt(self.loaded_root);
        ui.freeOpt(self.repo_url);
        alloc.destroy(self);
    }

    pub fn widget(self: *GitHub) *gtk.Widget {
        return ui.w(self.root);
    }

    /// Load if never loaded for the current root.
    pub fn ensureLoaded(self: *GitHub) void {
        const root = self.ag.root orelse return;
        if (self.loaded_root) |l| if (std.mem.eql(u8, l, root)) return;
        self.refresh();
    }

    pub fn refresh(self: *GitHub) void {
        if (!proc.have("gh")) {
            self.stack.setVisibleChildName("missing");
            return;
        }
        const root = self.ag.root orelse return;
        ui.freeOpt(self.loaded_root);
        self.loaded_root = ui.dupeZ(root);
        self.stack.setVisibleChildName("loading");
        proc.run(GitHub, self.ag.alive, root, &.{ "gh", "api", "user", "--jq", ".login" }, null, self, onUser);
    }

    fn onUser(self: *GitHub, r: proc.Result) void {
        if (!r.ok) {
            self.stack.setVisibleChildName("login");
            return;
        }
        const login_name = std.mem.trim(u8, r.stdout, " \n");
        const s = std.fmt.allocPrint(alloc, "Signed in as @{s}", .{login_name}) catch return;
        defer alloc.free(s);
        ui.setLabel(self.account, s);
        if (!self.ag.is_git) {
            self.stack.setVisibleChildName("norepo");
            return;
        }
        const root = self.ag.root orelse return;
        proc.run(GitHub, self.ag.alive, root, &.{ "gh", "repo", "view", "--json", "nameWithOwner,url" }, null, self, onRepo);
    }

    fn onRepo(self: *GitHub, r: proc.Result) void {
        if (!r.ok) {
            self.stack.setVisibleChildName("norepo");
            return;
        }
        const parsed = std.json.parseFromSlice(Repo, alloc, r.stdout, json_opts) catch {
            self.stack.setVisibleChildName("norepo");
            return;
        };
        defer parsed.deinit();
        ui.setLabel(self.repo_label, parsed.value.nameWithOwner);
        ui.freeOpt(self.repo_url);
        self.repo_url = ui.dupeZ(parsed.value.url);
        self.stack.setVisibleChildName("main");

        const root = self.ag.root orelse return;
        proc.run(GitHub, self.ag.alive, root, &.{ "gh", "pr", "view", "--json", "number,title,url,state,isDraft,reviewDecision,statusCheckRollup" }, null, self, onCurrentPr);
        proc.run(GitHub, self.ag.alive, root, &.{ "gh", "pr", "list", "--limit", "30", "--json", "number,title,url,headRefName,isDraft,author" }, null, self, onPrs);
        proc.run(GitHub, self.ag.alive, root, &.{ "gh", "issue", "list", "--limit", "30", "--json", "number,title,url,author,labels" }, null, self, onIssues);
    }

    fn onCurrentPr(self: *GitHub, r: proc.Result) void {
        ui.clearBox(self.current_box);
        const inner = ui.vbox(4);
        ui.margins(inner, 8);
        self.current_box.append(ui.w(inner));
        const branch = self.ag.branch orelse "HEAD";

        if (!r.ok) {
            const t = std.fmt.allocPrint(alloc, "No pull request for {s}", .{branch}) catch return;
            defer alloc.free(t);
            inner.append(ui.w(ui.labelZ(t)));
            const create_btn = ui.secondaryButton("agentic-git-pull-request-symbolic", "Create pull request");
            ui.onClickPtr(create_btn, GitHub, self, createPr);
            inner.append(ui.w(create_btn));
            return;
        }
        const parsed = std.json.parseFromSlice(CurrentPr, alloc, r.stdout, json_opts) catch return;
        defer parsed.deinit();
        const pr = parsed.value;

        const title = std.fmt.allocPrint(alloc, "#{d} {s}", .{ pr.number, pr.title }) catch return;
        defer alloc.free(title);
        const tl = ui.labelZ(title);
        ui.w(tl).addCssClass("heading");
        tl.setEllipsize(.none);
        tl.setWrap(1);
        inner.append(ui.w(tl));

        const sum = summarizeChecks(pr.statusCheckRollup);
        const state = std.fmt.allocPrint(alloc, "{s}{s}{s}  ·  checks ✓{d} ✗{d} ◌{d}", .{
            pr.state,
            if (pr.isDraft) " (draft)" else "",
            if (pr.reviewDecision) |d| (if (std.mem.eql(u8, d, "APPROVED")) " · approved" else if (std.mem.eql(u8, d, "CHANGES_REQUESTED")) " · changes requested" else "") else "",
            sum.passed,
            sum.failed,
            sum.pending,
        }) catch return;
        defer alloc.free(state);
        const sl = ui.labelZ(state);
        ui.w(sl).addCssClass("caption");
        if (sum.failed > 0) ui.w(sl).addCssClass("error");
        inner.append(ui.w(sl));

        const actions = ui.hbox(4);
        const num = pr.number;
        self.prButton(actions, "agentic-diff-symbolic", "Review diff", .diff, num, pr.url, pr.title);
        self.prButton(actions, "agentic-globe-symbolic", "Open in browser", .browser, num, pr.url, pr.title);
        self.prButton(actions, "agentic-workflow-symbolic", "Show checks", .checks, num, pr.url, pr.title);
        if (sum.failed > 0) self.prButton(actions, "agentic-sparkle-fill-symbolic", "Ask agent to fix failing checks", .fix_checks, num, pr.url, pr.title);
        inner.append(ui.w(actions));
    }

    fn onPrs(self: *GitHub, r: proc.Result) void {
        self.prs.removeAll();
        if (!r.ok) return;
        const parsed = std.json.parseFromSlice([]const Pr, alloc, r.stdout, json_opts) catch return;
        defer parsed.deinit();
        self.ag.setBadge(.github, parsed.value.len);
        if (parsed.value.len == 0) {
            self.prs.append(ui.w(ui.dimLabel("No open pull requests")));
            return;
        }
        for (parsed.value) |pr| {
            const row = ui.hbox(4);
            ui.w(row).addCssClass("agentic-file-row");
            row.append(ui.w(itemIcon(if (pr.isDraft) "agentic-git-pull-request-symbolic" else "agentic-git-pull-request-symbolic", if (pr.isDraft) "agentic-faint" else "agentic-added")));
            const texts = itemTexts(pr.number, pr.title, pr.author.login, pr.headRefName, pr.isDraft);
            const open = flatButton(texts);
            Action.bind(open, self, .browser, pr.number, pr.url, pr.title);
            row.append(ui.w(open));
            const hover = ui.hoverBox();
            self.prButton(hover, "agentic-diff-symbolic", "Review diff", .diff, pr.number, pr.url, pr.title);
            self.prButton(hover, "agentic-sparkle-fill-symbolic", "Ask agent to review", .agent_review, pr.number, pr.url, pr.title);
            self.prButton(hover, "agentic-git-branch-symbolic", "Checkout", .checkout, pr.number, pr.url, pr.title);
            row.append(ui.w(hover));
            self.prs.append(ui.w(row));
        }
    }

    fn onIssues(self: *GitHub, r: proc.Result) void {
        self.issues.removeAll();
        if (!r.ok) return;
        const parsed = std.json.parseFromSlice([]const Issue, alloc, r.stdout, json_opts) catch return;
        defer parsed.deinit();
        if (parsed.value.len == 0) {
            self.issues.append(ui.w(ui.dimLabel("No open issues")));
            return;
        }
        for (parsed.value) |is| {
            const row = ui.hbox(4);
            ui.margins(row, 2);
            var labels: std.ArrayList(u8) = .empty;
            defer labels.deinit(alloc);
            for (is.labels, 0..) |l, i| {
                if (i > 0) labels.appendSlice(alloc, ", ") catch {};
                labels.appendSlice(alloc, l.name) catch {};
            }
            ui.w(row).addCssClass("agentic-file-row");
            row.append(ui.w(itemIcon("agentic-issue-opened-symbolic", "agentic-added")));
            const texts = itemTexts(is.number, is.title, is.author.login, labels.items, false);
            const open = flatButton(texts);
            Action.bind(open, self, .browser, is.number, is.url, is.title);
            row.append(ui.w(open));
            const hover = ui.hoverBox();
            self.prButton(hover, "agentic-sparkle-fill-symbolic", "Fix with agent (new worktree)", .fix_issue, is.number, is.url, is.title);
            row.append(ui.w(hover));
            self.issues.append(ui.w(row));
        }
    }

    fn prButton(self: *GitHub, box: *gtk.Box, icon: [:0]const u8, tip: [:0]const u8, kind: Action.Kind, num: u32, url: []const u8, title: []const u8) void {
        const b = ui.iconButton(icon, tip);
        Action.bind(b, self, kind, num, url, title);
        box.append(ui.w(b));
    }

    const Action = struct {
        gh: *GitHub,
        kind: Kind,
        number: u32,
        url: [:0]u8,
        title: [:0]u8,

        const Kind = enum { browser, diff, checkout, checks, agent_review, fix_issue, fix_checks };

        fn bind(btn: *gtk.Button, gh: *GitHub, kind: Kind, number: u32, url: []const u8, title: []const u8) void {
            ui.onClick(btn, Action, .{
                .gh = gh,
                .kind = kind,
                .number = number,
                .url = ui.dupeZ(url),
                .title = ui.dupeZ(title),
            }, run);
        }

        pub fn deinit(self: *Action) void {
            alloc.free(self.url);
            alloc.free(self.title);
        }

        fn run(self: *Action) void {
            const gh = self.gh;
            const ag = gh.ag;
            const root = ag.root orelse return;
            var nb: [16]u8 = undefined;
            const n = std.fmt.bufPrint(&nb, "{d}", .{self.number}) catch return;
            switch (self.kind) {
                .browser => ag.openUrl(self.url),
                .diff => {
                    const ctx = TextCtx.create(gh, self.number, self.title, .diff);
                    proc.run(TextCtx, ag.alive, root, &.{ "gh", "pr", "diff", n, "--color", "never" }, null, ctx, TextCtx.done);
                },
                .checks => {
                    const ctx = TextCtx.create(gh, self.number, self.title, .text);
                    proc.run(TextCtx, ag.alive, root, &.{ "gh", "pr", "checks", n }, null, ctx, TextCtx.done);
                },
                .checkout => {
                    ag.toast("Checking out…");
                    proc.run(GitHub, ag.alive, root, &.{ "gh", "pr", "checkout", n }, null, gh, onCheckout);
                },
                .agent_review => {
                    const prompt = std.fmt.allocPrint(alloc, "Review GitHub pull request #{d} (\"{s}\"). Use `gh pr view {d}` and `gh pr diff {d}` to read it. Report bugs, risky changes and missing tests, ordered by severity. Do not modify files.", .{ self.number, self.title, self.number, self.number }) catch return;
                    defer alloc.free(prompt);
                    ag.agents.launch(agentSpec(ag), root, prompt, false);
                },
                .fix_issue => {
                    const prompt = std.fmt.allocPrint(alloc, "Fix GitHub issue #{d}: \"{s}\". Read the full issue with `gh issue view {d} --comments`, implement the fix with tests, and commit on this branch.", .{ self.number, self.title, self.number }) catch return;
                    defer alloc.free(prompt);
                    ag.agents.launch(agentSpec(ag), root, prompt, true);
                },
                .fix_checks => {
                    const prompt = std.fmt.allocPrint(alloc, "The CI checks for pull request #{d} are failing. Use `gh pr checks {d}` and `gh run view --log-failed` to find out why, then fix the problems.", .{ self.number, self.number }) catch return;
                    defer alloc.free(prompt);
                    ag.agents.launch(agentSpec(ag), root, prompt, false);
                },
            }
        }
    };

    fn onCheckout(self: *GitHub, r: proc.Result) void {
        const msg = std.mem.trim(u8, if (r.ok) r.stdout else r.stderr, " \n");
        self.ag.toast(if (msg.len > 0) lastLine(msg) else if (r.ok) "Checked out" else "Checkout failed");
        self.ag.changes.refresh();
    }

    fn login(self: *GitHub) void {
        _ = self.ag.newTab("gh auth login --web --git-protocol https", self.ag.root, "GitHub sign-in");
    }

    fn createPr(self: *GitHub) void {
        _ = self.ag.newTab("gh pr create", self.ag.root, "Create PR");
    }

    fn openRepo(self: *GitHub) void {
        if (self.repo_url) |u| self.ag.openUrl(u);
    }
};

const TextCtx = struct {
    gh: *GitHub,
    number: u32,
    title: [:0]u8,
    kind: enum { diff, text },

    fn create(gh: *GitHub, number: u32, title: []const u8, kind: @FieldType(TextCtx, "kind")) *TextCtx {
        const c = alloc.create(TextCtx) catch @panic("oom");
        c.* = .{ .gh = gh, .number = number, .title = ui.dupeZ(title), .kind = kind };
        return c;
    }

    fn done(self: *TextCtx, r: proc.Result) void {
        defer {
            alloc.free(self.title);
            alloc.destroy(self);
        }
        var tb: [32]u8 = undefined;
        const t = std.fmt.bufPrint(&tb, "PR #{d}", .{self.number}) catch "PR";
        const out = if (r.stdout.len > 0) r.stdout else r.stderr;
        switch (self.kind) {
            .diff => self.gh.ag.review.showDiff(self.title, t, out, null),
            .text => self.gh.ag.review.showText(self.title, t, out),
        }
    }
};

fn agentSpec(ag: *Agentic) @import("agents.zig").Spec {
    const agents = ag.agents;
    if (agents.specs.items.len > 0) return agents.specs.items[0];
    return @import("agents.zig").builtin[0];
}

fn itemTexts(number: u32, title: []const u8, author: []const u8, extra: []const u8, draft: bool) *gtk.Box {
    const texts = ui.vbox(0);
    ui.w(texts).setHexpand(1);
    const tl = ui.labelZ(title);
    texts.append(ui.w(tl));
    const sub = std.fmt.allocPrintSentinel(alloc, "#{d} · {s}{s}{s}{s}", .{
        number,
        author,
        if (extra.len > 0) " · " else "",
        extra,
        if (draft) " · draft" else "",
    }, 0) catch return texts;
    defer alloc.free(sub);
    texts.append(ui.w(ui.meta(sub)));
    const tip = ui.dupeZ(title);
    defer alloc.free(tip);
    ui.w(texts).setTooltipText(tip);
    return texts;
}

fn flatButton(child: *gtk.Box) *gtk.Button {
    return ui.rowButton(child);
}

fn itemIcon(icon: [:0]const u8, class: [:0]const u8) *gtk.Image {
    const i = ui.image(icon, 14);
    ui.w(i).addCssClass(class);
    ui.w(i).setValign(.start);
    ui.w(i).setMarginTop(3);
    return i;
}

fn lastLine(s: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, s, '\n')) |i| s[i + 1 ..] else s;
}

test summarizeChecks {
    const checks = [_]Check{
        .{ .name = "build", .status = "COMPLETED", .conclusion = "SUCCESS" },
        .{ .name = "test", .status = "COMPLETED", .conclusion = "FAILURE" },
        .{ .name = "lint", .status = "IN_PROGRESS", .conclusion = "" },
        .{ .context = "ci/legacy", .state = "PENDING" },
    };
    const s = summarizeChecks(&checks);
    try std.testing.expectEqual(@as(usize, 1), s.passed);
    try std.testing.expectEqual(@as(usize, 1), s.failed);
    try std.testing.expectEqual(@as(usize, 2), s.pending);
}

test "parse pr list" {
    const data =
        \\[{"author":{"login":"octo","is_bot":false},"headRefName":"feat","isDraft":true,"number":7,"title":"Add x","url":"https://github.com/o/r/pull/7"}]
    ;
    const parsed = try std.json.parseFromSlice([]const Pr, std.testing.allocator, data, json_opts);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 7), parsed.value[0].number);
    try std.testing.expectEqualStrings("octo", parsed.value[0].author.login);
    try std.testing.expect(parsed.value[0].isDraft);
}
