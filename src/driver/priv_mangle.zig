const std = @import("std");
const ast = @import("../ast/ast.zig");

/// Flattened multi-file merge keeps bare top-level names. Bare `private` is
/// file-local (JogDocs Syntax / Modules), so rewrite private fn decls and
/// same-file call sites to a path-stable asm-safe symbol before merge.
pub fn mangleFilePrivateFns(file: *ast.File, path: []const u8) !void {
    const arena = file.arena.allocator();
    var renames: std.StringHashMapUnmanaged([]const u8) = .{};
    defer renames.deinit(arena);

    for (file.decls) |*d| {
        switch (d.*) {
            .fn_decl, .actual_fn => |*fd| {
                if (!fd.is_private) continue;
                if (fd.body == null) continue;
                const mangled = try mangleName(arena, path, fd.name);
                try renames.put(arena, fd.name, mangled);
                fd.name = mangled;
            },
            else => {},
        }
    }
    if (renames.count() == 0) return;

    const empty_fields: std.StringHashMapUnmanaged([]const u8) = .{};
    for (file.decls) |*d| {
        switch (d.*) {
            .fn_decl, .actual_fn => |*fd| {
                if (fd.body) |body| rewriteBlock(body, &renames, &empty_fields);
            },
            .method => |*md| {
                if (md.body) |body| rewriteBlock(body, &renames, &empty_fields);
            },
            else => {},
        }
    }
}

