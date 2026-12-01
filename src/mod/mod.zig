const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    MissingJogMod,
    MissingModule,
    MissingRoot,
    DuplicateModule,
    DuplicateVersion,
    DuplicateRoot,
    EmptyDirective,
    UnknownDirective,
    OutOfMemory,
};

/// Link/libdir qualifier from `link.<target>` / `libdir.<target>`.
pub const LinkTarget = enum { any, linux, macos, windows, emscripten };

pub const LinkEntry = struct {
    lib: []const u8,
    target: LinkTarget,
};

pub const LibdirEntry = struct {
    path: []const u8,
    target: LinkTarget,
};

/// `require name path` / `require.test name path` (version requires need `--module`).
pub const RequireSpec = struct {
    name: []const u8,
    /// Path or version token as written; path specs start with `.` `/` or drive.
    spec: []const u8,
    test_only: bool,
};

pub const Kind = enum { executable, library };

/// Minimal jog.mod: module, version, root, optional source / link / libdir / require lines.
pub const Manifest = struct {
    name: []const u8,
    version: []const u8,
    kind: Kind,
    /// Paths relative to the module directory; root first (when present), then source lines.
    /// Entries may be `.jog` files (legacy flat list) or directories (package trees).
    sources: []const []const u8,
    /// `export <package path>` lines (library). Empty means export every package.
    exports: []const []const u8,
    /// True when at least one `source` line names a directory (package mode).
    has_dir_sources: bool,
    /// From `link` / `link.<os|emscripten>` — filter with `linksFor`.
    links: []const LinkEntry,
    /// From `libdir` / `libdir.<os|emscripten>` — filter with `libdirsFor`.
    libdir_entries: []const LibdirEntry,
    /// Production + test requires (filter with `test_only`).
    requires: []const RequireSpec,
    /// Convenience: libs after filtering for the last `parse`/`load` target hint.
    /// Prefer `linksFor` / `libdirsFor` when the build target is known.
    link_libs: []const []const u8,
    libdirs: []const []const u8,
    /// Directory that contains jog.mod (as given / relative to cwd).
    dir: []const u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
    }

    /// Keep untargeted + matching `link.<target>` for `build_target`
    /// (`"linux"` / `"emscripten"` / …). Freestanding wasm is not modeled here.
    pub fn linksFor(self: *const Manifest, a: std.mem.Allocator, build_target: []const u8) Error![]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .{};
        errdefer out.deinit(a);
        for (self.links) |e| {
            if (!linkApplies(e.target, build_target)) continue;
            try appendUnique(&out, a, e.lib);
        }
        return try out.toOwnedSlice(a);
    }

    pub fn libdirsFor(self: *const Manifest, a: std.mem.Allocator, build_target: []const u8) Error![]const []const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .{};
        errdefer {
            for (out.items) |p| a.free(p);
            out.deinit(a);
        }
        for (self.libdir_entries) |e| {
            if (!linkApplies(e.target, build_target)) continue;
            if (std.fs.path.isAbsolute(e.path)) {
                try appendUniqueOwned(&out, a, e.path);
            } else {
                const joined = try std.fs.path.join(a, &.{ self.dir, e.path });
                defer a.free(joined);
                try appendUniqueOwned(&out, a, joined);
            }
        }
        return try out.toOwnedSlice(a);
    }
};

fn linkApplies(t: LinkTarget, build_target: []const u8) bool {
    return switch (t) {
        .any => true,
        .linux => std.mem.eql(u8, build_target, "linux"),
        .macos => std.mem.eql(u8, build_target, "macos"),
        .windows => std.mem.eql(u8, build_target, "windows"),
        .emscripten => std.mem.eql(u8, build_target, "emscripten"),
    };
}

fn parseLinkTarget(name: []const u8) ?LinkTarget {
    if (std.mem.eql(u8, name, "linux")) return .linux;
    if (std.mem.eql(u8, name, "macos")) return .macos;
    if (std.mem.eql(u8, name, "windows")) return .windows;
    if (std.mem.eql(u8, name, "emscripten")) return .emscripten;
    return null;
}

