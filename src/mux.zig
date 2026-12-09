const std = @import("std");
const term = @import("term.zig");
const repo = @import("repo.zig");
const tmux = @import("tmux.zig");
const rex = @import("rex.zig");

/// The terminal multiplexers git-session can drive.
pub const Kind = enum {
    tmux,
    rex,

    /// Parses a `multiplexer` config value (case-insensitive).
    pub fn parse(value: []const u8) ?Kind {
        if (std.ascii.eqlIgnoreCase(value, "tmux")) return .tmux;
        if (std.ascii.eqlIgnoreCase(value, "rex")) return .rex;
        return null;
    }

    /// Human-readable backend name used in messages ("tmux" / "Rex").
    pub fn displayName(self: Kind) []const u8 {
        return switch (self) {
            .tmux => "tmux",
            .rex => "Rex",
        };
    }
};

/// Picks the backend. An explicit `configured` value (the `multiplexer`
/// key of config.toml) always wins. Without one, Rex is auto-detected
/// when git-session runs in a Rex terminal (`REX_BLOCK` set) that is
/// not also inside tmux (`TMUX` unset); otherwise tmux, the default.
pub fn chooseKind(configured: ?[]const u8, rex_block_env: ?[]const u8, tmux_env: ?[]const u8) error{UnknownMultiplexer}!Kind {
    if (configured) |value| return Kind.parse(value) orelse error.UnknownMultiplexer;
    const in_rex = if (rex_block_env) |v| v.len > 0 else false;
    if (in_rex and tmux_env == null) return .rex;
    return .tmux;
}

/// Convenience wrapper around `chooseKind` that reads the Rex and tmux
/// environment variables from `env`.
pub fn chooseKindFromEnv(configured: ?[]const u8, env: *const std.process.Environ.Map) error{UnknownMultiplexer}!Kind {
    return chooseKind(configured, env.get(rex.block_env_var), env.get("TMUX"));
}