/// After every file in a flatten merge is parsed (and private-mangled), public
/// top-level fns that share a bare name across packages — or with an `extern`
/// C symbol (`rename`, `open`, …) — would emit duplicate asm symbols / shadow
/// libc. Path-qualify those colliding Jog decls and rewrite same-file /
/// same-package bare calls plus `import_bind.fn` sites.
pub fn mangleCollidingPublicFns(files: []ast.File, paths: []const []const u8) !void {
    if (files.len != paths.len) return error.InvalidPathList;
    if (files.len < 2) return;

    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var def_counts: std.StringHashMapUnmanaged(usize) = .{};
    defer def_counts.deinit(gpa);

    for (files) |file| {
        for (file.decls) |d| {
            switch (d) {
                .fn_decl, .actual_fn => |fd| {
                    if (fd.is_private) continue;
                    if (fd.body == null) continue;
                    if (fd.is_annotation) continue;
                    const gop = try def_counts.getOrPut(gpa, fd.name);
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                },
                // Extern/C ABI names (`rename`, `open`, …) also claim the asm
                // symbol. A Jog `actual fn rename` that keeps the bare name
                // shadows libc so `c.rename` recurses into itself.
                .extern_block => |eb| {
                    for (eb.fns) |ef| {
                        const gop = try def_counts.getOrPut(gpa, ef.name);
                        if (!gop.found_existing) gop.value_ptr.* = 0;
                        gop.value_ptr.* += 1;
                    }
                },
                else => {},
            }
        }
    }

    var colliding: std.StringHashMapUnmanaged(void) = .{};
    defer colliding.deinit(gpa);
    {
        var it = def_counts.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* > 1) try colliding.put(gpa, e.key_ptr.*, {});
        }
    }
    if (colliding.count() == 0) return;

    // Parallel to files/paths: bare → mangled for colliding public defs in that file.
    var locals = try gpa.alloc(std.StringHashMapUnmanaged([]const u8), files.len);
    defer {
        for (locals) |*m| m.deinit(gpa);
        gpa.free(locals);
    }
    for (locals) |*m| m.* = .{};

    // dirname → (bare → mangled) when exactly one defining file in that package dir.
    var by_dir: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .{};
    defer {
        var it = by_dir.iterator();
        while (it.next()) |e| {
            e.value_ptr.deinit(gpa);
            gpa.free(e.key_ptr.*);
        }
        by_dir.deinit(gpa);
    }
    var dir_ambig: std.StringHashMapUnmanaged(void) = .{};
    defer dir_ambig.deinit(gpa);

    // package leaf (file stem) → (bare → mangled).
    var by_leaf: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .{};
    defer {
        var it = by_leaf.iterator();
        while (it.next()) |e| {
            e.value_ptr.deinit(gpa);
            gpa.free(e.key_ptr.*);
        }
        by_leaf.deinit(gpa);
    }

    for (files, paths, 0..) |*file, path, fi| {
        const arena = file.arena.allocator();
        for (file.decls) |*d| {
            switch (d.*) {
                .fn_decl, .actual_fn => |*fd| {
                    if (fd.is_private) continue;
                    if (fd.body == null) continue;
                    if (fd.is_annotation) continue;
                    if (!colliding.contains(fd.name)) continue;
                    const mangled = try mangleName(arena, path, fd.name);
                    try locals[fi].put(gpa, fd.name, mangled);
                    fd.name = mangled;
                },
                else => {},
            }
        }
        if (locals[fi].count() == 0) continue;

        var leaf_buf: [96]u8 = undefined;
        const leaf = packageLeaf(&leaf_buf, path);
        const leaf_gop = try by_leaf.getOrPut(gpa, leaf);
        if (!leaf_gop.found_existing) {
            leaf_gop.key_ptr.* = try gpa.dupe(u8, leaf);
            leaf_gop.value_ptr.* = .{};
        }
        var lit = locals[fi].iterator();
        while (lit.next()) |e| {
            try leaf_gop.value_ptr.put(gpa, e.key_ptr.*, e.value_ptr.*);
        }

        const dir = std.fs.path.dirname(path) orelse ".";
        if (dir_ambig.contains(dir)) continue;
        const dir_gop = try by_dir.getOrPut(gpa, dir);
        if (!dir_gop.found_existing) {
            dir_gop.key_ptr.* = try gpa.dupe(u8, dir);
            dir_gop.value_ptr.* = .{};
            var lit2 = locals[fi].iterator();
            while (lit2.next()) |e| {
                try dir_gop.value_ptr.put(gpa, e.key_ptr.*, e.value_ptr.*);
            }
        } else {
            var clash = false;
            var lit2 = locals[fi].iterator();
            while (lit2.next()) |e| {
                if (dir_gop.value_ptr.contains(e.key_ptr.*)) {
                    clash = true;
                    break;
                }
            }
            if (clash) {
                // `dir` is a subslice of an owned path; keep that for ambig lookups.
                try dir_ambig.put(gpa, dir, {});
                dir_gop.value_ptr.deinit(gpa);
                const key = dir_gop.key_ptr.*;
                _ = by_dir.remove(key);
                gpa.free(key);
            } else {
                var lit3 = locals[fi].iterator();
                while (lit3.next()) |e| {
                    try dir_gop.value_ptr.put(gpa, e.key_ptr.*, e.value_ptr.*);
                }
            }
        }
    }

    // Per-file call rewrites.
    for (files, paths, 0..) |*file, path, fi| {
        const arena = file.arena.allocator();
        var renames: std.StringHashMapUnmanaged([]const u8) = .{};
        defer renames.deinit(arena);

        {
            var it = locals[fi].iterator();
            while (it.next()) |e| {
                try renames.put(arena, e.key_ptr.*, e.value_ptr.*);
            }
        }
        const dir = std.fs.path.dirname(path) orelse ".";
        if (!dir_ambig.contains(dir)) {
            if (by_dir.get(dir)) |dir_map| {
                var it = dir_map.iterator();
                while (it.next()) |e| {
                    if (renames.contains(e.key_ptr.*)) continue;
                    if (!colliding.contains(e.key_ptr.*)) continue;
                    try renames.put(arena, e.key_ptr.*, e.value_ptr.*);
                }
            }
        }

        var field_renames: std.StringHashMapUnmanaged([]const u8) = .{};
        defer field_renames.deinit(arena);
        for (file.decls) |d| {
            if (d != .import_decl) continue;
            const imp = d.import_decl;
            if (std.mem.eql(u8, imp.path, "core") or std.mem.eql(u8, imp.path, "std")) continue;
            const bind = if (imp.alias) |al| al else importLeaf(imp.path);
            var leaf_buf: [96]u8 = undefined;
            const want_leaf = packageLeafFromImport(&leaf_buf, imp.path);
            if (by_leaf.get(want_leaf)) |leaf_map| {
                var it = leaf_map.iterator();
                while (it.next()) |e| {
                    const key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ bind, e.key_ptr.* });
                    try field_renames.put(arena, key, e.value_ptr.*);
                }
            }
        }

        if (renames.count() == 0 and field_renames.count() == 0) continue;

        for (file.decls) |*d| {
            switch (d.*) {
                .fn_decl, .actual_fn => |*fd| {
                    if (fd.body) |body| rewriteBlock(body, &renames, &field_renames);
                },
                .method => |*md| {
                    if (md.body) |body| rewriteBlock(body, &renames, &field_renames);
                },
                else => {},
            }
        }
    }
}

