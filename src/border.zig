// border.zig — tmux-style shared-gutter borders.
//
// The look (per the user's spec): ONLY the focused window is decorated, and only
// on the faces it actually shares with a neighbour across a gap — never the edges
// facing the screen, never anything on the neighbour itself. A floating window
// shares no seam, so it is the one exception: it gets a full box instead. Every
// OTHER gap between tiled windows is filled flat in `border_inactive` underneath
// (`gutters`), so with an inner gap the wallpaper never shows through a seam the
// focused window doesn't touch.
//
// A shared face carries ONE line, tmux-style, sitting just OUTSIDE the FOCUSED
// window's own edge — flush against it, never over it, so no pixel of the window
// is covered. Its offset from the window is the same whatever `inner_gap` is; a
// gap of at least `border_thickness` keeps the line entirely in the gutter. The
// line is drawn at full length *along the windows it separates* — broken wherever
// the gutter crosses a gap, so a gap band is never crossed by a lone stub — and
// cut collinearly — the stretch running alongside the focused window is
// `border_active`, the remainder of the same line is `border_inactive`. That
// split is the DIRECTION cue: the active stretch shows you where the focus is
// along the shared edge.
//
// dwl's half-line-at-junction rule survives in the two-pane cases, where the cut
// lands exactly at the midpoint — half active, half inactive.
//
// Drawing mechanism — no shm needed for solid colors:
//   * a 1x1 wp_single_pixel_buffer holds the color,
//   * a wp_viewport scales that one pixel up to the rectangle size,
//   * a river shell-surface + node place the rectangle in the scene.
// Surfaces are pooled and reused frame to frame; spares are hidden, not freed.

const std = @import("std");
const log = std.log.scoped(.border);

const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const config = @import("config.zig");
const Context = @import("context.zig");
const query = @import("query.zig");
const Window = @import("window.zig").Window;
const Output = @import("output.zig").Output;

/// One reusable solid-color rectangle in the scene.
pub const BorderSurface = struct {
    surface: *wl.Surface,
    viewport: *wp.Viewport,
    shell: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    visible: bool = false,

    fn create() !*BorderSurface {
        const ctx = Context.get();
        const surface = try ctx.wl_compositor.?.createSurface();
        errdefer surface.destroy();
        const viewport = try ctx.wp_viewporter.?.getViewport(surface);
        errdefer viewport.destroy();
        const shell = try ctx.rwm.getShellSurface(surface);
        errdefer shell.destroy();
        const node = try shell.getNode();
        errdefer node.destroy();

        const self = try ctx.gpa.create(BorderSurface);
        self.* = .{ .surface = surface, .viewport = viewport, .shell = shell, .node = node };
        return self;
    }

    /// Release every protocol object and the allocation — the reverse of `create`.
    fn destroy(self: *BorderSurface) void {
        self.node.destroy();
        self.shell.destroy();
        self.viewport.destroy();
        self.surface.destroy();
        Context.get().gpa.destroy(self);
    }

    /// Show this border at global (gx, gy) with size (w, h) in `color` (0xRRGGBB).
    /// Must be called inside a render sequence. Does NOT place the node — `raise`
    /// stacks every visible border in one pass afterwards, at the layer
    /// stack.apply() picks.
    fn show(self: *BorderSurface, gx: i32, gy: i32, w: i32, h: i32, color: u32) void {
        const ctx = Context.get();

        // A fresh 1x1 buffer of the color (cheap; released after commit).
        // 32-bit-per-channel, opaque, premultiplied components, as
        // wp_single_pixel_buffer expects (8-bit c → 32-bit by byte-repeat).
        const buffer = ctx.wp_single_pixel_buffer_manager.?.createU32RgbaBuffer(
            chan(@truncate(color >> 16)),
            chan(@truncate(color >> 8)),
            chan(@truncate(color)),
            0xffff_ffff,
        ) catch |err| {
            log.err("create color buffer failed: {}", .{err});
            return;
        };
        defer buffer.destroy();

        self.surface.attach(buffer, 0, 0);
        self.surface.damage(0, 0, w, h);
        self.viewport.setDestination(w, h); // scale the 1px up to w x h
        self.shell.syncNextCommit(); // align this commit with the render sequence
        self.surface.commit();

        self.node.setPosition(gx, gy);
        self.visible = true;
    }

    /// Hide by detaching the buffer (an unmapped surface draws nothing).
    fn hide(self: *BorderSurface) void {
        if (!self.visible) return;
        self.surface.attach(null, 0, 0);
        self.shell.syncNextCommit();
        self.surface.commit();
        self.visible = false;
    }
};

