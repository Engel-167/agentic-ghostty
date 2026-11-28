//! Usage page: token usage and estimated API-equivalent cost for Claude
//! Code, computed locally from its transcripts
//! (`~/.claude/projects/**/*.jsonl`). Parsing runs on a worker thread.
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
const log = std.log.scoped(.agentic_usage);

/// USD per million tokens.
pub const Price = struct {
    input: f64,
    output: f64,
    cache_write_5m: f64,
    cache_write_1h: f64,
    cache_read: f64,

    fn std_(input: f64, output: f64, cache_read: f64) Price {
        return .{
            .input = input,
            .output = output,
            .cache_write_5m = input * 1.25,
            .cache_write_1h = input * 2.0,
            .cache_read = cache_read,
        };
    }
};

/// Model-id substring → price. First match wins, so more specific
/// entries come first. First-party API list prices (Nov 2026); these are
/// estimates of API-equivalent cost, not what a subscription is billed.
pub const prices = [_]struct { []const u8, Price }{
    .{ "fable-5-2", Price.std_(8, 40, 0.20) },
    .{ "mythos-5-2", Price.std_(8, 40, 0.20) },
    .{ "fable-5-1", Price.std_(10, 50, 1.0) },
    .{ "mythos-5-1", Price.std_(10, 50, 1.0) },
    .{ "fable-5", Price.std_(10, 50, 1.0) },
    .{ "mythos-5", Price.std_(10, 50, 1.0) },
    .{ "opus-5-5", Price.std_(4, 20, 0.20) },
    .{ "opus-5", Price.std_(5, 25, 0.50) },
    .{ "opus-4-8", Price.std_(5, 25, 0.50) },
    .{ "opus-4-7", Price.std_(5, 25, 0.50) },
    .{ "opus-4-6", Price.std_(5, 25, 0.50) },
    .{ "opus-4-5", Price.std_(5, 25, 0.50) },
    .{ "opus-4", Price.std_(15, 75, 1.50) },
    .{ "sonnet-5-5", Price.std_(2, 10, 0.10) },
    .{ "sonnet-5", Price.std_(2, 10, 0.20) },
    .{ "sonnet-4", Price.std_(3, 15, 0.30) },
    .{ "sonnet", Price.std_(3, 15, 0.30) },
    .{ "haiku-5-5", Price.std_(0.10, 0.50, 0.01) },
    .{ "haiku-4-5", Price.std_(1, 5, 0.10) },
    .{ "haiku", Price.std_(0.80, 4, 0.08) },
};

pub fn priceFor(model: []const u8) ?Price {
    for (prices) |p| {
        if (std.mem.indexOf(u8, model, p[0]) != null) return p[1];
    }
    return null;
}

pub const Tokens = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_write_5m: u64 = 0,
    cache_write_1h: u64 = 0,
    cache_read: u64 = 0,
    cost: f64 = 0,
    messages: u64 = 0,

    pub fn total(self: Tokens) u64 {
        return self.input + self.output + self.cache_write_5m + self.cache_write_1h + self.cache_read;
    }

    fn add(self: *Tokens, o: Tokens) void {
        self.input += o.input;
        self.output += o.output;
        self.cache_write_5m += o.cache_write_5m;
        self.cache_write_1h += o.cache_write_1h;
        self.cache_read += o.cache_read;
        self.cost += o.cost;
        self.messages += o.messages;
    }
};

pub fn costOf(t: Tokens, p: Price) f64 {
    const m = 1_000_000.0;
    return @as(f64, @floatFromInt(t.input)) * p.input / m +
        @as(f64, @floatFromInt(t.output)) * p.output / m +
        @as(f64, @floatFromInt(t.cache_write_5m)) * p.cache_write_5m / m +
        @as(f64, @floatFromInt(t.cache_write_1h)) * p.cache_write_1h / m +
        @as(f64, @floatFromInt(t.cache_read)) * p.cache_read / m;
}