/// True when `path` is a directory or a `jog.mod` file.
pub fn isModulePath(path: []const u8) bool {
    if (std.mem.eql(u8, std.fs.path.basename(path), "jog.mod")) return true;
    const st = std.fs.cwd().statFile(path) catch return false;
    return st.kind == .directory;
}

/// Load and parse `dir/jog.mod` (or `path` when it is a jog.mod file).
pub fn loadFromPath(parent: std.mem.Allocator, path: []const u8) Error!Manifest {
    const st = std.fs.cwd().statFile(path) catch return error.MissingJogMod;

    const dir: []const u8 = if (st.kind == .directory)
        path
    else if (std.mem.eql(u8, std.fs.path.basename(path), "jog.mod"))
        (std.fs.path.dirname(path) orelse ".")
    else
        return error.MissingJogMod;

    const mod_path = if (st.kind == .directory)
        try std.fs.path.join(parent, &.{ path, "jog.mod" })
    else
        try parent.dupe(u8, path);
    defer parent.free(mod_path);

    const text = std.fs.cwd().readFileAlloc(parent, mod_path, 1024 * 1024) catch return error.MissingJogMod;
    defer parent.free(text);

    return parse(parent, text, dir);
}

pub fn parse(parent: std.mem.Allocator, text: []const u8, dir: []const u8) Error!Manifest {
    var arena = std.heap.ArenaAllocator.init(parent);
    errdefer arena.deinit();
    const a = arena.allocator();

    var name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var root: ?[]const u8 = null;
    var kind: Kind = .executable;
    var extras: std.ArrayListUnmanaged([]const u8) = .{};
    var exports_list: std.ArrayListUnmanaged([]const u8) = .{};
    var links: std.ArrayListUnmanaged(LinkEntry) = .{};
    var libdir_entries: std.ArrayListUnmanaged(LibdirEntry) = .{};
    var requires: std.ArrayListUnmanaged(RequireSpec) = .{};

    var line_it = std.mem.splitScalar(u8, text, '\n');
    while (line_it.next()) |raw_line| {
        const line = trimComment(std.mem.trim(u8, raw_line, " \t\r"));
        if (line.len == 0) continue;

        var tok_it = std.mem.tokenizeAny(u8, line, " \t");
        const key = tok_it.next() orelse continue;
        const value = std.mem.trim(u8, line[key.len..], " \t");
        if (value.len == 0) return error.EmptyDirective;

        if (std.mem.eql(u8, key, "module")) {
            if (name != null) return error.DuplicateModule;
            name = try a.dupe(u8, firstWord(value));
        } else if (std.mem.eql(u8, key, "version")) {
            if (version != null) return error.DuplicateVersion;
            version = try a.dupe(u8, firstWord(value));
        } else if (std.mem.eql(u8, key, "root")) {
            if (root != null) return error.DuplicateRoot;
            root = try a.dupe(u8, firstWord(value));
        } else if (std.mem.eql(u8, key, "kind")) {
            const k = firstWord(value);
            if (std.mem.eql(u8, k, "library")) {
                kind = .library;
            } else if (std.mem.eql(u8, k, "executable")) {
                kind = .executable;
            } else {
                return error.UnknownDirective;
            }
        } else if (std.mem.eql(u8, key, "source")) {
            try extras.append(a, try a.dupe(u8, firstWord(value)));
        } else if (std.mem.eql(u8, key, "export")) {
            try exports_list.append(a, try a.dupe(u8, firstWord(value)));
        } else if (std.mem.eql(u8, key, "link")) {
            try links.append(a, .{ .lib = try a.dupe(u8, firstWord(value)), .target = .any });
        } else if (std.mem.startsWith(u8, key, "link.")) {
            const tname = key["link.".len..];
            const t = parseLinkTarget(tname) orelse return error.UnknownDirective;
            try links.append(a, .{ .lib = try a.dupe(u8, firstWord(value)), .target = t });
        } else if (std.mem.eql(u8, key, "libdir")) {
            try libdir_entries.append(a, .{ .path = try a.dupe(u8, firstWord(value)), .target = .any });
        } else if (std.mem.startsWith(u8, key, "libdir.")) {
            const tname = key["libdir.".len..];
            const t = parseLinkTarget(tname) orelse return error.UnknownDirective;
            try libdir_entries.append(a, .{ .path = try a.dupe(u8, firstWord(value)), .target = t });
        } else if (std.mem.eql(u8, key, "require") or std.mem.eql(u8, key, "require.test")) {
            const test_only = std.mem.eql(u8, key, "require.test");
            var vit = std.mem.tokenizeAny(u8, value, " \t");
            const rname = vit.next() orelse return error.EmptyDirective;
            const rspec = vit.next() orelse return error.EmptyDirective;
            try requires.append(a, .{
                .name = try a.dupe(u8, rname),
                .spec = try a.dupe(u8, rspec),
                .test_only = test_only,
            });
        } else if (std.mem.eql(u8, key, "jog") or std.mem.eql(u8, key, "targets")) {
            // Accepted; platform selection / compiler version checked elsewhere.
            continue;
        } else {
            return error.UnknownDirective;
        }
    }

    const mod_name = name orelse return error.MissingModule;
    const mod_version = version orelse try a.dupe(u8, "0.0.0");

    // Directory `source` lines: path does not end in `.jog` (or exists as a directory).
    // Per-file lists keep the legacy `.jog` suffix.
    var has_dir_sources = false;
    for (extras.items) |s| {
        if (!std.mem.endsWith(u8, s, ".jog")) {
            has_dir_sources = true;
            break;
        }
        const joined = try std.fs.path.join(a, &.{ dir, s });
        const st = std.fs.cwd().statFile(joined) catch continue;
        if (st.kind == .directory) {
            has_dir_sources = true;
            break;
        }
    }

    var sources: std.ArrayListUnmanaged([]const u8) = .{};
    if (root) |r| {
        try sources.append(a, r);
    } else if (!has_dir_sources) {
        // Std packages / legacy modules often ship only `module name` — default `{name}.jog`.
        try sources.append(a, try std.fmt.allocPrint(a, "{s}.jog", .{mod_name}));
    }
    for (extras.items) |s| {
        if (containsPath(sources.items, s)) continue;
        try sources.append(a, s);
    }

    const links_slice = try links.toOwnedSlice(a);
    const libdirs_slice = try libdir_entries.toOwnedSlice(a);

    // Default convenience slices: native linux (matches prior v2 behavior).
    var default_libs: std.ArrayListUnmanaged([]const u8) = .{};
    for (links_slice) |e| {
        if (linkApplies(e.target, "linux")) try appendUnique(&default_libs, a, e.lib);
    }
    var default_dirs: std.ArrayListUnmanaged([]const u8) = .{};
    for (libdirs_slice) |e| {
        if (linkApplies(e.target, "linux")) try appendUnique(&default_dirs, a, e.path);
    }

    return .{
        .name = mod_name,
        .version = mod_version,
        .kind = kind,
        .sources = try sources.toOwnedSlice(a),
        .exports = try exports_list.toOwnedSlice(a),
        .has_dir_sources = has_dir_sources,
        .links = links_slice,
        .libdir_entries = libdirs_slice,
        .requires = try requires.toOwnedSlice(a),
        .link_libs = try default_libs.toOwnedSlice(a),
        .libdirs = try default_dirs.toOwnedSlice(a),
        .dir = try a.dupe(u8, dir),
        .arena = arena,
    };
}