/// Reusable pool of border surfaces. Grown on demand; unused ones are hidden
/// rather than destroyed.
var pool: std.ArrayList(*BorderSurface) = .empty;

/// A second pool, for the gutter fill (see `gutters`). Separate because it is
/// stacked at a different layer: just above the tiled windows, always, where the
/// focused window's own lines go above the floats when a float has focus.
var gutter_pool: std.ArrayList(*BorderSurface) = .empty;

/// A highlight rectangle in output-local coordinates.
const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// Recompute and draw the focused window's border highlights. Called from the
/// render cycle, after windows are positioned.
pub fn update() void {
    const ctx = Context.get();

    // Borders need the viewporter + single-pixel-buffer globals; if either is
    // missing we simply draw nothing.
    if (ctx.wp_viewporter == null or ctx.wp_single_pixel_buffer_manager == null) return;

    var used: usize = 0;

    // Only the focused window is decorated. Its inactive twins go down first so
    // the active line wins if a narrow gutter makes the two overlap.
    if (focusedLines()) |l| {
        used = draw(&pool, l.inactive.items(), l.out_x, l.out_y, config.border_inactive, used);
        used = draw(&pool, l.active.items(), l.out_x, l.out_y, config.border_active, used);
    }

    // Hide any pooled surfaces we didn't use this frame.
    for (pool.items[used..]) |bs| bs.hide();

    // Every other gutter, on every output, in the inactive colour.
    var filled: usize = 0;
    for (ctx.outputs.items) |out| {
        var g: Rects(32) = .{};
        gutters(out, &g);
        filled = draw(&gutter_pool, g.items(), out.x, out.y, config.border_inactive, filled);
    }
    for (gutter_pool.items[filled..]) |bs| bs.hide();
}

/// The gaps between tiled windows on `out`, in output-local coordinates: the
/// divider between the columns, full height, and each gap between two windows in
/// one column, full column width. The focused window's lines only cover the
/// seams it touches, so without this every other gap showed the wallpaper.
///
/// Never thicker than `inner_gap`: a fill is laid INSIDE the gap, and with a gap
/// narrower than `border_thickness` it would otherwise reach over a window. So
/// `inner_gap = 0` draws nothing here, as before. A gap wider than
/// `border_thickness` is filled only that far, leaving the rest as the gap the
/// config asked for. Nothing on an output showing a fullscreen window, since
/// these are stacked above every tiled node.
fn gutters(out: *Output, g: *Rects(32)) void {
    const t = @min(config.border_thickness, config.inner_gap);
    if (t <= 0 or query.fullscreenOn(out)) return;
    const ctx = Context.get();
    var tiled: std.ArrayList(*Window) = .empty;
    defer tiled.deinit(ctx.gpa);
    query.collectTiled(ctx.gpa, out, &tiled) catch return; // OOM: skip this frame
    const ws = tiled.items;
    if (ws.len < 2) return;
    const total: i32 = @intCast(ws.len);
    const nmaster = @min(total, out.nmaster);

    if (nmaster > 0 and total > nmaster) {
        var reach: i32 = 0;
        for (ws[0..@intCast(nmaster)]) |w| reach = @max(reach, rightEdge(w));
        var top: i32 = std.math.maxInt(i32);
        var bottom: i32 = std.math.minInt(i32);
        for (ws) |w| {
            top = @min(top, w.y);
            bottom = @max(bottom, bottomEdge(w));
        }
        g.add(.{ .x = reach, .y = top, .w = t, .h = bottom - top });
    }
    for (ws[0 .. ws.len - 1], 0..) |w, idx| {
        const i: i32 = @intCast(idx);
        if ((i < nmaster) != (i + 1 < nmaster)) continue; // the next one is in the other column
        g.add(.{ .x = w.x, .y = bottomEdge(w), .w = w.width, .h = t });
    }
}

/// Raise the gutter fill above the tiled windows. stack.apply() calls this right
/// after the tiled layer and before `raise`, so floats and the focused window's
/// own lines both stay on top of it.
pub fn raiseGutters() void {
    for (gutter_pool.items) |bs| {
        if (bs.visible) bs.node.placeTop();
    }
}

