//! Opt-in single-slot queue consumer. The installed diagnostics unit does not use it.
const std = @import("std");
const linux = std.os.linux;
const nats = @import("nats");
const podman = @import("podman");
const janitor = @import("janitor");
const core = @import("core.zig");
const job = @import("control/job.zig");
const lease = @import("control/lease.zig");
const delivery = @import("control/delivery.zig");
const rpc = @import("control/artifact_rpc.zig");
const Consumer = @import("control/jetstream.zig").Consumer;
const phase3 = @import("phase3.zig");
const Service = phase3.Service;
const executor = @import("standard/executor.zig");
const report = @import("standard/report.zig");
const Result = @import("standard/result.zig").Result;
const Journal = @import("workspace/upload.zig").Journal;
const Outbox = @import("control/outbox.zig").Outbox;
const lua = @import("lua/executor.zig");
const lua_built = @import("build_options").lua_worker;

extern fn podtest_has_disk_space(fd: c_int) c_int;

pub fn run(init: std.process.Init, config: core.Config, journal: janitor.Journal, client: podman.Client, signals: c_int, once: bool, is_lua: bool) !void {
    const format: [:0]const u8 = if (is_lua) "scripted_lua" else "standard";
    const lua_command = if (is_lua) (if (lua_built) try lua.sandboxCommand(init) else return error.LuaWorkerNotBuilt) else null;
    var service = try Service.open(init, config.state_dir, config.invoker_id);
    defer service.close();
    try service.cleanInterruptedInputs();
    const io = init.io;
    service.state.createDir(io, "standard-runs", .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
    try phase3.sync(service.state);
    const outputs = try service.state.openDir(io, "standard-runs", .{ .iterate = true, .follow_symlinks = false });
    defer outputs.close(io);
    const a = service.allocator;
    const invoker = try a.dupeSentinel(u8, config.invoker_id, 0);
    if (!job.validId(invoker)) return error.InvalidInvokerId;
    if (podtest_has_disk_space(service.state.handle) != 1) return error.InsufficientWorkerDisk;
    const images: executor.Images = .{
        .posix_sh = try imageId(init.environ_map.get("PODTEST_STANDARD_SH_IMAGE_ID")),
        .javascript = try imageId(init.environ_map.get("PODTEST_STANDARD_JS_IMAGE_ID")),
        .testlib = try imageId(init.environ_map.get("PODTEST_TESTLIB_IMAGE_ID")),
        .cpp23 = try imageId(init.environ_map.get("PODTEST_STANDARD_CPP23_IMAGE_ID")),
        .python314 = try imageId(init.environ_map.get("PODTEST_STANDARD_PYTHON314_IMAGE_ID")),
    };
    if (images.posix_sh == null and images.javascript == null and images.cpp23 == null and images.python314 == null) return error.StandardImagesNotConfigured;
    // Backend currently schedules by execution format, so a persistent worker
    // has to support the baseline languages published as Standard v1.
    if (is_lua and images.posix_sh == null) return error.StandardImagesNotConfigured;
    if (!is_lua and !once and (images.posix_sh == null or images.javascript == null)) return error.StandardImagesNotConfigured;
    const buffer = try a.alloc(u8, 128 << 10);
    const Info = struct { host: struct { security: struct { rootless: bool } } };
    const info = try std.json.parseFromSliceLeaky(Info, a, try client.info(buffer), .{ .ignore_unknown_fields = true });
    if (!info.host.security.rootless) return error.RootlessRequired;
    if (images.posix_sh) |image| try validateImage(a, client, image, buffer);
    if (images.javascript) |image| try validateImage(a, client, image, buffer);
    if (images.testlib) |image| try validateImage(a, client, image, buffer);
    if (images.cpp23) |image| try validateImage(a, client, image, buffer);
    if (images.python314) |image| try validateImage(a, client, image, buffer);

    var handler: Handler = .{ .service = service, .journal = journal, .client = client, .signals = signals, .outputs = outputs, .images = images, .timeout = config.run_timeout_seconds, .lua_command = lua_command };
    // A previous process may have received the JetStream ACK or the terminal
    // Report ACK without recording the corresponding local progress.
    while (try handler.recover()) {
        if (once or stopping(signals)) return;
    }
    const url = init.environ_map.get("PODTEST_NATS_URL") orelse return error.MissingNatsUrl;
    const connection = try nats.Client.connect(init.gpa, io, url, try queueOptions(init, url, is_lua));
    defer connection.deinit();
    var js = try nats.jetstream.JetStream.init(connection, .{});
    var consumer = try Consumer.bind(&js, "PODTEST_JUDGING", if (is_lua) "podtest-scripted-lua" else "podtest-standard", if (is_lua) "podtest.judging.lua.v1" else "podtest.judging.jobs.v1");
    defer service.heartbeat() catch |err| std.log.warn("withdrawing Standard capacity: {s}", .{@errorName(err)});
    var heartbeat_at: i128 = 0;
    while (!stopping(signals)) {
        if (podtest_has_disk_space(service.state.handle) != 1) return error.InsufficientWorkerDisk;
        const stamp = phase3.now(io).monotonic_ns;
        if (heartbeat_at == 0 or stamp >= heartbeat_at) {
            try service.channel.heartbeat(invoker, 1, 0, format);
            heartbeat_at = stamp + 5 * std.time.ns_per_s;
        }
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        handler.service.allocator = arena.allocator();
        const outcome = try consumer.step(init.gpa, io, .{ .free_slots = 1, .podman_available = true, .disk_available = true }, &handler);
        if (outcome == .started) {
            if (once or stopping(signals)) return;
            // Execution is serial, so no resources owned by this process are
            // live here. Sweep under the same instance lock before pulling.
            var idle_journal = journal;
            idle_journal.epoch = "";
            const cleanup = idle_journal.sweep(init.gpa, client, signals) catch |err| switch (err) {
                error.ContainerSweepInterrupted => return,
                else => return err,
            };
            if (cleanup.rejected != 0 or cleanup.unresolved != 0) return error.ContainerRecoveryPending;
            heartbeat_at = 0;
        }
    }
}

fn queueOptions(init: std.process.Init, url: []const u8, is_lua: bool) !nats.Options {
    const profile = init.environ_map.get("PODTEST_NATS_PROFILE") orelse return .{};
    if (profile.len == 0) return .{};
    if (!std.mem.eql(u8, profile, "protected")) return error.UnknownNatsProfile;
    const prefix = "tls://";
    if (!std.mem.startsWith(u8, url, prefix) or std.mem.indexOfAny(u8, url[prefix.len..], "@,/?# \t\r\n") != null)
        return error.InvalidProtectedNatsUrl;
    const ca = init.environ_map.get("PODTEST_NATS_CA") orelse return error.MissingNatsCA;
    const seed = init.environ_map.get("PODTEST_NATS_CONSUMER_SEED") orelse return error.MissingNatsSeed;
    if (!std.fs.path.isAbsolute(ca) or !std.fs.path.isAbsolute(seed)) return error.InvalidNatsCredentialPath;
    return .{
        .tls_required = true,
        .tls_handshake_first = true,
        .tls_ca_file = ca,
        .nkey_seed_file = seed,
        .discover_servers = false,
        .inbox_prefix = if (is_lua) "_INBOX.podtest.lua" else "_INBOX.podtest.standard",
    };
}

const Handler = struct {
    service: Service,
    journal: janitor.Journal,
    client: podman.Client,
    signals: c_int,
    outputs: std.Io.Dir,
    images: executor.Images,
    timeout: u32,
    lua_command: ?[*:null]?[*:0]const u8,
    token: [32]u8 = undefined,

    pub fn claim(self: *Handler, assignment: job.Job) !delivery.Claim {
        if ((assignment.execution_format == .scripted_lua) != (self.lua_command != null)) return .retry;
        const grant = self.service.pinAssigned(assignment, self.journal.epoch) catch |err| switch (err) {
            error.ControlRetry => return .retry,
            error.LeaseInactive => return .stale,
            else => return err,
        };
        self.token = grant.token;
        return .{ .granted = .{ .fencing_token = &self.token, .expires_unix = grant.expires } };
    }

    pub fn persist(self: *Handler, assignment: job.Job, _: delivery.Lease) !void {
        // Claim already fsynced the intent and grant. Do not ACK until the
        // original execution deadline is durable as well.
        const dir = try self.openRun(assignment.run_id);
        defer dir.close(self.service.io);
        try Deadline.persist(self.service.io, dir, self.timeout);
    }

    pub fn start(self: *Handler, assignment: job.Job, _: delivery.Lease) !void {
        // The assignment itself occupies the sole Backend slot. Even if the
        // capacity withdrawal times out, handle the already-ACKed job.
        self.service.heartbeat() catch |err| std.log.warn("withdrawing Standard capacity: {s}", .{@errorName(err)});
        try self.executeWithRetry(assignment);
    }

    fn executeWithRetry(self: *Handler, assignment: job.Job) !void {
        // Keep an unresolved durable report for the next process rather than
        // blocking the sole slot indefinitely while the control plane is down.
        const retry_budget = 30 * std.time.ns_per_s;
        var first_failure: ?i128 = null;
        while (!stopping(self.signals)) {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            var attempt = self.*;
            attempt.service.allocator = arena.allocator();
            attempt.execute(assignment) catch |err| switch (err) {
                error.ControlRetry => {
                    // Don't pull a second job while this one has durable state
                    // to finish. Reopen it without moving its deadline.
                    const now = std.Io.Clock.boot.now(self.service.io).nanoseconds;
                    if (first_failure) |first| {
                        if (now - first >= retry_budget) return err;
                    } else first_failure = now;
                    try std.Io.sleep(self.service.io, .fromMilliseconds(500), .awake);
                    continue;
                },
                error.LeaseInactive, error.LeaseExpired => return,
                error.WorkerStopping => return,
                else => return err,
            };
            return;
        }
    }

    fn recover(self: *Handler) !bool {
        const io = self.service.io;
        const intents = try self.service.state.openDir(io, "claim-intents", .{ .iterate = true, .follow_symlinks = false });
        defer intents.close(io);
        var it = intents.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "pin-")) continue;
            const run_id = entry.name[4..];
            if (!job.validId(run_id)) return error.ClaimIntentMismatch;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            var worker = self.*;
            worker.service.allocator = arena.allocator();
            const record = try worker.service.loadClaim(run_id);
            if ((record.job.execution_format == .scripted_lua) != (self.lua_command != null)) continue;
            if (try worker.hasMarker(run_id, "done")) continue;
            if (try worker.hasMarker(run_id, "lease-ended")) continue;
            try worker.executeWithRetry(record.job);
            return true;
        }
        return false;
    }

    fn hasMarker(self: Handler, run_id: []const u8, marker: []const u8) !bool {
        const path = try std.fmt.allocPrint(self.service.allocator, "{s}/{s}", .{ run_id, marker });
        return exists(self.service.io, self.outputs, path);
    }

    fn openRun(self: Handler, run_id: []const u8) !std.Io.Dir {
        const io = self.service.io;
        self.outputs.createDir(io, run_id, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
        try phase3.sync(self.outputs);
        return self.outputs.openDir(io, run_id, .{ .iterate = true, .follow_symlinks = false });
    }

    fn execute(self: *Handler, assignment: job.Job) !void {
        const svc = self.service;
        const io = svc.io;
        const a = svc.allocator;
        const run_id = assignment.run_id;
        if (stopping(self.signals)) return error.WorkerStopping;
        const dir = try self.openRun(run_id);
        defer dir.close(io);
        if (try exists(io, dir, "done") or try exists(io, dir, "lease-ended")) return;
        self.executeRun(assignment, dir) catch |err| switch (err) {
            error.LeaseInactive, error.LeaseExpired => {
                const cleanup = try self.journal.sweepRun(a, self.client, self.signals, run_id);
                if (cleanup.rejected != 0 or cleanup.unresolved != 0) return error.ContainerRecoveryPending;
                try mark(io, dir, "lease-ended");
            },
            else => return err,
        };
    }

    fn executeRun(self: *Handler, assignment: job.Job, dir: std.Io.Dir) !void {
        const svc = self.service;
        const io = svc.io;
        const a = svc.allocator;
        const run_id = assignment.run_id;
        var box = try Outbox.open(io, svc.root, 64 << 20);
        defer box.close();
        if (try exists(io, dir, "cancel-first")) {
            const ticket = try svc.loadTicket(run_id);
            try self.reportTerminal(dir, &box, ticket, run_id, "cancel-first", .cancelled);
        } else if (try exists(io, dir, "timeout-first")) {
            const ticket = try svc.loadTicket(run_id);
            try self.reportTerminal(dir, &box, ticket, run_id, "timeout-first", .timeout);
        } else if (try exists(io, dir, "error-first")) {
            const ticket = try svc.loadTicket(run_id);
            try self.reportTerminal(dir, &box, ticket, run_id, "error-first", .infrastructure_error);
        } else if (try exists(io, dir, "report-ready")) {
            try box.flushRun(a, run_id, svc.channel);
        } else {
            const record = try svc.loadClaim(run_id);
            const grant = try svc.pinAssigned(assignment, record.epoch);
            const ticket = try svc.loadTicket(run_id);
            var control = try Supervisor.init(self.*, ticket, run_id, grant.expires, try Deadline.load(io, dir));
            self.executeAssigned(assignment, dir, &box, record, ticket, &control) catch |err| {
                const terminal: struct { marker: []const u8, result: rpc.ResultEvent.Result } = switch (err) {
                    error.RunCancellationRequested => .{ .marker = "cancel-first", .result = .cancelled },
                    error.StandardRunTimeout => .{ .marker = "timeout-first", .result = .timeout },
                    error.JobInputUnavailable => .{ .marker = "error-first", .result = .infrastructure_error },
                    else => return err,
                };
                try self.reportTerminal(dir, &box, ticket, run_id, terminal.marker, terminal.result);
            };
        }
        try mark(io, dir, "done");
        try box.compact(a);
    }

    fn reportTerminal(self: *Handler, dir: std.Io.Dir, box: *Outbox, ticket: Service.Ticket, run_id: []const u8, marker: []const u8, result: rpc.ResultEvent.Result) !void {
        const svc = self.service;
        const a = svc.allocator;
        const ordinal = try persistOrdinal(svc.io, dir, box, a, run_id, marker, 1);
        const cleanup = try self.journal.sweepRun(a, self.client, self.signals, run_id);
        if (cleanup.rejected != 0 or cleanup.unresolved != 0) return error.ContainerRecoveryPending;
        var event: rpc.ResultEvent = .{
            .identity = .{ .invoker = try a.dupeSentinel(u8, ticket.invoker_id, 0), .epoch = try a.dupeSentinel(u8, ticket.epoch, 0), .attempt = try a.dupeSentinel(u8, ticket.attempt_id, 0), .run = try a.dupeSentinel(u8, run_id, 0), .token = ticket.token },
            .submission = try a.dupeSentinel(u8, ticket.submission_id, 0),
            .timestamp_ms = @intCast(std.Io.Clock.real.now(svc.io).toMilliseconds()),
            .result = result,
        };
        _ = try box.enqueueAt(a, run_id, ordinal, &event);
        try box.flushRun(a, run_id, svc.channel);
    }

    fn executeAssigned(self: *Handler, assignment: job.Job, dir: std.Io.Dir, box: *Outbox, record: Service.ClaimIntent, ticket: Service.Ticket, control: *Supervisor) !void {
        const svc = self.service;
        const io = svc.io;
        const a = svc.allocator;
        const run_id = assignment.run_id;
        const submission = try a.dupeSentinel(u8, ticket.submission_id, 0);
        // Once final reporting is committed locally, let its ordered
        // terminal event race the cancellation request at the Backend.
        const finalizing_marked = try exists(io, dir, "finalizing");
        control.finalizing = finalizing_marked or try exists(io, dir, "result-first");
        try control.checkpoint();
        if (!(try exists(io, dir, "execution/result.json"))) {
            var preparation = svc;
            preparation.options.execution_deadline_ns = control.timeout_at;
            preparation.prepare(assignment, record.epoch) catch |err| switch (err) {
                error.ArtifactHttpRejected, error.ArtifactTimeout, error.ArtifactTransientFailure, error.ArtifactSizeMismatch, error.ArtifactDigestMismatch => {
                    try control.checkpoint();
                    std.log.warn("input preparation failed for run {s}: {s}", .{ run_id, @errorName(err) });
                    return error.JobInputUnavailable;
                },
                else => return err,
            };
            // An interrupted executor cannot have produced artifact intents
            // until result.json exists. Its private output can be rebuilt.
            try dir.deleteTree(io, "execution");
            try dir.createDir(io, "execution", .fromMode(0o700));
            try phase3.sync(dir);
            const execution = try dir.openDir(io, "execution", .{ .iterate = true, .follow_symlinks = false });
            defer execution.close(io);
            const workspace_path = try std.fmt.allocPrint(a, "workspaces/{s}", .{run_id});
            const workspace = try svc.state.openDir(io, workspace_path, .{ .follow_symlinks = false });
            defer workspace.close(io);
            try control.checkpoint();
            if (!(try exists(io, dir, "progress-enabled"))) try mark(io, dir, "progress-enabled");
            var progress: LiveProgress = .{ .box = box, .allocator = a, .control = control, .submission = submission };
            try progress.emit(.run_started, null);
            const cancellation: podman.Cancellation = .{ .check = Supervisor.cancelled, .context = control };
            if (lua_built and assignment.execution_format == .scripted_lua) {
                var scripted: lua.Run = .{
                    .a = a,
                    .workspace = .{ .io = io, .dir = workspace },
                    .client = self.client,
                    .journal = self.journal,
                    .image = self.images.posix_sh.?,
                    .run_id = run_id,
                    .cancellation = cancellation,
                };
                // Leave time for cleanup and fenced reporting after the sandbox exits.
                const timeout_seconds: u32 = @min(self.timeout, 300);
                scripted.execute(execution, self.lua_command.?, timeout_seconds * 900) catch |err| return control.failure orelse err;
            } else {
                executor.runSelected(a, io, self.client, workspace, execution, self.images, assignment.language, cancellation, .{ .journal = self.journal, .run_id = run_id }, .{ .context = &progress, .emit = LiveProgress.observe }) catch |err| return control.failure orelse err;
            }
        }
        try control.checkpoint();
        if (!finalizing_marked) try mark(io, dir, "finalizing");
        control.finalizing = true;
        const first = try resultOrdinal(io, dir, box, a, run_id);
        const is_lua = assignment.execution_format == .scripted_lua;
        const log_path = try std.fs.path.join(a, &.{ svc.root, "standard-runs", run_id, "execution", if (is_lua) "runner.log" else "build.log" });
        try svc.stage(run_id, run_id, if (is_lua) "runner_log" else "build_log", log_path);
        var uploads = try Journal.open(io, try std.fs.path.join(a, &.{ svc.root, "upload-journal" }));
        defer uploads.close();
        const pending = try uploads.load(a, run_id);
        defer pending.deinit();
        try svc.recordArtifact(&uploads, box, pending.value);
        const result_bytes = try dir.readFileAlloc(io, "execution/result.json", a, .limited(256 << 10));
        const result = try std.json.parseFromSliceLeaky(Result, a, result_bytes, .{});
        try report.enqueue(box, a, &uploads, pending.value, &.{run_id}, submission, @intCast(std.Io.Clock.real.now(io).toMilliseconds()), first, result);
        try mark(io, dir, "report-ready");
        try box.flushRun(a, run_id, control);
    }
};