/// True when `spec` looks like a filesystem path (not a semver).
pub fn isPathSpec(spec: []const u8) bool {
    if (spec.len == 0) return false;
    if (spec[0] == '.' or spec[0] == '/' or spec[0] == '\\') return true;
    // Windows drive: C:\ or C:/
    if (spec.len >= 2 and spec[1] == ':') return true;
    return false;
}

/// True when a path/`require` spec names a `.jogz` archive (compiler never opens these).
pub fn isJogzSpec(spec: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(spec, ".jogz");
}

/// Resolve a path require relative to the requiring module dir. Caller frees.
pub fn resolveRequireDir(allocator: std.mem.Allocator, m: *const Manifest, spec: []const u8) Error![]u8 {
    if (std.fs.path.isAbsolute(spec)) return try allocator.dupe(u8, spec);
    return try std.fs.path.join(allocator, &.{ m.dir, spec });
}

/// True when `basename` is a platform file for an OS other than this host.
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
        // `foo.windows.jog` and companion `foo.windows.test.jog`.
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

/// Join module dir + relative sources, expanding directory `source` trees into `.jog` files.
/// Skips `*.test.jog`, hidden names, `out/`, and nested modules (subfolders with their own `jog.mod`).
/// Caller frees each path and the slice.
pub fn resolveSourcePaths(allocator: std.mem.Allocator, m: *const Manifest) Error![][]const u8 {
    return resolveSourcePathsOpts(allocator, m, false);
}