const Line = struct {
    type: []const u8 = "",
    timestamp: []const u8 = "",
    requestId: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    message: ?struct {
        id: ?[]const u8 = null,
        model: ?[]const u8 = null,
        usage: ?struct {
            input_tokens: u64 = 0,
            output_tokens: u64 = 0,
            cache_creation_input_tokens: u64 = 0,
            cache_read_input_tokens: u64 = 0,
            cache_creation: ?struct {
                ephemeral_5m_input_tokens: u64 = 0,
                ephemeral_1h_input_tokens: u64 = 0,
            } = null,
        } = null,
    } = null,
};

/// Parse an RFC 3339 UTC timestamp ("2026-10-28T01:49:42.376Z") to unix
/// seconds. Offsets other than Z are accepted as `+hh:mm`/`-hh:mm`.
pub fn parseTimestamp(s: []const u8) ?i64 {
    if (s.len < 19) return null;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const h = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const mi = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const se = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    // days_from_civil (Howard Hinnant)
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(mo + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    var t = days * 86400 + h * 3600 + mi * 60 + se;
    // Offset
    var i: usize = 19;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    if (i + 6 <= s.len and (s[i] == '+' or s[i] == '-')) {
        const oh = std.fmt.parseInt(i64, s[i + 1 .. i + 3], 10) catch 0;
        const om = std.fmt.parseInt(i64, s[i + 4 .. i + 6], 10) catch 0;
        const off = oh * 3600 + om * 60;
        t = if (s[i] == '+') t - off else t + off;
    }
    return t;
}

/// Aggregated report handed back to the UI thread.
pub const Report = struct {
    today: Tokens = .{},
    window5h: Tokens = .{},
    week: Tokens = .{},
    month: Tokens = .{},
    models: std.StringArrayHashMapUnmanaged(Tokens) = .empty,
    projects: std.StringArrayHashMapUnmanaged(Tokens) = .empty,
    unknown_models: bool = false,
    files: usize = 0,
    arena: std.heap.ArenaAllocator,

    fn deinit(self: *Report) void {
        self.arena.deinit();
    }
};

const Bounds = struct { now: i64, today: i64, month: i64, week: i64, window5h: i64 };

fn localBounds() Bounds {
    const now_dt = glib.DateTime.newNowLocal() orelse return .{ .now = 0, .today = 0, .month = 0, .week = 0, .window5h = 0 };
    defer now_dt.unref();
    const now = now_dt.toUnix();
    const y = now_dt.getYear();
    const m = now_dt.getMonth();
    const d = now_dt.getDayOfMonth();
    const tz = now_dt.getTimezone();
    const midnight = glib.DateTime.new(tz, y, m, d, 0, 0, 0) orelse return .{ .now = now, .today = now - 86400, .month = now - 30 * 86400, .week = now - 7 * 86400, .window5h = now - 5 * 3600 };
    defer midnight.unref();
    const month_dt = glib.DateTime.new(tz, y, m, 1, 0, 0, 0) orelse return .{ .now = now, .today = midnight.toUnix(), .month = now - 30 * 86400, .week = now - 7 * 86400, .window5h = now - 5 * 3600 };
    defer month_dt.unref();
    const today = midnight.toUnix();
    return .{
        .now = now,
        .today = today,
        .month = month_dt.toUnix(),
        .week = today - 6 * 86400,
        .window5h = now - 5 * 3600,
    };
}

/// Accumulate one transcript into `report`.
fn scanFile(report: *Report, seen: *std.AutoHashMapUnmanaged(u64, void), data: []const u8, b: Bounds) void {
    const ra = report.arena.allocator();
    var line_arena = std.heap.ArenaAllocator.init(alloc);
    defer line_arena.deinit();
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        // Cheap prefilter before JSON parsing.
        if (std.mem.indexOf(u8, raw, "\"usage\"") == null) continue;
        if (std.mem.indexOf(u8, raw, "\"assistant\"") == null) continue;
        _ = line_arena.reset(.retain_capacity);
        const line = std.json.parseFromSliceLeaky(Line, line_arena.allocator(), raw, .{
            .ignore_unknown_fields = true,
        }) catch continue;
        if (!std.mem.eql(u8, line.type, "assistant")) continue;
        const msg = line.message orelse continue;
        const usage = msg.usage orelse continue;
        const ts = parseTimestamp(line.timestamp) orelse continue;
        if (ts < @min(b.month, b.week)) continue;

        // Streaming writes the same message several times; count once.
        var h = std.hash.Wyhash.init(0);
        h.update(msg.id orelse "");
        h.update(line.requestId orelse "");
        const key = h.final();
        if (msg.id != null) {
            const gop = seen.getOrPut(alloc, key) catch continue;
            if (gop.found_existing) continue;
        }

        const model = msg.model orelse "unknown";
        if (std.mem.eql(u8, model, "<synthetic>")) continue;
        var t: Tokens = .{
            .input = usage.input_tokens,
            .output = usage.output_tokens,
            .cache_read = usage.cache_read_input_tokens,
            .messages = 1,
        };
        if (usage.cache_creation) |cc| {
            t.cache_write_5m = cc.ephemeral_5m_input_tokens;
            t.cache_write_1h = cc.ephemeral_1h_input_tokens;
            // Older logs only have the total.
            if (t.cache_write_5m + t.cache_write_1h == 0) t.cache_write_5m = usage.cache_creation_input_tokens;
        } else {
            t.cache_write_5m = usage.cache_creation_input_tokens;
        }
        if (priceFor(model)) |p| {
            t.cost = costOf(t, p);
        } else report.unknown_models = true;

        if (ts >= b.today) report.today.add(t);
        if (ts >= b.window5h) report.window5h.add(t);
        if (ts >= b.week) report.week.add(t);
        if (ts >= b.month) {
            report.month.add(t);
            const mgop = report.models.getOrPut(ra, model) catch continue;
            if (!mgop.found_existing) {
                mgop.key_ptr.* = ra.dupe(u8, model) catch continue;
                mgop.value_ptr.* = .{};
            }
            mgop.value_ptr.add(t);
            const proj = ui.basename(line.cwd orelse "unknown");
            const pgop = report.projects.getOrPut(ra, proj) catch continue;
            if (!pgop.found_existing) {
                pgop.key_ptr.* = ra.dupe(u8, proj) catch continue;
                pgop.value_ptr.* = .{};
            }
            pgop.value_ptr.add(t);
        }
    }
}

