//! Profile button in the header bar: the GitHub avatar (via `gh api user`)
//! and a popover with your contributions to the current project.
//!
//! Project stats come from local git (`git log --author`, matched on your
//! git email and your GitHub noreply address), so they work offline and
//! for repos that are not on GitHub. When `gh` is signed in, the popover
//! also shows your PRs / issues / reviews in the repo and your GitHub
//! contributions over the last year (one GraphQL call).
const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const ui = @import("ui.zig");
const proc = @import("proc.zig");
const Agentic = @import("main.zig").Agentic;

const alloc = ui.alloc;
const log = std.log.scoped(.agentic_profile);
const json_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

/// Weeks shown in the contribution grid.
pub const heat_weeks = 26;
const heat_cells = heat_weeks * 7;
/// Days of history kept per load (grid + streak).
pub const history_days = 371;

/// Reload the popover at most this often (seconds) for the same project.
const reload_after = 120;

/// The avatar is downloaded at most once per process; windows share it.
var avatar_fetched = false;

const User = struct {
    id: u64 = 0,
    login: []const u8 = "",
    name: ?[]const u8 = null,
    avatar_url: []const u8 = "",
    html_url: []const u8 = "",
    public_repos: u32 = 0,
    followers: u32 = 0,
    location: ?[]const u8 = null,
    created_at: []const u8 = "",
};

const Count = struct { issueCount: u32 = 0 };
const Gql = struct {
    data: ?struct {
        viewer: ?struct {
            contributionsCollection: struct {
                contributionCalendar: struct { totalContributions: u32 = 0 } = .{},
                totalCommitContributions: u32 = 0,
                totalPullRequestContributions: u32 = 0,
                totalIssueContributions: u32 = 0,
                totalPullRequestReviewContributions: u32 = 0,
            } = .{},
        } = null,
        prs: ?Count = null,
        merged: ?Count = null,
        issues: ?Count = null,
        reviews: ?Count = null,
        repository: ?struct { stargazerCount: u32 = 0, forkCount: u32 = 0 } = null,
    } = null,
};

const viewer_fields =
    \\viewer{contributionsCollection{contributionCalendar{totalContributions}
    \\totalCommitContributions totalPullRequestContributions totalIssueContributions
    \\totalPullRequestReviewContributions}}
;
const query_viewer = "query{" ++ viewer_fields ++ "}";
const query_repo =
    "query($pr:String!,$merged:String!,$issues:String!,$reviews:String!,$owner:String!,$name:String!){" ++
    viewer_fields ++
    \\ prs:search(query:$pr,type:ISSUE){issueCount}
    \\ merged:search(query:$merged,type:ISSUE){issueCount}
    \\ issues:search(query:$issues,type:ISSUE){issueCount}
    \\ reviews:search(query:$reviews,type:ISSUE){issueCount}
    \\ repository(owner:$owner,name:$name){stargazerCount forkCount}}
    ;

