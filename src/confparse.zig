// confparse.zig — load an optional runtime config file (ZON) and overlay it onto
// the compiled-in defaults in config.zig.
//
// WHY a file at all: reach is dwl-style (config in code), but to ship as a real
// package the per-user, per-machine bits (monitors, env, window rules, keybinds)
// must NOT be baked into the ELF — `/home/<you>/…` paths and your
// monitor layout don't belong in a distro binary. So at startup we look for a
// `config.zon` and overlay whatever it sets on top of config.zig's defaults. No
// file → defaults are used verbatim (the binary works out of the box).
//
// RELOAD: the file is re-read on demand (SIGHUP, or a `reload` keybind) — see
// reload.zig for the ordering. Each load parses into its OWN arena; the previous
// arena is freed only once every subsystem has rebound to the new one, because
// config slices (rules, spawn strings, monitors) borrow straight from the
// parsed AST. Reload is IDEMPOTENT: `defaults` is snapshotted before the first
// overlay, and re-applied ahead of every later one, so deleting a field from
// config.zon reverts it to the compiled-in value instead of stranding the old
// override.
//
// FORMAT: ZON (Zig Object Notation) — the same syntax config.zig already uses for
// its literals, parsed straight into the same types via std.zon. Every field is
// optional; a file only needs to mention what it overrides. Example:
//
//   .{
//       .mfact = 0.6,
//       .monitors = .{
//           .{ .name = "DP-1", .w = 2560, .h = 1440, .x = 0, .y = 0 },
//       },
//       .binds = .{
//           .{ .key = "Super+Return", .action = .{ .spawn = "kitty" } },
//       },
//   }
//
// SPLIT FILES: every `*.zon` directly inside the config directory is read, each
// one the same schema as config.zon, and overlaid in order — config.zon first,
// then the rest by name — so a later file wins field by field. That turns one
// file into as many as you like: a GUI or script that owns ONE setting writes
// one small file and never has to parse or rewrite config.zon (ZON has no
// include, and nothing but reach can read it reliably). Nested tables merge, so
// two files may each set one field of `.gamma`; a list (`binds`, `rules`,
// `monitors`) is a single value and the last file to set it replaces it whole.
//
//   monitors.zon   .{ .monitors = .{ .{ .name = "DP-1", .w = 2560, .h = 1440, .x = 0, .y = 0 } } }
//   colors.zon     .{ .border_active = 0xcba6f7, .border_inactive = 0x45475a }
//   nightlight.zon .{ .gamma = .{ .temperature = 4000 } }
//
// SWITCHING monitor layouts is a job for the filesystem, not for a selector
// field: keep a file per arrangement in a subdirectory (`monitors/docked.zon` —
// subdirectories are not read) and make `monitors.zon` a SYMLINK to the one in
// use. Re-pointing the link and reloading is the whole docking gesture; reload.zig
// diffs `config.monitors` by value and re-applies only on a real change. A
// DANGLING link reads exactly like an absent file.
//
// A file that is present but broken fails the WHOLE load, whichever file it is:
// skipping it would silently revert what it set (a broken monitors.zon would
// scatter the screens), and on a reload failing means keeping the running config,
// which costs a log line. The price is at startup, where it means compiled-in
// defaults — no binds.
//
// LOOKUP: the first of these directories holding any `*.zon` is the config
// directory (dwl/river-style XDG with a system default for packaging); the others
// are not consulted:
//   $XDG_CONFIG_HOME/reach/
//   $HOME/.config/reach/
//   /etc/reach/   (the ebuild ships only config.zon)

const std = @import("std");
const log = std.log.scoped(.config);

const action = @import("action.zig");
const config = @import("config.zig");

// libc file IO + getenv. This Zig's std.posix is gutted (no open/getenv), and the
// rest of the codebase already calls libc directly (setenv in main.zig, sockets
// in ipc.zig), so we do the same here rather than fight std.fs. std.c covers
// everything but fseek/ftell.
const c = std.c;
const C = struct {
    extern fn fseek(stream: *c.FILE, off: c_long, whence: c_int) c_int;
    extern fn ftell(stream: *c.FILE) c_long;
    const SEEK_SET: c_int = 0;
    const SEEK_END: c_int = 2;
};

// ---------------------------------------------------------------------------
// The file schema. Every field is optional (null = "not set, keep the default").
// These mirror config.zig's types so std.zon parses straight into them.
// ---------------------------------------------------------------------------