// The executor restarts from its first step if it has no durable result. Its
// progress markers own the same ordinals on replay for this pinned task.
const LiveProgress = struct {
    box: *Outbox,
    allocator: std.mem.Allocator,
    control: *Supervisor,
    submission: [:0]const u8,
    ordinal: u64 = 1,

    fn emit(self: *LiveProgress, kind: rpc.ProgressEvent.Kind, test_id: ?[:0]const u8) !void {
        const run_id = std.mem.span(self.control.identity.run);
        var event: rpc.ProgressEvent = .{
            .identity = self.control.identity,
            .submission = self.submission,
            .timestamp_ms = @intCast(std.Io.Clock.real.now(self.control.io).toMilliseconds()),
            .kind = kind,
            .test_id = test_id,
        };
        _ = try self.box.enqueueAt(self.allocator, run_id, self.ordinal, &event);
        self.box.flushRun(self.allocator, run_id, self.control) catch |err| switch (err) {
            error.ControlRetry => {}, // The event is durable; later flushes preserve order.
            else => return err,
        };
        self.ordinal += 1;
    }

    fn observe(context: *anyopaque, event: executor.Progress.Event) !void {
        const self: *LiveProgress = @ptrCast(@alignCast(context));
        switch (event) {
            .build_started => try self.emit(.build_started, null),
            .build_finished => try self.emit(.build_finished, null),
            .test_started => |id| try self.emit(.test_started, try self.allocator.dupeSentinel(u8, id, 0)),
        }
    }
};