/// Recursively collect .jsonl files modified since `since`.
fn collect(dir: *gio.File, depth: u8, since: i64, out: *std.ArrayList([:0]u8)) void {
    var err: ?*glib.Error = null;
    const en = dir.enumerateChildren("standard::name,standard::type,time::modified", .{ .nofollow_symlinks = true }, null, &err) orelse {
        if (err) |e| e.free();
        return;
    };
    defer en.unref();
    while (true) {
        const info = en.nextFile(null, null) orelse break;
        defer info.unref();
        const name = std.mem.span(info.getName());
        const child = dir.getChild(info.getName());
        defer child.unref();
        switch (info.getFileType()) {
            .directory => if (depth > 0) collect(child, depth - 1, since, out),
            .regular => {
                if (!std.mem.endsWith(u8, name, ".jsonl")) continue;
                const mtime = info.getAttributeUint64("time::modified");
                if (@as(i64, @intCast(mtime)) < since) continue;
                const p = child.getPath() orelse continue;
                defer glib.free(p);
                out.append(alloc, ui.dupeZ(std.mem.span(p))) catch {};
            },
            else => {},
        }
    }
}

fn claudeDirs(out: *std.ArrayList([:0]u8)) void {
    if (std.c.getenv("CLAUDE_CONFIG_DIR")) |d| {
        var it = std.mem.splitScalar(u8, std.mem.span(d), ',');
        while (it.next()) |p| {
            const s = std.fmt.allocPrintSentinel(alloc, "{s}/projects", .{std.mem.trim(u8, p, " ")}, 0) catch continue;
            out.append(alloc, s) catch {};
        }
    }
    const home = std.mem.span(glib.getHomeDir());
    out.append(alloc, ui.fmtZ("{s}/.claude/projects", .{home})) catch {};
    out.append(alloc, ui.fmtZ("{s}/.config/claude/projects", .{home})) catch {};
}