fn mangleName(arena: std.mem.Allocator, path: []const u8, name: []const u8) ![]u8 {
    var h: u64 = 14695981039346656037;
    for (path) |c| {
        h ^= c;
        h *%= 1099511628211;
    }
    const base = std.fs.path.basename(path);
    const stem = if (std.mem.endsWith(u8, base, ".jog"))
        base[0 .. base.len - ".jog".len]
    else
        base;
    var stem_buf: [96]u8 = undefined;
    const stem_safe = sanitizeIdent(&stem_buf, stem);
    // Short hash keeps labels unique across packages that share a leaf name.
    const tag: u32 = @truncate(h);
    return try std.fmt.allocPrint(arena, "jogp_{s}_{x}_{s}", .{ stem_safe, tag, name });
}

fn sanitizeIdent(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const c = s[i];
        buf[i] = if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_')
            c
        else
            '_';
    }
    if (n == 0) {
        if (buf.len == 0) return "";
        buf[0] = 'x';
        return buf[0..1];
    }
    return buf[0..n];
}

fn importLeaf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '.')) |dot| return path[dot + 1 ..];
    return path;
}

fn packageLeafFromImport(buf: []u8, import_path: []const u8) []const u8 {
    const leaf = importLeaf(import_path);
    return sanitizeIdent(buf, leaf);
}

/// `std/fs/fs.jog` / `fs.posix.test.jog` → `fs`; `io.jog` → `io`.
fn packageLeaf(buf: []u8, path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    var stem = if (std.mem.endsWith(u8, base, ".jog"))
        base[0 .. base.len - ".jog".len]
    else
        base;
    if (std.mem.endsWith(u8, stem, ".test")) stem = stem[0 .. stem.len - ".test".len];
    const plats = [_][]const u8{ "windows", "linux", "macos", "wasm", "posix" };
    for (plats) |plat| {
        if (stem.len > plat.len + 1 and stem[stem.len - plat.len - 1] == '.' and
            std.mem.eql(u8, stem[stem.len - plat.len ..], plat))
        {
            stem = stem[0 .. stem.len - plat.len - 1];
            break;
        }
    }
    return sanitizeIdent(buf, stem);
}

fn rewriteBlock(
    block: *ast.Block,
    renames: *const std.StringHashMapUnmanaged([]const u8),
    field_renames: *const std.StringHashMapUnmanaged([]const u8),
) void {
    for (block.stmts) |*stmt| rewriteStmt(stmt, renames, field_renames);
}

fn rewriteStmt(
    stmt: *ast.Stmt,
    renames: *const std.StringHashMapUnmanaged([]const u8),
    field_renames: *const std.StringHashMapUnmanaged([]const u8),
) void {
    switch (stmt.*) {
        .var_decl => |*vd| {
            if (vd.init) |init| rewriteExpr(init, renames, field_renames);
        },
        .destructure => |*ds| rewriteExpr(ds.init, renames, field_renames),
        .assign => |*as| {
            rewriteExpr(as.value, renames, field_renames);
            if (as.field) |*fa| rewriteExpr(fa.base, renames, field_renames);
            if (as.index) |*ix| {
                rewriteExpr(ix.base, renames, field_renames);
                rewriteExpr(ix.index, renames, field_renames);
            }
        },
        .expr => |e| rewriteExpr(e, renames, field_renames),
        .return_stmt => |re| if (re) |e| rewriteExpr(e, renames, field_renames),
        .if_stmt => |*ifs| {
            rewriteExpr(ifs.cond, renames, field_renames);
            rewriteBlock(ifs.then_block, renames, field_renames);
            if (ifs.else_block) |eb| rewriteBlock(eb, renames, field_renames);
        },
        .while_stmt => |*ws| {
            rewriteExpr(ws.cond, renames, field_renames);
            rewriteBlock(ws.body, renames, field_renames);
        },
        .for_in_stmt => |*fs| {
            rewriteExpr(fs.iter, renames, field_renames);
            rewriteBlock(fs.body, renames, field_renames);
        },
        .with_stmt => |*ws| {
            for (ws.values) |v| rewriteExpr(v, renames, field_renames);
            rewriteBlock(ws.body, renames, field_renames);
        },
        .defer_stmt, .errdefer_stmt => |*ds| {
            switch (ds.*) {
                .expr => |e| rewriteExpr(e, renames, field_renames),
                .block => |b| rewriteBlock(b, renames, field_renames),
            }
        },
        .break_stmt, .continue_stmt => {},
    }
}