pub const Profile = struct {
    ag: *Agentic,
    button: *gtk.MenuButton,
    popover: *gtk.Popover,
    avatar: *adw.Avatar,
    big: *adw.Avatar,
    name: *gtk.Label,
    handle: *gtk.Label,
    social: *gtk.Label,
    open_btn: *gtk.Button,
    signin_btn: *gtk.Button,
    project_title: *gtk.Label,
    stats_box: *gtk.Box,
    not_git: *gtk.Label,
    commits: *gtk.Label,
    adds: *gtk.Label,
    dels: *gtk.Label,
    files: *gtk.Label,
    cells: [heat_cells]*gtk.Widget,
    heat_caption: *gtk.Label,
    span: *gtk.Label,
    github_line: *gtk.Label,
    code_line: *gtk.Label,
    year_line: *gtk.Label,

    login: ?[:0]u8 = null,
    html_url: ?[:0]u8 = null,
    user_id: u64 = 0,
    loaded_root: ?[:0]u8 = null,
    loaded_at: i64 = 0,
    stats: LogStats = .{},
    total_commits: ?u64 = null,
    first_ago_ok: bool = false,

    pub fn create(ag: *Agentic) *Profile {
        const self = alloc.create(Profile) catch @panic("oom");

        const button = gtk.MenuButton.new();
        ui.w(button).addCssClass("agentic-profile");
        ui.w(button).setTooltipText("Your profile");
        ui.w(button).setValign(.center);
        ui.w(button).setFocusOnClick(0);
        ui.w(button).setCanFocus(0);
        const avatar = adw.Avatar.new(22, null, 1);
        button.setChild(ui.w(avatar));

        const pop = gtk.Popover.new();
        ui.w(pop).addCssClass("agentic-profile-popover");
        const root = ui.vbox(0);
        ui.w(root).setSizeRequest(344, -1);

        // Identity header.
        const head = ui.hbox(12);
        ui.w(head).addCssClass("agentic-profile-head");
        const big = adw.Avatar.new(52, null, 1);
        ui.w(big).setValign(.center);
        head.append(ui.w(big));
        const ids = ui.vbox(1);
        ui.w(ids).setHexpand(1);
        ui.w(ids).setValign(.center);
        const name = ui.label("");
        ui.w(name).addCssClass("agentic-profile-name");
        const handle = ui.mono("");
        ui.w(handle).addCssClass("agentic-meta");
        const social = ui.meta("");
        ids.append(ui.w(name));
        ids.append(ui.w(handle));
        ids.append(ui.w(social));
        head.append(ui.w(ids));
        const open_btn = ui.iconButton("agentic-link-external-symbolic", "Open GitHub profile");
        ui.w(open_btn).setValign(.start);
        head.append(ui.w(open_btn));
        root.append(ui.w(head));

        const signin_btn = ui.primaryButton("agentic-mark-github-symbolic", "Sign in with GitHub");
        ui.w(signin_btn).setMarginStart(12);
        ui.w(signin_btn).setMarginEnd(12);
        ui.w(signin_btn).setMarginBottom(10);
        ui.w(signin_btn).setVisible(0);
        root.append(ui.w(signin_btn));

        // This project.
        const sec = ui.section("This project");
        const project_title = ui.mono("");
        ui.w(project_title).addCssClass("agentic-meta");
        ui.w(project_title).setMarginStart(6);
        sec.box.insertChildAfter(ui.w(project_title), ui.w(sec.box).getFirstChild());
        const refresh = sec.action("agentic-sync-symbolic", "Refresh");
        root.append(ui.w(sec.box));

        const not_git = ui.hint("Not a git repository.");
        ui.w(not_git).addCssClass("agentic-profile-pad");
        ui.w(not_git).setVisible(0);
        root.append(ui.w(not_git));

        const stats_box = ui.vbox(8);
        ui.w(stats_box).addCssClass("agentic-profile-pad");
        const cards = ui.hbox(6);
        cards.setHomogeneous(1);
        const commits = statCard(cards, "agentic-git-commit-symbolic", "commits");
        const lines_card = statCardBox(cards, "agentic-diff-symbolic", "lines");
        const adds = ui.label("");
        ui.w(adds).addCssClass("agentic-add-text");
        const dels = ui.label("");
        ui.w(dels).addCssClass("agentic-del-text");
        {
            const row = ui.hbox(6);
            ui.w(row).addCssClass("agentic-profile-value");
            row.append(ui.w(adds));
            row.append(ui.w(dels));
            lines_card.insertChildAfter(ui.w(row), null);
        }
        const files = statCard(cards, "agentic-file-symbolic", "files touched");
        stats_box.append(ui.w(cards));

        // Contribution grid: columns are weeks, rows Sun..Sat.
        const grid = gtk.Grid.new();
        grid.setRowSpacing(3);
        grid.setColumnSpacing(3);
        ui.w(grid).setHalign(.center);
        ui.w(grid).addCssClass("agentic-heat");
        var cells: [heat_cells]*gtk.Widget = undefined;
        for (0..heat_weeks) |col| for (0..7) |row| {
            const cell = ui.w(gtk.Box.new(.horizontal, 0));
            cell.setSizeRequest(9, 9);
            cell.addCssClass("agentic-heat-cell");
            grid.attach(cell, @intCast(col), @intCast(row), 1, 1);
            cells[col * 7 + row] = cell;
        };
        stats_box.append(ui.w(grid));
        const heat_row = ui.hbox(6);
        const heat_caption = ui.meta("");
        ui.w(heat_caption).setHexpand(1);
        heat_row.append(ui.w(heat_caption));
        heat_row.append(ui.w(ui.meta("Less")));
        for (0..5) |lv| {
            const c = ui.w(gtk.Box.new(.horizontal, 0));
            c.setSizeRequest(9, 9);
            c.setValign(.center);
            c.addCssClass("agentic-heat-cell");
            c.addCssClass(heat_classes[lv]);
            heat_row.append(c);
        }
        heat_row.append(ui.w(ui.meta("More")));
        stats_box.append(ui.w(heat_row));

        const span = infoRow(stats_box, "agentic-calendar-symbolic");
        const github_line = infoRow(stats_box, "agentic-git-pull-request-symbolic");
        const code_line = infoRow(stats_box, "agentic-file-code-symbolic");
        root.append(ui.w(stats_box));

        // GitHub, last year.
        const gsec = ui.section("GitHub · last 12 months");
        root.append(ui.w(gsec.box));
        const ybox = ui.vbox(0);
        ui.w(ybox).addCssClass("agentic-profile-pad");
        ui.w(ybox).addCssClass("agentic-profile-last");
        const year_line = infoRow(ybox, "agentic-graph-symbolic");
        root.append(ui.w(ybox));

        pop.setChild(ui.w(root));
        button.setPopover(pop);

        self.* = .{
            .ag = ag,
            .button = button,
            .popover = pop,
            .avatar = avatar,
            .big = big,
            .name = name,
            .handle = handle,
            .social = social,
            .open_btn = open_btn,
            .signin_btn = signin_btn,
            .project_title = project_title,
            .stats_box = stats_box,
            .not_git = not_git,
            .commits = commits,
            .adds = adds,
            .dels = dels,
            .files = files,
            .cells = cells,
            .heat_caption = heat_caption,
            .span = span,
            .github_line = github_line,
            .code_line = code_line,
            .year_line = year_line,
        };
        self.showSignedOut();
        ui.onClickPtr(open_btn, Profile, self, openProfile);
        ui.onClickPtr(signin_btn, Profile, self, signIn);
        ui.onClickPtr(refresh, Profile, self, reload);
        _ = gobject.Object.signals.notify.connect(button, *Profile, onActive, self, .{ .detail = "active" });

        self.loadCachedAvatar();
        self.loadUser();
        return self;
    }

    pub fn destroy(self: *Profile) void {
        ui.freeOpt(self.login);
        ui.freeOpt(self.html_url);
        ui.freeOpt(self.loaded_root);
        alloc.destroy(self);
    }

    pub fn widget(self: *Profile) *gtk.Widget {
        return ui.w(self.button);
    }

    /// Open the popover (also used by the snapshot hook).
    pub fn popup(self: *Profile) void {
        self.button.popup();
    }

    fn onActive(_: *gtk.MenuButton, _: *gobject.ParamSpec, self: *Profile) callconv(.c) void {
        if (self.button.getActive() == 0) return;
        const root = self.ag.root orelse return;
        const now = nowSecs();
        if (self.loaded_root) |l| if (std.mem.eql(u8, l, root) and now - self.loaded_at < reload_after) return;
        self.reload();
    }

    fn openProfile(self: *Profile) void {
        const url = self.html_url orelse return;
        self.button.popdown();
        self.ag.openUrl(url);
    }

    fn signIn(self: *Profile) void {
        self.button.popdown();
        if (!proc.have("gh")) {
            self.ag.toast("Install the GitHub CLI (gh) to sign in");
            return;
        }
        _ = self.ag.newTab("gh auth login --web --git-protocol https", self.ag.root, "GitHub sign-in");
    }

    // ---------------------------------------------------------------
    // GitHub identity and avatar

    fn loadUser(self: *Profile) void {
        if (!proc.have("gh")) {
            self.loadGitIdentity();
            return;
        }
        proc.run(Profile, self.ag.alive, null, &.{ "gh", "api", "user" }, null, self, onUser);
    }

    fn onUser(self: *Profile, r: proc.Result) void {
        if (!r.ok) {
            self.showSignedOut();
            self.loadGitIdentity();
            return;
        }
        const parsed = std.json.parseFromSlice(User, alloc, r.stdout, json_opts) catch {
            self.loadGitIdentity();
            return;
        };
        defer parsed.deinit();
        const u = parsed.value;
        ui.freeOpt(self.login);
        self.login = ui.dupeZ(u.login);
        ui.freeOpt(self.html_url);
        self.html_url = ui.dupeZ(u.html_url);
        self.user_id = u.id;

        const display = if (u.name) |n| (if (n.len > 0) n else u.login) else u.login;
        self.setName(display);
        var hb: [160]u8 = undefined;
        ui.setLabel(self.handle, if (u.location) |loc|
            std.fmt.bufPrint(&hb, "@{s} · {s}", .{ u.login, loc }) catch u.login
        else
            std.fmt.bufPrint(&hb, "@{s}", .{u.login}) catch u.login);
        var sb: [160]u8 = undefined;
        ui.setLabel(self.social, std.fmt.bufPrint(&sb, "{d} follower{s} · {d} repos{s}{s}", .{
            u.followers,
            if (u.followers == 1) "" else "s",
            u.public_repos,
            if (u.created_at.len >= 4) " · since " else "",
            if (u.created_at.len >= 4) u.created_at[0..4] else "",
        }) catch "");
        ui.w(self.social).setVisible(1);
        ui.w(self.open_btn).setVisible(1);
        ui.w(self.signin_btn).setVisible(0);
        var tb: [128]u8 = undefined;
        ui.w(self.button).setTooltipText(ui.fmtZBuf(&tb, "@{s}", .{u.login}));

        if (!avatar_fetched and u.avatar_url.len > 0 and u.id != 0) {
            avatar_fetched = true;
            self.fetchAvatar(u.avatar_url);
        } else self.loadCachedAvatar();
    }

    /// Without gh: show the git identity of the current project.
    fn loadGitIdentity(self: *Profile) void {
        proc.run(Profile, self.ag.alive, self.ag.root, &.{ "git", "var", "GIT_AUTHOR_IDENT" }, null, self, onGitIdentity);
    }

    fn onGitIdentity(self: *Profile, r: proc.Result) void {
        if (!r.ok) return;
        const id = parseIdent(r.stdout);
        if (id.name.len > 0) self.setName(id.name);
        ui.setLabel(self.handle, id.email);
    }

    fn showSignedOut(self: *Profile) void {
        self.setName("Not signed in");
        ui.setLabel(self.handle, "Sign in to see your GitHub stats");
        ui.w(self.social).setVisible(0);
        ui.w(self.open_btn).setVisible(0);
        ui.w(self.signin_btn).setVisible(1);
    }

    fn setName(self: *Profile, name: []const u8) void {
        ui.setLabel(self.name, name);
        const z = ui.dupeZ(name);
        defer alloc.free(z);
        self.avatar.setText(z);
        self.big.setText(z);
    }

    fn avatarPath() [:0]u8 {
        return ui.fmtZ("{s}/ghostty/agentic/avatar", .{std.mem.span(glib.getUserCacheDir())});
    }

    fn loadCachedAvatar(self: *Profile) void {
        const path = avatarPath();
        defer alloc.free(path);
        if (glib.fileTest(path, .{ .exists = true }) == 0) return;
        var err: ?*glib.Error = null;
        const tex = gdk.Texture.newFromFilename(path, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer tex.as(gobject.Object).unref();
        self.avatar.setCustomImage(tex.as(gdk.Paintable));
        self.big.setCustomImage(tex.as(gdk.Paintable));
    }

    fn fetchAvatar(self: *Profile, url: []const u8) void {
        self.loadCachedAvatar();
        const dir = ui.fmtZ("{s}/ghostty/agentic", .{std.mem.span(glib.getUserCacheDir())});
        defer alloc.free(dir);
        _ = glib.mkdirWithParents(dir, 0o700);
        const tmp = ui.fmtZ("{s}/avatar.part", .{dir});
        defer alloc.free(tmp);
        const sized = ui.fmtZ("{s}{s}s=128", .{ url, if (std.mem.indexOfScalar(u8, url, '?') != null) "&" else "?" });
        defer alloc.free(sized);
        proc.run(Profile, self.ag.alive, null, &.{ "curl", "-fsSL", "--max-time", "20", "-o", tmp, sized }, null, self, onAvatar);
    }

    fn onAvatar(self: *Profile, r: proc.Result) void {
        const dir = ui.fmtZ("{s}/ghostty/agentic", .{std.mem.span(glib.getUserCacheDir())});
        defer alloc.free(dir);
        const tmp = ui.fmtZ("{s}/avatar.part", .{dir});
        defer alloc.free(tmp);
        if (!r.ok) {
            log.info("avatar download failed: {s}", .{r.stderr});
            return;
        }
        const path = avatarPath();
        defer alloc.free(path);
        _ = glib.rename(tmp, path);
        self.loadCachedAvatar();
        // Other windows show the fresh avatar when they next load.
    }

    // ---------------------------------------------------------------
    // Project stats

    pub fn reload(self: *Profile) void {
        const root = self.ag.root orelse return;
        ui.freeOpt(self.loaded_root);
        self.loaded_root = ui.dupeZ(root);
        self.loaded_at = nowSecs();
        ui.setLabel(self.project_title, ui.basename(root));
        self.total_commits = null;

        ui.w(self.not_git).setVisible(@intFromBool(!self.ag.is_git));
        ui.w(self.stats_box).setVisible(@intFromBool(self.ag.is_git));
        if (self.ag.is_git) {
            ui.setLabel(self.span, "Reading history…");
            proc.run(Profile, self.ag.alive, root, &.{ "git", "var", "GIT_AUTHOR_IDENT" }, null, self, onIdent);
            proc.run(Profile, self.ag.alive, root, &.{ "git", "rev-list", "--count", "--no-merges", "--branches", "--remotes", "--tags" }, null, self, onTotal);
            proc.run(Profile, self.ag.alive, root, &.{ "git", "grep", "-z", "-I", "-c", "" }, null, self, onGrep);
        }

        if (self.login == null) {
            ui.setLabel(self.github_line, "Sign in with GitHub to see your PRs and reviews here");
            ui.setLabel(self.year_line, "Not signed in");
            return;
        }
        ui.setLabel(self.year_line, "Loading…");
        if (self.ag.is_git) {
            ui.setLabel(self.github_line, "Loading…");
            proc.run(Profile, self.ag.alive, root, &.{ "gh", "repo", "view", "--json", "nameWithOwner" }, null, self, onRepo);
        } else self.runGraphql(null);
    }

    fn onIdent(self: *Profile, r: proc.Result) void {
        const root = self.ag.root orelse return;
        const id = parseIdent(if (r.ok) r.stdout else "");
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(arena, &.{ "git", "log", "--no-merges", "--branches", "--remotes", "--tags", "-F", "-i", "--format=@%at", "--numstat" }) catch return;
        if (id.email.len > 0) argv.append(arena, std.fmt.allocPrint(arena, "--author=<{s}>", .{id.email}) catch return) catch return;
        if (self.login) |l| {
            argv.append(arena, std.fmt.allocPrint(arena, "--author=<{s}@users.noreply.github.com>", .{l}) catch return) catch return;
            argv.append(arena, std.fmt.allocPrint(arena, "--author=+{s}@users.noreply.github.com>", .{l}) catch return) catch return;
        }
        if (argv.items.len == 10) {
            ui.setLabel(self.span, "Set git user.email to see your commits");
            return;
        }
        proc.run(Profile, self.ag.alive, root, argv.items, null, self, onLog);
    }

    fn onLog(self: *Profile, r: proc.Result) void {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const now = nowSecs();
        const off = utcOffset();
        self.stats = parseLog(arena_state.allocator(), if (r.ok) r.stdout else "", now, off);
        const s = &self.stats;

        var b1: [32]u8 = undefined;
        ui.setLabel(self.commits, std.fmt.bufPrint(&b1, "{d}", .{s.commits}) catch "");
        var b2: [32]u8 = undefined;
        var n2: [24]u8 = undefined;
        ui.setLabel(self.adds, std.fmt.bufPrint(&b2, "+{s}", .{ui.compactNum(&n2, s.added)}) catch "");
        var b3: [32]u8 = undefined;
        var n3: [24]u8 = undefined;
        ui.setLabel(self.dels, std.fmt.bufPrint(&b3, "−{s}", .{ui.compactNum(&n3, s.deleted)}) catch "");
        var b4: [32]u8 = undefined;
        var n4: [24]u8 = undefined;
        ui.setLabel(self.files, std.fmt.bufPrint(&b4, "{s}", .{ui.compactNum(&n4, s.files)}) catch "");

        // Grid: the last column is the current week.
        const today = localDay(now, off);
        const today_wd: usize = @intCast(@mod(today + 4, 7)); // 1970-01-01 was a Thursday
        var max: u16 = 0;
        for (s.days[0..heat_cells]) |d| max = @max(max, d);
        var in_window: u32 = 0;
        for (0..heat_cells) |i| {
            const col = i / 7;
            const row = i % 7;
            const cell = self.cells[i];
            for (heat_classes) |c| cell.removeCssClass(c);
            // Days ago for this cell.
            const back = (heat_weeks - 1 - col) * 7 + today_wd;
            if (row > back) {
                cell.setOpacity(0);
                continue;
            }
            const ago_days = back - row;
            cell.setOpacity(1);
            const n = s.days[ago_days];
            in_window += n;
            cell.addCssClass(heat_classes[heatLevel(n, max)]);
            const day_ts = (today - @as(i64, @intCast(ago_days))) * 86400;
            var date_buf: [64]u8 = undefined;
            const date = fmtDate(&date_buf, day_ts, "%a %b %-d");
            var tb: [96]u8 = undefined;
            cell.setTooltipText(ui.fmtZBuf(&tb, "{d} commit{s} · {s}", .{ n, if (n == 1) "" else "s", date }));
        }

        var cb: [96]u8 = undefined;
        const streak = s.streak();
        ui.setLabel(self.heat_caption, if (streak > 1)
            std.fmt.bufPrint(&cb, "{d} in 6 months · {d}-day streak", .{ in_window, streak }) catch ""
        else
            std.fmt.bufPrint(&cb, "{d} commit{s} in 6 months", .{ in_window, if (in_window == 1) "" else "s" }) catch "");
        self.updateSpan();
    }

    fn onTotal(self: *Profile, r: proc.Result) void {
        if (!r.ok) return;
        self.total_commits = std.fmt.parseInt(u64, std.mem.trim(u8, r.stdout, " \n"), 10) catch return;
        self.updateSpan();
    }

    fn updateSpan(self: *Profile) void {
        const s = &self.stats;
        var buf: [192]u8 = undefined;
        var w_: std.Io.Writer = .fixed(&buf);
        if (s.commits == 0) {
            w_.writeAll("No commits by you yet") catch {};
        } else {
            const now = nowSecs();
            var a1: [32]u8 = undefined;
            var a2: [32]u8 = undefined;
            w_.print("Since {s} · last {s}", .{ ago(&a1, now - s.first), ago(&a2, now - s.last) }) catch {};
        }
        if (self.total_commits) |t| if (t > 0 and s.commits > 0) {
            var nb: [24]u8 = undefined;
            const pct = @as(f64, @floatFromInt(s.commits)) * 100.0 / @as(f64, @floatFromInt(t));
            if (pct < 0.1)
                w_.print(" · <0.1% of {s}", .{ui.compactNum(&nb, t)}) catch {}
            else
                w_.print(" · {d:.0}% of {s}", .{ pct, ui.compactNum(&nb, t) }) catch {};
        };
        ui.setLabel(self.span, w_.buffered());
    }

    fn onGrep(self: *Profile, r: proc.Result) void {
        if (!r.ok) {
            ui.setLabel(self.code_line, "");
            return;
        }
        const c = parseGrep(r.stdout);
        var buf: [192]u8 = undefined;
        var w_: std.Io.Writer = .fixed(&buf);
        var n1: [24]u8 = undefined;
        var n2: [24]u8 = undefined;
        w_.print("{s} lines · {s} files", .{ ui.compactNum(&n1, c.lines), ui.compactNum(&n2, c.files) }) catch {};
        for (c.top()) |lang| {
            if (lang.lines == 0 or c.lines == 0) break;
            const pct = @as(f64, @floatFromInt(lang.lines)) * 100.0 / @as(f64, @floatFromInt(c.lines));
            if (pct < 1) break;
            w_.print(" · {s} {d:.0}%", .{ lang.name, pct }) catch {};
        }
        ui.setLabel(self.code_line, w_.buffered());
    }

    fn onRepo(self: *Profile, r: proc.Result) void {
        if (!r.ok) {
            ui.setLabel(self.github_line, "No GitHub remote");
            self.runGraphql(null);
            return;
        }
        const parsed = std.json.parseFromSlice(struct { nameWithOwner: []const u8 = "" }, alloc, r.stdout, json_opts) catch {
            self.runGraphql(null);
            return;
        };
        defer parsed.deinit();
        self.runGraphql(if (parsed.value.nameWithOwner.len > 0) parsed.value.nameWithOwner else null);
    }

    fn runGraphql(self: *Profile, repo: ?[]const u8) void {
        const login = self.login orelse return;
        const slug = repo orelse {
            proc.run(Profile, self.ag.alive, null, &.{ "gh", "api", "graphql", "-f", "query=" ++ query_viewer }, null, self, onGraphql);
            return;
        };
        const slash = std.mem.indexOfScalar(u8, slug, '/') orelse return;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const f = std.fmt.allocPrint;
        proc.run(Profile, self.ag.alive, null, &.{
            "gh",                                                                                               "api",                                                                        "graphql",
            "-f",                                                                                               "query=" ++ query_repo,                                                       "-f",
            f(a, "pr=repo:{s} type:pr author:{s}", .{ slug, login }) catch return,                              "-f",                                                                         f(a, "merged=repo:{s} type:pr is:merged author:{s}", .{ slug, login }) catch return,
            "-f",                                                                                               f(a, "issues=repo:{s} type:issue author:{s}", .{ slug, login }) catch return, "-f",
            f(a, "reviews=repo:{s} type:pr reviewed-by:{s} -author:{s}", .{ slug, login, login }) catch return, "-f",                                                                         f(a, "owner={s}", .{slug[0..slash]}) catch return,
            "-f",                                                                                               f(a, "name={s}", .{slug[slash + 1 ..]}) catch return,
        }, null, self, onGraphql);
    }

    fn onGraphql(self: *Profile, r: proc.Result) void {
        if (!r.ok) {
            ui.setLabel(self.year_line, "Couldn't reach GitHub");
            return;
        }
        const parsed = std.json.parseFromSlice(Gql, alloc, r.stdout, json_opts) catch {
            ui.setLabel(self.year_line, "Couldn't read GitHub's answer");
            return;
        };
        defer parsed.deinit();
        const data = parsed.value.data orelse return;
        if (data.viewer) |v| {
            const c = v.contributionsCollection;
            var buf: [160]u8 = undefined;
            ui.setLabel(self.year_line, std.fmt.bufPrint(&buf, "{d} contributions · {d} commits · {d} PRs · {d} reviews", .{
                c.contributionCalendar.totalContributions,
                c.totalCommitContributions,
                c.totalPullRequestContributions,
                c.totalPullRequestReviewContributions,
            }) catch "");
        }
        if (data.prs) |prs| {
            var buf: [160]u8 = undefined;
            var sb: [24]u8 = undefined;
            const stars = if (data.repository) |repo| ui.compactNum(&sb, repo.stargazerCount) else "?";
            ui.setLabel(self.github_line, std.fmt.bufPrint(&buf, "{d} PR{s} ({d} merged) · {d} issue{s} · {d} review{s} · ★ {s}", .{
                prs.issueCount,
                if (prs.issueCount == 1) "" else "s",
                if (data.merged) |m| m.issueCount else 0,
                if (data.issues) |i| i.issueCount else 0,
                if ((if (data.issues) |i| i.issueCount else 0) == 1) "" else "s",
                if (data.reviews) |rv| rv.issueCount else 0,
                if ((if (data.reviews) |rv| rv.issueCount else 0) == 1) "" else "s",
                stars,
            }) catch "");
        }
    }
};

// -------------------------------------------------------------------
// Widgets

const heat_classes = [_][:0]const u8{ "heat-0", "heat-1", "heat-2", "heat-3", "heat-4" };

fn statCardBox(parent: *gtk.Box, icon: [:0]const u8, caption: [:0]const u8) *gtk.Box {
    const card = ui.vbox(2);
    ui.w(card).addCssClass("agentic-usage-card");
    const cap = ui.hbox(4);
    const img = ui.image(icon, 12);
    ui.w(img).addCssClass("agentic-faint");
    cap.append(ui.w(img));
    cap.append(ui.w(ui.meta(caption)));
    card.append(ui.w(cap));
    parent.append(ui.w(card));
    return card;
}

fn statCard(parent: *gtk.Box, icon: [:0]const u8, caption: [:0]const u8) *gtk.Label {
    const card = statCardBox(parent, icon, caption);
    const v = ui.label("");
    ui.w(v).addCssClass("agentic-profile-value");
    card.insertChildAfter(ui.w(v), null);
    return v;
}

fn infoRow(parent: *gtk.Box, icon: [:0]const u8) *gtk.Label {
    const row = ui.hbox(8);
    ui.w(row).addCssClass("agentic-profile-info");
    const img = ui.image(icon, 14);
    ui.w(img).addCssClass("agentic-faint");
    ui.w(img).setValign(.start);
    row.append(ui.w(img));
    const l = ui.hint("");
    ui.w(l).addCssClass("agentic-meta");
    ui.w(l).setHexpand(1);
    row.append(ui.w(l));
    parent.append(ui.w(row));
    return l;
}

// -------------------------------------------------------------------
// Pure helpers

fn nowSecs() i64 {
    return @divTrunc(glib.getRealTime(), 1_000_000);
}

fn utcOffset() i64 {
    const dt = glib.DateTime.newNowLocal() orelse return 0;
    defer dt.unref();
    return @divTrunc(dt.getUtcOffset(), 1_000_000);
}

fn localDay(ts: i64, off: i64) i64 {
    return @divFloor(ts + off, 86400);
}

fn fmtDate(buf: []u8, ts: i64, fmt: [:0]const u8) []const u8 {
    const dt = glib.DateTime.newFromUnixUtc(ts) orelse return "";
    defer dt.unref();
    const s = dt.format(fmt) orelse return "";
    defer glib.free(s);
    const span = std.mem.span(s);
    const n = @min(span.len, buf.len);
    @memcpy(buf[0..n], span[0..n]);
    return buf[0..n];
}

pub const Ident = struct { name: []const u8 = "", email: []const u8 = "" };

/// Parse `git var GIT_AUTHOR_IDENT`: "Name <email> 1700000000 +0100".
pub fn parseIdent(out: []const u8) Ident {
    const lt = std.mem.indexOfScalar(u8, out, '<') orelse return .{};
    const gt = std.mem.indexOfScalarPos(u8, out, lt, '>') orelse return .{};
    return .{
        .name = std.mem.trim(u8, out[0..lt], " "),
        .email = out[lt + 1 .. gt],
    };
}

pub const LogStats = struct {
    commits: u32 = 0,
    added: u64 = 0,
    deleted: u64 = 0,
    files: u32 = 0,
    first: i64 = 0,
    last: i64 = 0,
    /// Commits per local day: `days[0]` is today, `days[i]` i days ago.
    days: [history_days]u16 = @splat(0),

    /// Consecutive days with commits, ending today (or yesterday, so a
    /// streak isn't lost before you've committed today).
    pub fn streak(self: *const LogStats) u32 {
        var i: usize = if (self.days[0] == 0) 1 else 0;
        var n: u32 = 0;
        while (i < self.days.len and self.days[i] > 0) : (i += 1) n += 1;
        return n;
    }
};

/// Parse `git log --format=@%at --numstat`.
pub fn parseLog(a: std.mem.Allocator, out: []const u8, now: i64, off: i64) LogStats {
    var s: LogStats = .{};
    var files: std.StringHashMapUnmanaged(void) = .empty;
    const today = localDay(now, off);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '@') {
            const ts = std.fmt.parseInt(i64, line[1..], 10) catch continue;
            s.commits += 1;
            if (s.first == 0 or ts < s.first) s.first = ts;
            if (ts > s.last) s.last = ts;
            const back = today - localDay(ts, off);
            if (back >= 0 and back < history_days) {
                const i: usize = @intCast(back);
                s.days[i] +|= 1;
            }
            continue;
        }
        var cols = std.mem.splitScalar(u8, line, '\t');
        const add = cols.next() orelse continue;
        const del = cols.next() orelse continue;
        const path = cols.rest();
        if (path.len == 0) continue;
        s.added += std.fmt.parseInt(u64, add, 10) catch 0;
        s.deleted += std.fmt.parseInt(u64, del, 10) catch 0;
        files.put(a, path, {}) catch {};
    }
    s.files = files.count();
    return s;
}