/// Worker thread state.
const Job = struct {
    usage: *Usage,
    alive: *proc.Alive,
    report: Report,

    fn run(data: ?*anyopaque) callconv(.c) ?*anyopaque {
        const job: *Job = @ptrCast(@alignCast(data.?));
        const b = localBounds();
        var dirs: std.ArrayList([:0]u8) = .empty;
        defer {
            for (dirs.items) |d| alloc.free(d);
            dirs.deinit(alloc);
        }
        claudeDirs(&dirs);
        var files: std.ArrayList([:0]u8) = .empty;
        defer {
            for (files.items) |f| alloc.free(f);
            files.deinit(alloc);
        }
        for (dirs.items) |d| {
            const f = gio.File.newForPath(d);
            defer f.unref();
            collect(f, 3, @min(b.month, b.week), &files);
        }
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(alloc);
        for (files.items) |path| {
            const f = gio.File.newForPath(path);
            defer f.unref();
            var contents: [*]u8 = undefined;
            var len: usize = 0;
            if (f.loadContents(null, &contents, &len, null, null) == 0) continue;
            defer glib.free(contents);
            scanFile(&job.report, &seen, contents[0..len], b);
            job.report.files += 1;
        }
        _ = glib.idleAdd(deliver, job);
        return null;
    }

    fn deliver(data: ?*anyopaque) callconv(.c) c_int {
        const job: *Job = @ptrCast(@alignCast(data.?));
        defer {
            job.alive.unref();
            alloc.destroy(job);
        }
        if (!job.alive.alive) {
            job.report.deinit();
            return 0;
        }
        job.usage.show(job.report);
        return 0;
    }
};