/// Like `resolveSourcePaths`, but when `include_tests` also keeps root-module `*.test.jog` files.
pub fn resolveSourcePathsOpts(allocator: std.mem.Allocator, m: *const Manifest, include_tests: bool) Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .{};
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    for (m.sources) |rel| {
        const joined = try std.fs.path.join(allocator, &.{ m.dir, rel });
        const st = std.fs.cwd().statFile(joined) catch {
            // Keep missing file paths (legacy root defaults); loader reports read errors.
            try out.append(allocator, joined);
            continue;
        };
        if (st.kind == .directory) {
            defer allocator.free(joined);
            try walkJogSources(allocator, &out, joined, include_tests);
        } else {
            try out.append(allocator, joined);
        }
    }
    if (include_tests) {
        try appendCompanionTestFiles(allocator, &out);
    }
    return try out.toOwnedSlice(allocator);
}

/// For each non-test `.jog` already listed, add same-folder `*.test.jog` companions (OS-filtered).
fn appendCompanionTestFiles(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged([]const u8)) Error!void {
    const n = out.items.len;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const p = out.items[i];
        if (!std.mem.endsWith(u8, p, ".jog") or std.mem.endsWith(u8, p, ".test.jog")) continue;
        const dir = std.fs.path.dirname(p) orelse continue;
        var d = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch continue;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".test.jog")) continue;
            if (isForeignPlatformSource(entry.name)) continue;
            const child = try std.fs.path.join(allocator, &.{ dir, entry.name });
            if (containsPath(out.items, child)) {
                allocator.free(child);
                continue;
            }
            try out.append(allocator, child);
        }
    }
}

/// True when this dependency should not be flat-merged into the consumer.
/// Directory `source` trees use real imports + `--module`; legacy per-file lists still flat-merge.
pub fn usesPackageLayout(m: *const Manifest) bool {
    return m.has_dir_sources;
}

/// Whether outsiders may import `package_path` (dot path relative to the module root).
pub fn isExported(m: *const Manifest, package_path: []const u8) bool {
    if (m.kind != .library) return true;
    if (m.exports.len == 0) return true;
    // Root package (empty / module name) is always exported when any export lines exist.
    if (package_path.len == 0 or std.mem.eql(u8, package_path, m.name)) return true;
    for (m.exports) |e| {
        if (std.mem.eql(u8, e, package_path)) return true;
        // `export sdl` covers `sdl.window`.
        if (std.mem.startsWith(u8, package_path, e) and package_path.len > e.len and package_path[e.len] == '.') {
            return true;
        }
    }
    return false;
}