pub fn heatLevel(n: u16, max: u16) usize {
    if (n == 0 or max == 0) return 0;
    const l = (@as(u32, n) * 4 + max - 1) / max;
    return @min(4, @max(1, l));
}

/// "3d ago"-style relative time.
pub fn ago(buf: []u8, secs_: i64) []const u8 {
    const secs: u64 = @intCast(@max(0, secs_));
    const d = secs / 86400;
    return (if (secs < 3600)
        std.fmt.bufPrint(buf, "{d}m ago", .{secs / 60})
    else if (d < 1)
        std.fmt.bufPrint(buf, "{d}h ago", .{secs / 3600})
    else if (d < 45)
        std.fmt.bufPrint(buf, "{d}d ago", .{d})
    else if (d < 365)
        std.fmt.bufPrint(buf, "{d}mo ago", .{d / 30})
    else
        std.fmt.bufPrint(buf, "{d:.1}y ago", .{@as(f64, @floatFromInt(d)) / 365.0})) catch "";
}

const langs = [_]struct { []const u8, []const u8 }{
    .{ "zig", "Zig" },        .{ "c", "C" },            .{ "h", "C" },
    .{ "cpp", "C++" },        .{ "cc", "C++" },         .{ "hpp", "C++" },
    .{ "m", "Obj-C" },        .{ "swift", "Swift" },    .{ "rs", "Rust" },
    .{ "go", "Go" },          .{ "py", "Python" },      .{ "js", "JavaScript" },
    .{ "jsx", "JavaScript" }, .{ "mjs", "JavaScript" }, .{ "ts", "TypeScript" },
    .{ "tsx", "TypeScript" }, .{ "java", "Java" },      .{ "kt", "Kotlin" },
    .{ "rb", "Ruby" },        .{ "php", "PHP" },        .{ "cs", "C#" },
    .{ "lua", "Lua" },        .{ "sh", "Shell" },       .{ "bash", "Shell" },
    .{ "zsh", "Shell" },      .{ "fish", "Shell" },     .{ "css", "CSS" },
    .{ "scss", "CSS" },       .{ "html", "HTML" },      .{ "vue", "Vue" },
    .{ "svelte", "Svelte" },  .{ "astro", "Astro" },    .{ "md", "Markdown" },
    .{ "blp", "Blueprint" },  .{ "nix", "Nix" },        .{ "dart", "Dart" },
    .{ "ex", "Elixir" },      .{ "exs", "Elixir" },     .{ "hs", "Haskell" },
    .{ "ml", "OCaml" },       .{ "scala", "Scala" },    .{ "sql", "SQL" },
};
const lang_names = blk: {
    @setEvalBranchQuota(20_000);
    var names: []const []const u8 = &.{};
    for (langs) |l| {
        for (names) |n| {
            if (std.mem.eql(u8, n, l[1])) break;
        } else names = names ++ [_][]const u8{l[1]};
    }
    break :blk names;
};