pub const Usage = struct {
    ag: *Agentic,
    root: *gtk.Box,
    stack: *gtk.Stack,
    cards: *gtk.Box,
    models: *gtk.ListBox,
    projects: *gtk.ListBox,
    note: *gtk.Label,
    report: ?Report = null,
    loading: bool = false,
    loaded_at: i64 = 0,

    pub fn create(ag: *Agentic) *Usage {
        const self = alloc.create(Usage) catch @panic("oom");
        const root = ui.vbox(0);

        const head = ui.section("Claude Code usage");
        const refresh_btn = head.action("agentic-sync-symbolic", "Rescan transcripts");
        root.append(ui.w(head.box));

        const stack = gtk.Stack.new();
        const spinner = adw.Spinner.new();
        ui.w(spinner).setSizeRequest(32, 32);
        ui.w(spinner).setMarginTop(24);
        _ = stack.addNamed(ui.w(spinner), "loading");
        _ = stack.addNamed(ui.w(ui.status("agentic-graph-symbolic", "No usage found", "No Claude Code transcripts from this month were found in ~/.claude/projects.")), "empty");

        const body = ui.vbox(0);
        const cards = ui.vbox(6);
        ui.w(cards).addCssClass("agentic-usage-cards");
        body.append(ui.w(cards));
        body.append(ui.w(ui.section("By model").box));
        const models = ui.listBox();
        body.append(ui.w(models));
        body.append(ui.w(ui.section("By project").box));
        const projects = ui.listBox();
        body.append(ui.w(projects));
        const note = ui.hint("");
        ui.margins(note, 12);
        body.append(ui.w(note));
        _ = stack.addNamed(ui.w(body), "report");
        stack.setVisibleChildName("loading");
        root.append(ui.w(stack));

        self.* = .{
            .ag = ag,
            .root = root,
            .stack = stack,
            .cards = cards,
            .models = models,
            .projects = projects,
            .note = note,
        };
        ui.onClickPtr(refresh_btn, Usage, self, refresh);
        return self;
    }

    pub fn destroy(self: *Usage) void {
        if (self.report) |*r| r.deinit();
        alloc.destroy(self);
    }

    pub fn widget(self: *Usage) *gtk.Widget {
        return ui.w(ui.scrolled(self.root));
    }

    /// Today's estimated spend, once a report has loaded.
    pub fn todayCost(self: *Usage) ?f64 {
        const r = self.report orelse return null;
        return r.today.cost;
    }

    /// Load if never loaded or older than five minutes.
    pub fn ensureLoaded(self: *Usage) void {
        const now = @divTrunc(glib.getRealTime(), 1_000_000);
        if (self.report != null and now - self.loaded_at < 300) return;
        self.refresh();
    }

    pub fn refresh(self: *Usage) void {
        if (self.loading) return;
        self.loading = true;
        if (self.report == null) self.stack.setVisibleChildName("loading");
        const job = alloc.create(Job) catch return;
        job.* = .{
            .usage = self,
            .alive = self.ag.alive.ref(),
            .report = .{ .arena = std.heap.ArenaAllocator.init(alloc) },
        };
        const t = glib.Thread.new("agentic-usage", Job.run, job);
        t.unref();
    }

    fn show(self: *Usage, report: Report) void {
        self.loading = false;
        self.loaded_at = @divTrunc(glib.getRealTime(), 1_000_000);
        if (self.report) |*r| r.deinit();
        self.report = report;
        const r = &self.report.?;

        ui.clearBox(self.cards);
        self.models.removeAll();
        self.projects.removeAll();
        if (r.month.messages == 0 and r.week.messages == 0) {
            self.stack.setVisibleChildName("empty");
            return;
        }
        self.stack.setVisibleChildName("report");

        // Hero: this month, then today / 5h / 7 days.
        self.cards.append(hero(r.month));
        const grid = gtk.Grid.new();
        grid.setColumnSpacing(6);
        grid.setColumnHomogeneous(1);
        grid.attach(card("Today", r.today), 0, 0, 1, 1);
        grid.attach(card("Last 5h", r.window5h), 1, 0, 1, 1);
        grid.attach(card("7 days", r.week), 2, 0, 1, 1);
        self.cards.append(ui.w(grid));

        sortByCost(&r.models);
        for (r.models.keys(), r.models.values()) |k, v| self.models.append(breakdownRow(k, v, r.month.cost));
        sortByCost(&r.projects);
        for (r.projects.keys()[0..@min(r.projects.count(), 8)], r.projects.values()[0..@min(r.projects.count(), 8)]) |k, v|
            self.projects.append(breakdownRow(k, v, r.month.cost));

        const note = ui.fmtZ("Estimated at API list prices from {d} transcript files this month{s}. Subscription plans are not billed per token.", .{
            r.files,
            if (r.unknown_models) "; some models have no known price" else "",
        });
        defer alloc.free(note);
        self.note.setText(note);
    }
};

fn sortByCost(map: *std.StringArrayHashMapUnmanaged(Tokens)) void {
    const Ctx = struct {
        values: []const Tokens,
        pub fn lessThan(c: @This(), a: usize, b: usize) bool {
            return c.values[a].cost > c.values[b].cost;
        }
    };
    map.sort(Ctx{ .values = map.values() });
}

fn hero(t: Tokens) *gtk.Widget {
    const box = ui.vbox(2);
    ui.w(box).addCssClass("agentic-usage-hero");
    const l = ui.label("THIS MONTH");
    ui.w(l).addCssClass("agentic-section-title");
    box.append(ui.w(l));
    const cost = ui.fmtZ("${d:.2}", .{t.cost});
    defer alloc.free(cost);
    const cl = ui.label(cost);
    ui.w(cl).addCssClass("agentic-usage-amount");
    box.append(ui.w(cl));
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    const sub = ui.fmtZ("{s} tokens · {s} output · {d} messages", .{ ui.compactNum(&b1, t.total()), ui.compactNum(&b2, t.output), t.messages });
    defer alloc.free(sub);
    box.append(ui.w(ui.meta(sub)));
    return ui.w(box);
}

