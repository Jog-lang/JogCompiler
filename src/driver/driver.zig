const std = @import("std");
const builtin = @import("builtin");
const ast = @import("../ast/ast.zig");
const parse = @import("../parse/parse.zig");
const check_mod = @import("../check/check.zig");
const ir = @import("../ir/ir.zig");
const link = @import("../codegen/link.zig");
const mod = @import("../mod/mod.zig");
const roots_mod = @import("roots.zig");
const priv_mangle = @import("priv_mangle.zig");
const fuzz = @import("fuzz.zig");
const expand_mod = @import("../meta/expand.zig");

/// True when `basename` is a platform file for an OS other than this host.
/// Keeps `.posix.jog` on linux/macos; drops `.windows.jog` on linux, etc.
fn isForeignPlatformSource(basename: []const u8) bool {
    const host: []const u8 = switch (builtin.os.tag) {
        .windows => "windows",
        .macos => "macos",
        .linux => "linux",
        else => "linux",
    };
    const plats = [_][]const u8{ "windows", "linux", "macos", "wasm", "posix" };
    for (plats) |plat| {
        var buf: [48]u8 = undefined;
        // `foo.windows.jog` and companion `foo.windows.test.jog` (not `*.test.jog` alone).
        const suf = std.fmt.bufPrint(&buf, ".{s}.jog", .{plat}) catch continue;
        const is_plat = std.mem.endsWith(u8, basename, suf);
        var tbuf: [56]u8 = undefined;
        const test_suf = std.fmt.bufPrint(&tbuf, ".{s}.test.jog", .{plat}) catch continue;
        const is_plat_test = std.mem.endsWith(u8, basename, test_suf);
        if (!is_plat and !is_plat_test) continue;
        if (std.mem.eql(u8, plat, "posix")) {
            return !(std.mem.eql(u8, host, "linux") or std.mem.eql(u8, host, "macos"));
        }
        return !std.mem.eql(u8, plat, host);
    }
    return false;
}

pub const version_string = "jog 0.2.15-v2 (zig host, object+std/core; ir→asm→native | ir→c→emcc; jog test; @fuzz; jog ide; jog bindgen; --object; emit-object)";

pub fn cmdVersion(writer: anytype) !void {
    try writer.print("{s}\n", .{version_string});
}

pub fn cmdRoots(allocator: std.mem.Allocator, writer: anytype) !void {
    var roots = try roots_mod.locate(allocator);
    defer roots.deinit(allocator);
    try writer.print("source: {s}\n", .{roots.source});
    try writer.print("std: {s}\n", .{if (roots.std_root.len > 0) roots.std_root else "(missing)"});
    try writer.print("core: {s}\n", .{if (roots.core_root.len > 0) roots.core_root else "(missing)"});
    if (try roots_mod.resolveCoreScalar(allocator, roots.core_root)) |scalar| {
        defer allocator.free(scalar);
        try writer.print("core/scalar.jog: {s}\n", .{scalar});
    }
}

/// `--module name=dir` mapping (absolute or cwd-relative).
pub const ModuleMapping = struct {
    name: []const u8,
    dir: []const u8,
};

pub const LoadOptions = struct {
    modules: []const ModuleMapping = &.{},
    /// When true, also pull `require.test` path/module deps (LSP `*.test.jog`).
    include_test_requires: bool = false,
    /// When true, load root-module `*.test.jog` files (`jog test`). Never loads tests of
    /// imported std / mapped modules (seed parity).
    include_tests: bool = false,
};

/// JogLSP writes unsaved buffers as `<realpath>.jog-lsp-tmp` next to the file.
fn stripLspTmpSuffix(path: []const u8) []const u8 {
    const suf = ".jog-lsp-tmp";
    if (std.mem.endsWith(u8, path, suf)) return path[0 .. path.len - suf.len];
    return path;
}

/// True when `a` and `b` name the same source file.
/// Accepts exact equality, realpath equality, or one path as a `/`-bounded suffix of the other
/// (relative vs absolute). Never matches on bare basename alone — JogSDL flat merge has many
/// `sdl/<cat>/<cat>.jog` ↔ `sdl3/<cat>/<cat>.jog` pairs that share a leaf name.
fn sameSourcePath(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (pathSuffixMatch(a, b) or pathSuffixMatch(b, a)) return true;
    var buf_a: [std.fs.max_path_bytes]u8 = undefined;
    var buf_b: [std.fs.max_path_bytes]u8 = undefined;
    const ra = std.fs.cwd().realpath(a, &buf_a) catch return false;
    const rb = std.fs.cwd().realpath(b, &buf_b) catch return false;
    return std.mem.eql(u8, ra, rb);
}

fn pathSuffixMatch(longer: []const u8, shorter: []const u8) bool {
    if (shorter.len == 0 or longer.len <= shorter.len) return false;
    if (!std.mem.endsWith(u8, longer, shorter)) return false;
    const before = longer[longer.len - shorter.len - 1];
    return before == '/' or before == '\\';
}

fn jogModExists(dir: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const joined = if (dir.len == 0 or std.mem.eql(u8, dir, "."))
        "jog.mod"
    else blk: {
        const n = std.fmt.bufPrint(&buf, "{s}/jog.mod", .{dir}) catch return false;
        break :blk n;
    };
    std.fs.cwd().access(joined, .{}) catch return false;
    return true;
}

fn findModuleDirUp(allocator: std.mem.Allocator, start_file: []const u8) !?[]u8 {
    // Relative paths like `sdl/init/init.jog` walk `sdl/init` → `sdl` then stop
    // (`dirname("sdl")` is null). Still probe cwd so `./jog.mod` is found.
    var dir_opt = std.fs.path.dirname(start_file);
    while (true) {
        if (dir_opt) |dir| {
            if (jogModExists(dir)) return try allocator.dupe(u8, dir);
            const parent = std.fs.path.dirname(dir);
            if (parent == null or std.mem.eql(u8, parent.?, dir)) {
                if (jogModExists(".")) return try allocator.dupe(u8, ".");
                return null;
            }
            dir_opt = parent;
        } else {
            if (jogModExists(".")) return try allocator.dupe(u8, ".");
            return null;
        }
    }
}

/// Parsed Jog unit: one file or a merged module. Keeps source buffers alive
/// because the parser stores string slices into them.
pub const Unit = struct {
    file: ast.File,
    /// Owned source buffers (one per input file).
    srcs: [][]u8,
    /// Absolute or load-time paths parallel to `srcs` / `parts` (or single-file path).
    paths: [][]u8,
    /// Per-file ASTs when multi-file; empty for single-file.
    parts: []ast.File,
    /// Merged decls slice owned by `allocator` when parts.len > 0.
    merged_decls: ?[]ast.Decl,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Unit) void {
        if (self.merged_decls) |d| self.allocator.free(d);
        for (self.parts) |*p| p.deinit();
        if (self.parts.len > 0) {
            self.allocator.free(self.parts);
            // file.arena was never used for nodes
            self.file.arena.deinit();
        } else {
            self.file.deinit();
        }
        for (self.srcs) |s| self.allocator.free(s);
        self.allocator.free(self.srcs);
        for (self.paths) |p| self.allocator.free(p);
        self.allocator.free(self.paths);
    }
};

