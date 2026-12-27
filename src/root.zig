//! Public API for hosts that run tasks in process.

const manager = @import("taskmanager.zig");

pub const TaskManager = manager.TaskManager;
pub const AttachJob = manager.AttachJob;
pub const BeginTaskOptions = manager.BeginTaskOptions;

pub const task = @import("types/task.zig");
pub const submission = @import("submission.zig");
pub const temp_triggers = @import("temp_triggers.zig");
pub const snapshot = @import("snapshot.zig");
pub const parse = @import("parse.zig");
pub const diagnostics = @import("diagnostics.zig");

pub const Terminal = @import("terminal/Terminal.zig");
pub const TerminalSize = @import("terminal/types.zig").Size;
