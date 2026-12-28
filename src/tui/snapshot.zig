const snap = @import("ztask").snapshot;

/// Snapshot of the current state.
pub const UiSnapshot = struct {
    updated: i64,
    tasks: []snap.TaskSnapshot, // Allocated with gpa
    selected_task: ?snap.TaskDetail = null, // Allocated with arena
    status: snap.ManagerStatus,
};
