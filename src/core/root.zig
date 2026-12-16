const std = @import("std");

pub const domain = struct {
    pub const manifest = @import("domain/manifest.zig");
    pub const manifest_protocol = @import("domain/manifest_protocol.zig");
    pub const script = @import("domain/script.zig");
    pub const semver = @import("domain/semver.zig");
    pub const lockfile = @import("domain/lockfile.zig");
    pub const lock_protocol = @import("domain/lock_protocol.zig");
    pub const locked_package = @import("domain/locked_package.zig");
    pub const resolution_profile = @import("domain/resolution_profile.zig");
    pub const package_spec = @import("domain/package_spec.zig");
    pub const registry_name = @import("domain/registry_name.zig");
    pub const replay_contract = @import("domain/replay_contract.zig");
    pub const moonstone_version = @import("domain/moonstone_version.zig");
};

pub const tools = struct {
    pub const host_resolver = @import("tools/host_resolver.zig");
};

pub const system_tools = @import("system_tools/root.zig");
pub const archive = @import("archive/root.zig");

pub const identity = struct {
    pub const hash = @import("identity/hash.zig");
};

pub const diagnostics = struct {
    pub const profiler = @import("diagnostics/profiler.zig");
    pub const error_context = @import("diagnostics/error_context.zig");
    pub const version_incompatibility = @import("diagnostics/version_incompatibility.zig");
};

pub const cache = struct {
    pub const manifest = @import("cache/manifest_cache.zig");
};

pub const platform = struct {
    pub const executable = @import("platform/executable.zig");
    pub const process = @import("platform/process.zig");
    pub const fs = @import("platform/fs.zig");
    pub const env = @import("platform/env.zig");
    pub const target = @import("platform/target.zig");
    pub const flavor = @import("platform/flavor.zig");
    pub const fetcher = @import("platform/fetcher.zig");
    pub const http = @import("platform/http.zig");
};

pub const store = struct {
    pub const driver = @import("store/driver.zig");
    pub const artifacts = @import("store/artifacts.zig");
    pub const links = @import("store/links.zig");
    pub const facade = @import("store.zig");
};

pub const registry = struct {
    pub const core = @import("registry/registry.zig");
    pub const resolver = @import("registry/registry_resolver.zig");
};

pub const luarocks = struct {
    pub const rockspec = @import("luarocks/rockspec.zig");
    pub const translate = @import("luarocks/translate.zig");
    pub const patch = @import("luarocks/patch.zig");
};

pub const runtime = struct {
    pub const c_api = @import("runtime/c_api.zig");
};

pub const resolution = @import("resolution/root.zig");

pub const artifacts = struct {
    pub const provider = @import("artifacts/provider.zig");
    pub const transport = @import("artifacts/transport.zig");
    pub const publisher = @import("artifacts/publisher.zig");
    pub const retention = @import("artifacts/retention.zig");
};

pub const materialization = struct {
    pub const external_input = @import("materialization/external_input.zig");
    pub const materializer = @import("materialization/materializer.zig");
    pub const plan = @import("materialization/plan.zig");
    pub const executor = @import("materialization/executor.zig");
    pub const adapter = @import("materialization/adapter.zig");
    pub const materializers = struct {
        pub const cmake = @import("materialization/materializers/cmake.zig");
        pub const copy_lua = @import("materialization/materializers/copy_lua.zig");
        pub const unpack_binary = @import("materialization/materializers/unpack_binary.zig");
        pub const command = @import("materialization/materializers/command.zig");
        pub const native_cmodule = @import("materialization/materializers/native_cmodule.zig");
    };
};

pub const realization = struct {
    pub const scheduler = @import("realization/scheduler.zig");
    pub const request_coordinator = @import("realization/request_coordinator.zig");
};

pub const project = struct {
    pub const build_scope = @import("project/build_scope.zig");
    pub const environment = @import("project/environment.zig");
    pub const linker = @import("project/linker.zig");
    pub const linked_native_library = @import("project/linked_native_library.zig");
    pub const native_build = @import("project/native_build.zig");
    pub const package_root = @import("project/package_root.zig");
    pub const run_env = @import("project/run_env.zig");
    pub const script_executor = @import("project/script_executor.zig");
    pub const manifest_editor = @import("project/manifest_editor.zig");
    pub const manifest_tidy = @import("project/manifest_tidy.zig");
    pub const tool_lua = @import("project/tool_lua.zig");
    pub const tool_resolve = @import("project/tool_resolve.zig");
    pub const discovery = @import("project/discovery.zig");
    pub const orbits = @import("project/orbits.zig");
    pub const moonstone_modules = @import("project/moonstone_modules.zig");
};