fn resultOrdinal(io: std.Io, dir: std.Io.Dir, box: *Outbox, allocator: std.mem.Allocator, run_id: []const u8) !u64 {
    // Older runs start with the build artifact at ordinal 1.
    if (!(try exists(io, dir, "progress-enabled"))) return 2;
    return persistOrdinal(io, dir, box, allocator, run_id, "result-first", 2);
}

fn persistOrdinal(io: std.Io, dir: std.Io.Dir, box: *Outbox, allocator: std.mem.Allocator, run_id: []const u8, name: []const u8, offset: u64) !u64 {
    const saved = dir.readFileAlloc(io, name, allocator, .limited(32)) catch |err| switch (err) {
        error.FileNotFound => {
            const first = try std.math.add(u64, try box.lastRunOrdinal(allocator, run_id), offset);
            var file = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600) });
            defer file.deinit(io);
            var buffer: [32]u8 = undefined;
            try file.file.writeStreamingAll(io, try std.fmt.bufPrint(&buffer, "{d}", .{first}));
            try file.file.sync(io);
            try file.link(io);
            try phase3.sync(dir);
            return first;
        },
        else => return err,
    };
    defer allocator.free(saved);
    try phase3.sync(dir);
    return std.fmt.parseInt(u64, saved, 10);
}