/// A selected multiplexer backend. The `tmux` arm forwards to the
/// functions in `tmux.zig` unchanged; the `rex` arm to `rex.zig`.
///
/// Methods that only make sense for tmux's client model (client name,
/// pop-ups, status-line notifications) return `null` / do nothing for
/// Rex: Rex does not report which session the app is showing, so the TUI
/// never takes its "user switched away" path with that backend.
pub const Mux = union(Kind) {
    tmux,
    rex: rex.Rex,

    /// Selects the backend from `configured` and the environment, and
    /// resolves the `rex` CLI when Rex is chosen. Call `deinit` with the
    /// same allocator.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, configured: ?[]const u8) !Mux {
        return switch (try chooseKindFromEnv(configured, env)) {
            .tmux => .tmux,
            .rex => .{ .rex = .{ .bin = try rex.findBinary(allocator, io, env) } },
        };
    }

    /// Like `init`, but prints a clear message and exits the process
    /// (status 1) when the backend cannot be set up.
    pub fn initOrExit(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, configured: ?[]const u8) Mux {
        return init(allocator, io, env, configured) catch |err| {
            switch (err) {
                error.UnknownMultiplexer => term.eprint(
                    io,
                    "Error: unknown multiplexer \"{s}\" in ~/.config/git-session/config.toml. Use \"tmux\" or \"rex\".\n",
                    .{configured orelse ""},
                ),
                error.RexNotFound => term.eprint(
                    io,
                    "Error: the `rex` command was not found on PATH or in $REX_BIN_DIR.\n" ++
                        "Rex (macOS app, public beta) only puts `rex` on PATH in its own terminals.\n" ++
                        "Run git-session from a Rex terminal, or link the CLI shipped in the Rex app into a directory on your PATH.\n" ++
                        "To use tmux instead, pass --multiplexer tmux or set multiplexer = \"tmux\" in ~/.config/git-session/config.toml.\n",
                    .{},
                ),
                else => term.eprint(io, "Error: could not set up the terminal multiplexer: {any}\n", .{err}),
            }
            std.process.exit(1);
        };
    }

    /// Frees the resolved `rex` path (nothing to free for tmux).
    pub fn deinit(self: Mux, allocator: std.mem.Allocator) void {
        switch (self) {
            .tmux => {},
            .rex => |r| allocator.free(r.bin),
        }
    }

    /// Exits with status 4 and a clear message when the backend's server
    /// cannot be reached. A no-op for tmux, whose commands already
    /// tolerate a missing server.
    pub fn ensureReadyOrExit(self: Mux, allocator: std.mem.Allocator, io: std.Io) void {
        switch (self) {
            .tmux => {},
            .rex => |r| r.ensureServerRunning(allocator, io) catch |err| switch (err) {
                error.RexServerNotRunning => std.process.exit(rex.exit_server_unreachable),
                else => std.process.exit(1),
            },
        }
    }

    /// Human-readable backend name used in messages ("tmux" / "Rex").
    pub fn displayName(self: Mux) []const u8 {
        return Kind.displayName(self);
    }

    /// Generates the session name for a worktree. The caller owns it.
    pub fn sessionName(self: Mux, allocator: std.mem.Allocator, worktree: []const u8, branch: []const u8, repo_name: []const u8) ![]u8 {
        return switch (self) {
            .tmux => tmux.tmuxSessionName(allocator, worktree, branch, repo_name),
            .rex => rex.sessionLabel(allocator, worktree, branch, repo_name),
        };
    }

    /// Returns `true` when a session named `name` exists; `false` on any
    /// error (e.g. no server running).
    pub fn sessionExists(self: Mux, allocator: std.mem.Allocator, io: std.Io, name: []const u8) bool {
        return switch (self) {
            .tmux => tmux.tmuxSessionExists(allocator, io, name),
            .rex => |r| r.sessionExists(allocator, io, name),
        };
    }

    /// Returns the name the backend stores for the session git-session
    /// would name `name`. tmux rewrites `.` and `:` to `_`, so an existing
    /// session has to be targeted by the rewritten name; Rex stores labels
    /// verbatim.
    /// The returned slice is heap-allocated; the caller must free it with
    /// `allocator.free`.
    pub fn storedSessionName(self: Mux, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return switch (self) {
            .tmux => tmux.tmuxStoredSessionName(allocator, name),
            .rex => allocator.dupe(u8, name),
        };
    }

    /// Creates the session with one window per `windows` entry, typing
    /// each window's commands for `mode` (see `WindowConfig.commandsFor`).
    /// Does nothing (besides printing a message) when it already exists.
    pub fn createSession(
        self: Mux,
        allocator: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        name: []const u8,
        worktree_path: []const u8,
        windows: []const repo.WindowConfig,
        mode: repo.SessionMode,
    ) !void {
        return switch (self) {
            .tmux => tmux.tmuxCreateSession(allocator, io, name, worktree_path, windows, mode),
            .rex => |r| r.createSession(allocator, io, env, name, worktree_path, windows, mode),
        };
    }

    /// Kills the session named `name` (with Rex: every session with that label).
    pub fn killSession(self: Mux, allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
        return switch (self) {
            .tmux => tmux.tmuxKillSession(allocator, io, name),
            .rex => |r| r.killSession(allocator, io, name),
        };
    }

    /// tmux: attaches, or switches the client when already inside tmux.
    /// Rex: asks the Rex app to show the session. When the app refuses,
    /// `failure_reason` (if given) receives rex's message, owned by the
    /// caller. tmux never sets it.
    pub fn attachOrSwitch(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8, failure_reason: ?*?[]u8) !void {
        return switch (self) {
            .tmux => tmux.tmuxAttachOrSwitch(allocator, io, env, name),
            .rex => |r| r.attachOrSwitch(allocator, io, env, name, failure_reason),
        };
    }

    /// Moves the user off `name` before it is torn down, when they are
    /// in it. Best-effort.
    pub fn switchAwayIfCurrent(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) void {
        switch (self) {
            .tmux => tmux.tmuxSwitchAwayIfCurrent(allocator, io, env, name),
            .rex => |r| r.switchAwayIfCurrent(allocator, io, env, name),
        }
    }

    /// Sends Ctrl-C then `exit` to every pane/block of the session so
    /// programs release the worktree directory. Best-effort.
    pub fn stopPanes(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) void {
        switch (self) {
            .tmux => tmux.tmuxSendExitToAllPanes(allocator, io, name),
            .rex => |r| r.stopPanes(allocator, io, env, name),
        }
    }

    /// Waits briefly (~500 ms at most) for the panes signalled by
    /// `stopPanes` to exit.
    pub fn waitForPanesToExit(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) void {
        switch (self) {
            .tmux => {
                var attempts: u8 = 0;
                while (attempts < 10) : (attempts += 1) {
                    if (!tmux.tmuxSessionExists(allocator, io, name)) break;
                    io.sleep(.fromMilliseconds(50), .awake) catch {};
                }
            },
            .rex => |r| r.waitForPanesToExit(allocator, io, env, name),
        }
    }

    /// Whether git-session runs inside this multiplexer.
    pub fn isInside(self: Mux, env: *const std.process.Environ.Map) bool {
        return switch (self) {
            .tmux => tmux.isInsideTmux(env),
            .rex => rex.currentBlock(env) != null,
        };
    }

    /// Returns whether git-session is running inside the session named `name`:
    /// - `false` when not inside this multiplexer, or inside a different session.
    /// - `true` when running inside `name`.
    /// - `null` when inside this multiplexer (`TMUX` or non-empty `REX_BLOCK`
    ///   is set) but the current session cannot be determined.
    pub fn isCurrentSession(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) ?bool {
        return switch (self) {
            .tmux => {
                if (!tmux.isInsideTmux(env)) return false;
                const current = tmux.tmuxGetCurrentSession(allocator, io, env) orelse return null;
                defer allocator.free(current);
                return tmux.sessionNameMatches(current, name);
            },
            .rex => |r| {
                // Skip `rex ls` and `rex block ls` subprocesses when REX_BLOCK is unset or empty.
                const own_block = rex.currentBlock(env) orelse return false;
                const sessions = r.listSessions(allocator, io) catch return null;
                defer rex.freeSessions(allocator, sessions);
                return r.sessionLabelContainsBlock(allocator, io, sessions, name, own_block) catch null;
            },
        };
    }

    /// tmux client tty of this process; always `null` for Rex.
    pub fn clientName(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
        return switch (self) {
            .tmux => tmux.tmuxGetClientName(allocator, io, env),
            .rex => null,
        };
    }

    /// Session the given tmux client is viewing; always `null` for Rex.
    pub fn clientSession(self: Mux, allocator: std.mem.Allocator, io: std.Io, client_name: []const u8) ?[]const u8 {
        return switch (self) {
            .tmux => tmux.tmuxGetClientSession(allocator, io, client_name),
            .rex => null,
        };
    }

    /// Current tmux session of this process; always `null` for Rex.
    pub fn currentSession(self: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
        return switch (self) {
            .tmux => tmux.tmuxGetCurrentSession(allocator, io, env),
            .rex => null,
        };
    }

    /// tmux pop-up offering to switch to `name`; a no-op for Rex.
    pub fn displayPopup(self: Mux, allocator: std.mem.Allocator, io: std.Io, name: []const u8, client_name: ?[]const u8) void {
        switch (self) {
            .tmux => tmux.tmuxDisplayPopup(allocator, io, name, client_name),
            .rex => {},
        }
    }

    /// tmux status-line notification; a no-op for Rex.
    pub fn notify(self: Mux, allocator: std.mem.Allocator, io: std.Io, message: []const u8, delay_ms: u32, client_name: ?[]const u8) void {
        switch (self) {
            .tmux => tmux.tmuxNotify(allocator, io, message, delay_ms, client_name),
            .rex => {},
        }
    }
};