/// Raise this frame's border lines to the top of the scene, inactive pieces first
/// and active pieces last. stack.apply() calls this at the appropriate layer:
/// after tiled windows but before floats for a tiled focus, or after floats for a
/// floating focus.
///
/// This must be above every tiled node, not merely above the focused one. With a
/// zero-width inner gap the outside edge of a border necessarily overlaps the
/// neighbouring tile; anchoring it only above a lower stack tile lets a higher
/// tiled node occlude the separator completely.
pub fn raise() void {
    for (pool.items) |bs| {
        if (bs.visible) bs.node.placeTop();
    }
}

/// Draw `rects` (output-local) in `color` with surfaces from `from`, continuing
/// the frame's allocation at `used` and returning the new count.
fn draw(from: *std.ArrayList(*BorderSurface), rects: []const Rect, out_x: i32, out_y: i32, color: u32, used: usize) usize {
    var n = used;
    for (rects) |r| {
        const bs = ensure(from, n) orelse return n;
        n += 1;
        bs.show(out_x + r.x, out_y + r.y, r.w, r.h, color);
    }
    return n;
}

/// A capped run of rectangles. Empty rectangles are dropped rather than stored —
/// a focused window flush against the end of a seam leaves no remainder on that
/// side — and so is anything past the cap.
fn Rects(comptime cap: usize) type {
    return struct {
        buf: [cap]Rect = undefined,
        len: usize = 0,

        fn add(self: *@This(), r: Rect) void {
            if (r.w <= 0 or r.h <= 0) return;
            if (self.len == cap) return;
            self.buf[self.len] = r;
            self.len += 1;
        }

        fn items(self: *const @This()) []const Rect {
            return self.buf[0..self.len];
        }
    };
}

/// The lines to draw this frame, split by colour. There is ONE line per shared
/// face — the tmux single-divider look, laid just outside the focused window's own
/// edge so it never covers it, at any `inner_gap` — drawn full length along the
/// windows it separates, broken at the gaps, and cut collinearly: the stretch
/// running alongside the focused window is `active`, the rest of that same line is
/// `inactive`. Nothing is drawn on any face the focused window doesn't touch.
const Lines = struct {
    // The divider is emitted one segment per facing pair of windows, so the counts
    // are data-driven rather than fixed: cap them and drop the overflow. Only the
    // focused window's own row can be active, so `active` stays tiny.
    active: Rects(4) = .{},
    inactive: Rects(32) = .{},
    out_x: i32 = 0,
    out_y: i32 = 0,

    /// A vertical seam at `x`, spanning [y0, y1), whose [ay0, ay1) stretch is the
    /// active one. The two leftovers either side become the inactive halves.
    fn vline(self: *Lines, x: i32, t: i32, y0: i32, y1: i32, ay0: i32, ay1: i32) void {
        self.active.add(.{ .x = x, .y = ay0, .w = t, .h = ay1 - ay0 });
        self.inactive.add(.{ .x = x, .y = y0, .w = t, .h = ay0 - y0 });
        self.inactive.add(.{ .x = x, .y = ay1, .w = t, .h = y1 - ay1 });
    }

    /// A horizontal seam at `y`, spanning [x0, x1), whose [ax0, ax1) stretch is
    /// the active one.
    fn hline(self: *Lines, y: i32, t: i32, x0: i32, x1: i32, ax0: i32, ax1: i32) void {
        self.active.add(.{ .x = ax0, .y = y, .w = ax1 - ax0, .h = t });
        self.inactive.add(.{ .x = x0, .y = y, .w = ax0 - x0, .h = t });
        self.inactive.add(.{ .x = ax1, .y = y, .w = x1 - ax1, .h = t });
    }
};

/// Right/bottom edge of what a tiled window really covers. A client can commit a
/// bigger size than its tile (a min_width wider than the column — satty), and then
/// the seam you SEE is its drawn edge, not the tile's: a line placed at the tile
/// edge would float over the middle of the overflowing window. Without overflow
/// these are just the tile edges.
fn rightEdge(w: *const Window) i32 {
    return w.x + w.drawnWidth();
}

fn bottomEdge(w: *const Window) i32 {
    return w.y + w.drawnHeight();
}

/// Where the general-case divider sits beside `w`: past its drawn right edge in
/// the master column, or at the master column's `reach` in the stack. Both are
/// the same x — the line sits on the stack side of the seam whichever column has
/// focus, so switching focus never moves it.
fn dividerX(w: *const Window, master: bool, reach: i32) i32 {
    return if (master) rightEdge(w) else reach;
}