/// Resolve libdir entries relative to the module directory. Caller frees.
pub fn resolveLibdirs(allocator: std.mem.Allocator, m: *const Manifest) Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .{};
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    for (m.libdirs) |rel| {
        if (std.fs.path.isAbsolute(rel)) {
            try out.append(allocator, try allocator.dupe(u8, rel));
        } else {
            try out.append(allocator, try std.fs.path.join(allocator, &.{ m.dir, rel }));
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn walkJogSources(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged([]const u8), abs_dir: []const u8, include_tests: bool) Error!void {
    var dir = std.fs.cwd().openDir(abs_dir, .{ .iterate = true }) catch return error.MissingJogMod;
    defer dir.close();

    // Nested module: skip this tree (parent pack/loader should require it separately).
    if (dir.access("jog.mod", .{})) |_| {
        // Only skip when this is NOT the module root being expanded as a source dir.
        // Source dirs themselves are never the module root (jog.mod lives above them).
        // If a *subdir* has jog.mod we skip when recursing — handled below per entry.
    } else |_| {}

    var it = dir.iterate();
    while (it.next() catch return error.MissingJogMod) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "out")) continue;
        const child = try std.fs.path.join(allocator, &.{ abs_dir, entry.name });
        errdefer allocator.free(child);
        switch (entry.kind) {
            .directory => {
                // Nested module → skip entire subtree.
                const nested_mod = try std.fs.path.join(allocator, &.{ child, "jog.mod" });
                defer allocator.free(nested_mod);
                if (std.fs.cwd().access(nested_mod, .{})) |_| {
                    allocator.free(child);
                    continue;
                } else |_| {}
                try walkJogSources(allocator, out, child, include_tests);
                allocator.free(child);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".jog")) {
                    allocator.free(child);
                    continue;
                }
                if (std.mem.endsWith(u8, entry.name, ".test.jog") and !include_tests) {
                    allocator.free(child);
                    continue;
                }
                // Drop platform files for other OSes (e.g. *.windows.jog on linux).
                if (isForeignPlatformSource(entry.name)) {
                    allocator.free(child);
                    continue;
                }
                if (containsPath(out.items, child)) {
                    allocator.free(child);
                    continue;
                }
                try out.append(allocator, child);
            },
            else => allocator.free(child),
        }
    }
}

fn appendUnique(list: *std.ArrayListUnmanaged([]const u8), a: std.mem.Allocator, word: []const u8) !void {
    for (list.items) |e| {
        if (std.mem.eql(u8, e, word)) return;
    }
    try list.append(a, try a.dupe(u8, word));
}

fn appendUniqueOwned(list: *std.ArrayListUnmanaged([]const u8), a: std.mem.Allocator, word: []const u8) !void {
    for (list.items) |e| {
        if (std.mem.eql(u8, e, word)) return;
    }
    try list.append(a, try a.dupe(u8, word));
}

fn containsPath(hay: []const []const u8, needle: []const u8) bool {
    for (hay) |p| {
        if (std.mem.eql(u8, p, needle)) return true;
    }
    return false;
}

fn firstWord(s: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, s, " \t");
    return it.next() orelse s;
}

fn trimComment(line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, '#')) |i| {
        return std.mem.trim(u8, line[0..i], " \t");
    }
    return line;
}

test "parse minimal jog.mod" {
    const text =
        \\module demo
        \\version 0.1.0
        \\root main.jog
        \\source util.jog
        \\
    ;
    var m = try parse(std.testing.allocator, text, ".");
    defer m.deinit();
    try std.testing.expectEqualStrings("demo", m.name);
    try std.testing.expectEqualStrings("0.1.0", m.version);
    try std.testing.expectEqual(@as(usize, 2), m.sources.len);
    try std.testing.expectEqualStrings("main.jog", m.sources[0]);
    try std.testing.expectEqualStrings("util.jog", m.sources[1]);
}

test "root listed again in source is deduped" {
    const text =
        \\module demo
        \\root main.jog
        \\source main.jog
        \\
    ;
    var m = try parse(std.testing.allocator, text, ".");
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 1), m.sources.len);
}

test "require path lines" {
    const text =
        \\module app
        \\root main.jog
        \\require util ../util
        \\require.test mock ./mocks/mock
        \\
    ;
    var m = try parse(std.testing.allocator, text, "/tmp/app");
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 2), m.requires.len);
    try std.testing.expectEqualStrings("util", m.requires[0].name);
    try std.testing.expectEqualStrings("../util", m.requires[0].spec);
    try std.testing.expect(!m.requires[0].test_only);
    try std.testing.expect(m.requires[1].test_only);
    try std.testing.expect(isPathSpec("../util"));
    try std.testing.expect(!isPathSpec("1.2.3"));
    try std.testing.expect(isJogzSpec("../deps/jog_sdl-0.1.0.jogz"));
    try std.testing.expect(isJogzSpec("C:\\cache\\lib.JOGZ"));
    try std.testing.expect(!isJogzSpec("../util"));
}