/// One keybinding. `key` is a combo string: zero or more modifiers and the xkb
/// keysym NAME, joined by '+' — e.g. "Super+Shift+q", "Alt+Up", "XF86AudioPlay".
/// Sub-keys of a chord normally carry no modifier, so just "d". Modifier aliases
/// (case-insensitive): Super/Mod/Mod4/Logo/Win/Meta, Alt/Mod1, Ctrl/Control,
/// Shift, Mod3, Mod5. The keysym is the xkb name ("Return", "space", "comma",
/// "bracketleft"; letters/digits are themselves), resolved via
/// xkb_keysym_from_name (binding.zig). A leaf bind sets `action`; a chord leader
/// leaves `action` null and lists its sub-keys in `chord`, which nests to any
/// depth (dwl-style multi-key chords).
///
/// `action` is the real action.Action: the file names the same verbs the WM
/// executes, so there is no parallel schema to keep in step with it.
pub const KeySpec = struct {
    key: []const u8,
    action: ?action.Action = null,
    chord: []const KeySpec = &.{},
};

/// nested `cursor.shake` table.
pub const ShakeSpec = struct {
    enabled: ?bool = null,
    delay: ?u32 = null,
    command: ?[:0]const u8 = null,
};

/// nested `gamma` table.
pub const GammaSpec = struct {
    temperature: ?u32 = null,
    brightness: ?u32 = null,
};

/// nested `cursor` table.
pub const CursorSpec = struct {
    theme: ?[:0]const u8 = null,
    size: ?u32 = null,
    export_env: ?bool = null,
    shake: ?ShakeSpec = null,
};

/// The top-level document of config.zon and of every other `*.zon` beside it.
pub const FileConfig = struct {
    outer_gap: ?i32 = null,
    inner_gap: ?i32 = null,
    sloppy_focus: ?bool = null,
    repeat_rate: ?i32 = null,
    repeat_delay: ?i32 = null,
    nmaster: ?i32 = null,
    mfact: ?f32 = null,
    float_default_frac_w: ?f32 = null,
    float_default_frac_h: ?f32 = null,
    float_step: ?i32 = null,
    border_active: ?u32 = null,
    border_inactive: ?u32 = null,
    border_thickness: ?i32 = null,
    env: ?[]const [2][:0]const u8 = null,
    autostart: ?[]const [:0]const u8 = null,
    monitors: ?[]const config.Monitor = null,
    rules: ?[]const config.Rule = null,
    cursor: ?CursorSpec = null,
    gamma: ?GammaSpec = null,
    binds: ?[]const KeySpec = null,
};

test "the shipped example config parses" {
    // config.example.zon is installed as /etc/reach/config.zon (the system-wide
    // fallback), so a typo in it is a broken default session for anyone with no
    // config of their own — and an unknown key fails the WHOLE parse, dropping
    // reach to compiled-in defaults with no binds at all. Documenting a new
    // field there without adding it to the schema is exactly the mistake this
    // catches.
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var diag: std.zon.parse.Diagnostics = .{};
    _ = parseZon(FileConfig, ar.allocator(), @embedFile("config.example"), &diag) catch |err| {
        std.debug.print("config.example.zon: {}\n{f}\n", .{ err, diag });
        return err;
    };
}

test "split files parse as the config.zon schema" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var diag: std.zon.parse.Diagnostics = .{};
    const cf = try parseZon(FileConfig, ar.allocator(), ".{ .border_active = 0x123456, .border_inactive = 0xabcdef }", &diag);
    try std.testing.expectEqual(@as(?u32, 0x123456), cf.border_active);
    try std.testing.expectEqual(@as(?f32, null), cf.mfact);
    var diag2: std.zon.parse.Diagnostics = .{};
    const gf = try parseZon(FileConfig, ar.allocator(), ".{ .gamma = .{ .brightness = 70 } }", &diag2);
    try std.testing.expectEqual(@as(?u32, 70), gf.gamma.?.brightness);
    try std.testing.expectEqual(@as(?u32, null), gf.gamma.?.temperature);
}

test "the shipped example monitors file parses" {
    // Same bargain as the test above, with one extra edge: an unknown key here
    // fails the whole monitors.zon parse, and `stage` treats that as a reason to
    // apply NOTHING — so a typo in this file would cost a user their keybinds too.
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var diag: std.zon.parse.Diagnostics = .{};
    const mf = parseZon(FileConfig, ar.allocator(), @embedFile("monitors.example"), &diag) catch |err| {
        std.debug.print("monitors.example.zon: {}\n{f}\n", .{ err, diag });
        return err;
    };

    // An example that lists nothing would blank the layout at runtime (`commit`
    // applies an empty list as-is), so it would document no layout at all.
    const listed = mf.monitors orelse return error.ExampleListsNoOutputs;
    if (listed.len == 0) return error.ExampleListsNoOutputs;
}