fn loadSingle(allocator: std.mem.Allocator, path: []const u8, modules: []const ModuleMapping) !Unit {
    // Follow `import` decls to sibling `.jog` files and `std.*` via library roots (BFS).
    var lib_roots = try roots_mod.locate(allocator);
    defer lib_roots.deinit(allocator);

    var pending: std.ArrayListUnmanaged([]const u8) = .{};
    defer {
        for (pending.items) |x| allocator.free(x);
        pending.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .{};
    defer seen.deinit(allocator);

    // JogLSP may pass `<file>.jog-lsp-tmp`: read that buffer, but treat the
    // logical `.jog` path as the graph key (imports resolve next to it).
    const logical_root = stripLspTmpSuffix(path);
    const root_read = path;
    const root = try allocator.dupe(u8, logical_root);
    try pending.append(allocator, root);
    try seen.put(allocator, root, {});

    var srcs: std.ArrayListUnmanaged([]u8) = .{};
    errdefer {
        for (srcs.items) |s| allocator.free(s);
        srcs.deinit(allocator);
    }
    var paths: std.ArrayListUnmanaged([]u8) = .{};
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    var parts: std.ArrayListUnmanaged(ast.File) = .{};
    errdefer {
        for (parts.items) |*pf| pf.deinit();
        parts.deinit(allocator);
    }
    var decls: std.ArrayListUnmanaged(ast.Decl) = .{};
    errdefer decls.deinit(allocator);

    var qi: usize = 0;
    while (qi < pending.items.len) : (qi += 1) {
        const cur = pending.items[qi];
        const read_path = blk: {
            if (qi == 0 and !std.mem.eql(u8, logical_root, root_read)) break :blk root_read;
            break :blk cur;
        };
        const src = try std.fs.cwd().readFileAlloc(allocator, read_path, 16 * 1024 * 1024);
        try srcs.append(allocator, src);
        try paths.append(allocator, try allocator.dupe(u8, cur));
        var file = try parse.Parser.parseFile(allocator, src);
        // File-local `private fn` → path-stable symbols before flattened merge
        // (avoids duplicate `.Lname_end` / link symbols across packages).
        try priv_mangle.mangleFilePrivateFns(&file, cur);
        try decls.appendSlice(allocator, file.decls);
        for (file.decls) |d| {
            if (d == .import_decl) {
                const imp = d.import_decl;
                if (std.mem.eql(u8, imp.path, "core") or std.mem.eql(u8, imp.path, "std")) continue;
                const resolved = (try resolveImportPath(allocator, cur, imp.path, modules, &lib_roots)) orelse continue;
                defer allocator.free(resolved);
                if (seen.contains(resolved)) continue;
                std.fs.cwd().access(resolved, .{}) catch continue;
                const owned = try allocator.dupe(u8, resolved);
                try seen.put(allocator, owned, {});
                try pending.append(allocator, owned);
                try enqueuePackageSiblings(allocator, &pending, &seen, owned);
                try enqueuePlatformSiblings(allocator, &pending, &seen, owned);
                // Also pull full mapped module trees (see appendMappedModuleSources).
                var tmp_list: std.ArrayListUnmanaged([]const u8) = .{};
                defer {
                    for (tmp_list.items) |x| allocator.free(x);
                    tmp_list.deinit(allocator);
                }
                try appendMappedModuleSources(allocator, &tmp_list, modules, imp.path);
                for (tmp_list.items) |p| {
                    if (seen.contains(p)) continue;
                    const o = try allocator.dupe(u8, p);
                    try seen.put(allocator, o, {});
                    try pending.append(allocator, o);
                }
            } else if (d == .require_decl) {
                const req = d.require_decl;
                var resolved: ?[]u8 = null;
                for (modules) |m| {
                    if (!std.mem.eql(u8, m.name, req.name)) continue;
                    resolved = try resolveModuleEntry(allocator, m.dir, req.name);
                    break;
                }
                if (resolved == null) resolved = try resolveRequirePath(allocator, cur, req.name);
                defer if (resolved) |r| allocator.free(r);
                const res = resolved orelse continue;
                if (seen.contains(res)) continue;
                std.fs.cwd().access(res, .{}) catch continue;
                const owned = try allocator.dupe(u8, res);
                try seen.put(allocator, owned, {});
                try pending.append(allocator, owned);
            }
        }
        try parts.append(allocator, file);
    }

    if (parts.items.len == 1) {
        // Single file, no imports pulled — same shape as before.
        decls.deinit(allocator);
        const srcs_slice = try srcs.toOwnedSlice(allocator);
        const paths_slice = try paths.toOwnedSlice(allocator);
        const parts_owned = try parts.toOwnedSlice(allocator);
        const file = parts_owned[0];
        allocator.free(parts_owned);
        return .{
            .file = file,
            .srcs = srcs_slice,
            .paths = paths_slice,
            .parts = &[_]ast.File{},
            .merged_decls = null,
            .allocator = allocator,
        };
    }

    return finishMergedUnit(allocator, &srcs, &paths, &parts, &decls);
}

fn finishMergedUnit(
    allocator: std.mem.Allocator,
    srcs: *std.ArrayListUnmanaged([]u8),
    paths: *std.ArrayListUnmanaged([]u8),
    parts: *std.ArrayListUnmanaged(ast.File),
    decls: *std.ArrayListUnmanaged(ast.Decl),
) !Unit {
    // Public same-name fns across packages → path-stable symbols before the
    // flattened decl list is sealed (avoids duplicate `join` / `read_all` labels).
    try priv_mangle.mangleCollidingPublicFns(parts.items, paths.items);
    decls.clearRetainingCapacity();
    for (parts.items) |pf| {
        try decls.appendSlice(allocator, pf.decls);
    }
    const merged = try decls.toOwnedSlice(allocator);
    const parts_slice = try parts.toOwnedSlice(allocator);
    var file: ast.File = .{
        .decls = merged,
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    // Preserve expression spans from each part for diagnostics.
    const fa = file.arena.allocator();
    for (parts_slice) |*pf| {
        var it = pf.expr_spans.iterator();
        while (it.next()) |e| {
            try file.expr_spans.put(fa, e.key_ptr.*, e.value_ptr.*);
        }
    }
    return .{
        .file = file,
        .srcs = try srcs.toOwnedSlice(allocator),
        .paths = try paths.toOwnedSlice(allocator),
        .parts = parts_slice,
        .merged_decls = merged,
        .allocator = allocator,
    };
}

fn resolveImportPath(
    allocator: std.mem.Allocator,
    from_file: []const u8,
    import_path: []const u8,
    modules: []const ModuleMapping,
    lib_roots: *const roots_mod.Roots,
) !?[]u8 {
    // Library: `import std.math` → `$JOG_ROOT/std/math/math.jog` (etc.).
    if (std.mem.startsWith(u8, import_path, "std.")) {
        if (try roots_mod.resolveStdImport(allocator, lib_roots.std_root, import_path)) |p| return p;
    }

    // First segment = required module name → package path under that module dir.
    if (std.mem.indexOfScalar(u8, import_path, '.')) |dot| {
        const head = import_path[0..dot];
        const rest = import_path[dot + 1 ..];
        for (modules) |m| {
            if (!std.mem.eql(u8, m.name, head)) continue;
            if (try resolvePackageEntry(allocator, m.dir, rest)) |p| return p;
        }
    } else {
        // Bare `import greeter` → root package entry of mapped module `greeter`.
        for (modules) |m| {
            if (!std.mem.eql(u8, m.name, import_path)) continue;
            if (try resolveModuleEntry(allocator, m.dir, m.name)) |p| return p;
            if (try resolvePackageEntry(allocator, m.dir, m.name)) |p| return p;
        }
    }

    // Local package under the requiring module: walk up to jog.mod, then package path.
    if (try findModuleDirUp(allocator, from_file)) |mod_dir| {
        defer allocator.free(mod_dir);
        if (try resolvePackageEntry(allocator, mod_dir, import_path)) |p| return p;
    }

    const dir = std.fs.path.dirname(from_file) orelse ".";
    var leaf = import_path;
    if (std.mem.lastIndexOfScalar(u8, import_path, '.')) |dot| {
        leaf = import_path[dot + 1 ..];
    }
    const name = try std.fmt.allocPrint(allocator, "{s}.jog", .{leaf});
    defer allocator.free(name);
    const joined = try std.fs.path.join(allocator, &.{ dir, name });
    return joined;
}

/// Resolve `a.b.c` under `module_dir` to a `.jog` file (Go-style package layout).
fn resolvePackageEntry(allocator: std.mem.Allocator, module_dir: []const u8, package_path: []const u8) !?[]u8 {
    if (package_path.len == 0) return null;
    var parts: std.ArrayListUnmanaged([]const u8) = .{};
    defer parts.deinit(allocator);
    var it = std.mem.splitScalar(u8, package_path, '.');
    while (it.next()) |p| {
        if (p.len == 0) continue;
        try parts.append(allocator, p);
    }
    if (parts.items.len == 0) return null;

    // `foo/bar/bar.jog` (package folder + folder-named file)
    const leaf = parts.items[parts.items.len - 1];
    var nest: std.ArrayListUnmanaged(u8) = .{};
    defer nest.deinit(allocator);
    try nest.appendSlice(allocator, module_dir);
    for (parts.items) |p| {
        try nest.append(allocator, std.fs.path.sep);
        try nest.appendSlice(allocator, p);
    }
    try nest.append(allocator, std.fs.path.sep);
    try nest.appendSlice(allocator, leaf);
    try nest.appendSlice(allocator, ".jog");
    const nested = try allocator.dupe(u8, nest.items);
    if (std.fs.cwd().access(nested, .{})) |_| return nested else |_| {
        allocator.free(nested);
    }

    // `foo/bar.jog` (flat file along the path)
    var flat: std.ArrayListUnmanaged(u8) = .{};
    defer flat.deinit(allocator);
    try flat.appendSlice(allocator, module_dir);
    for (parts.items) |p| {
        try flat.append(allocator, std.fs.path.sep);
        try flat.appendSlice(allocator, p);
    }
    try flat.appendSlice(allocator, ".jog");
    const flat_path = try allocator.dupe(u8, flat.items);
    if (std.fs.cwd().access(flat_path, .{})) |_| return flat_path else |_| {
        allocator.free(flat_path);
    }

    // Any `.jog` in the package directory (first by name).
    var pkg_dir_buf: std.ArrayListUnmanaged(u8) = .{};
    defer pkg_dir_buf.deinit(allocator);
    try pkg_dir_buf.appendSlice(allocator, module_dir);
    for (parts.items) |p| {
        try pkg_dir_buf.append(allocator, std.fs.path.sep);
        try pkg_dir_buf.appendSlice(allocator, p);
    }
    var pkg_dir = std.fs.cwd().openDir(pkg_dir_buf.items, .{ .iterate = true }) catch return null;
    defer pkg_dir.close();
    var dit = pkg_dir.iterate();
    while (dit.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jog")) continue;
        if (std.mem.endsWith(u8, entry.name, ".test.jog")) continue;
        if (isForeignPlatformSource(entry.name)) continue;
        return try std.fs.path.join(allocator, &.{ pkg_dir_buf.items, entry.name });
    }
    return null;
}

/// When loading `foo.jog`, also queue `foo.posix.jog` / `foo.linux.jog` if present (std platform files).
fn enqueuePlatformSiblings(
    allocator: std.mem.Allocator,
    pending: *std.ArrayListUnmanaged([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    path: []const u8,
) !void {
    if (!std.mem.endsWith(u8, path, ".jog")) return;
    const base = path[0 .. path.len - ".jog".len];
    const plats = [_][]const u8{ "posix", "linux" };
    for (plats) |plat| {
        const cand = try std.fmt.allocPrint(allocator, "{s}.{s}.jog", .{ base, plat });
        defer allocator.free(cand);
        std.fs.cwd().access(cand, .{}) catch continue;
        if (seen.contains(cand)) continue;
        const owned = try allocator.dupe(u8, cand);
        try seen.put(allocator, owned, {});
        try pending.append(allocator, owned);
    }
}

/// Load every `.jog` in the same package folder (Go-style package = folder).
fn enqueuePackageSiblings(
    allocator: std.mem.Allocator,
    pending: *std.ArrayListUnmanaged([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    path: []const u8,
) !void {
    const dir = std.fs.path.dirname(path) orelse return;
    var d = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jog")) continue;
        if (std.mem.endsWith(u8, entry.name, ".test.jog")) continue;
        if (isForeignPlatformSource(entry.name)) continue;
        const cand = try std.fs.path.join(allocator, &.{ dir, entry.name });
        defer allocator.free(cand);
        if (seen.contains(cand)) continue;
        std.fs.cwd().access(cand, .{}) catch continue;
        const owned = try allocator.dupe(u8, cand);
        try seen.put(allocator, owned, {});
        try pending.append(allocator, owned);
    }
}

fn appendPackageSiblings(allocator: std.mem.Allocator, path_list: *std.ArrayListUnmanaged([]const u8), path: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse return;
    var d = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jog")) continue;
        if (std.mem.endsWith(u8, entry.name, ".test.jog")) continue;
        if (isForeignPlatformSource(entry.name)) continue;
        const cand = try std.fs.path.join(allocator, &.{ dir, entry.name });
        defer allocator.free(cand);
        try appendUniquePath(path_list, allocator, cand);
    }
}

/// If `import_path` starts with a mapped module name, append that module's discovered sources.
fn appendMappedModuleSources(
    allocator: std.mem.Allocator,
    path_list: *std.ArrayListUnmanaged([]const u8),
    modules: []const ModuleMapping,
    import_path: []const u8,
) !void {
    const head = blk: {
        if (std.mem.indexOfScalar(u8, import_path, '.')) |dot| break :blk import_path[0..dot];
        break :blk import_path;
    };
    for (modules) |m| {
        if (!std.mem.eql(u8, m.name, head)) continue;
        var dep_man = mod.loadFromPath(allocator, m.dir) catch return;
        defer dep_man.deinit();
        if (!mod.usesPackageLayout(&dep_man)) return;
        const paths = mod.resolveSourcePaths(allocator, &dep_man) catch return;
        defer {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        for (paths) |p| try appendUniquePath(path_list, allocator, p);
        return;
    }
}

/// `require foo` → sibling `foo.jog`, `foo/root.jog`, or `foo/main.jog`.
fn resolveRequirePath(allocator: std.mem.Allocator, from_file: []const u8, name: []const u8) !?[]u8 {
    const dir = std.fs.path.dirname(from_file) orelse ".";
    return resolveModuleEntry(allocator, dir, name);
}

/// Entry file for a module directory or a same-folder `name.jog`.
fn resolveModuleEntry(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) !?[]u8 {
    const a = try std.fmt.allocPrint(allocator, "{s}/{s}.jog", .{ dir, name });
    if (std.fs.cwd().access(a, .{})) |_| return a else |_| allocator.free(a);
    const b = try std.fs.path.join(allocator, &.{ dir, "root.jog" });
    if (std.fs.cwd().access(b, .{})) |_| return b else |_| allocator.free(b);
    const c = try std.fs.path.join(allocator, &.{ dir, "main.jog" });
    if (std.fs.cwd().access(c, .{})) |_| return c else |_| allocator.free(c);
    const d = try std.fmt.allocPrint(allocator, "{s}/{s}/root.jog", .{ dir, name });
    if (std.fs.cwd().access(d, .{})) |_| return d else |_| allocator.free(d);
    const e = try std.fmt.allocPrint(allocator, "{s}/{s}/main.jog", .{ dir, name });
    if (std.fs.cwd().access(e, .{})) |_| return e else |_| allocator.free(e);
    return null;
}

fn appendUniquePath(list: *std.ArrayListUnmanaged([]const u8), allocator: std.mem.Allocator, path: []const u8) !void {
    for (list.items) |p| {
        if (std.mem.eql(u8, p, path)) return;
    }
    try list.append(allocator, try allocator.dupe(u8, path));
}

fn loadModule(allocator: std.mem.Allocator, path: []const u8, writer: anytype, opts: LoadOptions) !Unit {
    return loadModuleWithOverride(allocator, path, writer, opts, null, null);
}

/// `override_real` / `override_read`: when set, read `override_read` in place of source `override_real`
/// (JogLSP temp buffer sitting next to the real file).
fn loadModuleWithOverride(
    allocator: std.mem.Allocator,
    path: []const u8,
    writer: anytype,
    opts: LoadOptions,
    override_real: ?[]const u8,
    override_read: ?[]const u8,
) !Unit {
    var manifest = mod.loadFromPath(allocator, path) catch |err| {
        try writer.print("jog.mod error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer manifest.deinit();

    var path_list: std.ArrayListUnmanaged([]const u8) = .{};
    defer {
        for (path_list.items) |p| allocator.free(p);
        path_list.deinit(allocator);
    }

    const own_paths = mod.resolveSourcePathsOpts(allocator, &manifest, opts.include_tests) catch |err| {
        try writer.print("jog.mod error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer {
        for (own_paths) |p| allocator.free(p);
        allocator.free(own_paths);
    }
    for (own_paths) |p| try appendUniquePath(&path_list, allocator, p);

    // Build effective module map: CLI `--module` plus path requires from jog.mod.
    // `owned_dirs` keeps path-require directories alive for `map_buf` pointers.
    var owned_dirs: std.ArrayListUnmanaged([]u8) = .{};
    defer {
        for (owned_dirs.items) |d| allocator.free(d);
        owned_dirs.deinit(allocator);
    }
    var map_buf: std.ArrayListUnmanaged(ModuleMapping) = .{};
    defer map_buf.deinit(allocator);
    try map_buf.appendSlice(allocator, opts.modules);

    for (manifest.requires) |req| {
        if (req.test_only and !opts.include_test_requires) continue;
        var dep_dir: []const u8 = undefined;
        // Prefer an explicit `--module` mapping (jog-build unpacks `.jogz` into the cache).
        var cli_dir: ?[]const u8 = null;
        for (opts.modules) |m| {
            if (std.mem.eql(u8, m.name, req.name)) {
                cli_dir = m.dir;
                break;
            }
        }
        if (mod.isPathSpec(req.spec)) {
            if (mod.isJogzSpec(req.spec)) {
                if (cli_dir) |d| {
                    dep_dir = d;
                } else {
                    try writer.print(
                        "require {s}: .jogz archive needs jog-build resolve (or --module {s}=<cache>/mod/{s}/<ver>/src); jog never opens archives\n",
                        .{ req.name, req.name, req.name },
                    );
                    std.process.exit(1);
                }
            } else {
                const resolved = mod.resolveRequireDir(allocator, &manifest, req.spec) catch |err| {
                    try writer.print("require {s}: {s}\n", .{ req.name, @errorName(err) });
                    std.process.exit(1);
                };
                try owned_dirs.append(allocator, resolved);
                dep_dir = if (cli_dir) |d| d else resolved;
            }
        } else {
            if (cli_dir == null) {
                try writer.print("require {s}: missing --module {s}=<dir> (version requires need a mapping)\n", .{ req.name, req.name });
                std.process.exit(1);
            }
            dep_dir = cli_dir.?;
        }
        if (mod.isJogzSpec(dep_dir)) {
            try writer.print(
                "require {s}: --module points at a .jogz; pass the unpacked cache src dir (jog-build deps --flags)\n",
                .{req.name},
            );
            std.process.exit(1);
        }
        // Record mapping for import resolution.
        var already = false;
        for (map_buf.items) |m| {
            if (std.mem.eql(u8, m.name, req.name)) {
                already = true;
                break;
            }
        }
        if (!already) {
            try map_buf.append(allocator, .{ .name = req.name, .dir = dep_dir });
        }
        // Legacy flat-merge: only when the dependency still uses per-file `source` lists.
        // Directory `source` / `kind library` modules are imported via `--module` + `import`.
        if (mod.isModulePath(dep_dir)) {
            var dep_man = mod.loadFromPath(allocator, dep_dir) catch |err| {
                try writer.print("require {s}: jog.mod error: {s}\n", .{ req.name, @errorName(err) });
                std.process.exit(1);
            };
            defer dep_man.deinit();
            if (mod.usesPackageLayout(&dep_man)) {
                // Package mode: do not merge; imports resolve through the mapping.
                continue;
            }
            const dep_paths = mod.resolveSourcePaths(allocator, &dep_man) catch |err| {
                try writer.print("require {s}: {s}\n", .{ req.name, @errorName(err) });
                std.process.exit(1);
            };
            defer {
                for (dep_paths) |p| allocator.free(p);
                allocator.free(dep_paths);
            }
            for (dep_paths) |p| try appendUniquePath(&path_list, allocator, p);
        } else if (try resolveModuleEntry(allocator, dep_dir, req.name)) |entry| {
            defer allocator.free(entry);
            try appendUniquePath(&path_list, allocator, entry);
        }
    }

    const modules = map_buf.items;
    if (path_list.items.len == 0) {
        try writer.writeAll("jog.mod error: no sources\n");
        std.process.exit(1);
    }
    if (path_list.items.len == 1) {
        return loadSingle(allocator, path_list.items[0], modules) catch |err| {
            try writer.print("parse error ({s}): {s}\n", .{ path_list.items[0], @errorName(err) });
            std.process.exit(1);
        };
    }

    var srcs: std.ArrayListUnmanaged([]u8) = .{};
    errdefer {
        for (srcs.items) |s| allocator.free(s);
        srcs.deinit(allocator);
    }
    var paths: std.ArrayListUnmanaged([]u8) = .{};
    errdefer {
        for (paths.items) |pp| allocator.free(pp);
        paths.deinit(allocator);
    }
    var parts: std.ArrayListUnmanaged(ast.File) = .{};
    errdefer {
        for (parts.items) |*p| p.deinit();
        parts.deinit(allocator);
    }
    var decls: std.ArrayListUnmanaged(ast.Decl) = .{};
    errdefer decls.deinit(allocator);

    var lib_roots = try roots_mod.locate(allocator);
    defer lib_roots.deinit(allocator);

    var pi: usize = 0;
    while (pi < path_list.items.len) : (pi += 1) {
        const p = path_list.items[pi];
        const read_path = blk: {
            if (override_real) |real| {
                if (override_read) |alt| {
                    // Full-path identity only — basename matching would swap sibling
                    // `sdl/foo.jog` and `sdl3/foo.jog` in flat-merge modules (JogSDL).
                    if (sameSourcePath(p, real)) break :blk alt;
                }
            }
            break :blk p;
        };
        const src = std.fs.cwd().readFileAlloc(allocator, read_path, 16 * 1024 * 1024) catch |err| {
            try writer.print("read error ({s}): {s}\n", .{ read_path, @errorName(err) });
            std.process.exit(1);
        };
        try srcs.append(allocator, src);
        try paths.append(allocator, try allocator.dupe(u8, p));
        var file = parse.Parser.parseFile(allocator, src) catch |err| {
            try writer.print("parse error ({s}): {s}\n", .{ read_path, @errorName(err) });
            std.process.exit(1);
        };
        try priv_mangle.mangleFilePrivateFns(&file, p);
        try decls.appendSlice(allocator, file.decls);
        // Also BFS imports from each file against the module map / std roots.
        for (file.decls) |d| {
            if (d != .import_decl) continue;
            const imp = d.import_decl;
            if (std.mem.eql(u8, imp.path, "core") or std.mem.eql(u8, imp.path, "std")) continue;
            const resolved = (try resolveImportPath(allocator, p, imp.path, modules, &lib_roots)) orelse continue;
            defer allocator.free(resolved);
            std.fs.cwd().access(resolved, .{}) catch continue;
            try appendUniquePath(&path_list, allocator, resolved);
            try appendPackageSiblings(allocator, &path_list, resolved);
            // Migration: importing any package of a mapped directory-source module
            // loads that module's full source tree (flattened merge still used for names).
            try appendMappedModuleSources(allocator, &path_list, modules, imp.path);
            // Platform siblings for std packages (c.posix.jog, …).
            if (!std.mem.endsWith(u8, resolved, ".jog")) continue;
            const base = resolved[0 .. resolved.len - ".jog".len];
            for ([_][]const u8{ "posix", "linux" }) |plat| {
                const cand = try std.fmt.allocPrint(allocator, "{s}.{s}.jog", .{ base, plat });
                defer allocator.free(cand);
                std.fs.cwd().access(cand, .{}) catch continue;
                try appendUniquePath(&path_list, allocator, cand);
            }
        }
        // Platform siblings of each listed source (std.c → c.posix.jog).
        if (std.mem.endsWith(u8, p, ".jog")) {
            const base = p[0 .. p.len - ".jog".len];
            for ([_][]const u8{ "posix", "linux" }) |plat| {
                const cand = try std.fmt.allocPrint(allocator, "{s}.{s}.jog", .{ base, plat });
                defer allocator.free(cand);
                std.fs.cwd().access(cand, .{}) catch continue;
                try appendUniquePath(&path_list, allocator, cand);
            }
        }
        try parts.append(allocator, file);
    }

    return finishMergedUnit(allocator, &srcs, &paths, &parts, &decls);
}

pub fn loadPath(allocator: std.mem.Allocator, path: []const u8, writer: anytype) !Unit {
    return loadPathOpts(allocator, path, writer, .{});
}

pub fn loadPathOpts(allocator: std.mem.Allocator, path: []const u8, writer: anytype, opts: LoadOptions) !Unit {
    if (mod.isModulePath(path)) {
        return loadModule(allocator, path, writer, opts);
    }
    // JogLSP temp buffer or plain file under a module: load the whole module
    // (with path requires / --module) so cross-module names resolve.
    const logical = stripLspTmpSuffix(path);
    if (try findModuleDirUp(allocator, logical)) |mod_dir| {
        defer allocator.free(mod_dir);
        const is_tmp = !std.mem.eql(u8, logical, path);
        return loadModuleWithOverride(
            allocator,
            mod_dir,
            writer,
            opts,
            if (is_tmp) logical else null,
            if (is_tmp) path else null,
        );
    }
    return loadSingle(allocator, path, opts.modules) catch |err| {
        try writer.print("parse error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

/// One JSON object per line (v1 LSP contract). Emits `end_line`/`end_column` when set.
fn writeDiag(
    allocator: std.mem.Allocator,
    writer: anytype,
    file: []const u8,
    line: u32,
    column: u32,
    end_line: u32,
    end_column: u32,
    severity: []const u8,
    message: []const u8,
) !void {
    var buf: std.ArrayListUnmanaged(u8) = .{};
    defer buf.deinit(allocator);
    if (end_line != 0 and end_column != 0) {
        try std.json.stringify(.{
            .file = file,
            .line = line,
            .column = column,
            .end_line = end_line,
            .end_column = end_column,
            .severity = severity,
            .message = message,
        }, .{}, buf.writer(allocator));
    } else {
        try std.json.stringify(.{
            .file = file,
            .line = line,
            .column = column,
            .severity = severity,
            .message = message,
        }, .{}, buf.writer(allocator));
    }
    try writer.writeAll(buf.items);
    try writer.writeAll("\n");
}

pub fn cmdParse(allocator: std.mem.Allocator, path: []const u8, writer: anytype, opts: LoadOptions) !void {
    var unit = try loadPathOpts(allocator, path, writer, opts);
    defer unit.deinit();
    try writer.print("ok: {d} declaration(s)\n", .{unit.file.decls.len});
    for (unit.file.decls) |d| {
        switch (d) {
            .type_alias => |t| try writer.print("  type {s}\n", .{t.name}),
            .struct_decl => |s| try writer.print("  {s} {s}\n", .{ if (s.is_object) "object" else "struct", s.name }),
            .enum_decl => |e| try writer.print("  enum {s}\n", .{e.name}),
            .import_decl => |i| try writer.print("  import {s}\n", .{i.path}),
            .require_decl => |r| try writer.print("  require {s}\n", .{r.name}),
            .interface_fn => |i| try writer.print("  interface fn {s}\n", .{i.name}),
            .interface_struct => |i| try writer.print("  interface struct {s}\n", .{i.name}),
            .fn_decl => |f| try writer.print("  fn {s}\n", .{f.name}),
            .method => |m| try writer.print("  method {s}.{s}\n", .{ m.type_name, m.name }),
            .extern_block => |eb| {
                for (eb.fns) |ef| try writer.print("  extern fn {s}\n", .{ef.name});
            },
            .expect_fn => |e| try writer.print("  expect fn {s}\n", .{e.name}),
            .actual_fn => |f| try writer.print("  actual fn {s}\n", .{f.name}),
            .global_decl => |g| try writer.print("  {s} {s}\n", .{ if (g.mutable) "var" else "val", g.name }),
        }
    }
}

/// Document symbols for LSP (`jog symbols --json <path>`).
pub fn cmdSymbols(allocator: std.mem.Allocator, path: []const u8, json: bool, writer: anytype, opts: LoadOptions) !void {
    var unit = try loadPathOpts(allocator, path, writer, opts);
    defer unit.deinit();
    for (unit.file.decls) |d| {
        const name: []const u8 = switch (d) {
            .fn_decl => |f| f.name,
            .actual_fn => |f| f.name,
            .struct_decl => |s| s.name,
            .enum_decl => |e| e.name,
            .global_decl => |g| g.name,
            .type_alias => |t| t.name,
            .interface_fn => |i| i.name,
            .interface_struct => |i| i.name,
            .method => |m| m.name,
            else => continue,
        };
        const kind: []const u8 = switch (d) {
            .fn_decl, .actual_fn, .method => "function",
            .struct_decl => |s| if (s.is_object) "object" else "struct",
            .enum_decl => "enum",
            .global_decl => |g| if (g.mutable) "variable" else "constant",
            .type_alias => "type",
            .interface_fn, .interface_struct => "interface",
            else => "variable",
        };
        const line: u32 = switch (d) {
            .fn_decl => |f| f.line,
            .actual_fn => |f| f.line,
            .struct_decl => |s| s.line,
            .enum_decl => |e| e.line,
            .global_decl => |g| g.line,
            else => 1,
        };
        const col: u32 = switch (d) {
            .fn_decl => |f| f.col,
            .actual_fn => |f| f.col,
            .struct_decl => |s| s.col,
            .enum_decl => |e| e.col,
            .global_decl => |g| g.col,
            else => 1,
        };
        if (json) {
            var buf: std.ArrayListUnmanaged(u8) = .{};
            defer buf.deinit(allocator);
            const is_test: bool = switch (d) {
                .fn_decl => |f| f.is_test,
                .actual_fn => |f| f.is_test,
                else => false,
            };
            try std.json.stringify(.{
                .name = name,
                .kind = kind,
                .line = line,
                .column = col,
                .end_line = line,
                .end_column = col + @as(u32, @intCast(name.len)),
                .is_test = is_test,
            }, .{}, buf.writer(allocator));
            try writer.writeAll(buf.items);
            try writer.writeAll("\n");
        } else {
            try writer.print("{s}\t{s}\t{d}:{d}\n", .{ kind, name, line, col });
        }
    }
}

pub fn cmdCheck(allocator: std.mem.Allocator, path: []const u8, diag_json: bool, writer: anytype, opts: LoadOptions) !void {
    var unit = try loadPathOpts(allocator, path, writer, opts);
    defer unit.deinit();
    const expanded = try expand_mod.expandAnnotations(&unit.file);
    if (expanded.diagnostics.len > 0) {
        for (expanded.diagnostics) |d| {
            if (diag_json) {
                try writeDiag(allocator, writer, path, d.line, d.col, 0, 0, "error", d.message);
            } else {
                try writer.print("error: {s}\n", .{d.message});
            }
        }
        std.process.exit(1);
    }
    var result = try check_mod.check(allocator, &unit.file);
    defer result.deinit();
    if (!result.ok) {
        for (result.diagnostics) |d| {
            if (diag_json) {
                try writeDiag(allocator, writer, path, d.line, d.col, d.end_line, d.end_col, d.severity, d.message);
            } else {
                try writer.print("{s}: {s}\n", .{ d.severity, d.message });
            }
        }
        std.process.exit(1);
    }
    if (!diag_json) {
        try writer.print("check: ok\n", .{});
    }
}

pub const BuildOptions = struct {
    keep_asm: bool = false,
    keep_c: bool = false,
    /// JOG-233: enable debug race detector instrumentation.
    race: bool = false,
    target: link.Target = .native,
    cli_libdirs: []const []const u8 = &.{},
    /// JOG-237: precompiled objects / static libs from `.jogz` `obj/<target>/`.
    cli_objects: []const []const u8 = &.{},
    modules: []const ModuleMapping = &.{},
    include_test_requires: bool = false,
};

pub fn cmdBuild(allocator: std.mem.Allocator, path: []const u8, out_path: []const u8, keep_asm: bool, cli_libdirs: []const []const u8, writer: anytype) !void {
    try cmdBuildOpts(allocator, path, out_path, .{
        .keep_asm = keep_asm,
        .cli_libdirs = cli_libdirs,
    }, writer);
}

pub fn cmdBuildOpts(allocator: std.mem.Allocator, path: []const u8, out_path: []const u8, opts: BuildOptions, writer: anytype) !void {
    var unit = try loadPathOpts(allocator, path, writer, .{
        .modules = opts.modules,
        .include_test_requires = opts.include_test_requires,
    });
    defer unit.deinit();
    const expanded = try expand_mod.expandAnnotations(&unit.file);
    if (expanded.diagnostics.len > 0) {
        for (expanded.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }
    var result = try check_mod.check(allocator, &unit.file);
    defer result.deinit();
    if (!result.ok) {
        for (result.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }
    if (!result.has_main) {
        try writer.print("error: no fn main\n", .{});
        std.process.exit(1);
    }

    var program = ir.lower(allocator, &unit.file, &result) catch |err| {
        try writer.print("lower error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer program.deinit();
    program.race = opts.race;

    const mod_target: []const u8 = switch (opts.target) {
        .native => "linux",
        .wasm32_emscripten => "emscripten",
    };
    try mergeLinkMeta(allocator, &program, path, opts.cli_libdirs, mod_target);
    if (opts.cli_objects.len > 0) {
        const a = program.arena.allocator();
        var objs: std.ArrayListUnmanaged([]const u8) = .{};
        for (opts.cli_objects) |o| try objs.append(a, try a.dupe(u8, o));
        program.extra_objects = try objs.toOwnedSlice(a);
        // JOG-246: elide bodies listed in sibling `<object>.symbols` (from emit-object).
        try elideCoveredBodies(allocator, &program, opts.cli_objects, writer);
    }

    if (std.fs.path.dirname(out_path)) |dir| {
        std.fs.cwd().makePath(dir) catch {};
    }

    try link.buildExecutableTargeted(allocator, &program, out_path, opts.keep_asm, opts.keep_c, opts.target, writer);
}

pub const EmitObjectOptions = struct {
    keep_asm: bool = false,
    modules: []const ModuleMapping = &.{},
};

/// JOG-246: compile `@export` free functions of a library into a native `.o` / `.a`.
/// No `main` required. Package globals / methods are out of scope for this slice.
pub fn cmdEmitObject(allocator: std.mem.Allocator, path: []const u8, out_path: []const u8, opts: EmitObjectOptions, writer: anytype) !void {
    var unit = try loadPathOpts(allocator, path, writer, .{ .modules = opts.modules });
    defer unit.deinit();
    const expanded = try expand_mod.expandAnnotations(&unit.file);
    if (expanded.diagnostics.len > 0) {
        for (expanded.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }
    var result = try check_mod.check(allocator, &unit.file);
    defer result.deinit();
    if (!result.ok) {
        for (result.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }

    var export_names: std.StringHashMapUnmanaged(void) = .{};
    defer export_names.deinit(allocator);
    try collectLibExportNames(allocator, &unit, &export_names);
    if (export_names.count() == 0) {
        try writer.writeAll("emit-object: no @export functions in library sources (JOG-246 slice)\n");
        std.process.exit(1);
    }

    var program = ir.lower(allocator, &unit.file, &result) catch |err| {
        try writer.print("lower error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer program.deinit();

    if (program.globals.len > 0) {
        try writer.writeAll("emit-object: package globals are not supported in this slice (JOG-246)\n");
        std.process.exit(1);
    }

    try filterFuncsToExports(allocator, &program, &export_names, writer);
    if (program.funcs.len == 0) {
        try writer.writeAll("emit-object: no matching @export function bodies after lower\n");
        std.process.exit(1);
    }

    if (std.fs.path.dirname(out_path)) |dir| {
        std.fs.cwd().makePath(dir) catch {};
    }
    try link.buildObject(allocator, &program, out_path, opts.keep_asm, writer);
}

fn isStdOrCorePath(path: []const u8) bool {
    // Match …/std/… or …/core/… (and Windows-ish backslashes).
    if (std.mem.indexOf(u8, path, "/std/") != null or std.mem.indexOf(u8, path, "\\std\\") != null) return true;
    if (std.mem.indexOf(u8, path, "/core/") != null or std.mem.indexOf(u8, path, "\\core\\") != null) return true;
    if (std.mem.endsWith(u8, path, "/std") or std.mem.endsWith(u8, path, "\\std")) return true;
    if (std.mem.endsWith(u8, path, "/core") or std.mem.endsWith(u8, path, "\\core")) return true;
    return false;
}

fn collectExportsFromDecls(decls: []const ast.Decl, into: *std.StringHashMapUnmanaged(void), allocator: std.mem.Allocator) !void {
    for (decls) |d| {
        switch (d) {
            .fn_decl, .actual_fn => |fd| {
                if (fd.exported and fd.body != null and fd.type_params.len == 0) {
                    try into.put(allocator, fd.name, {});
                }
            },
            else => {},
        }
    }
}

fn collectLibExportNames(allocator: std.mem.Allocator, unit: *const Unit, into: *std.StringHashMapUnmanaged(void)) !void {
    if (unit.parts.len == 0) {
        if (unit.paths.len > 0 and isStdOrCorePath(unit.paths[0])) return;
        try collectExportsFromDecls(unit.file.decls, into, allocator);
        return;
    }
    for (unit.parts, 0..) |part, i| {
        const p = if (i < unit.paths.len) unit.paths[i] else "";
        if (isStdOrCorePath(p)) continue;
        try collectExportsFromDecls(part.decls, into, allocator);
    }
}

fn filterFuncsToExports(
    allocator: std.mem.Allocator,
    program: *ir.Program,
    export_names: *const std.StringHashMapUnmanaged(void),
    writer: anytype,
) !void {
    const a = program.arena.allocator();
    var kept: std.ArrayListUnmanaged(ir.Func) = .{};
    for (program.funcs) |f| {
        if (export_names.get(f.name) == null) continue;
        // Ensure the object exports the symbol for `--object` consumers.
        var copy = f;
        copy.exported = true;
        try kept.append(a, copy);
    }
    program.funcs = try kept.toOwnedSlice(a);
    _ = allocator;
    _ = writer;
}

fn elideCoveredBodies(
    allocator: std.mem.Allocator,
    program: *ir.Program,
    objects: []const []const u8,
    writer: anytype,
) !void {
    var elide: std.StringHashMapUnmanaged(void) = .{};
    defer {
        var it = elide.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        elide.deinit(allocator);
    }
    for (objects) |obj| {
        const sym_path = try std.fmt.allocPrint(allocator, "{s}.symbols", .{obj});
        defer allocator.free(sym_path);
        const data = std.fs.cwd().readFileAlloc(allocator, sym_path, 1024 * 1024) catch continue;
        defer allocator.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;
            const gop = try elide.getOrPut(allocator, line);
            if (!gop.found_existing) {
                gop.key_ptr.* = try allocator.dupe(u8, line);
            }
        }
    }
    if (elide.count() == 0) return;

    const a = program.arena.allocator();
    var kept: std.ArrayListUnmanaged(ir.Func) = .{};
    var n_elided: usize = 0;
    for (program.funcs) |f| {
        if (elide.contains(f.name)) {
            n_elided += 1;
            continue;
        }
        try kept.append(a, f);
    }
    program.funcs = try kept.toOwnedSlice(a);
    if (n_elided > 0) {
        try writer.print("elided {d} function body(ies) covered by --object (JOG-246)\n", .{n_elided});
    }
}

fn mergeLinkMeta(allocator: std.mem.Allocator, program: *ir.Program, path: []const u8, cli_libdirs: []const []const u8, build_target: []const u8) !void {
    const a = program.arena.allocator();
    var libs: std.ArrayListUnmanaged([]const u8) = .{};
    var dirs: std.ArrayListUnmanaged([]const u8) = .{};
    for (program.link_libs) |l| try libs.append(a, l);
    for (program.libdirs) |d| try dirs.append(a, d);

    if (mod.isModulePath(path)) {
        if (mod.loadFromPath(allocator, path)) |manifest_val| {
            var m = manifest_val;
            defer m.deinit();
            if (m.linksFor(allocator, build_target)) |filtered| {
                defer {
                    for (filtered) |l| allocator.free(l);
                    allocator.free(filtered);
                }
                for (filtered) |l| {
                    if (!containsStr(libs.items, l)) try libs.append(a, try a.dupe(u8, l));
                }
            } else |_| {}
            if (m.libdirsFor(allocator, build_target)) |resolved| {
                defer {
                    for (resolved) |p| allocator.free(p);
                    allocator.free(resolved);
                }
                for (resolved) |d| {
                    if (!containsStr(dirs.items, d)) try dirs.append(a, try a.dupe(u8, d));
                }
            } else |_| {}
        } else |_| {}
    }
    for (cli_libdirs) |d| {
        if (!containsStr(dirs.items, d)) try dirs.append(a, try a.dupe(u8, d));
    }
    program.link_libs = try libs.toOwnedSlice(a);
    program.libdirs = try dirs.toOwnedSlice(a);
}

fn containsStr(hay: []const []const u8, needle: []const u8) bool {
    for (hay) |e| {
        if (std.mem.eql(u8, e, needle)) return true;
    }
    return false;
}

pub fn cmdDeps(allocator: std.mem.Allocator, path: []const u8, writer: anytype) !void {
    try cmdDepsOpts(allocator, path, writer, false, false);
}

/// `flags`: emit `--module=name=absdir` lines for **path-folder** requires (LSP fallback).
/// Skips `.jogz` archives — use `jog-build deps --flags` for those (Packages contract).
/// `include_test`: also emit mappings for `require.test`.
pub fn cmdDepsOpts(allocator: std.mem.Allocator, path: []const u8, writer: anytype, flags: bool, include_test: bool) !void {
    var manifest = mod.loadFromPath(allocator, path) catch |err| {
        try writer.print("deps: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer manifest.deinit();

    if (flags) {
        for (manifest.requires) |req| {
            if (req.test_only and !include_test) continue;
            if (!mod.isPathSpec(req.spec)) continue;
            // Archives are jog-build's job; never emit `--module=name=/path/to.jogz`.
            if (mod.isJogzSpec(req.spec)) continue;
            const rel = mod.resolveRequireDir(allocator, &manifest, req.spec) catch continue;
            defer allocator.free(rel);
            if (mod.isJogzSpec(rel)) continue;
            const abs = std.fs.cwd().realpathAlloc(allocator, rel) catch try allocator.dupe(u8, rel);
            defer allocator.free(abs);
            // Only emit directory (or jog.mod) mappings the compiler can load.
            if (!mod.isModulePath(abs)) continue;
            try writer.print("--module={s}={s}\n", .{ req.name, abs });
        }
        return;
    }

    const paths = try mod.resolveSourcePaths(allocator, &manifest);
    defer {
        for (paths) |p| allocator.free(p);
        allocator.free(paths);
    }
    for (paths) |p| {
        try writer.print("{s}\n", .{p});
    }
}

pub const TestOptions = struct {
    modules: []const ModuleMapping = &.{},
    cli_libdirs: []const []const u8 = &.{},
    /// When set, run coverage-guided mutation on this `@fuzz` target (`jog test --fuzz name`).
    fuzz_target: ?[]const u8 = null,
    /// Iteration cap for `--fuzz` (0 = default 200). Spec is "until stopped"; agents use a cap.
    fuzz_iters: u32 = 0,
    fuzz_seed: u64 = 1,
    /// Emit per-test JSON (`jog test --json`): {name, file, line, status} records.
    json: bool = false,
    /// Run only tests whose names contain this substring (`jog test --filter substr`).
    filter: ?[]const u8 = null,
};

const TestFn = struct {
    name: []const u8,
    ncontexts: usize,
    line: u32,
};

fn findTestDirForName(unit: *const Unit, name: []const u8) []const u8 {
    if (unit.parts.len > 0) {
        for (unit.parts, 0..) |part, i| {
            if (i >= unit.paths.len) break;
            for (part.decls) |d| {
                const fd: ?ast.FnDecl = switch (d) {
                    .fn_decl => |f| f,
                    .actual_fn => |f| f,
                    else => null,
                };
                if (fd) |f| {
                    if ((f.is_fuzz or f.is_test) and std.mem.eql(u8, f.name, name)) {
                        return std.fs.path.dirname(unit.paths[i]) orelse ".";
                    }
                }
            }
        }
    }
    if (unit.paths.len > 0) return std.fs.path.dirname(unit.paths[0]) orelse ".";
    return ".";
}

fn collectFuzzTargets(allocator: std.mem.Allocator, unit: *const Unit, writer: anytype) ![]fuzz.FuzzTarget {
    var out: std.ArrayListUnmanaged(fuzz.FuzzTarget) = .{};
    errdefer {
        for (out.items) |t| allocator.free(t.params);
        out.deinit(allocator);
    }
    for (unit.file.decls) |d| {
        const fd: ?ast.FnDecl = switch (d) {
            .fn_decl => |f| f,
            .actual_fn => |f| f,
            else => null,
        };
        if (fd) |f| {
            if (!f.is_fuzz or f.body == null) continue;
            const class = fuzz.classifyFuzzFn(&f) orelse {
                try writer.print("error: @fuzz '{s}' has unsupported parameter types\n", .{f.name});
                std.process.exit(1);
            };
            if (f.contexts.len > 1) {
                try writer.print("error: @fuzz '{s}' has {d} contexts; only 0 or 1 supported\n", .{ f.name, f.contexts.len });
                std.process.exit(1);
            }
            const params = try allocator.dupe(fuzz.ParamKind, class[1]);
            try out.append(allocator, .{
                .name = f.name,
                .ncontexts = f.contexts.len,
                .kind = class[0],
                .params = params,
                .test_dir = findTestDirForName(unit, f.name),
            });
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// `jog test`: load root-module `*.test.jog`, synthesize a harness `main` that calls every
/// `@test` (with `testing()` context supply), replay `@fuzz` corpus inputs, build, run, and
/// fail the process on a nonzero exit or `// expect:` stdout mismatch.
/// `jog test --fuzz name` builds an instrumented binary and mutates until `--fuzz-iters`.
pub fn cmdTest(allocator: std.mem.Allocator, path: []const u8, opts: TestOptions, writer: anytype) !void {
    var unit = try loadPathOpts(allocator, path, writer, .{
        .modules = opts.modules,
        .include_test_requires = true,
        .include_tests = true,
    });
    defer unit.deinit();
    const expanded = try expand_mod.expandAnnotations(&unit.file);
    if (expanded.diagnostics.len > 0) {
        for (expanded.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }

    var tests: std.ArrayListUnmanaged(TestFn) = .{};
    defer tests.deinit(allocator);
    for (unit.file.decls) |d| {
        const fd: ?ast.FnDecl = switch (d) {
            .fn_decl => |f| f,
            .actual_fn => |f| f,
            else => null,
        };
        if (fd) |f| {
            if (!f.is_test or f.body == null) continue;
            if (opts.filter) |filt| {
                if (std.mem.indexOf(u8, f.name, filt) == null) continue;
            }
            try tests.append(allocator, .{ .name = f.name, .ncontexts = f.contexts.len, .line = f.line });
        }
    }

    const fuzz_targets = try collectFuzzTargets(allocator, &unit, writer);
    defer {
        for (fuzz_targets) |t| allocator.free(t.params);
        allocator.free(fuzz_targets);
    }

    if (opts.fuzz_target) |want| {
        var found: ?fuzz.FuzzTarget = null;
        for (fuzz_targets) |t| {
            if (std.mem.eql(u8, t.name, want)) {
                found = t;
                break;
            }
        }
        if (found == null) {
            try writer.print("error: no @fuzz target named '{s}'\n", .{want});
            std.process.exit(1);
        }
        try runFuzzMode(allocator, path, &unit, found.?, opts, writer);
        return;
    }

    if (tests.items.len == 0 and fuzz_targets.len == 0) {
        try writer.writeAll("no tests\n");
        return;
    }

    var harness_src: std.ArrayListUnmanaged(u8) = .{};
    defer harness_src.deinit(allocator);
    try harness_src.appendSlice(allocator, "fn main() {\n");
    if (opts.json) {
        // JOG-002.21: testing.jog emits jog:test: <name> <0|1> records to stdout
        // when set_json(1) is called first; the driver renders them as JSON.
        try harness_src.appendSlice(allocator, "  set_json(1)\n");
    }
    var ran: usize = 0;
    for (tests.items) |t| {
        try harness_src.writer(allocator).print("  note(\"{s}\")\n", .{t.name});
        if (t.ncontexts == 0) {
            try harness_src.writer(allocator).print("  {s}()\n", .{t.name});
        } else if (t.ncontexts == 1) {
            try harness_src.writer(allocator).print("  {s}() with (testing())\n", .{t.name});
        } else {
            try writer.print("error: @test '{s}' has {d} contexts; only 0 or 1 supported\n", .{ t.name, t.ncontexts });
            std.process.exit(1);
        }
        ran += 1;
    }
    // Corpus replay: each saved input runs once like an ordinary test.
    for (fuzz_targets) |ft| {
        const corpus_dir = try fuzz.findCorpusDir(allocator, ft.test_dir, ft.name);
        defer allocator.free(corpus_dir);
        const seeds = try fuzz.loadCorpus(allocator, corpus_dir);
        defer {
            for (seeds) |s| allocator.free(s);
            allocator.free(seeds);
        }
        for (seeds, 0..) |seed, si| {
            const lit = try fuzz.escapeJogString(allocator, seed);
            defer allocator.free(lit);
            try harness_src.writer(allocator).print("  note(\"fuzz:{s}:{d}\")\n", .{ ft.name, si });
            try fuzz.appendDecodeAndCall(allocator, &harness_src, ft, lit);
            ran += 1;
        }
    }
    try harness_src.writer(allocator).print("  report({d})\n", .{ran});
    try harness_src.appendSlice(allocator, "}\n");

    try buildAndRunHarness(allocator, path, &unit, harness_src.items, .{
        .fuzz_instrument = false,
        .cli_libdirs = opts.cli_libdirs,
        .json = opts.json,
        .tests = tests.items,
    }, writer);
}

const HarnessBuildOpts = struct {
    fuzz_instrument: bool,
    cli_libdirs: []const []const u8,
    /// JOG-002.21: render jog:test: records from harness stdout as JSON objects.
    json: bool = false,
    /// Test names/lines in the run order the harness notes; used for JSON `line`.
    tests: []const TestFn = &.{},
};

fn injectFuzzExtern(allocator: std.mem.Allocator, decls: *std.ArrayListUnmanaged(ast.Decl)) !void {
    const src =
        \\extern {
        \\    fn jogrt_fuzz_prepare(): i64
        \\    fn jogrt_fuzz_ptr(): *u8
        \\    fn jogrt_fuzz_report()
        \\}
        \\
    ;
    // Process-scoped: AST nodes must outlive Unit (decls point here). page_allocator avoids GPA leak noise.
    const file = try parse.Parser.parseFile(std.heap.page_allocator, src);
    try decls.appendSlice(allocator, file.decls);
}

fn buildAndRunHarness(
    allocator: std.mem.Allocator,
    path: []const u8,
    unit: *Unit,
    harness_src: []const u8,
    hopts: HarnessBuildOpts,
    writer: anytype,
) !void {
    var harness_file = parse.Parser.parseFile(allocator, harness_src) catch |err| {
        try writer.print("test harness parse error: {s}\n", .{@errorName(err)});
        try writer.writeAll(harness_src);
        std.process.exit(1);
    };
    defer harness_file.deinit();

    var new_decls: std.ArrayListUnmanaged(ast.Decl) = .{};
    errdefer new_decls.deinit(allocator);
    if (hopts.fuzz_instrument) {
        try injectFuzzExtern(allocator, &new_decls);
    }
    for (unit.file.decls) |d| {
        const skip_main = switch (d) {
            .fn_decl => |f| std.mem.eql(u8, f.name, "main"),
            .actual_fn => |f| std.mem.eql(u8, f.name, "main"),
            else => false,
        };
        if (skip_main) continue;
        try new_decls.append(allocator, d);
    }
    try new_decls.appendSlice(allocator, harness_file.decls);
    if (unit.merged_decls) |old| allocator.free(old);
    const owned = try new_decls.toOwnedSlice(allocator);
    unit.merged_decls = owned;
    unit.file.decls = owned;

    var result = try check_mod.check(allocator, &unit.file);
    defer result.deinit();
    if (!result.ok) {
        for (result.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }

    var program = ir.lower(allocator, &unit.file, &result) catch |err| {
        try writer.print("lower error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer program.deinit();

    if (hopts.fuzz_instrument) {
        program.fuzz_instrument = true;
        program.needs_libc = true;
    }

    const mod_name, const mod_root = try resolveTestModuleIdentity(allocator, path);
    defer allocator.free(mod_name);
    defer allocator.free(mod_root);

    try mergeLinkMeta(allocator, &program, path, hopts.cli_libdirs, "linux");

    const out_dir = try std.fs.path.join(allocator, &.{ mod_root, "out" });
    defer allocator.free(out_dir);
    std.fs.cwd().makePath(out_dir) catch {};
    const exe_path = try std.fmt.allocPrint(allocator, "{s}/{s}.exe", .{ out_dir, mod_name });
    defer allocator.free(exe_path);

    try link.buildExecutableTargeted(allocator, &program, exe_path, false, false, .native, writer);

    const expects = try collectExpectLines(allocator, unit);
    defer {
        for (expects) |e| allocator.free(e);
        allocator.free(expects);
    }

    const run_result = try runTestExe(allocator, exe_path);
    const captured = run_result.stdout;
    const run_code = run_result.code;
    defer allocator.free(captured);
    if (hopts.json) {
        try emitTestJson(allocator, path, captured, hopts.tests, writer);
    } else {
        try writer.writeAll(captured);
    }

    var status: u8 = run_code;
    if (run_code != 0) {
        if (hopts.json) {
            try std.io.getStdErr().writer().print("error: test exited with status {d}\n", .{run_code});
        } else {
            try writer.print("error: test exited with status {d}\n", .{run_code});
        }
    }
    if (expects.len > 0 and !expectsMatch(allocator, expects, captured, writer)) {
        try writer.writeAll("error: test output did not match // expect: lines\n");
        if (status == 0) status = 1;
    }
    if (status != 0) std.process.exit(status);
}

/// Render the harness's `jog:test: <name> <0|1>` stdout records as JSON objects
/// (JOG-002.21): one object per line, `{name, file, line, status}`, like
/// `jog symbols --json`. A record's `0/1` is whether that test recorded any
/// failures since note() took its snapshot. Unknown names (e.g. fuzz seeds)
/// emit with line 0.
fn emitTestJson(
    allocator: std.mem.Allocator,
    path: []const u8,
    captured: []const u8,
    tests: []const TestFn,
    writer: anytype,
) !void {
    var it = std.mem.splitScalar(u8, captured, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "jog:test: ")) continue;
        const rest = line["jog:test: ".len..];
        // rest = "<name> <0|1>"
        const sp = std.mem.lastIndexOfScalar(u8, rest, ' ') orelse continue;
        const name = rest[0..sp];
        const status: []const u8 = if (sp + 1 < rest.len and rest[sp + 1] == '1') "failed" else "passed";
        var line_no: u32 = 0;
        for (tests) |t| {
            if (std.mem.eql(u8, t.name, name)) {
                line_no = t.line;
                break;
            }
        }
        var buf: std.ArrayListUnmanaged(u8) = .{};
        defer buf.deinit(allocator);
        try std.json.stringify(.{
            .name = name,
            .file = path,
            .line = line_no,
            .status = status,
        }, .{}, buf.writer(allocator));
        try writer.writeAll(buf.items);
        try writer.writeAll("\n");
    }
}

fn runFuzzMode(
    allocator: std.mem.Allocator,
    path: []const u8,
    unit: *Unit,
    target: fuzz.FuzzTarget,
    opts: TestOptions,
    writer: anytype,
) !void {
    var harness_src: std.ArrayListUnmanaged(u8) = .{};
    defer harness_src.deinit(allocator);
    try harness_src.appendSlice(allocator, "fn main() {\n");
    try fuzz.appendFileInputCall(allocator, &harness_src, target);
    try harness_src.appendSlice(allocator, "}\n");

    // Build instrumented exe (do not exit on test failures inside mutation — handle below).
    var harness_file = parse.Parser.parseFile(allocator, harness_src.items) catch |err| {
        try writer.print("fuzz harness parse error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer harness_file.deinit();

    var new_decls: std.ArrayListUnmanaged(ast.Decl) = .{};
    errdefer new_decls.deinit(allocator);
    try injectFuzzExtern(allocator, &new_decls);
    for (unit.file.decls) |d| {
        const skip_main = switch (d) {
            .fn_decl => |f| std.mem.eql(u8, f.name, "main"),
            .actual_fn => |f| std.mem.eql(u8, f.name, "main"),
            else => false,
        };
        if (skip_main) continue;
        try new_decls.append(allocator, d);
    }
    try new_decls.appendSlice(allocator, harness_file.decls);
    if (unit.merged_decls) |old| allocator.free(old);
    const owned = try new_decls.toOwnedSlice(allocator);
    unit.merged_decls = owned;
    unit.file.decls = owned;

    var result = try check_mod.check(allocator, &unit.file);
    defer result.deinit();
    if (!result.ok) {
        for (result.diagnostics) |d| {
            try writer.print("error: {s}\n", .{d.message});
        }
        std.process.exit(1);
    }

    var program = ir.lower(allocator, &unit.file, &result) catch |err| {
        try writer.print("lower error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer program.deinit();
    program.fuzz_instrument = true;
    program.needs_libc = true;

    const mod_name, const mod_root = try resolveTestModuleIdentity(allocator, path);
    defer allocator.free(mod_name);
    defer allocator.free(mod_root);

    try mergeLinkMeta(allocator, &program, path, opts.cli_libdirs, "linux");

    const out_dir = try std.fs.path.join(allocator, &.{ mod_root, "out" });
    defer allocator.free(out_dir);
    std.fs.cwd().makePath(out_dir) catch {};
    const exe_path = try std.fmt.allocPrint(allocator, "{s}/{s}_fuzz.exe", .{ out_dir, mod_name });
    defer allocator.free(exe_path);

    try link.buildExecutableTargeted(allocator, &program, exe_path, false, false, .native, writer);

    const corpus_dir = try fuzz.findCorpusDir(allocator, target.test_dir, target.name);
    defer allocator.free(corpus_dir);
    std.fs.cwd().makePath(corpus_dir) catch {};

    var corpus = try fuzz.loadCorpus(allocator, corpus_dir);
    defer {
        for (corpus) |s| allocator.free(s);
        allocator.free(corpus);
    }
    if (corpus.len == 0) {
        allocator.free(corpus);
        var list: std.ArrayListUnmanaged([]u8) = .{};
        try list.append(allocator, try allocator.dupe(u8, ""));
        try list.append(allocator, try allocator.dupe(u8, &[_]u8{0}));
        try list.append(allocator, try allocator.dupe(u8, "AAAA"));
        corpus = try list.toOwnedSlice(allocator);
    }

    const tmp_input = try std.fs.path.join(allocator, &.{ out_dir, "fuzz_input.bin" });
    defer allocator.free(tmp_input);

    var prng = std.Random.DefaultPrng.init(opts.fuzz_seed);
    var rng = prng.random();
    const iters: u32 = if (opts.fuzz_iters == 0) 200 else opts.fuzz_iters;

    var interesting: std.ArrayListUnmanaged([]u8) = .{};
    defer {
        for (interesting.items) |s| allocator.free(s);
        interesting.deinit(allocator);
    }
    for (corpus) |s| try interesting.append(allocator, try allocator.dupe(u8, s));

    var seen_hashes: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer seen_hashes.deinit(allocator);

    var crashes: u32 = 0;
    var kept: u32 = 0;

    // Replay current corpus once (also catches saved crash seeds on the next `jog test --fuzz`).
    for (interesting.items) |seed| {
        {
            const f = try std.fs.cwd().createFile(tmp_input, .{});
            defer f.close();
            try f.writeAll(seed);
        }
        const run = try runTestExeArgs(allocator, &.{ exe_path, tmp_input });
        defer allocator.free(run.stdout);
        if (run.code != 0) {
            crashes += 1;
            try writer.print("fuzz: corpus seed failed for {s}\n", .{target.name});
        } else if (parseCovHash(run.stdout)) |h| {
            _ = try seen_hashes.getOrPut(allocator, h);
        }
    }

    var i: u32 = 0;
    while (i < iters) : (i += 1) {
        const base = interesting.items[rng.intRangeLessThan(usize, 0, interesting.items.len)];
        var buf: std.ArrayListUnmanaged(u8) = .{};
        defer buf.deinit(allocator);
        try buf.appendSlice(allocator, base);
        try fuzz.mutate(&buf, allocator, &rng);

        {
            const f = try std.fs.cwd().createFile(tmp_input, .{});
            defer f.close();
            try f.writeAll(buf.items);
        }

        const run = try runTestExeArgs(allocator, &.{ exe_path, tmp_input });
        defer allocator.free(run.stdout);

        if (run.code != 0) {
            crashes += 1;
            // Save failing input into the corpus dir.
            const name = try std.fmt.allocPrint(allocator, "crash-{d}-{d}", .{ opts.fuzz_seed, i });
            defer allocator.free(name);
            const dest = try std.fs.path.join(allocator, &.{ corpus_dir, name });
            defer allocator.free(dest);
            const outf = try std.fs.cwd().createFile(dest, .{});
            defer outf.close();
            try outf.writeAll(buf.items);
            try writer.print("fuzz: saved failing input {s}\n", .{dest});
            // Keep going; Spec saves and continues until stopped.
            continue;
        }

        // Parse __JOG_COV__ <popcount> <hash64>; keep inputs that show a new edge-set hash.
        if (parseCovHash(run.stdout)) |h| {
            const gop = try seen_hashes.getOrPut(allocator, h);
            if (!gop.found_existing) {
                try interesting.append(allocator, try allocator.dupe(u8, buf.items));
                kept += 1;
            }
        }
    }

    try writer.print("fuzz: {s}: {d} iters, {d} new-coverage keeps, {d} crashes, corpus={d}\n", .{
        target.name,
        iters,
        kept,
        crashes,
        interesting.items.len,
    });
    if (crashes > 0) std.process.exit(1);
}

fn parseCovHash(stdout_text: []const u8) ?u64 {
    var at: usize = 0;
    while (at < stdout_text.len) {
        const start = at;
        while (at < stdout_text.len and stdout_text[at] != '\n' and stdout_text[at] != '\r') : (at += 1) {}
        const line = stdout_text[start..at];
        if (std.mem.startsWith(u8, line, "__JOG_COV__ ")) {
            var it = std.mem.tokenizeScalar(u8, line["__JOG_COV__ ".len..], ' ');
            _ = it.next(); // popcount
            const h = it.next() orelse return null;
            return std.fmt.parseInt(u64, h, 10) catch null;
        }
        if (at < stdout_text.len and stdout_text[at] == '\r') at += 1;
        if (at < stdout_text.len and stdout_text[at] == '\n') at += 1;
    }
    return null;
}

fn runTestExeArgs(allocator: std.mem.Allocator, argv: []const []const u8) !RunTestResult {
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    try child.spawn();
    const stdout = child.stdout orelse return error.MissingStdout;
    const body = try stdout.readToEndAlloc(allocator, 16 * 1024 * 1024);
    errdefer allocator.free(body);
    const term = try child.wait();
    const code: u8 = switch (term) {
        .Exited => |c| @intCast(@min(c, 255)),
        else => 1,
    };
    return .{ .stdout = body, .code = code };
}

fn expectsMatch(allocator: std.mem.Allocator, expects: []const []const u8, stdout_text: []const u8, writer: anytype) bool {
    var lines: std.ArrayListUnmanaged([]const u8) = .{};
    defer lines.deinit(allocator);
    var at: usize = 0;
    while (at < stdout_text.len) {
        const start = at;
        while (at < stdout_text.len and stdout_text[at] != '\n' and stdout_text[at] != '\r') : (at += 1) {}
        lines.append(allocator, stdout_text[start..at]) catch return false;
        if (at < stdout_text.len and stdout_text[at] == '\r') at += 1;
        if (at < stdout_text.len and stdout_text[at] == '\n') at += 1;
    }
    const same = lines.items.len == expects.len and blk: {
        for (expects, lines.items) |want, have| {
            if (!std.mem.eql(u8, want, have)) break :blk false;
        }
        break :blk true;
    };
    if (!same) {
        writer.print("expected ({d})\n", .{expects.len}) catch {};
        for (expects) |e| writer.print("  |{s}|\n", .{e}) catch {};
        writer.print("actual ({d})\n", .{lines.items.len}) catch {};
        for (lines.items) |e| writer.print("  |{s}|\n", .{e}) catch {};
    }
    return same;
}

fn resolveTestModuleIdentity(allocator: std.mem.Allocator, path: []const u8) !struct { []u8, []u8 } {
    if (mod.isModulePath(path)) {
        if (mod.loadFromPath(allocator, path)) |manifest_val| {
            var m = manifest_val;
            defer m.deinit();
            return .{
                try allocator.dupe(u8, m.name),
                try allocator.dupe(u8, m.dir),
            };
        } else |_| {}
        const dir = if (std.mem.eql(u8, path, ".") or path.len == 0) try allocator.dupe(u8, ".") else try allocator.dupe(u8, path);
        const base = std.fs.path.basename(dir);
        const name = if (base.len == 0 or std.mem.eql(u8, base, ".")) "jog" else base;
        return .{ try allocator.dupe(u8, name), dir };
    }
    if (try findModuleDirUp(allocator, stripLspTmpSuffix(path))) |mod_dir| {
        if (mod.loadFromPath(allocator, mod_dir)) |manifest_val| {
            var m = manifest_val;
            defer m.deinit();
            const name = try allocator.dupe(u8, m.name);
            const dir = try allocator.dupe(u8, m.dir);
            allocator.free(mod_dir);
            return .{ name, dir };
        } else |_| {
            const base = std.fs.path.basename(mod_dir);
            const name = try allocator.dupe(u8, if (base.len == 0) "jog" else base);
            return .{ name, mod_dir };
        }
    }
    const dir = std.fs.path.dirname(path) orelse ".";
    return .{ try allocator.dupe(u8, "jog"), try allocator.dupe(u8, dir) };
}

fn collectExpectLines(allocator: std.mem.Allocator, unit: *const Unit) ![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .{};
    errdefer {
        for (out.items) |e| allocator.free(e);
        out.deinit(allocator);
    }
    const n = @min(unit.srcs.len, unit.paths.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (!std.mem.endsWith(u8, unit.paths[i], ".test.jog")) continue;
        const src = unit.srcs[i];
        var at: usize = 0;
        while (at < src.len) {
            const start = at;
            while (at < src.len and src[at] != '\n' and src[at] != '\r') : (at += 1) {}
            const line = src[start..at];
            if (expectLineText(line)) |text| {
                try out.append(allocator, try allocator.dupe(u8, text));
            }
            if (at < src.len and src[at] == '\r') at += 1;
            if (at < src.len and src[at] == '\n') at += 1;
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn expectLineText(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    const prefix = "// expect:";
    if (line.len - i < prefix.len) return null;
    if (!std.mem.eql(u8, line[i .. i + prefix.len], prefix)) return null;
    i += prefix.len;
    if (i < line.len and line[i] == ' ') i += 1;
    return line[i..];
}

const RunTestResult = struct {
    stdout: []u8,
    code: u8,
};

fn runTestExe(allocator: std.mem.Allocator, exe_path: []const u8) !RunTestResult {
    var child = std.process.Child.init(&.{exe_path}, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    try child.spawn();
    const stdout = child.stdout orelse return error.MissingStdout;
    const body = try stdout.readToEndAlloc(allocator, 16 * 1024 * 1024);
    errdefer allocator.free(body);
    const term = try child.wait();
    const code: u8 = switch (term) {
        .Exited => |c| @intCast(@min(c, 255)),
        else => 1,
    };
    return .{ .stdout = body, .code = code };
}

/// JOG-230: locate and exec `jog-bindgen` with the remaining argv.
pub fn cmdBindgen(allocator: std.mem.Allocator, args: *std.process.ArgIterator, stderr: anytype) !void {
    const bindgen_path = try findJogBindgen(allocator);
    defer allocator.free(bindgen_path);

    var child_args: std.ArrayListUnmanaged([]const u8) = .{};
    defer child_args.deinit(allocator);
    try child_args.append(allocator, bindgen_path);
    while (args.next()) |a| {
        try child_args.append(allocator, a);
    }

    var child = std.process.Child.init(child_args.items, allocator);
    child.stdin_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    const term = child.spawnAndWait() catch |err| {
        try stderr.print("bindgen: failed to run {s}: {s}\n", .{ bindgen_path, @errorName(err) });
        std.process.exit(1);
    };
    switch (term) {
        .Exited => |code| std.process.exit(code),
        else => {
            try stderr.writeAll("bindgen: jog-bindgen terminated abnormally\n");
            std.process.exit(1);
        },
    }
}

fn findJogBindgen(allocator: std.mem.Allocator) ![]u8 {
    if (std.posix.getenv("JOG_BINDGEN")) |env| {
        return try allocator.dupe(u8, env);
    }
    // Sibling of this executable: <dir>/jog-bindgen
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExePath(&buf) catch {
        return try allocator.dupe(u8, "jog-bindgen");
    };
    const dir = std.fs.path.dirname(exe) orelse ".";
    const sibling = try std.fs.path.join(allocator, &.{ dir, "jog-bindgen" });
    if (std.fs.cwd().access(sibling, .{})) |_| {
        return sibling;
    } else |_| {
        allocator.free(sibling);
    }
    // Fall back to PATH lookup name.
    return try allocator.dupe(u8, "jog-bindgen");
}

pub fn usage(writer: anytype) !void {
    try writer.writeAll(
        \\usage: jog <command> [args]
        \\
        \\commands:
        \\  version                 print version
        \\  parse <path>            parse and list declarations
        \\  symbols [--json] <path> document symbols (LSP)
        \\  ide <hover|definition|complete|references|symbols>
        \\      [--line N] [--column N] [--test] [--module name=dir]... <path>
        \\                          JSON IDE queries (JogLSP); line/column 1-based
        \\  check [--diag=json] [--test] [--module name=dir]... <path>
        \\                          typecheck subset (JSON diags for LSP)
        \\  test [package | --all] [--module name=dir ...]
        \\                          [--libdir DIR | -L DIR]...
        \\                          [--fuzz NAME] [--fuzz-iters N] [--fuzz-seed N]
        \\                          build+run @test / @fuzz corpus in *.test.jog
        \\                          --fuzz: coverage-guided mutation of one @fuzz target
        \\  build <path> -o OUT [--keep-asm] [--keep-c] [--race]
        \\                          [--target wasm32-emscripten]
        \\                          [--libdir DIR | -L DIR]...
        \\                          [--object PATH]...
        \\                          [--module name=dir]...
        \\                          native: IR → asm → zig cc
        \\                          wasm32-emscripten: IR → C → emcc (.html/.js)
        \\                          @link / jog.mod link.* → -l; libdir → -L (+ rpath native)
        \\                          --object: link a .o/.a from .jogz obj/<target>/ (JOG-237)
        \\                          sibling <object>.symbols elides covered bodies (JOG-246)
        \\                          jog.mod require path| --module for deps
        \\  emit-object <path> -o OUT.a|.o [--keep-asm] [--module name=dir]...
        \\                          library @export fns → native object / archive (JOG-246)
        \\                          writes OUT.symbols for consumer body elision
        \\  bindgen <header> [-o OUT] [--prefix P] [--link LIB] [-I DIR]... [-D MACRO]...
        \\                          generate Jog extern bindings via libclang
        \\                          (runs sibling jog-bindgen; compiler stays free of libclang)
        \\  deps [--flags] [--test] [path]
        \\                          source paths, or path-folder --module flags
        \\                          (.jogz → jog-build deps --flags)
        \\  roots                   print std/core discovery ($JOG_ROOT or next to jog)
        \\  help                    this message
        \\
        \\path may be a .jog file, a directory with jog.mod, or a jog.mod file.
        \\std/core: $JOG_ROOT/{std,core} or <jog>/../{std,core} (see `jog roots`).
        \\Unsaved buffers: pass `<realpath>.jog-lsp-tmp` (same override as check).
        \\
    );
}