test "link and libdir lines" {
    const text =
        \\module jog_sdl
        \\root sdl.jog
        \\link.linux SDL3
        \\link.emscripten SDL3
        \\libdir.linux ./prefix/lib64
        \\libdir.emscripten ./prefix-emscripten/lib
        \\export sdl
        \\
    ;
    var m = try parse(std.testing.allocator, text, "/tmp/jog_sdl");
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 1), m.link_libs.len);
    try std.testing.expectEqualStrings("SDL3", m.link_libs[0]);
    try std.testing.expectEqual(@as(usize, 1), m.libdirs.len);
    try std.testing.expectEqualStrings("./prefix/lib64", m.libdirs[0]);
    try std.testing.expectEqual(@as(usize, 1), m.exports.len);
    try std.testing.expectEqualStrings("sdl", m.exports[0]);

    const em_libs = try m.linksFor(std.testing.allocator, "emscripten");
    defer {
        for (em_libs) |p| std.testing.allocator.free(p);
        std.testing.allocator.free(em_libs);
    }
    try std.testing.expectEqual(@as(usize, 1), em_libs.len);
    try std.testing.expectEqualStrings("SDL3", em_libs[0]);

    const em_dirs = try m.libdirsFor(std.testing.allocator, "emscripten");
    defer {
        for (em_dirs) |p| std.testing.allocator.free(p);
        std.testing.allocator.free(em_dirs);
    }
    try std.testing.expectEqual(@as(usize, 1), em_dirs.len);
    // path.join may keep a `./` segment from the relative libdir entry.
    try std.testing.expect(std.mem.endsWith(u8, em_dirs[0], "prefix-emscripten/lib"));
}

test "kind library and source dirs without default root" {
    const text =
        \\module greeter
        \\version 0.1.0
        \\kind library
        \\source greeter
        \\export greeter
        \\
    ;
    // Use a path that won't accidentally be a real directory named greeter under cwd.
    var m = try parse(std.testing.allocator, text, "/tmp/no_such_greeter_mod");
    defer m.deinit();
    try std.testing.expect(m.kind == .library);
    try std.testing.expectEqual(@as(usize, 1), m.sources.len);
    try std.testing.expectEqualStrings("greeter", m.sources[0]);
    try std.testing.expect(isExported(&m, "greeter"));
    try std.testing.expect(!isExported(&m, "internal"));
}

test "resolveSourcePaths expands package directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("pkgs/hello");
    try tmp.dir.makePath("pkgs/util");
    try tmp.dir.writeFile(.{ .sub_path = "jog.mod", .data = "module pkg_dirs\nsource pkgs\n" });
    try tmp.dir.writeFile(.{ .sub_path = "pkgs/hello/hello.jog", .data = "fn hello_n(): i64 { return 1 }\n" });
    try tmp.dir.writeFile(.{ .sub_path = "pkgs/util/util.jog", .data = "fn util_n(): i64 { return 2 }\n" });
    try tmp.dir.writeFile(.{ .sub_path = "pkgs/util/util.test.jog", .data = "fn t() {}\n" });
    try tmp.dir.makePath("pkgs/nested");
    try tmp.dir.writeFile(.{ .sub_path = "pkgs/nested/jog.mod", .data = "module nested\n" });
    try tmp.dir.writeFile(.{ .sub_path = "pkgs/nested/skip.jog", .data = "fn skip() {}\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = try tmp.dir.realpath(".", &path_buf);
    const text = try tmp.dir.readFileAlloc(std.testing.allocator, "jog.mod", 1024);
    defer std.testing.allocator.free(text);
    var m = try parse(std.testing.allocator, text, abs);
    defer m.deinit();
    try std.testing.expect(m.has_dir_sources);
    const paths = try resolveSourcePaths(std.testing.allocator, &m);
    defer {
        for (paths) |p| std.testing.allocator.free(p);
        std.testing.allocator.free(paths);
    }
    try std.testing.expectEqual(@as(usize, 2), paths.len);
}