/// Binds parsed from the file, if any. binding.registerForSeat reads this: null
/// means "no file binds, use the compiled-in default keymap"; non-null fully
/// REPLACES the default action/spawn/chord binds (the desktop binds are always
/// generated). Owned by the current generation's arena (see `arena`).
pub var binds: ?[]const KeySpec = null;

/// The arena owning the CURRENTLY LIVE parsed config — every string and slice in
/// config.zig points into it. Replaced wholesale on reload; the outgoing arena is
/// destroyed by `release`, never before the new one is committed.
var arena: ?*std.heap.ArenaAllocator = null;

/// config.zig's compiled-in values, captured on the first `commit` before any
/// overlay. Re-applied ahead of every reload so a field dropped from config.zon
/// returns to its default rather than keeping the previous run's override. Every
/// field is non-null once taken, so `overlay(defaults)` is a full reset.
var defaults: ?FileConfig = null;

/// A parsed-but-not-yet-applied config plus the arena backing it. All files share
/// ONE arena: they are read together, committed together and freed together, so
/// the generation lifetime reload.zig is built around stays a single thing.
pub const Staged = struct {
    /// Every file, in overlay order (config.zon first, then by name).
    files: []const FileConfig,
    arena: *std.heap.ArenaAllocator,
};

/// Locate, read and apply the config files. Call once at startup, before the seat
/// and outputs are configured (so the overlaid values are the ones used). On
/// any problem (no file, parse error) the compiled defaults are left in place and
/// reach keeps running — a bad config never bricks the session.
pub fn load(gpa: std.mem.Allocator) void {
    const staged = stage(gpa) orelse return;
    // First load: there is no previous generation to displace.
    std.debug.assert(commit(staged) == null);
}

/// Read and parse every `*.zon` in the config directory into a FRESH arena,
/// without touching any live state. Returns null (having logged why) if there is
/// no file or one doesn't parse — the caller then keeps running on the config it
/// already has, which is what makes a typo survivable during a reload.
pub fn stage(gpa: std.mem.Allocator) ?Staged {
    const ar = gpa.create(std.heap.ArenaAllocator) catch return null;
    ar.* = .init(gpa);
    // Everything below allocates from the arena, so one deinit reclaims every
    // name, file buffer and parsed AST together.
    const aa = ar.allocator();
    // A half-read generation is never committed: either every file parsed or the
    // caller keeps the config it already has.
    var complete = false;
    defer if (!complete) release(gpa, ar);

    const found = locateDir(aa) orelse {
        // At startup this means "run on the compiled-in defaults". On a reload it
        // means the files went away, and we keep what is already loaded rather
        // than yanking the session back to defaults over a missing file.
        log.info("no reach/*.zon found; keeping built-in defaults", .{});
        return null;
    };

    const files = aa.alloc(FileConfig, found.paths.len) catch return null;
    for (found.paths, files) |path, *fc| fc.* = parseFile(FileConfig, aa, path) orelse return null;

    log.info("merged {d} file(s) from {s}", .{ files.len, found.dir });
    complete = true;
    return .{ .files = files, .arena = ar };
}

/// Read and ZON-parse one file into `aa`. Null (having logged) on any problem, so
/// every caller can treat it as "keep what we have".
fn parseFile(comptime T: type, aa: std.mem.Allocator, path: [:0]const u8) ?T {
    const source = readFileZ(aa, path) catch |err| {
        log.warn("could not read {s}: {} — keeping current config", .{ path, err });
        return null;
    };

    var diag: std.zon.parse.Diagnostics = .{};
    const parsed = parseZon(T, aa, source, &diag) catch |err| {
        log.err("{s} parse failed ({}):\n{f}", .{ path, err, diag });
        log.warn("keeping current config", .{});
        return null;
    };

    log.info("parsed config from {s}", .{path});
    return parsed;
}

/// std.zon.parse.fromSliceAlloc with the eval quota it needs: the parser
/// inline-unrolls over every field at comptime and each new field costs
/// branches, so lift the quota above the default 1000.
fn parseZon(comptime T: type, aa: std.mem.Allocator, source: [:0]const u8, diag: *std.zon.parse.Diagnostics) !T {
    @setEvalBranchQuota(4000);
    return std.zon.parse.fromSliceAlloc(T, aa, source, diag, .{});
}