// ===========================================================================
// Cross-backend cleanup and lookup
//
// A worktree created while one backend was selected keeps its terminal
// session there even after the user switches backends. Removal therefore
// cleans up both backends, and the TUI session lists show where each
// worktree currently has a live session.
// ===========================================================================

/// Identifies a git-session session by what its terminal-session name is
/// derived from, so the name can be computed for any backend.
pub const SessionRef = struct {
    worktree: []const u8,
    branch: []const u8,
    repo_name: []const u8,
};

/// The active backend plus the other one when it is usable: tmux is always
/// tried (its commands fail quietly when tmux is missing), Rex only when
/// the `rex` CLI is found. Call `deinit` with the allocator given to `init`.
pub const Backends = struct {
    active: Mux,
    /// Owned by this struct (it may hold a resolved `rex` path).
    other: ?Mux = null,

    /// Resolves the non-active backend. Never fails: an unusable backend
    /// is simply left out.
    pub fn init(active: Mux, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Backends {
        const other: ?Mux = switch (active) {
            .rex => .tmux,
            .tmux => if (rex.findBinary(allocator, io, env)) |bin| Mux{ .rex = .{ .bin = bin } } else |_| null,
        };
        return .{ .active = active, .other = other };
    }

    /// Frees the resolved other backend; the active one is not owned.
    pub fn deinit(self: Backends, allocator: std.mem.Allocator) void {
        if (self.other) |o| o.deinit(allocator);
    }

    /// Returns the backends in order: active first.
    fn all(self: Backends) [2]?Mux {
        return .{ self.active, self.other };
    }

    /// Moves the user off the session in every backend they are in.
    pub fn switchAway(self: Backends, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, ref: SessionRef) void {
        for (self.all()) |maybe| {
            const m = maybe orelse continue;
            const name = m.sessionName(allocator, ref.worktree, ref.branch, ref.repo_name) catch continue;
            defer allocator.free(name);
            m.switchAwayIfCurrent(allocator, io, env, name);
        }
    }

    /// Asks programs in every backend's session to exit and waits briefly
    /// for them to release the worktree directory.
    pub fn stopAndWait(self: Backends, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, ref: SessionRef) void {
        for (self.all()) |maybe| {
            const m = maybe orelse continue;
            const name = m.sessionName(allocator, ref.worktree, ref.branch, ref.repo_name) catch continue;
            defer allocator.free(name);
            if (m.sessionExists(allocator, io, name)) {
                m.stopPanes(allocator, io, env, name);
                m.waitForPanesToExit(allocator, io, env, name);
            }
        }
    }

    /// Kills the session in every backend that has it. The backend this
    /// process runs inside goes last: killing that session may end
    /// git-session itself.
    pub fn killSessions(self: Backends, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, ref: SessionRef) void {
        for ([_]bool{ false, true }) |inside_pass| {
            for (self.all()) |maybe| {
                const m = maybe orelse continue;
                if (m.isInside(env) != inside_pass) continue;
                const name = m.sessionName(allocator, ref.worktree, ref.branch, ref.repo_name) catch continue;
                defer allocator.free(name);
                if (m.sessionExists(allocator, io, name)) {
                    m.killSession(allocator, io, name) catch {};
                }
            }
        }
    }
};

/// Where a worktree currently has a live terminal session.
pub const Presence = struct {
    tmux: bool = false,
    rex: bool = false,

    /// Suffix shown after the worktree name in TUI lists, e.g. " [tmux]".
    /// Empty when no session exists in any backend.
    pub fn tag(self: Presence) []const u8 {
        if (self.tmux and self.rex) return "  [tmux, Rex]";
        if (self.tmux) return "  [tmux]";
        if (self.rex) return "  [Rex]";
        return "";
    }
};

/// Snapshot of the live session names in every available backend, taken
/// with one listing per backend. Call `deinit` to free it.
pub const SessionIndex = struct {
    tmux_names: [][]u8 = &.{},
    /// Owned; free with `rex.freeSessions` (done by `deinit`).
    rex_sessions: []rex.SessionEntry = &.{},
    /// Used to leave out Rex sessions whose tabs were all closed (Rex keeps
    /// them, unlike tmux). `null` skips that check (unit tests).
    rex_cli: ?rex.Rex = null,

    /// Lists sessions in each of `backends`. A backend that cannot be
    /// queried (not installed, server down) contributes no names.
    pub fn load(backends: Backends, allocator: std.mem.Allocator, io: std.Io) SessionIndex {
        var index: SessionIndex = .{};
        for (backends.all()) |maybe| {
            const m = maybe orelse continue;
            switch (m) {
                .tmux => index.tmux_names = tmux.tmuxListSessionNames(allocator, io),
                .rex => |r| {
                    index.rex_sessions = r.listSessions(allocator, io) catch &.{};
                    index.rex_cli = r;
                },
            }
        }
        return index;
    }

    /// Frees every listed session.
    pub fn deinit(self: SessionIndex, allocator: std.mem.Allocator) void {
        rex.freeStrings(allocator, self.tmux_names);
        rex.freeSessions(allocator, self.rex_sessions);
    }

    /// Reports in which backends the session for `ref` is live. Returns an
    /// empty presence when its names cannot be computed. A matching Rex
    /// session with no tabs left does not count (one `rex` call per match).
    pub fn presence(self: SessionIndex, allocator: std.mem.Allocator, io: std.Io, ref: SessionRef) Presence {
        var p: Presence = .{};
        if (tmux.tmuxSessionName(allocator, ref.worktree, ref.branch, ref.repo_name)) |name| {
            defer allocator.free(name);
            for (self.tmux_names) |listed| {
                if (tmux.sessionNameMatches(listed, name)) p.tmux = true;
            }
        } else |_| {}
        if (rex.sessionLabel(allocator, ref.worktree, ref.branch, ref.repo_name)) |label| {
            defer allocator.free(label);
            for (self.rex_sessions) |s| {
                if (p.rex or !std.mem.eql(u8, s.label, label)) continue;
                p.rex = if (self.rex_cli) |r| r.sessionHasBlocks(allocator, io, s.session_id) else true;
            }
        } else |_| {}
        return p;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "Kind.parse accepts tmux and rex case-insensitively" {
    try testing.expectEqual(Kind.tmux, Kind.parse("tmux").?);
    try testing.expectEqual(Kind.rex, Kind.parse("rex").?);
    try testing.expectEqual(Kind.rex, Kind.parse("Rex").?);
    try testing.expect(Kind.parse("screen") == null);
    try testing.expect(Kind.parse("") == null);
}

test "chooseKind defaults to tmux" {
    try testing.expectEqual(Kind.tmux, try chooseKind(null, null, null));
}

test "chooseKind auto-detects Rex inside a Rex terminal" {
    try testing.expectEqual(Kind.rex, try chooseKind(null, "block:abc", null));
}

test "chooseKind keeps tmux when running tmux inside a Rex terminal" {
    try testing.expectEqual(Kind.tmux, try chooseKind(null, "block:abc", "/tmp/tmux-501/default,1,0"));
}

test "chooseKind ignores an empty REX_BLOCK" {
    try testing.expectEqual(Kind.tmux, try chooseKind(null, "", null));
}

test "chooseKind: explicit config beats detection" {
    try testing.expectEqual(Kind.tmux, try chooseKind("tmux", "block:abc", null));
    try testing.expectEqual(Kind.rex, try chooseKind("rex", null, "/tmp/tmux-501/default,1,0"));
    try testing.expectEqual(Kind.rex, try chooseKind("rex", null, null));
    try testing.expectEqual(Kind.rex, try chooseKind("rex", "block:abc", "/tmp/tmux-501/default,1,0"));
}

test "chooseKind rejects an unknown configured value" {
    try testing.expectError(error.UnknownMultiplexer, chooseKind("zellij", null, null));
}

test "chooseKindFromEnv reads REX_BLOCK and TMUX from env" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    try testing.expectEqual(Kind.tmux, try chooseKindFromEnv(null, &env));

    try env.put("REX_BLOCK", "block:abc");
    try testing.expectEqual(Kind.rex, try chooseKindFromEnv(null, &env));

    try env.put("TMUX", "/tmp/tmux-501/default,1,0");
    try testing.expectEqual(Kind.tmux, try chooseKindFromEnv(null, &env));
    try testing.expectEqual(Kind.rex, try chooseKindFromEnv("rex", &env));
}

test "Mux.init selects tmux without touching the filesystem" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const m = try Mux.init(testing.allocator, testing.io, &env, null);
    defer m.deinit(testing.allocator);
    try testing.expect(m == .tmux);
    try testing.expectEqualStrings("tmux", m.displayName());
}

test "Mux.init reports RexNotFound when rex is not on PATH or in REX_BIN_DIR" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/nonexistent-git-session-test-dir");
    try testing.expectError(error.RexNotFound, Mux.init(testing.allocator, testing.io, &env, "rex"));
}