/// Compute the focused window's seam lines. `cidx` (the focused window's index
/// among the tiled windows) and `total` drive which seams exist and where the
/// active/inactive cut falls; the two `total == 2` cases below are where dwl's
/// `drawclientborders` half-line geometry survives. Returns null when there is
/// nothing to draw.
fn focusedLines() ?Lines {
    const ctx = Context.get();
    const f = ctx.focused orelse return null;
    if (f.fullscreen or !f.visible()) return null;
    const out = f.output orelse return null;

    var l: Lines = .{ .out_x = out.x, .out_y = out.y };

    // Floating window: it shares no seam with anything (it stacks above the tiled
    // windows), so there is no line to cut. Draw a full box outline instead — a
    // ring inset along its own edges, so it can't spill off-screen when the window
    // sits flush against an output edge.
    //
    // Sized to what the client COMMITTED, not what we proposed: floats are the
    // windows most likely to refuse a proposal (a dialog's min size, a fixed-size
    // app, a client lagging a keyboard resize). Unlike the tiled `drawnWidth`,
    // this follows a smaller commit too — a float owns no tile, so a ring at the
    // proposed size would hang in empty space past its right/bottom edge.
    if (f.floating) {
        const t = config.border_thickness;
        const w = if (f.actual_width > 0) f.actual_width else f.width;
        const h = if (f.actual_height > 0) f.actual_height else f.height;
        if (w <= 0 or h <= 0) return null;
        l.active.add(.{ .x = f.x, .y = f.y, .w = w, .h = t }); // top
        l.active.add(.{ .x = f.x, .y = f.y + h - t, .w = w, .h = t }); // bottom
        l.active.add(.{ .x = f.x, .y = f.y, .w = t, .h = h }); // left
        l.active.add(.{ .x = f.x + w - t, .y = f.y, .w = t, .h = h }); // right
        return l;
    }

    // Where the focused window sits among the tiled, visible windows on its output,
    // in the same order layout.arrange used (master column first, then the stack).
    var tiled: std.ArrayList(*Window) = .empty;
    defer tiled.deinit(ctx.gpa);
    query.collectTiled(ctx.gpa, out, &tiled) catch return null; // OOM: skip this frame
    const total: i32 = @intCast(tiled.items.len);
    const cidx: i32 = @intCast(std.mem.indexOfScalar(*Window, tiled.items, f) orelse return null);
    if (total <= 1) return null; // single tiled window → no shared seam

    const t = config.border_thickness;
    const nmaster = out.nmaster;

    // Every line is laid just OUTSIDE the focused window's own facing edge: it
    // starts at the first pixel past that edge and grows away from the window, so
    // it never covers any of it. A leading edge (left/top) therefore sits at
    // `edge - t`; a trailing edge (right/bottom) sits at `edge`. The gutter's width
    // never enters into it, so the offset from the window is the same whatever
    // `inner_gap` is — but only a gap of >= `border_thickness` has room to hold the
    // line without it reaching over the neighbour.
    //
    // A leading line normally starts at the focused window's own edge, but if the
    // neighbour on that side overflows past it, the visible seam is the
    // neighbour's drawn edge — so the line moves there, onto the neighbour's last
    // pixels, and still never covers what's visible of the focused window. A
    // trailing line uses the focused window's drawn edge.
    if (nmaster == 1 and total == 2) {
        // Two panes side by side: one full-height divider on the focused pane's
        // facing edge, cut in half. The half alongside the focused pane is active —
        // TOP half when it is the master (left, cidx 0), BOTTOM when it is the
        // stack (right, cidx 1).
        //
        // The seam spans the two panes, so it is measured off a PANE — side by side
        // they are both full height, so the focused one's own extent is the seam's.
        // Taking it from the usable area instead would only hold while the layout
        // happens to fill that area, and it is layout.arrange, not this file, that
        // decides whether it does.
        const other = tiled.items[@intCast(1 - cidx)];
        // Always past the master's right edge, so the line stays put when focus
        // crosses the seam.
        const x = rightEdge(if (cidx == 1) other else f);
        const mid = f.y + @divFloor(f.height, 2);
        const ay0 = if (cidx == 1) mid else f.y;
        const ay1 = if (cidx == 1) f.y + f.height else mid;
        l.vline(x, t, f.y, f.y + f.height, ay0, ay1);
    } else if (total == 2) {
        // Two panes stacked — both in the master column (nmaster >= 2) or both in
        // the stack (nmaster == 0). One divider across them on the focused pane's
        // facing edge, cut in half — LEFT or RIGHT half active depending on which
        // pane is focused. Measured off the focused pane for the reason above: when
        // the panes share a column that is narrower than the output, a divider run
        // across the usable width spills over the empty column and any panel.
        const other = tiled.items[@intCast(1 - cidx)];
        const y = if (cidx == 1) @max(f.y, bottomEdge(other)) - t else bottomEdge(f);
        const mid = f.x + @divFloor(f.width, 2);
        const ax0 = if (cidx == 1) mid else f.x;
        const ax1 = if (cidx == 1) f.x + f.width else mid;
        l.hline(y, t, f.x, f.x + f.width, ax0, ax1);
    } else {
        generalLines(&l, f, tiled.items, cidx, total, nmaster, t);
    }

    if (l.active.len == 0 and l.inactive.len == 0) return null;
    return l;
}

