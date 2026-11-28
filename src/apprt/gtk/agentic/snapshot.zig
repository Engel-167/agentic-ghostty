//! Developer hook for visual testing without a screenshot portal.
//!
//! When `AGENTIC_SNAPSHOT=/path/prefix` is set, the first window runs the
//! `;`-separated agentic commands in `AGENTIC_SNAPSHOT_STEPS` (default: all
//! sidebar pages), waiting between steps, and renders itself to
//! `<prefix>-<n>-<step>.png` after each. Steps starting with `@` are
//! test-only actions (see `runStep`). Does nothing when the variable is
//! unset.
const std = @import("std");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const graphene = @import("graphene");
const gsk = @import("gsk");
const gtk = @import("gtk");

const ui = @import("ui.zig");
const Agentic = @import("main.zig").Agentic;

const alloc = ui.alloc;
const log = std.log.scoped(.agentic_snapshot);

var started = false;

const Run = struct {
    ag: *Agentic,
    prefix: []const u8,
    steps: std.ArrayList([]const u8) = .empty,
    index: usize = 0,
    buf: []u8,
};

pub fn maybeStart(ag: *Agentic) void {
    if (started) return;
    const prefix = std.c.getenv("AGENTIC_SNAPSHOT") orelse return;
    started = true;
    const steps_env: []const u8 = if (std.c.getenv("AGENTIC_SNAPSHOT_STEPS")) |s|
        std.mem.span(s)
    else
        "agents;files;changes;github;usage";
    const run = alloc.create(Run) catch return;
    run.* = .{ .ag = ag, .prefix = std.mem.span(prefix), .buf = alloc.dupe(u8, steps_env) catch return };
    var it = std.mem.splitScalar(u8, run.buf, ';');
    while (it.next()) |s| {
        const t = std.mem.trim(u8, s, " ");
        if (t.len > 0) run.steps.append(alloc, t) catch {};
    }
    // Give the window and the first git/pwd sync time to settle.
    _ = glib.timeoutAdd(3500, tick, run);
}

fn tick(data: ?*anyopaque) callconv(.c) c_int {
    const run: *Run = @ptrCast(@alignCast(data.?));
    if (run.index > 0) {
        // Snapshot the result of the previous step.
        const name = run.steps.items[run.index - 1];
        var clean: [48]u8 = undefined;
        var n: usize = 0;
        for (name) |c| {
            if (n >= clean.len) break;
            clean[n] = if (std.ascii.isAlphanumeric(c)) c else '_';
            n += 1;
        }
        const path = ui.fmtZ("{s}-{d}-{s}.png", .{ run.prefix, run.index, clean[0..n] });
        defer alloc.free(path);
        save(ui.w(run.ag.window), path);
        // Popovers are separate surfaces: render the profile one too.
        const pop = ui.w(run.ag.profile.popover);
        if (pop.getMapped() != 0) {
            const ppath = ui.fmtZ("{s}-{d}-{s}-popover.png", .{ run.prefix, run.index, clean[0..n] });
            defer alloc.free(ppath);
            save(pop, ppath);
        }
    }
    if (run.index >= run.steps.items.len) {
        log.info("snapshot run finished", .{});
        if (std.c.getenv("AGENTIC_SNAPSHOT_QUIT") != null) std.process.exit(0);
        return 0;
    }
    runStep(run.ag, run.steps.items[run.index]);
    run.index += 1;
    _ = glib.timeoutAdd(2500, tick, run);
    return 0;
}

fn runStep(ag: *Agentic, step: []const u8) void {
    log.info("snapshot step: {s}", .{step});
    if (std.mem.startsWith(u8, step, "@url=")) {
        ag.openUrl(step[5..]);
    } else if (std.mem.eql(u8, step, "@reviewall")) {
        ag.changes.reviewAllPublic();
    } else if (std.mem.startsWith(u8, step, "@preview=")) {
        const root = ag.root orelse return;
        const full = std.fs.path.join(alloc, &.{ root, step[9..] }) catch return;
        defer alloc.free(full);
        ag.review.showFile(full, step[9..]);
    } else if (std.mem.startsWith(u8, step, "@type=")) {
        ag.insertText(step[6..]);
    } else if (std.mem.startsWith(u8, step, "@worktree-agent=")) {
        if (ag.agents.specs.items.len == 0) return;
        ag.agents.launch(ag.agents.specs.items[0], ag.root, step[16..], true);
    } else if (std.mem.startsWith(u8, step, "@select-tab=")) {
        const n = std.fmt.parseInt(c_int, step[12..], 10) catch return;
        const tv = ag.window.getTabView();
        if (n < tv.getNPages()) tv.setSelectedPage(tv.getNthPage(n));
    } else if (std.mem.eql(u8, step, "@profile")) {
        ag.profile.popup();
    } else if (std.mem.eql(u8, step, "@closeprofile")) {
        ag.profile.button.popdown();
    } else if (std.mem.startsWith(u8, step, "@size=")) {
        var it = std.mem.splitScalar(u8, step[6..], 'x');
        const wv = std.fmt.parseInt(c_int, it.next() orelse return, 10) catch return;
        const hv = std.fmt.parseInt(c_int, it.next() orelse return, 10) catch return;
        ag.window.as(gtk.Window).setDefaultSize(wv, hv);
    } else if (std.mem.eql(u8, step, "@maximize")) {
        ag.window.as(gtk.Window).maximize();
    } else if (std.mem.eql(u8, step, "@unmaximize")) {
        ag.window.as(gtk.Window).unmaximize();
    } else if (std.mem.eql(u8, step, "@hidepane")) {
        ag.hidePane();
    } else if (std.mem.eql(u8, step, "@wait")) {
        // nothing
    } else {
        _ = ag.command(step);
    }
}

fn save(widget: *gtk.Widget, path: [:0]const u8) void {
    const width = widget.getWidth();
    const height = widget.getHeight();
    if (width <= 0 or height <= 0) return;
    const native: *gtk.Native = @ptrCast(widget);
    const renderer = native.getRenderer() orelse return;
    const paintable = gtk.WidgetPaintable.new(widget);
    defer paintable.as(gobject.Object).unref();
    const snap = gtk.Snapshot.new();
    paintable.as(gdk.Paintable).snapshot(@ptrCast(snap), @floatFromInt(width), @floatFromInt(height));
    const node = snap.freeToNode() orelse return;
    defer node.unref();
    var rect: graphene.Rect = undefined;
    _ = rect.init(0, 0, @floatFromInt(width), @floatFromInt(height));
    const texture = renderer.renderTexture(node, &rect);
    defer texture.as(gobject.Object).unref();
    if (texture.saveToPng(path) == 0) log.warn("failed to save {s}", .{path}) else log.info("saved {s}", .{path});
}