const Supervisor = struct {
    io: std.Io,
    channel: rpc.Channel,
    identity: rpc.Identity,
    guard: lease.Guard,
    signals: c_int,
    timeout_at: i128,
    renew_at: i128,
    failure: ?anyerror = null,
    finalizing: bool = false,

    fn init(worker: Handler, ticket: Service.Ticket, run_id: []const u8, expires: i64, timeout_at: i128) !Supervisor {
        const a = worker.service.allocator;
        const now = phase3.now(worker.service.io);
        // Keep the guard's token in separately owned storage across return by value.
        const token = try a.dupe(u8, &ticket.token);
        return .{
            .io = worker.service.io,
            .channel = worker.service.channel,
            .identity = .{ .invoker = try a.dupeSentinel(u8, ticket.invoker_id, 0), .epoch = try a.dupeSentinel(u8, ticket.epoch, 0), .attempt = try a.dupeSentinel(u8, ticket.attempt_id, 0), .run = try a.dupeSentinel(u8, run_id, 0), .token = ticket.token },
            .guard = try lease.Guard.init(.{ .invoker_id = ticket.invoker_id, .process_epoch = ticket.epoch, .attempt_id = ticket.attempt_id, .run_id = run_id, .token = token }, expires, now),
            .signals = worker.signals,
            .timeout_at = timeout_at,
            .renew_at = now.monotonic_ns,
        };
    }

    fn checkpoint(self: *Supervisor) !void {
        const now = phase3.now(self.io);
        if (stopping(self.signals)) return error.WorkerStopping;
        if (!self.guard.active(now)) return error.LeaseInactive;
        if (!self.finalizing and std.Io.Clock.boot.now(self.io).nanoseconds >= self.timeout_at) return error.StandardRunTimeout;
        const margin = 15 * std.time.ns_per_s;
        if (now.monotonic_ns < self.renew_at and self.guard.deadline_ns - now.monotonic_ns > margin) return;
        if (self.guard.deadline_ns - now.monotonic_ns <= margin) return error.LeaseInactive;
        const remaining = self.guard.deadline_ns - now.monotonic_ns - margin;
        const until_timeout = if (self.finalizing) remaining else @min(remaining, self.timeout_at - std.Io.Clock.boot.now(self.io).nanoseconds);
        const timeout_ms: u32 = @intCast(@min(1000, @divFloor(@max(0, until_timeout), std.time.ns_per_ms)));
        if (timeout_ms == 0) return if (until_timeout == remaining) error.LeaseInactive else error.StandardRunTimeout;
        const renewed = self.channel.renewWithin(&self.identity, timeout_ms) catch |err| switch (err) {
            error.ControlRetry => {
                const received = phase3.now(self.io);
                if (!self.guard.active(received) or self.guard.deadline_ns - received.monotonic_ns <= margin) return error.LeaseInactive;
                if (!self.finalizing and std.Io.Clock.boot.now(self.io).nanoseconds >= self.timeout_at) return error.StandardRunTimeout;
                self.renew_at = received.monotonic_ns + 500 * std.time.ns_per_ms;
                return;
            },
            else => return err,
        };
        const received = phase3.now(self.io);
        if (!self.guard.active(received)) return error.LeaseInactive;
        if (renewed.cancel_requested != 0 and !self.finalizing) return error.RunCancellationRequested;
        const expires = renewed.expires;
        if (expires > self.guard.expires_unix) try self.guard.renew(self.guard.identity, expires, received);
        if (expires < self.guard.expires_unix or self.guard.deadline_ns - received.monotonic_ns <= 15 * std.time.ns_per_s) return error.LeaseInactive;
        if (!self.finalizing and std.Io.Clock.boot.now(self.io).nanoseconds >= self.timeout_at) return error.StandardRunTimeout;
        if (stopping(self.signals)) return error.WorkerStopping;
        self.renew_at = now.monotonic_ns + 5 * std.time.ns_per_s;
    }

    fn cancelled(context: *anyopaque) bool {
        const self: *Supervisor = @ptrCast(@alignCast(context));
        if (self.failure != null) return true;
        self.checkpoint() catch |err| {
            self.failure = err;
            return true;
        };
        return false;
    }

    pub fn report(self: *Supervisor, wire: []const u8) !void {
        try self.checkpoint();
        if (self.finalizing) return self.channel.report(wire);
        const remaining = self.timeout_at - std.Io.Clock.boot.now(self.io).nanoseconds;
        const ms = @divFloor(remaining, std.time.ns_per_ms);
        if (ms <= 0) return error.StandardRunTimeout;
        try self.channel.reportWithin(wire, @intCast(@min(ms, 1000)));
    }
};

