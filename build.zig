//! Builds the `zmz` module, its example programs, the checkers and generators under `tools/`, the
//! benchmark, and the tests.
//!
//! `-Dkernel-backend` chooses every CPU-specific path at once; `dispatch` also builds the zlib and
//! Zstandard decoders a second time for x86-64-v3. `-Dtest-filter=TEXT` (repeatable) runs only the
//! tests whose names contain a text. The library suites are one executable a group, so that they
//! run in parallel; the tests of the examples, the tools, and the benchmark run in Debug only. The
//! benchmark is always built in ReleaseFast.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});
    const kernel_backend = b.option(
        KernelBackend,
        "kernel-backend",
        "dispatch: pick CPU-specific code for the running CPU; portable: never use it",
    ) orelse .dispatch;
    const library_kernels = buildKernels(b, target, optimize, kernel_backend);
    const package_options = b.addOptions();
    package_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    package_options.addOption([]const u8, "package", "zmz");
    const zmz = b.addModule("zmz", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    configureLibraryModule(zmz, library_kernels, package_options);

    const test_step = b.step("test", "Run the library tests, and in Debug the example, tool, and benchmark tests");
    const own: Own = .{
        .b = b,
        .target = target,
        .optimize = optimize,
        .zmz = zmz,
        .test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this text (repeatable)") orelse &.{},
    };
    const tool_tests = optimize == .Debug;
    const empty_run = b.path("tests/data/gates/empty_run.mzML");
    const declared_version = b.addOptions();
    declared_version.addOption([]const u8, "text", @import("build.zig.zon").version);
    for ([_][]const u8{ "indexing", "lookup", "reading", "writing", "building" }) |group| {
        const suite = own.module("tests/library.zig");
        suite.addOptions("declared_version", declared_version);
        suite.addAnonymousImport("empty_run", .{ .root_source_file = empty_run });
        const suite_group = b.addOptions();
        suite_group.addOption([]const u8, "name", group);
        suite.addOptions("suite_group", suite_group);
        test_step.dependOn(own.tests(b.fmt("library-{s}", .{group}), suite));
    }
    const package = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .strip = own.strip() });
    configureLibraryModule(package, library_kernels, package_options);
    test_step.dependOn(own.tests("package", package));

    const examples_step = b.step("examples", "Build and install the usage examples");
    const example_test_options = b.addOptions();
    for ([_][]const u8{ "stream", "select", "indexed", "write", "rewrite", "image" }) |name| {
        const executable = b.addExecutable(.{
            .name = b.fmt("{s}-{s}", .{ if (std.mem.eql(u8, name, "image")) "imzml" else "mzml", name }),
            .root_module = own.module(b.fmt("examples/{s}.zig", .{name})),
        });
        examples_step.dependOn(&b.addInstallArtifact(executable, .{}).step);
        example_test_options.addOptionPath(name, executable.getEmittedBin());
    }
    const example_suite = own.module("tests/mzml/test_examples.zig");
    example_suite.addOptions("example_test_options", example_test_options);
    const example_tests = own.tests("examples", example_suite);
    if (tool_tests) test_step.dependOn(example_tests);
    b.step("test-examples", "Run the compiled examples on small fixtures").dependOn(example_tests);

    for ([_][2][]const u8{
        .{ "mzml", "Read, decode, and compare indexed lookups in explicit external files" },
        .{ "mgf", "Read every value, copy, and compare indexed lookups in explicit MGF files" },
        .{ "imzml", "Read every array, compare indexed lookups, and verify checksums in explicit imzML pairs" },
    }) |checker| {
        const name = b.fmt("check-{s}", .{checker[0]});
        const executable = b.addExecutable(.{ .name = name, .root_module = own.module(b.fmt("tools/check_{s}.zig", .{checker[0]})) });
        const step = own.command(name, checker[1], executable);
        step.dependOn(&b.addInstallArtifact(executable, .{}).step);
        const suite = own.commandSuite(b.fmt("tests/cli/test_check_{s}.zig", .{checker[0]}), "check_test_options", executable);
        if (tool_tests) test_step.dependOn(own.tests(name, suite));
    }

    const bench_zmz = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .ReleaseFast });
    configureLibraryModule(bench_zmz, buildKernels(b, target, .ReleaseFast, kernel_backend), package_options);
    const bench = b.addExecutable(.{
        .name = "zmz-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .strip = true,
            .imports = &.{.{ .name = "zmz", .module = bench_zmz }},
        }),
    });
    if (tool_tests) test_step.dependOn(own.tests("bench", own.module("bench/bench.zig")));
    const bench_run = b.addRunArtifact(bench);
    bench_run.addArg(b.cache_root.join(b.allocator, &.{"zmz-bench"}) catch @panic("OOM"));
    b.step("bench", "Generate inputs and time reading, decoding, lookup, copying, and writing (ReleaseFast)").dependOn(&bench_run.step);

    const libm_data = b.addExecutable(.{ .name = "libm-data", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/libm_data.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    _ = own.command("libm-data", "Generate SLOF's exp and log tables from a musl source tree's src/math", libm_data);
    if (tool_tests) test_step.dependOn(own.tests("libm-data", own.module("tools/libm_data.zig")));

    const manifest = b.path("vocabularies/manifest.json");
    const vocabulary_module = own.module("tools/vocabulary.zig");
    vocabulary_module.addAnonymousImport("pinned_manifest", .{ .root_source_file = manifest });
    const vocabulary = b.addExecutable(.{ .name = "vocabulary", .root_module = vocabulary_module });
    _ = own.command("vocabulary", "Prepare, review, and generate vocabulary tables and their release history, or scan explicit mzML files, offline", vocabulary);
    const vocabulary_suite = own.commandSuite("tests/cli/test_vocabulary.zig", "vocabulary_test_options", vocabulary);
    vocabulary_suite.addAnonymousImport("empty_run", .{ .root_source_file = empty_run });
    vocabulary_suite.addAnonymousImport("pinned_manifest", .{ .root_source_file = manifest });
    if (tool_tests) {
        test_step.dependOn(own.tests("vocabulary-tool", vocabulary_module));
        test_step.dependOn(own.tests("vocabulary", vocabulary_suite));
    }
}

const Own = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zmz: *std.Build.Module,
    test_filters: []const []const u8,

    fn strip(self: Own) bool {
        return self.optimize == .ReleaseFast or self.optimize == .ReleaseSmall;
    }

    fn module(self: Own, path: []const u8) *std.Build.Module {
        return self.b.createModule(.{
            .root_source_file = self.b.path(path),
            .target = self.target,
            .optimize = self.optimize,
            .strip = self.strip(),
            .imports = &.{.{ .name = "zmz", .module = self.zmz }},
        });
    }

    fn tests(self: Own, name: []const u8, suite: *std.Build.Module) *std.Build.Step {
        return &self.b.addRunArtifact(self.b.addTest(.{ .name = name, .filters = self.test_filters, .root_module = suite })).step;
    }

    fn command(self: Own, name: []const u8, description: []const u8, executable: *std.Build.Step.Compile) *std.Build.Step {
        const run = self.b.addRunArtifact(executable);
        if (self.b.args) |args| run.addArgs(args);
        const step = self.b.step(name, description);
        step.dependOn(&run.step);
        return step;
    }

    fn commandSuite(self: Own, path: []const u8, options_name: []const u8, executable: *std.Build.Step.Compile) *std.Build.Module {
        const options = self.b.addOptions();
        options.addOptionPath("executable", executable.getEmittedBin());
        const suite = self.module(path);
        suite.addOptions(options_name, options);
        return suite;
    }
};