test "Mux.sessionName keeps the tmux name and uses the short Rex label" {
    const t = try (Mux{ .tmux = {} }).sessionName(testing.allocator, "fix-it", "bug.fix/fix-it", "app");
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("(app/bug_fix/) - fix-it", t);
    const r = try (Mux{ .rex = .{ .bin = "rex" } }).sessionName(testing.allocator, "fix-it", "bug.fix/fix-it", "app");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("app · fix-it", r);
}

test "Presence.tag names every backend holding a session" {
    try testing.expectEqualStrings("", (Presence{}).tag());
    try testing.expectEqualStrings("  [tmux]", (Presence{ .tmux = true }).tag());
    try testing.expectEqualStrings("  [Rex]", (Presence{ .rex = true }).tag());
    try testing.expectEqualStrings("  [tmux, Rex]", (Presence{ .tmux = true, .rex = true }).tag());
}

/// Builds an owned `[][]u8` copy of `items` for SessionIndex tests.
fn ownedNames(allocator: std.mem.Allocator, items: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, items.len);
    for (items, 0..) |s, i| out[i] = try allocator.dupe(u8, s);
    return out;
}

/// Builds owned Rex session entries (IDs "session:<n>") with the given
/// labels for SessionIndex tests.
fn ownedRexSessions(allocator: std.mem.Allocator, labels: []const []const u8) ![]rex.SessionEntry {
    const out = try allocator.alloc(rex.SessionEntry, labels.len);
    for (labels, 0..) |l, i| out[i] = .{
        .session_id = try std.fmt.allocPrint(allocator, "session:{d}", .{i}),
        .label = try allocator.dupe(u8, l),
    };
    return out;
}