const Deadline = struct {
    boot: [36]u8,
    at: i128,

    fn bootId(io: std.Io) ![36]u8 {
        const file = try std.Io.Dir.openFileAbsolute(io, "/proc/sys/kernel/random/boot_id", .{});
        defer file.close(io);
        var id: [36]u8 = undefined;
        if (try file.readPositionalAll(io, &id, 0) != id.len) return error.InvalidBootId;
        return id;
    }

    fn persist(io: std.Io, dir: std.Io.Dir, seconds: u32) !void {
        if (!try exists(io, dir, "deadline")) {
            const value: Deadline = .{
                .boot = try bootId(io),
                .at = std.Io.Clock.boot.now(io).nanoseconds + @as(i128, seconds) * std.time.ns_per_s,
            };
            var file = try dir.createFileAtomic(io, "deadline", .{ .permissions = .fromMode(0o600) });
            defer file.deinit(io);
            var buffer: [96]u8 = undefined;
            try file.file.writeStreamingAll(io, try std.fmt.bufPrint(&buffer, "{s}\n{d}", .{ value.boot, value.at }));
            try file.file.sync(io);
            try file.link(io);
        }
        try phase3.sync(dir);
    }

    fn load(io: std.Io, dir: std.Io.Dir) !i128 {
        const file = dir.openFile(io, "deadline", .{ .allow_directory = false, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return 0, // A pre-upgrade claim never gets a fresh budget.
            else => return err,
        };
        defer file.close(io);
        var bytes: [96]u8 = undefined;
        const len = try file.readPositionalAll(io, &bytes, 0);
        return decode(bytes[0..len], try bootId(io));
    }

    fn decode(bytes: []const u8, boot: [36]u8) !i128 {
        if (bytes.len <= boot.len + 1 or bytes[boot.len] != '\n') return error.InvalidRunDeadline;
        const at = try std.fmt.parseInt(i128, bytes[boot.len + 1 ..], 10);
        if (at <= 0) return error.InvalidRunDeadline;
        return if (std.mem.eql(u8, &boot, bytes[0..boot.len])) at else 0;
    }
};

test "restart preserves the execution deadline and reboot expires it" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try std.testing.expectEqual(@as(i128, 0), try Deadline.load(io, temp.dir));
    try Deadline.persist(io, temp.dir, 30);
    const original = try Deadline.load(io, temp.dir);
    try std.testing.expect(original > std.Io.Clock.boot.now(io).nanoseconds);
    try Deadline.persist(io, temp.dir, 300);
    try std.testing.expectEqual(original, try Deadline.load(io, temp.dir));
    try std.testing.expectEqual(@as(i128, 0), try Deadline.decode("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n123", @splat('b')));
}

fn exists(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    const file = dir.openFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidStandardState;
    return true;
}

fn mark(io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
    var file = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.sync(io);
    try file.link(io);
    try phase3.sync(dir);
}

fn imageId(value: ?[]const u8) !?podman.Id {
    const id = value orelse return null;
    if (id.len != 64) return error.InvalidStandardImageId;
    for (id) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return error.InvalidStandardImageId;
    return id[0..64].*;
}

fn validateImage(a: std.mem.Allocator, client: podman.Client, image: podman.Id, buffer: []u8) !void {
    const Image = struct { Config: struct { OnBuild: ?[][]const u8 = null } };
    const metadata = try std.json.parseFromSliceLeaky(Image, a, try client.inspectImage(image, buffer), .{ .ignore_unknown_fields = true });
    if (metadata.Config.OnBuild) |triggers| if (triggers.len != 0) return error.UnsupportedImageOnBuild;
}

fn stopping(fd: c_int) bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, fds.len, 0) != 0;
}