const KernelBackend = enum { dispatch, portable };
const FastZlib = enum { direct, object, absent };
const V3_FEATURES = [_]std.Target.x86.Feature{ .avx, .avx2, .bmi, .bmi2, .f16c, .fma, .lzcnt, .movbe };

const Kernels = struct {
    options: *std.Build.Step.Options,
    zipir: *std.Build.Module,
    fast_zlib: ?*std.Build.Step.Compile,
};

fn configureLibraryModule(module: *std.Build.Module, library_kernels: Kernels, package_options: *std.Build.Step.Options) void {
    module.addImport("zipir", library_kernels.zipir);
    module.addOptions("package_options", package_options);
    module.addOptions("kernel_options", library_kernels.options);
    if (library_kernels.fast_zlib) |object| module.addObject(object);
}

fn buildKernels(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, backend: KernelBackend) Kernels {
    const zipir = b.dependency("zipir", .{ .target = target, .optimize = optimize, .@"kernel-backend" = backend }).module("zipir");
    const fast_zlib: FastZlib = if (backend == .portable or target.result.cpu.arch != .x86_64)
        .absent
    else if (std.Target.x86.featureSetHasAll(target.result.cpu.features, V3_FEATURES))
        .direct
    else
        .object;
    const options = b.addOptions();
    options.addOption(bool, "dispatch", backend == .dispatch);
    options.addOption(FastZlib, "zlib_fast", fast_zlib);
    options.addOption(bool, "as_object", false);
    var object: ?*std.Build.Step.Compile = null;
    if (fast_zlib == .object) {
        var query = target.query;
        query.cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 };
        query.cpu_features_add = std.Target.x86.featureSet(&.{.pclmul});
        query.cpu_features_sub = .empty;
        const v3_target = b.resolveTargetQuery(query);
        const object_options = b.addOptions();
        object_options.addOption(bool, "as_object", true);
        const module = b.createModule(.{
            .root_source_file = b.path("src/binary/zlib.zig"),
            .target = v3_target,
            .optimize = optimize,
            .single_threaded = true,
        });
        module.addImport("zipir", b.dependency("zipir", .{ .target = v3_target, .optimize = optimize, .@"kernel-backend" = backend }).module("zipir"));
        module.addOptions("kernel_options", object_options);
        object = b.addObject(.{ .name = "zmz_zlib_fast", .root_module = module, .use_llvm = true });
    }
    return .{ .options = options, .zipir = zipir, .fast_zlib = object };
}
