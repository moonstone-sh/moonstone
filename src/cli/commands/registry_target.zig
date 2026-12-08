const std = @import("std");
const moonstone = @import("moonstone");
const router = @import("../router.zig");
const command_mod = @import("command.zig");
const file_commands = @import("registry_file.zig");
const ndjson = @import("ndjson.zig");

const Target = struct {
    path: []const u8,
};

fn usage(stdout: *std.Io.Writer) !void {
    try stdout.print(
        \\Usage: moon registry <name>: <operation> [flags]
        \\       moon registry --file <path> <operation> [flags]
        \\       moon registry init --file <path> [--name <name>]
        \\
        \\Target operations:
        \\  publish --descriptor <package.toml> [--artifact <archive>]... [--json]
        \\                 (repeat --artifact for a multi-target descriptor; each
        \\                 archive binds to the [[artifacts]] entry with its hash)
        \\  sync [--json]
        \\  fetch --descriptor <name>@<version> [--output <path>] [--json]
        \\  remove <name>@<version> [--json]
        \\  doctor [--json]
        \\
        \\A trailing colon marks a configured registry target. Registry names
        \\are resolved from the user config and current project, with project
        \\entries taking precedence. Target authoring currently supports file:// only.
        \\
    , .{});
}

fn targetForName(ctx: *router.Context, name: []const u8) !Target {
    const registries = try moonstone.registry.resolver.resolve(ctx.allocator, ctx.io, ctx.env);
    defer moonstone.registry.core.deinitResolved(registries, ctx.allocator);

    for (registries) |registry| {
        if (!std.mem.eql(u8, registry.name, name)) continue;
        if (!std.mem.startsWith(u8, registry.url, "file://")) return error.UnsupportedRegistryTransport;
        return .{ .path = try moonstone.registry.core.localRegistryPath(ctx.allocator, registry.url) };
    }
    return error.RegistryNotFound;
}

fn targetFromArgs(ctx: *router.Context, args: []const []const u8) !struct { target: Target, operation_index: usize } {
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--file")) {
        return .{ .target = .{ .path = try ctx.allocator.dupe(u8, args[1]) }, .operation_index = 2 };
    }
    if (args.len >= 1 and std.mem.endsWith(u8, args[0], ":")) {
        const name = args[0][0 .. args[0].len - 1];
        if (name.len == 0) return error.MissingArgument;
        return .{ .target = try targetForName(ctx, name), .operation_index = 1 };
    }
    return error.MissingArgument;
}

fn option(args: []const []const u8, name: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index + 1 < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], name)) return args[index + 1];
    }
    return null;
}

fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, name)) return true;
    return false;
}

fn splitPackageSpec(spec: []const u8) !struct { name: []const u8, version: []const u8 } {
    const at = std.mem.lastIndexOfScalar(u8, spec, '@') orelse return error.InvalidPackageSpec;
    if (at == 0 or at + 1 == spec.len) return error.InvalidPackageSpec;
    // Descriptor paths must remain under the selected registry.
    var segments = std.mem.splitScalar(u8, spec[0..at], '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidPackageSpec;
    }
    if (std.mem.indexOfScalar(u8, spec, '\\') != null) return error.InvalidPackageSpec;
    const version = spec[at + 1 ..];
    if (std.mem.indexOfScalar(u8, version, '/') != null or std.mem.eql(u8, version, ".") or std.mem.eql(u8, version, "..")) return error.InvalidPackageSpec;
    return .{ .name = spec[0..at], .version = spec[at + 1 ..] };
}

fn doctor(ctx: *router.Context, registry_path: []const u8, json: bool) !void {
    const required = [_][]const u8{ "registry.toml", "index.toml", "index.sqlite.zst", "blobs/b3" };
    var missing = std.ArrayList([]const u8).empty;
    defer missing.deinit(ctx.allocator);

    for (required) |relative_path| {
        const absolute_path = try std.fs.path.join(ctx.allocator, &.{ registry_path, relative_path });
        defer ctx.allocator.free(absolute_path);
        std.Io.Dir.cwd().access(ctx.io, absolute_path, .{}) catch |err| {
            if (err == error.FileNotFound) {
                try missing.append(ctx.allocator, relative_path);
                continue;
            }
            return err;
        };
    }

    if (missing.items.len > 0) {
        if (json) return error.RegistryHealthCheckFailed;
        try ctx.stdout.print("Registry {s} is incomplete; missing:\n", .{registry_path});
        for (missing.items) |relative_path| try ctx.stdout.print("  - {s}\n", .{relative_path});
        return error.RegistryHealthCheckFailed;
    }

    if (json) {
        var emitter = ndjson.Emitter.init(ctx.allocator, ctx.stdout, "registry-doctor");
        try emitter.terminate(ctx.io, "registry", "ok", .{ .path = registry_path, .healthy = true });
    } else try ctx.stdout.print("Registry {s} is healthy: metadata, TOML index, compact index, and blob root are present.\n", .{registry_path});
}

pub fn dispatch(args: []const []const u8, ctx: *router.Context) !void {
    dispatchImpl(args, ctx) catch |err| {
        if (err == error.AlreadyReported) return err;
        try command_mod.reportError(ctx.allocator, ctx.io, ctx.stdout, hasFlag(args, "--json"), err, "registry-target", ctx.error_detail);
        return error.AlreadyReported;
    };
}

