const std = @import("std");
const driver = @import("driver/driver.zig");

fn parseModuleFlag(allocator: std.mem.Allocator, raw: []const u8) !driver.ModuleMapping {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse {
        return error.BadModuleFlag;
    };
    const name = raw[0..eq];
    const dir = raw[eq + 1 ..];
    if (name.len == 0 or dir.len == 0) return error.BadModuleFlag;
    return .{
        .name = try allocator.dupe(u8, name),
        .dir = try allocator.dupe(u8, dir),
    };
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.skip(); // argv0

    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();

    const cmd = args.next() orelse {
        try driver.usage(stderr);
        std.process.exit(2);
    };

    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try driver.cmdVersion(stdout);
        return;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) {
        try driver.usage(stdout);
        return;
    }
    if (std.mem.eql(u8, cmd, "roots")) {
        try driver.cmdRoots(allocator, stdout);
        return;
    }
    if (std.mem.eql(u8, cmd, "parse")) {
        var path: ?[]const u8 = null;
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("parse: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("parse: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("parse: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("parse: unknown flag {s}\n", .{a});
                std.process.exit(2);
            } else if (path == null) {
                path = a;
            } else {
                try stderr.print("parse: unexpected arg {s}\n", .{a});
                std.process.exit(2);
            }
        }
        try driver.cmdParse(allocator, path orelse {
            try stderr.writeAll("parse: missing file\n");
            std.process.exit(2);
        }, stdout, .{ .modules = modules.items });
        return;
    }
    if (std.mem.eql(u8, cmd, "symbols")) {
        var path: ?[]const u8 = null;
        var json = false;
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("symbols: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("symbols: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("symbols: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("symbols: unknown flag {s}\n", .{a});
                std.process.exit(2);
            } else if (path == null) {
                path = a;
            } else {
                try stderr.print("symbols: unexpected arg {s}\n", .{a});
                std.process.exit(2);
            }
        }
        try driver.cmdSymbols(allocator, path orelse {
            try stderr.writeAll("symbols: missing file\n");
            std.process.exit(2);
        }, json, stdout, .{ .modules = modules.items });
        return;
    }
    if (std.mem.eql(u8, cmd, "check")) {
        var path: ?[]const u8 = null;
        var diag_json = false;
        var include_test = false;
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--diag=json")) {
                diag_json = true;
            } else if (std.mem.eql(u8, a, "--test")) {
                include_test = true;
            } else if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("check: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("check: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("check: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("check: unknown flag {s}\n", .{a});
                std.process.exit(2);
            } else if (path == null) {
                path = a;
            } else {
                try stderr.print("check: unexpected arg {s}\n", .{a});
                std.process.exit(2);
            }
        }
        try driver.cmdCheck(allocator, path orelse {
            try stderr.writeAll("check: missing file\n");
            std.process.exit(2);
        }, diag_json, stdout, .{
            .modules = modules.items,
            .include_test_requires = include_test,
            .include_tests = include_test,
        });
        return;
    }
    if (std.mem.eql(u8, cmd, "test")) {
        var path: []const u8 = ".";
        var saw_path = false;
        var all = false;
        var json = false;
        var filter_flag: ?[]const u8 = null;
        var fuzz_target: ?[]const u8 = null;
        var fuzz_iters: u32 = 0;
        var fuzz_seed: u64 = 1;
        var libdirs: std.ArrayListUnmanaged([]const u8) = .{};
        defer libdirs.deinit(allocator);
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--all")) {
                if (all or saw_path) {
                    try stderr.writeAll("usage: jog test [package | --all] [--fuzz name] [--fuzz-iters n] [--fuzz-seed n] [--json] [--filter substr] [--module name=dir ...] [--libdir dir | -L dir ...]\n");
                    std.process.exit(2);
                }
                all = true;
            } else if (std.mem.eql(u8, a, "--fuzz")) {
                fuzz_target = args.next() orelse {
                    try stderr.writeAll("test: --fuzz needs a target name\n");
                    std.process.exit(2);
                };
            } else if (std.mem.startsWith(u8, a, "--fuzz=")) {
                fuzz_target = a["--fuzz=".len..];
            } else if (std.mem.eql(u8, a, "--fuzz-iters")) {
                const v = args.next() orelse {
                    try stderr.writeAll("test: --fuzz-iters needs a number\n");
                    std.process.exit(2);
                };
                fuzz_iters = std.fmt.parseInt(u32, v, 10) catch {
                    try stderr.writeAll("test: --fuzz-iters needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.startsWith(u8, a, "--fuzz-iters=")) {
                fuzz_iters = std.fmt.parseInt(u32, a["--fuzz-iters=".len..], 10) catch {
                    try stderr.writeAll("test: --fuzz-iters needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--fuzz-seed")) {
                const v = args.next() orelse {
                    try stderr.writeAll("test: --fuzz-seed needs a number\n");
                    std.process.exit(2);
                };
                fuzz_seed = std.fmt.parseInt(u64, v, 10) catch {
                    try stderr.writeAll("test: --fuzz-seed needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.startsWith(u8, a, "--fuzz-seed=")) {
                fuzz_seed = std.fmt.parseInt(u64, a["--fuzz-seed=".len..], 10) catch {
                    try stderr.writeAll("test: --fuzz-seed needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("test: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("test: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("test: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.eql(u8, a, "--libdir") or std.mem.eql(u8, a, "-L")) {
                const dir = args.next() orelse {
                    try stderr.writeAll("test: --libdir needs a directory\n");
                    std.process.exit(2);
                };
                try libdirs.append(allocator, dir);
            } else if (std.mem.startsWith(u8, a, "--libdir=")) {
                try libdirs.append(allocator, a["--libdir=".len..]);
            } else if (std.mem.startsWith(u8, a, "-L") and a.len > 2) {
                try libdirs.append(allocator, a[2..]);
            } else if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--filter")) {
                filter_flag = args.next() orelse {
                    try stderr.writeAll("test: --filter needs a substring\n");
                    std.process.exit(2);
                };
            } else if (std.mem.startsWith(u8, a, "--filter=")) {
                filter_flag = a["--filter=".len..];
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("test: unknown flag {s}\n", .{a});
                std.process.exit(2);
            } else if (!saw_path and !all) {
                path = a;
                saw_path = true;
            } else {
                try stderr.writeAll("usage: jog test [package | --all] [--fuzz name] [--fuzz-iters n] [--fuzz-seed n] [--json] [--filter substr] [--module name=dir ...] [--libdir dir | -L dir ...]\n");
                std.process.exit(2);
            }
        }
        try driver.cmdTest(allocator, path, .{
            .modules = modules.items,
            .cli_libdirs = libdirs.items,
            .fuzz_target = fuzz_target,
            .fuzz_iters = fuzz_iters,
            .fuzz_seed = fuzz_seed,
            .json = json,
            .filter = filter_flag,
        }, stdout);
        return;
    }
    if (std.mem.eql(u8, cmd, "build")) {
        const link = @import("codegen/link.zig");
        var path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var keep_asm = false;
        var keep_c = false;
        var race = false;
        var target: link.Target = .native;
        var libdirs: std.ArrayListUnmanaged([]const u8) = .{};
        defer libdirs.deinit(allocator);
        var objects: std.ArrayListUnmanaged([]const u8) = .{};
        defer objects.deinit(allocator);
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "-o")) {
                out_path = args.next() orelse {
                    try stderr.writeAll("build: -o needs a path\n");
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--keep-asm")) {
                keep_asm = true;
            } else if (std.mem.eql(u8, a, "--keep-c")) {
                keep_c = true;
            } else if (std.mem.eql(u8, a, "--race")) {
                race = true;
            } else if (std.mem.eql(u8, a, "--object")) {
                const p = args.next() orelse {
                    try stderr.writeAll("build: --object needs a path\n");
                    std.process.exit(2);
                };
                try objects.append(allocator, p);
            } else if (std.mem.startsWith(u8, a, "--object=")) {
                try objects.append(allocator, a["--object=".len..]);
            } else if (std.mem.eql(u8, a, "--target")) {
                const t = args.next() orelse {
                    try stderr.writeAll("build: --target needs wasm32-emscripten\n");
                    std.process.exit(2);
                };
                if (std.mem.eql(u8, t, "wasm32-emscripten")) {
                    target = .wasm32_emscripten;
                } else {
                    try stderr.print("build: unsupported --target {s} (v2: wasm32-emscripten)\n", .{t});
                    std.process.exit(2);
                }
            } else if (std.mem.startsWith(u8, a, "--target=")) {
                const t = a["--target=".len..];
                if (std.mem.eql(u8, t, "wasm32-emscripten")) {
                    target = .wasm32_emscripten;
                } else {
                    try stderr.print("build: unsupported --target {s} (v2: wasm32-emscripten)\n", .{t});
                    std.process.exit(2);
                }
            } else if (std.mem.eql(u8, a, "--libdir") or std.mem.eql(u8, a, "-L")) {
                const dir = args.next() orelse {
                    try stderr.writeAll("build: --libdir needs a directory\n");
                    std.process.exit(2);
                };
                try libdirs.append(allocator, dir);
            } else if (std.mem.startsWith(u8, a, "--libdir=")) {
                try libdirs.append(allocator, a["--libdir=".len..]);
            } else if (std.mem.startsWith(u8, a, "-L") and a.len > 2) {
                try libdirs.append(allocator, a[2..]);
            } else if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("build: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("build: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("build: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("build: unknown arg {s}\n", .{a});
                std.process.exit(2);
            } else if (path == null) {
                path = a;
            } else {
                try stderr.print("build: unexpected arg {s}\n", .{a});
                std.process.exit(2);
            }
        }
        const default_out: []const u8 = if (target == .wasm32_emscripten) "a.out.html" else "a.out";
        try driver.cmdBuildOpts(allocator, path orelse {
            try stderr.writeAll("build: missing file\n");
            std.process.exit(2);
        }, out_path orelse default_out, .{
            .keep_asm = keep_asm,
            .keep_c = keep_c,
            .race = race,
            .target = target,
            .cli_libdirs = libdirs.items,
            .cli_objects = objects.items,
            .modules = modules.items,
        }, stdout);
        return;
    }
    if (std.mem.eql(u8, cmd, "emit-object")) {
        var path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var keep_asm = false;
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "-o")) {
                out_path = args.next() orelse {
                    try stderr.writeAll("emit-object: -o needs a path\n");
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--keep-asm")) {
                keep_asm = true;
            } else if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("emit-object: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("emit-object: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("emit-object: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("emit-object: unknown arg {s}\n", .{a});
                std.process.exit(2);
            } else if (path == null) {
                path = a;
            } else {
                try stderr.print("emit-object: unexpected arg {s}\n", .{a});
                std.process.exit(2);
            }
        }
        try driver.cmdEmitObject(allocator, path orelse {
            try stderr.writeAll("emit-object: missing file\n");
            std.process.exit(2);
        }, out_path orelse {
            try stderr.writeAll("emit-object: -o OUT.a|.o is required\n");
            std.process.exit(2);
        }, .{
            .keep_asm = keep_asm,
            .modules = modules.items,
        }, stdout);
        return;
    }
    if (std.mem.eql(u8, cmd, "deps")) {
        var path: []const u8 = ".";
        var flags = false;
        var include_test = false;
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--flags")) {
                flags = true;
            } else if (std.mem.eql(u8, a, "--test")) {
                include_test = true;
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("deps: unknown flag {s}\n", .{a});
                std.process.exit(2);
            } else {
                path = a;
            }
        }
        try driver.cmdDepsOpts(allocator, path, stdout, flags, include_test);
        return;
    }
    if (std.mem.eql(u8, cmd, "bindgen")) {
        // JOG-230: re-exec sibling `jog-bindgen` so this binary does not link libclang.
        try driver.cmdBindgen(allocator, &args, stderr);
        return;
    }
    if (std.mem.eql(u8, cmd, "ide")) {
        const ide = @import("driver/ide.zig");
        const sub = args.next() orelse {
            try stderr.writeAll("ide: missing subcommand (hover|definition|complete|references|symbols)\n");
            std.process.exit(2);
        };
        const mode: ide.Mode = blk: {
            if (std.mem.eql(u8, sub, "hover")) break :blk .hover;
            if (std.mem.eql(u8, sub, "definition")) break :blk .definition;
            if (std.mem.eql(u8, sub, "complete")) break :blk .complete;
            if (std.mem.eql(u8, sub, "references")) break :blk .references;
            if (std.mem.eql(u8, sub, "symbols")) break :blk .symbols;
            try stderr.print("ide: unknown subcommand {s}\n", .{sub});
            std.process.exit(2);
        };
        var path: ?[]const u8 = null;
        var line: u32 = 1;
        var column: u32 = 1;
        var include_test = false;
        var modules: std.ArrayListUnmanaged(driver.ModuleMapping) = .{};
        defer {
            for (modules.items) |m| {
                allocator.free(m.name);
                allocator.free(m.dir);
            }
            modules.deinit(allocator);
        }
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--line")) {
                const v = args.next() orelse {
                    try stderr.writeAll("ide: --line needs a number\n");
                    std.process.exit(2);
                };
                line = std.fmt.parseInt(u32, v, 10) catch {
                    try stderr.writeAll("ide: --line needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.startsWith(u8, a, "--line=")) {
                line = std.fmt.parseInt(u32, a["--line=".len..], 10) catch {
                    try stderr.writeAll("ide: --line needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--column")) {
                const v = args.next() orelse {
                    try stderr.writeAll("ide: --column needs a number\n");
                    std.process.exit(2);
                };
                column = std.fmt.parseInt(u32, v, 10) catch {
                    try stderr.writeAll("ide: --column needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.startsWith(u8, a, "--column=")) {
                column = std.fmt.parseInt(u32, a["--column=".len..], 10) catch {
                    try stderr.writeAll("ide: --column needs a number\n");
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--test")) {
                include_test = true;
            } else if (std.mem.eql(u8, a, "--module")) {
                const v = args.next() orelse {
                    try stderr.writeAll("ide: --module needs name=dir\n");
                    std.process.exit(2);
                };
                const m = parseModuleFlag(allocator, v) catch {
                    try stderr.writeAll("ide: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "--module=")) {
                const m = parseModuleFlag(allocator, a["--module=".len..]) catch {
                    try stderr.writeAll("ide: --module needs name=dir\n");
                    std.process.exit(2);
                };
                try modules.append(allocator, m);
            } else if (std.mem.startsWith(u8, a, "-")) {
                try stderr.print("ide: unknown flag {s}\n", .{a});
                std.process.exit(2);
            } else if (path == null) {
                path = a;
            } else {
                try stderr.print("ide: unexpected arg {s}\n", .{a});
                std.process.exit(2);
            }
        }
        try ide.run(allocator, mode, path orelse {
            try stderr.writeAll("ide: missing file\n");
            std.process.exit(2);
        }, line, column, stdout, .{
            .modules = modules.items,
            .include_test_requires = include_test,
        });
        return;
    }

    try stderr.print("unknown command: {s}\n", .{cmd});
    try driver.usage(stderr);
    std.process.exit(2);
}

test {
    _ = @import("lex/lex.zig");
    _ = @import("parse/parse.zig");
    _ = @import("check/check.zig");
    _ = @import("codegen/asm.zig");
    _ = @import("codegen/link.zig");
    _ = @import("mod/mod.zig");
    _ = @import("driver/ide.zig");
    _ = @import("driver/fuzz.zig");
    _ = @import("bindgen/emit.zig");
    _ = @import("bindgen/model.zig");
}