test "SessionIndex.presence finds a worktree's session in each backend" {
    const allocator = testing.allocator;
    const index = SessionIndex{
        .tmux_names = try ownedNames(allocator, &.{ "(app/feature/) - login", "other" }),
        .rex_sessions = try ownedRexSessions(allocator, &.{ "app · search", "app · login" }),
    };
    defer index.deinit(allocator);

    const login = index.presence(allocator, testing.io, .{ .worktree = "login", .branch = "feature/login", .repo_name = "app" });
    try testing.expect(login.tmux and login.rex);

    const search = index.presence(allocator, testing.io, .{ .worktree = "search", .branch = "feature/search", .repo_name = "app" });
    try testing.expect(!search.tmux and search.rex);

    const gone = index.presence(allocator, testing.io, .{ .worktree = "gone", .branch = "feature/gone", .repo_name = "app" });
    try testing.expect(!gone.tmux and !gone.rex);
}

test "SessionIndex.presence matches tmux names that tmux rewrote" {
    // tmux stores "my.app" as "my_app"; the tag must still appear.
    const allocator = testing.allocator;
    const index = SessionIndex{ .tmux_names = try ownedNames(allocator, &.{"(my_app) - x"}) };
    defer index.deinit(allocator);
    const p = index.presence(allocator, testing.io, .{ .worktree = "x", .branch = "x", .repo_name = "my.app" });
    try testing.expect(p.tmux and !p.rex);
}