fn dispatchImpl(args: []const []const u8, ctx: *router.Context) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) return usage(ctx.stdout);

    if (hasFlag(args, "--help") or hasFlag(args, "-h")) return usage(ctx.stdout);

    if (std.mem.eql(u8, args[0], "init")) {
        const path = option(args[1..], "--file") orelse return error.MissingArgument;
        const name = option(args[1..], "--name") orelse "local";
        return (file_commands.RegistryCreateCommand{
            .positionals = &.{path},
            .name_arg = name,
            .json = hasFlag(args[1..], "--json"),
        }).run(ctx);
    }

    const resolved = try targetFromArgs(ctx, args);
    defer ctx.allocator.free(resolved.target.path);
    if (resolved.operation_index >= args.len) return error.MissingArgument;

    const operation = args[resolved.operation_index];
    const rest = args[resolved.operation_index + 1 ..];
    if (std.mem.eql(u8, operation, "publish")) {
        const descriptor = option(rest, "--descriptor") orelse return error.MissingArgument;
        const artifact = option(rest, "--artifact") orelse option(rest, "--blob");
        var artifacts = std.ArrayList([]const u8).empty;
        defer artifacts.deinit(ctx.allocator);
        {
            var index: usize = 0;
            while (index + 1 < rest.len) : (index += 1) {
                if (std.mem.eql(u8, rest[index], "--artifact") or std.mem.eql(u8, rest[index], "--blob")) try artifacts.append(ctx.allocator, rest[index + 1]);
            }
        }
        return (file_commands.RegistryPushCommand{
            .registry = resolved.target.path,
            .descriptor = descriptor,
            .blob = artifact,
            .blobs = artifacts.items,
            .update = hasFlag(rest, "--update"),
            .replace = hasFlag(rest, "--replace"),
            .yes = hasFlag(rest, "--yes"),
            .json = hasFlag(rest, "--json"),
        }).run(ctx);
    }
    if (std.mem.eql(u8, operation, "sync")) {
        for (rest) |arg| if (!std.mem.eql(u8, arg, "--json")) return error.UnexpectedArgument;
        return (file_commands.RegistrySyncCommand{ .positionals = &.{resolved.target.path}, .json = hasFlag(rest, "--json") }).run(ctx);
    }
    if (std.mem.eql(u8, operation, "remove") and rest.len >= 1) {
        for (rest[1..]) |arg| if (!std.mem.eql(u8, arg, "--json")) return error.UnexpectedArgument;
        const package = try splitPackageSpec(rest[0]);
        return (file_commands.RegistryPurgeCommand{
            .registry = resolved.target.path,
            .p_name = package.name,
            .version = package.version,
            .json = hasFlag(rest, "--json"),
        }).run(ctx);
    }
    if (std.mem.eql(u8, operation, "fetch")) {
        const descriptor = option(rest, "--descriptor") orelse return error.MissingArgument;
        const package = try splitPackageSpec(descriptor);
        const source = try std.fs.path.join(ctx.allocator, &.{ resolved.target.path, "packages", package.name, package.version, "package.toml" });
        defer ctx.allocator.free(source);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(ctx.io, source, ctx.allocator, std.Io.Limit.limited(16 * 1024 * 1024));
        defer ctx.allocator.free(bytes);
        if (option(rest, "--output")) |output| {
            const file = try std.Io.Dir.cwd().createFile(ctx.io, output, .{});
            defer file.close(ctx.io);
            try file.writeStreamingAll(ctx.io, bytes);
        } else if (!hasFlag(rest, "--json")) {
            try ctx.stdout.writeAll(bytes);
        }
        if (hasFlag(rest, "--json")) {
            var emitter = ndjson.Emitter.init(ctx.allocator, ctx.stdout, "registry-fetch");
            try emitter.terminate(ctx.io, descriptor, "ok", .{
                .path = source,
                .output = option(rest, "--output"),
                .content = bytes,
            });
        }
        return;
    }
    if (std.mem.eql(u8, operation, "doctor") and (rest.len == 0 or (rest.len == 1 and hasFlag(rest, "--json")))) {
        return doctor(ctx, resolved.target.path, hasFlag(rest, "--json"));
    }

    return error.UnsupportedRegistryOperation;
}

pub fn complete(args: []const []const u8, ctx: *router.Context) ![]const []const u8 {
    var suggestions = std.ArrayList([]const u8).empty;
    const prefix = if (args.len == 0) "" else args[args.len - 1];

    if (args.len <= 1) {
        const globals = [_][]const u8{"init"};
        for (globals) |verb| if (std.mem.startsWith(u8, verb, prefix)) try suggestions.append(ctx.allocator, verb);

        const registries = moonstone.registry.resolver.resolve(ctx.allocator, ctx.io, ctx.env) catch return suggestions.toOwnedSlice(ctx.allocator);
        defer moonstone.registry.core.deinitResolved(registries, ctx.allocator);
        for (registries) |registry| {
            const candidate = try std.fmt.allocPrint(ctx.allocator, "{s}:", .{registry.name});
            if (std.mem.startsWith(u8, candidate, prefix)) try suggestions.append(ctx.allocator, candidate) else ctx.allocator.free(candidate);
        }
        return suggestions.toOwnedSlice(ctx.allocator);
    }

    if (std.mem.endsWith(u8, args[0], ":") or std.mem.eql(u8, args[0], "--file")) {
        const verbs = [_][]const u8{ "publish", "sync", "fetch", "remove", "doctor" };
        for (verbs) |verb| if (std.mem.startsWith(u8, verb, prefix)) try suggestions.append(ctx.allocator, verb);
    }
    return suggestions.toOwnedSlice(ctx.allocator);
}