fn rewriteExpr(
    e: *ast.Expr,
    renames: *const std.StringHashMapUnmanaged([]const u8),
    field_renames: *const std.StringHashMapUnmanaged([]const u8),
) void {
    switch (e.*) {
        .ident => {},
        .int, .float, .string, .cstring, .null_lit => {},
        .binary => |*b| {
            rewriteExpr(b.left, renames, field_renames);
            rewriteExpr(b.right, renames, field_renames);
        },
        .unary => |*u| rewriteExpr(u.expr, renames, field_renames),
        .call => |*c| {
            // Bare `helper(...)` — rewrite callee ident to the mangled symbol.
            if (c.callee.* == .ident) {
                if (renames.get(c.callee.ident)) |mangled| {
                    c.callee.* = .{ .ident = mangled };
                }
            } else {
                rewriteExpr(c.callee, renames, field_renames);
            }
            for (c.args) |arg| rewriteExpr(arg, renames, field_renames);
            for (c.with_args) |w| rewriteExpr(w, renames, field_renames);
        },
        .field => |*f| {
            if (f.base.* == .ident) {
                var key_buf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&key_buf, "{s}.{s}", .{ f.base.ident, f.name })) |key| {
                    if (field_renames.get(key)) |mangled| {
                        e.* = .{ .ident = mangled };
                        return;
                    }
                } else |_| {}
            }
            rewriteExpr(f.base, renames, field_renames);
        },
        .index => |*ix| {
            rewriteExpr(ix.base, renames, field_renames);
            rewriteExpr(ix.index, renames, field_renames);
        },
        .slice => |*sl| {
            rewriteExpr(sl.base, renames, field_renames);
            if (sl.start) |s| rewriteExpr(s, renames, field_renames);
            if (sl.end) |en| rewriteExpr(en, renames, field_renames);
        },
        .cast, .try_cast => |*c| rewriteExpr(c.expr, renames, field_renames),
        .is_type => |*it| rewriteExpr(it.expr, renames, field_renames),
        .optional_call => |*oc| {
            rewriteExpr(oc.base, renames, field_renames);
            for (oc.args) |arg| rewriteExpr(arg, renames, field_renames);
        },
        .struct_lit => |*sl| {
            for (sl.fields) |*f| rewriteExpr(f.value, renames, field_renames);
        },
        .enum_lit => |*el| {
            for (el.fields) |*f| rewriteExpr(f.value, renames, field_renames);
        },
        .panic_call => |*p| rewriteExpr(p.message, renames, field_renames),
        .when_expr => |*w| {
            rewriteExpr(w.scrutinee, renames, field_renames);
            for (w.arms) |*arm| rewriteExpr(arm.body, renames, field_renames);
            if (w.else_body) |eb| rewriteExpr(eb, renames, field_renames);
        },
        .if_expr => |*ifs| {
            rewriteExpr(ifs.cond, renames, field_renames);
            rewriteBlock(ifs.then_block, renames, field_renames);
            if (ifs.else_block) |eb| rewriteBlock(eb, renames, field_renames);
        },
        .tuple => |elems| {
            for (elems) |el| rewriteExpr(el, renames, field_renames);
        },
        .range => |*r| {
            rewriteExpr(r.start, renames, field_renames);
            rewriteExpr(r.end, renames, field_renames);
        },
        .array_lit => |*al| {
            for (al.elems) |el| rewriteExpr(el, renames, field_renames);
        },
        .interp => |*ip| {
            for (ip.parts) |*part| {
                switch (part.*) {
                    .text => {},
                    .expr => |ex| rewriteExpr(ex, renames, field_renames),
                }
            }
        },
        .force_unwrap => |inner| rewriteExpr(inner, renames, field_renames),
        .go_block => |*gb| {
            for (gb.with_args) |w| rewriteExpr(w, renames, field_renames);
            rewriteBlock(gb.body, renames, field_renames);
        },
        .go_expr => |ge| rewriteExpr(ge, renames, field_renames),
        .scope_block => |*sb| rewriteBlock(sb.body, renames, field_renames),
        .select_block => |*sb| rewriteBlock(sb.body, renames, field_renames),
        .type_value => {},
        .lambda => |*lam| {
            for (lam.params) |*p| {
                if (p.default) |d| rewriteExpr(d, renames, field_renames);
            }
            if (lam.expr_body) |eb| rewriteExpr(eb, renames, field_renames);
            if (lam.block) |b| rewriteBlock(b, renames, field_renames);
        },
        .quote => |*q| {
            for (q.parts) |*part| {
                switch (part.*) {
                    .text => {},
                    .splice => |ex| rewriteExpr(ex, renames, field_renames),
                }
            }
        },
    }
}