pub fn language(path: []const u8) ?usize {
    const base = ui.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    const ext = base[dot + 1 ..];
    for (langs) |l| if (std.ascii.eqlIgnoreCase(ext, l[0])) {
        for (lang_names, 0..) |n, i| if (std.mem.eql(u8, n, l[1])) return i;
    };
    return null;
}

pub const CodeStats = struct {
    lines: u64 = 0,
    files: u64 = 0,
    per_lang: [lang_names.len]u64 = @splat(0),

    pub const Lang = struct { name: []const u8 = "", lines: u64 = 0 };

    pub fn top(self: *const CodeStats) [3]Lang {
        var out: [3]Lang = .{ .{}, .{}, .{} };
        for (self.per_lang, 0..) |n, i| {
            var j: usize = 0;
            while (j < 3 and out[j].lines >= n) : (j += 1) {}
            if (j == 3) continue;
            var k: usize = 2;
            while (k > j) : (k -= 1) out[k] = out[k - 1];
            out[j] = .{ .name = lang_names[i], .lines = n };
        }
        return out;
    }
};

/// Parse `git grep -z -I -c ''`: "path\0count\n" per text file.
pub fn parseGrep(out: []const u8) CodeStats {
    var c: CodeStats = .{};
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        const nul = std.mem.indexOfScalar(u8, line, 0) orelse continue;
        const n = std.fmt.parseInt(u64, line[nul + 1 ..], 10) catch continue;
        c.lines += n;
        c.files += 1;
        if (language(line[0..nul])) |i| c.per_lang[i] += n;
    }
    return c;
}