fn card(title: [:0]const u8, t: Tokens) *gtk.Widget {
    const box = ui.vbox(2);
    ui.w(box).addCssClass("agentic-usage-card");
    var tb: [32]u8 = undefined;
    const up = std.ascii.upperString(&tb, title[0..@min(title.len, tb.len)]);
    const tl = ui.labelZ(up);
    ui.w(tl).addCssClass("agentic-section-title");
    box.append(ui.w(tl));
    const cost = ui.fmtZ("${d:.2}", .{t.cost});
    defer alloc.free(cost);
    const cl = ui.label(cost);
    ui.w(cl).addCssClass("agentic-usage-value");
    box.append(ui.w(cl));
    var b1: [16]u8 = undefined;
    const sub = ui.fmtZ("{s} tok", .{ui.compactNum(&b1, t.total())});
    defer alloc.free(sub);
    box.append(ui.w(ui.meta(sub)));
    return ui.w(box);
}

fn breakdownRow(name: []const u8, t: Tokens, total: f64) *gtk.Widget {
    const row = ui.vbox(3);
    ui.w(row).addCssClass("agentic-usage-row");
    const top = ui.hbox(6);
    const nl = ui.labelZ(name);
    ui.w(nl).setHexpand(1);
    nl.setEllipsize(.middle);
    top.append(ui.w(nl));
    const cost = ui.fmtZ("${d:.2}", .{t.cost});
    defer alloc.free(cost);
    const cl = ui.mono(cost);
    ui.w(cl).addCssClass("agentic-usage-cost");
    top.append(ui.w(cl));
    row.append(ui.w(top));

    const bar = gtk.LevelBar.newForInterval(0, 1);
    bar.setValue(if (total > 0) @min(1.0, t.cost / total) else 0);
    ui.w(bar).addCssClass("agentic-share");
    row.append(ui.w(bar));

    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    const sub = ui.fmtZ("{s} in · {s} out · {s} cached · {d} msgs", .{
        ui.compactNum(&b1, t.input + t.cache_write_5m + t.cache_write_1h),
        ui.compactNum(&b2, t.output),
        ui.compactNum(&b3, t.cache_read),
        t.messages,
    });
    defer alloc.free(sub);
    row.append(ui.w(ui.meta(sub)));
    return ui.w(row);
}

test parseTimestamp {
    try std.testing.expectEqual(@as(?i64, 0), parseTimestamp("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1793152182), parseTimestamp("2026-10-28T01:49:42.376Z"));
    try std.testing.expectEqual(@as(?i64, 1793152182), parseTimestamp("2026-10-28T03:49:42+02:00"));
}

test priceFor {
    try std.testing.expectEqual(@as(f64, 4), priceFor("claude-opus-5-5").?.input);
    try std.testing.expectEqual(@as(f64, 5), priceFor("claude-opus-5").?.input);
    try std.testing.expectEqual(@as(f64, 2), priceFor("claude-sonnet-5-5").?.input);
    try std.testing.expectEqual(@as(f64, 3), priceFor("claude-sonnet-4-6").?.input);
    try std.testing.expectEqual(@as(f64, 15), priceFor("claude-opus-4-1-20250805").?.input);
    try std.testing.expect(priceFor("gpt-5") == null);
}

test scanFile {
    var report: Report = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer report.deinit();
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(alloc);
    const line =
        \\{"type":"assistant","timestamp":"2026-10-28T01:49:42.376Z","requestId":"r1","cwd":"/x/proj","message":{"id":"m1","model":"claude-sonnet-5-5","usage":{"input_tokens":1000000,"output_tokens":100000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
    ;
    // Same message twice (streaming duplicate) is counted once.
    const data = line ++ "\n" ++ line ++ "\n";
    const b: Bounds = .{ .now = 1793152200, .today = 1793100000, .month = 1791000000, .week = 1792600000, .window5h = 1793140000 };
    scanFile(&report, &seen, data, b);
    try std.testing.expectEqual(@as(u64, 1), report.month.messages);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), report.month.cost, 1e-9);
    try std.testing.expectEqual(@as(u64, 1), report.today.messages);
    try std.testing.expectEqual(@as(usize, 1), report.projects.count());
}