/// Point config.zig at `staged`, returning the arena it displaces (null on the
/// first load). The caller MUST keep the returned arena alive until every
/// subsystem holding borrowed slices — bindings above all — has been rebuilt, then
/// hand it to `release`.
pub fn commit(staged: Staged) ?*std.heap.ArenaAllocator {
    // Idempotent, and this is the only place an overlay can happen — so taking the
    // snapshot here means the defaults are always captured pristine, with no
    // ordering requirement on the caller.
    if (defaults == null) defaults = mirror(FileConfig, config);

    const previous = arena;
    arena = staged.arena;

    // Reset first, so a field the file no longer mentions falls back to its
    // compiled-in default instead of keeping the outgoing generation's value.
    // `binds` needs doing by hand: overlay() skips nulls (that is how "the file
    // didn't mention this" is encoded), but null is precisely the reset value
    // here — it means "fall back to the compiled-in keymap".
    binds = null;
    overlay(config, defaults.?);
    // In `stage`'s order, so a later file wins. A `.monitors` list is applied as
    // given, empty included: whatever writes the file is better placed than reach
    // to decide what a sensible layout is.
    for (staged.files) |fc| overlay(config, fc);
    return previous;
}

/// Free a generation displaced by `commit`. Only safe once nothing points into it.
pub fn release(gpa: std.mem.Allocator, old: ?*std.heap.ArenaAllocator) void {
    const ar = old orelse return;
    ar.deinit();
    gpa.destroy(ar);
}

// ---------------------------------------------------------------------------
// Schema <-> config.zig, by reflection
// ---------------------------------------------------------------------------
//
// Every *Spec field names a like-named declaration in the matching config.zig
// namespace: a value (`inner_gap`, `cursor.size`) or, for a nested *Spec table, a
// nested namespace (`cursor`, `cursor.shake`, `gamma`). Walking that
// correspondence generically is what makes a new setting a two-edit change —
// config.zig and the schema — with no copy list to forget. A schema field with no
// counterpart, or a mismatched type, is a COMPILE error rather than a setting
// that silently never applies; `unmirrored` names the deliberate exceptions.

/// Schema fields with no config.zig declaration. `binds` is owned by this file
/// (see `binds` above), and its null default is exactly its reset value.
fn unmirrored(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "binds");
}

/// Whether `ns.name` is a nested namespace (a `pub const x = struct {...}`)
/// rather than a value.
fn isNamespace(comptime ns: type, comptime name: []const u8) bool {
    return @TypeOf(@field(ns, name)) == type;
}

/// Build an all-fields-populated `Spec` from the like-named declarations of the
/// namespace `ns`, recursing into nested tables. Used once, to snapshot the
/// compiled-in defaults, so `overlay(config, defaults)` is a full reset.
fn mirror(comptime Spec: type, comptime ns: type) Spec {
    var out: Spec = .{};
    inline for (@typeInfo(Spec).@"struct".fields) |f| {
        if (comptime unmirrored(f.name)) continue;
        const Child = @typeInfo(f.type).optional.child;
        @field(out, f.name) = if (comptime isNamespace(ns, f.name))
            mirror(Child, @field(ns, f.name))
        else
            @field(ns, f.name);
    }
    return out;
}

/// Copy every field `spec` sets over the like-named declaration in `ns`,
/// recursing into nested tables. Null means "the file didn't mention this", so
/// it is skipped. The top-level `binds` goes to this file's own `binds`.
fn overlay(comptime ns: type, spec: anytype) void {
    inline for (@typeInfo(@TypeOf(spec)).@"struct".fields) |f| {
        if (@field(spec, f.name)) |v| {
            if (comptime unmirrored(f.name)) {
                binds = v;
            } else if (comptime isNamespace(ns, f.name)) {
                overlay(@field(ns, f.name), v);
            } else {
                @field(ns, f.name) = v;
            }
        }
    }
}

test "defaults snapshot covers every setting" {
    // A field left null here would never be reset on reload: deleting it from
    // config.zon would strand the previous override.
    const d = mirror(FileConfig, config);
    inline for (@typeInfo(FileConfig).@"struct".fields) |f| {
        if (comptime unmirrored(f.name)) continue;
        try std.testing.expect(@field(d, f.name) != null);
    }
    try std.testing.expect(d.cursor.?.shake.?.delay != null);
    try std.testing.expect(d.gamma.?.temperature != null);
}

