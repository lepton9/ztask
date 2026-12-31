//! Public API for hosts that run tasks in process.

const manager = @import("taskmanager.zig");

pub const TaskManager = manager.TaskManager;
pub const AttachJob = manager.AttachJob;
pub const BeginTaskOptions = manager.BeginTaskOptions;

pub const task = @import("task/task.zig");
pub const submission = @import("submission.zig");
pub const temp_triggers = @import("temp_triggers.zig");
pub const snapshot = @import("snapshot.zig");
pub const parse = @import("task/parse.zig");
pub const diagnostics = @import("diagnostics.zig");

pub const Terminal = @import("terminal/Terminal.zig");
pub const TerminalSize = @import("terminal_backend").Size;

pub const RemoteAgent = @import("remote/remote_agent.zig").RemoteAgent;
const remote = @import("remote/remote_manager.zig");
pub const DEFAULT_ADDR = remote.DEFAULT_ADDR;
pub const DEFAULT_PORT = remote.DEFAULT_PORT;

pub const SharedValue = @import("util/shared_value.zig").SharedValue;
pub const SharedBytes = @import("util/shared_value.zig").SharedBytes;
pub const Notify = @import("util/queue.zig").Notify;
pub const date = @import("util/date.zig");

/// Storage and task file operations used by standalone clients.
pub const data = struct {
    const storage = @import("storage/data.zig");

    pub const DataStore = storage.DataStore;
    pub const TaskMetadata = storage.TaskMetadata;
    pub const TaskRunMetadata = storage.TaskRunMetadata;

    pub const PROJECT_MARKER_DIR = storage.PROJECT_MARKER_DIR;
    pub const DataDirMode = storage.DataDirMode;
    pub const RootDirOptions = storage.RootDirOptions;
    pub const resolveRootDir = storage.resolveRootDir;
    pub const openDir = storage.openDir;

    pub const loadTaskFile = storage.loadTaskFile;
    pub const allocResumeEditPath = storage.allocResumeEditPath;
    pub const allocUniqueTempPath = storage.allocUniqueTempPath;
    pub const fileExists = storage.fileExists;
    pub const fileHash = storage.fileHash;
};

/// Shared fixtures for the client test suite.
pub const testing = if (@import("builtin").is_test) struct {
    pub const TestEnv = @import("testing/utils.zig").TestEnv;
} else struct {};

test {
    _ = @import("tests.zig");
}