/// The general case of `focusedLines`: any tiling other than two panes. Adds the
/// focused window `f`'s divider and horizontal seams to `l`.
fn generalLines(l: *Lines, f: *const Window, tiled: []const *Window, cidx: i32, total: i32, nmaster: i32, t: i32) void {
    // General case. The divider sits just outside the focused window's facing
    // edge: past its right edge when it sits in the master column, before its
    // left edge when it sits in the stack. The stretch beside the focused window
    // is active and the rest is inactive.
    //
    // Both stretches are keyed to a WINDOW'S OWN EDGE, never to the seam as a
    // whole. The active one is the focused window's edge: one window, so one
    // continuous run — a full-height master gets a single unbroken line, gaps in
    // the far column included. The dim continuation is one segment per other
    // window in the focused window's OWN column, and that is what breaks it at
    // the gaps: the space between two of those windows belongs to no window, so
    // nothing is drawn there.
    //
    // Keyed to the seam, a full-height master would get one active segment per stack window.
    const in_master = cidx < nmaster;

    // One expression, used twice: the divider only exists when both columns do,
    // and the corner overshoot below only makes sense when there is a divider to
    // meet. They must never drift apart.
    const has_divider = nmaster > 0 and total > nmaster;

    // How far the master column really reaches. Seen from the stack, the seam
    // is wherever that is if it is past a stack window's own left edge.
    var master_reach: i32 = 0;
    if (has_divider) {
        for (tiled[0..@intCast(nmaster)]) |w| master_reach = @max(master_reach, rightEdge(w));

        // Per window, since each one's seam can sit at its own drawn edge.
        l.active.add(.{ .x = dividerX(f, in_master, master_reach), .y = f.y, .w = t, .h = f.height });
        for (tiled, 0..) |w, idx| {
            if (w == f) continue;
            if ((idx < nmaster) != in_master) continue; // focused window's column only
            l.inactive.add(.{ .x = dividerX(w, in_master, master_reach), .y = w.y, .w = t, .h = w.height });
        }
    }
    // Horizontal seams span exactly the focused window's own column, so the
    // whole line is active — except on the side facing the divider, where they
    // run `t` further to CLOSE THE CORNER. Both lines sit outside the window, so
    // without the overshoot they miss each other by exactly one t x t square and
    // the L reads as broken. There is no cut to make — the seam is active end to
    // end — so these go in as plain rectangles rather than through `hline`.
    const hx0 = if (has_divider and !in_master) dividerX(f, false, master_reach) else f.x;
    const hx1 = if (has_divider and in_master) rightEdge(f) + t else f.x + f.width;

    // Seam ABOVE, only when the focused window has a neighbour above it in its
    // own column.
    if ((cidx > 0 and cidx < nmaster) or (cidx > nmaster)) {
        const above = tiled[@intCast(cidx - 1)];
        const y = @max(f.y, bottomEdge(above)) - t;
        l.active.add(.{ .x = hx0, .y = y, .w = hx1 - hx0, .h = t });
    }
    // Seam BELOW, same reasoning.
    if ((cidx < nmaster - 1) or (cidx >= nmaster and cidx < total - 1)) {
        l.active.add(.{ .x = hx0, .y = bottomEdge(f), .w = hx1 - hx0, .h = t });
    }
}

/// Get surface `i` of `from`, growing that pool if needed.
fn ensure(from: *std.ArrayList(*BorderSurface), i: usize) ?*BorderSurface {
    const ctx = Context.get();
    while (from.items.len <= i) {
        const bs = BorderSurface.create() catch |err| {
            log.err("create border surface failed: {}", .{err});
            return null;
        };
        from.append(ctx.gpa, bs) catch {
            bs.destroy();
            return null;
        };
    }
    return from.items[i];
}

fn chan(c: u8) u32 {
    return @as(u32, c) * 0x0101_0101;
}