test "overlay applies set fields, nested ones included, and skips the rest" {
    const saved = mirror(FileConfig, config);
    const saved_binds = binds;
    defer {
        overlay(config, saved);
        binds = saved_binds;
    }

    const outer = config.outer_gap;
    const temperature = config.gamma.temperature;
    overlay(config, FileConfig{
        .inner_gap = 7,
        .cursor = .{ .size = 48, .shake = .{ .delay = 9 } },
    });
    try std.testing.expectEqual(@as(i32, 7), config.inner_gap);
    try std.testing.expectEqual(@as(u32, 48), config.cursor.size);
    try std.testing.expectEqual(@as(u32, 9), config.cursor.shake.delay);
    try std.testing.expectEqual(outer, config.outer_gap);
    try std.testing.expectEqual(temperature, config.gamma.temperature);
}

const Found = struct { dir: []const u8, paths: []const [:0]const u8 };

/// The first candidate directory holding any `*.zon`, with those files' paths in
/// overlay order. Null if none does.
fn locateDir(aa: std.mem.Allocator) ?Found {
    var dirs: [3][]const u8 = undefined;
    var n: usize = 0;
    if (c.getenv("XDG_CONFIG_HOME")) |x| {
        if (std.mem.span(x).len != 0) {
            dirs[n] = std.fmt.allocPrint(aa, "{s}/reach", .{std.mem.span(x)}) catch return null;
            n += 1;
        }
    }
    if (c.getenv("HOME")) |h| {
        dirs[n] = std.fmt.allocPrint(aa, "{s}/.config/reach", .{std.mem.span(h)}) catch return null;
        n += 1;
    }
    dirs[n] = "/etc/reach";
    n += 1;

    for (dirs[0..n]) |dir| {
        const paths = listZon(aa, dir) catch return null;
        if (paths.len != 0) return .{ .dir = dir, .paths = paths };
    }
    return null;
}

/// Paths of the readable `*.zon` files directly in `dir`, config.zon first and the
/// rest by name. Dotfiles (editor swap files) are skipped, and so is anything
/// fopen refuses — which is how a dangling symlink reads as absent. A missing
/// directory is simply empty.
fn listZon(aa: std.mem.Allocator, dir: []const u8) ![]const [:0]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const dz = try aa.dupeZ(u8, dir);
    const d = c.opendir(dz.ptr) orelse return &.{};
    defer _ = c.closedir(d);
    while (c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
        if (name.len == 0 or name[0] == '.' or !std.mem.endsWith(u8, name, ".zon")) continue;
        try names.append(aa, try aa.dupe(u8, name));
    }
    std.mem.sort([]const u8, names.items, {}, overlayOrder);

    var paths: std.ArrayList([:0]const u8) = .empty;
    for (names.items) |name| {
        const path = try std.fmt.allocPrintSentinel(aa, "{s}/{s}", .{ dir, name }, 0);
        const f = c.fopen(path.ptr, "rb") orelse continue;
        _ = c.fclose(f);
        try paths.append(aa, path);
    }
    return paths.items;
}

/// config.zon first — it is the base the split files refine — then by name.
fn overlayOrder(_: void, a: []const u8, b: []const u8) bool {
    const base = "config.zon";
    if (std.mem.eql(u8, b, base)) return false;
    if (std.mem.eql(u8, a, base)) return true;
    return std.mem.lessThan(u8, a, b);
}

test "overlay order puts config.zon first, then by name" {
    var names = [_][]const u8{ "monitors.zon", "colors.zon", "config.zon", "brightness.zon" };
    std.mem.sort([]const u8, &names, {}, overlayOrder);
    try std.testing.expectEqualStrings("config.zon", names[0]);
    try std.testing.expectEqualStrings("brightness.zon", names[1]);
    try std.testing.expectEqualStrings("colors.zon", names[2]);
    try std.testing.expectEqualStrings("monitors.zon", names[3]);
}

/// Read an entire file into a freshly allocated, null-terminated buffer (the shape
/// std.zon.parse wants).
fn readFileZ(gpa: std.mem.Allocator, path: [:0]const u8) ![:0]const u8 {
    const f = c.fopen(path.ptr, "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(f);

    if (C.fseek(f, 0, C.SEEK_END) != 0) return error.SeekFailed;
    const len = C.ftell(f);
    if (len < 0) return error.TellFailed;
    if (C.fseek(f, 0, C.SEEK_SET) != 0) return error.SeekFailed;

    const size: usize = @intCast(len);
    const buf = try gpa.allocSentinel(u8, size, 0);
    errdefer gpa.free(buf);
    const got = c.fread(buf.ptr, 1, size, f);
    if (got != size) return error.ShortRead;
    return buf;
}