pub const assets = struct {
    pub const bridge_lua = @embedFile("luarocks/bridge.lua");

    pub const raw = struct {
        pub const gitignore = @embedFile("assets/gitignore.template");

        pub const templates = struct {
            pub const script_main = @embedFile("assets/templates/script/main.lua");
            pub const lib_lua = @embedFile("assets/templates/lib/lib.lua");
            pub const nvim_init = @embedFile("assets/templates/nvim/init.lua");
            pub const nvim_config = @embedFile("assets/templates/nvim/config.lua");
            pub const nvim_plugin = @embedFile("assets/templates/nvim/plugin.lua");
            pub const nvim_luarc = @embedFile("assets/templates/nvim/luarc.json");
            pub const nvim_partiture = @embedFile("assets/templates/nvim/partiture.lua");
            pub const nvim_minimal_init = @embedFile("assets/templates/nvim/minimal_init.lua");
            pub const nvim_doc = @embedFile("assets/templates/nvim/doc.txt");
            pub const nvim_readme = @embedFile("assets/templates/nvim/README.md");
            pub const love_main = @embedFile("assets/templates/love/main.lua");
            pub const love_conf = @embedFile("assets/templates/love/conf.lua");
            pub const love_partiture = @embedFile("assets/templates/love/partiture.lua");
            pub const love_luarc = @embedFile("assets/templates/love/luarc.json");
            pub const c_bin_main = @embedFile("assets/templates/c-bin/main.c");
            pub const c_bin_makefile = @embedFile("assets/templates/c-bin/Makefile");
            pub const zig_bin_main = @embedFile("assets/templates/zig-bin/main.zig");
            pub const zig_bin_build = @embedFile("assets/templates/zig-bin/build.zig");
            pub const lua_zig_main = @embedFile("assets/templates/lua-zig/src/main.lua");
            pub const lua_zig_app = @embedFile("assets/templates/lua-zig/src/app.lua");
            pub const lua_zig_bridge = @embedFile("assets/templates/lua-zig/zig/bridge.zig");
            pub const lua_zig_build = @embedFile("assets/templates/lua-zig/build.zig");
            pub const lua_zig_luarc = @embedFile("assets/templates/lua-zig/luarc.json");
            pub const lua_zig_readme = @embedFile("assets/templates/lua-zig/README.md");
            pub const rust_bin_main = @embedFile("assets/templates/rust-bin/main.rs");
            pub const rust_bin_cargo = @embedFile("assets/templates/rust-bin/Cargo.toml");
            pub const bin_main = @embedFile("assets/templates/bin/main.c");
            pub const generic_luarc = @embedFile("assets/templates/generic_luarc.json");
        };

        pub const shells = struct {
            pub const posix = @embedFile("assets/shells/posix.sh");
            pub const fish = @embedFile("assets/shells/fish.fish");
        };
    };
};

// Zig 0.16's std.testing.refAllDecls is NOT recursive: it only references a
// type's own direct declarations, so nested modules like `domain.manifest`
// or `project.linker` -- and every `test` block inside them -- were never
// actually reachable from this file's own `test {}` block and silently
// never ran under `zig build test`. This hand-rolled recursive version
// (refAllDeclsRecursive isn't in std as of 0.16) walks into every nested
// struct/enum/union/opaque declaration so their test blocks get discovered.
//
// Turning this on surfaces ~37 real compile errors in code that was
// previously unreachable from both the CLI binary's call graph and the test
// suite -- being fixed domain-by-domain in follow-up commits. Until all of
// them land, `zig build test` will fail to compile; that failure is
// expected and documents real, pre-existing dead-code bugs, not a
// regression introduced here.
fn refAllDeclsRecursive(comptime T: type) void {
    refAllDeclsRecursiveVisiting(T, &.{});
}

// `visited` is the chain of types currently being walked (the ancestors of
// T, not a global "already fully processed" set) -- enough to break a
// genuine cycle (a type reachable from itself through some path of nested
// declarations) without needing a real comptime set type. A type reached via
// two different, non-cyclic paths is simply walked twice, which is
// redundant but harmless; the alternative (missing real cycles) crashed the
// whole test binary with a stack-overflow segfault the one time this
// codebase's module graph actually had one.
fn refAllDeclsRecursiveVisiting(comptime T: type, comptime visited: []const type) void {
    if (!@import("builtin").is_test) return;
    inline for (visited) |seen| {
        if (seen == T) return;
    }
    const next_visited = visited ++ .{T};
    inline for (comptime std.meta.declarations(T)) |decl| {
        if (@TypeOf(@field(T, decl.name)) == type) {
            const Field = @field(T, decl.name);
            switch (@typeInfo(Field)) {
                .@"struct", .@"enum", .@"union", .@"opaque" => {
                    // Don't recurse into raw @cImport translation units (e.g.
                    // store.driver.c, from @cInclude("sqlite3.h")). They hold
                    // no zig `test {}` blocks to discover, and Zig 0.16's
                    // translate-c unconditionally emits a few inert
                    // `@compileError` placeholders for compiler builtins it
                    // can't express as Zig values -- notably Darwin's
                    // `_Nonnull`/`_Nullable`/`_Null_unspecified`, which are
                    // hardcoded lexer keywords in Zig's bundled Aro C
                    // frontend (aro/Tokenizer.zig), not ordinary macros, so
                    // no `-D` flag can neutralize them. They're harmless
                    // unless something actually forces their evaluation --
                    // which walking every declaration here would do. Every
                    // @cImport unconditionally defines `__builtin_va_list` as
                    // part of its libc-compatibility shims, so its presence
                    // is a reliable signal this is a C translation unit
                    // rather than hand-written Zig with tests to surface.
                    if (!@hasDecl(Field, "__builtin_va_list")) {
                        refAllDeclsRecursiveVisiting(Field, next_visited);
                    }
                },
                else => {},
            }
        }
        _ = &@field(T, decl.name);
    }
}

test {
    refAllDeclsRecursive(@This());
}