test "SessionIndex.presence matches truncated Rex labels" {
    const allocator = testing.allocator;
    const worktree = "w" ** 200;
    const label = try rex.sessionLabel(allocator, worktree, worktree, "app");
    defer allocator.free(label);
    const index = SessionIndex{ .rex_sessions = try ownedRexSessions(allocator, &.{label}) };
    defer index.deinit(allocator);
    try testing.expect(index.presence(allocator, testing.io, .{ .worktree = worktree, .branch = worktree, .repo_name = "app" }).rex);
}

test "SessionIndex: an empty index frees cleanly" {
    const index = SessionIndex{};
    index.deinit(testing.allocator);
}

test "Backends.init pairs Rex with tmux" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const b = Backends.init(.{ .rex = .{ .bin = "rex" } }, testing.allocator, testing.io, &env);
    defer b.deinit(testing.allocator);
    try testing.expect(b.other.? == .tmux);
}

test "Backends.init leaves Rex out when the rex CLI is missing" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/nonexistent-git-session-test-dir");
    const b = Backends.init(.tmux, testing.allocator, testing.io, &env);
    defer b.deinit(testing.allocator);
    try testing.expect(b.other == null);
}

test "Mux.isInside checks the backend's own environment variable" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const t: Mux = .tmux;
    const r: Mux = .{ .rex = .{ .bin = "rex" } };
    try testing.expect(!t.isInside(&env));
    try testing.expect(!r.isInside(&env));
    try env.put("REX_BLOCK", "");
    try testing.expect(!r.isInside(&env));
    try env.put("REX_BLOCK", "block:abc");
    try testing.expect(r.isInside(&env));
    try testing.expect(!t.isInside(&env));
}

/// Writes an executable fake `rex` script inside `tmp` and returns its
/// absolute path. Caller frees the returned path.
fn writeFakeRex(allocator: std.mem.Allocator, tmp: *testing.TmpDir, script: []const u8) ![]u8 {
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "fake-rex",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);
    return std.fmt.allocPrint(allocator, "{s}/fake-rex", .{dir_path});
}