test parseIdent {
    const id = parseIdent("Jane Doe <jane@example.com> 1700000000 +0100\n");
    try std.testing.expectEqualStrings("Jane Doe", id.name);
    try std.testing.expectEqualStrings("jane@example.com", id.email);
    try std.testing.expectEqualStrings("", parseIdent("garbage").email);
}

test parseLog {
    const now: i64 = 1_700_000_000;
    const out = std.fmt.comptimePrint("@{d}\n\n10\t2\tsrc/a.zig\n-\t-\timg.png\n" ++
        "@{d}\n\n3\t1\tsrc/a.zig\n1\t0\tREADME.md\n@{d}\n", .{ now - 60, now - 86400, now - 10 * 86400 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = parseLog(arena.allocator(), out, now, 0);
    try std.testing.expectEqual(3, s.commits);
    try std.testing.expectEqual(14, s.added);
    try std.testing.expectEqual(3, s.deleted);
    try std.testing.expectEqual(3, s.files);
    try std.testing.expectEqual(now - 10 * 86400, s.first);
    try std.testing.expectEqual(now - 60, s.last);
    try std.testing.expectEqual(1, s.days[0]);
    try std.testing.expectEqual(1, s.days[1]);
    try std.testing.expectEqual(1, s.days[10]);
    try std.testing.expectEqual(2, s.streak());
}

test heatLevel {
    try std.testing.expectEqual(0, heatLevel(0, 10));
    try std.testing.expectEqual(1, heatLevel(1, 10));
    try std.testing.expectEqual(4, heatLevel(10, 10));
    try std.testing.expectEqual(2, heatLevel(5, 10));
}

test ago {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("5m ago", ago(&buf, 300));
    try std.testing.expectEqualStrings("3d ago", ago(&buf, 3 * 86400 + 5));
    try std.testing.expectEqualStrings("3mo ago", ago(&buf, 95 * 86400));
}

test parseGrep {
    const c = parseGrep("src/a.zig\x00100\nsrc/b.c\x0050\nLICENSE\x0020\n");
    try std.testing.expectEqual(170, c.lines);
    try std.testing.expectEqual(3, c.files);
    const t = c.top();
    try std.testing.expectEqualStrings("Zig", t[0].name);
    try std.testing.expectEqual(100, t[0].lines);
    try std.testing.expectEqualStrings("C", t[1].name);
    try std.testing.expectEqual(0, t[2].lines);
}