test "Mux.isCurrentSession matches REX_BLOCK across duplicate labels and fails safe" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const script =
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in
        \\    --*) shift ;;
        \\    *) break ;;
        \\  esac
        \\done
        \\if [ "$1" = "ls" ]; then
        \\  printf '{"sessions":[{"session_id":"session:0","label":"app · login"},{"session_id":"session:1","label":"app · other"},{"session_id":"session:2","label":"app · login"},{"session_id":"session:3","label":"app · broken"}]}\n'
        \\  exit 0
        \\fi
        \\if [ "$1" = "block" ] && [ "$2" = "ls" ]; then
        \\  shift 2
        \\  session=""
        \\  while [ $# -gt 0 ]; do
        \\    case "$1" in
        \\      -s) session="$2"; shift 2 ;;
        \\      *) shift ;;
        \\    esac
        \\  done
        \\  case "$session" in
        \\    session:0) printf '{"blocks":[{"block_id":"block:0"}]}\n' ;;
        \\    session:1) printf '{"blocks":[{"block_id":"block:1"}]}\n' ;;
        \\    session:2) printf '{"blocks":[{"block_id":"block:2"}]}\n' ;;
        \\    # Simulates `rex block ls` failing for a matching-label session.
        \\    session:3) exit 1 ;;
        \\    *) exit 1 ;;
        \\  esac
        \\  exit 0
        \\fi
        \\exit 1
        \\
    ;
    const fake_bin = try writeFakeRex(testing.allocator, &tmp, script);
    defer testing.allocator.free(fake_bin);

    const r: Mux = .{ .rex = .{ .bin = fake_bin } };
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    try env.put("REX_BLOCK", "block:0");
    try testing.expectEqual(@as(?bool, true), r.isCurrentSession(testing.allocator, testing.io, &env, "app · login"));

    try env.put("REX_BLOCK", "block:2");
    try testing.expectEqual(@as(?bool, true), r.isCurrentSession(testing.allocator, testing.io, &env, "app · login"));

    try env.put("REX_BLOCK", "block:1");
    try testing.expectEqual(@as(?bool, false), r.isCurrentSession(testing.allocator, testing.io, &env, "app · login"));

    try env.put("REX_BLOCK", "block:99");
    try testing.expectEqual(@as(?bool, false), r.isCurrentSession(testing.allocator, testing.io, &env, "app · login"));

    // A failing `block ls` for a matching session must return null (unknown), not false.
    try testing.expectEqual(@as(?bool, null), r.isCurrentSession(testing.allocator, testing.io, &env, "app · broken"));

    // A non-existent label returns false without needing block lookups.
    try testing.expectEqual(@as(?bool, false), r.isCurrentSession(testing.allocator, testing.io, &env, "app · missing"));
}

test "Mux.storedSessionName folds for tmux and copies for Rex" {
    const allocator = testing.allocator;

    const t: Mux = .tmux;
    const folded = try t.storedSessionName(allocator, "(my.app) - x");
    defer allocator.free(folded);
    try testing.expectEqualStrings("(my_app) - x", folded);

    const r: Mux = .{ .rex = .{ .bin = "rex" } };
    const label = try r.storedSessionName(allocator, "app · wt");
    defer allocator.free(label);
    try testing.expectEqualStrings("app · wt", label);
    // Rex labels are copied, not aliased, so the caller can free freely.
    try testing.expect(label.ptr != "app · wt".ptr);
}

test "Mux.isCurrentSession distinguishes outside from lookup failure" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    const t: Mux = .tmux;
    const r: Mux = .{ .rex = .{ .bin = "/nonexistent/rex" } };
    try testing.expectEqual(@as(?bool, false), t.isCurrentSession(testing.allocator, testing.io, &env, "(app) - wt"));
    try testing.expectEqual(@as(?bool, false), r.isCurrentSession(testing.allocator, testing.io, &env, "app · wt"));

    try env.put("REX_BLOCK", "");
    try testing.expectEqual(@as(?bool, false), r.isCurrentSession(testing.allocator, testing.io, &env, "app · wt"));

    try env.put("REX_BLOCK", "block:abc");
    try testing.expectEqual(@as(?bool, null), r.isCurrentSession(testing.allocator, testing.io, &env, "app · wt"));
}
