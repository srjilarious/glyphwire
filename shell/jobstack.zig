// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! What a shell waiting on a job makes of its pane's context stack
//! (`list_contexts`) after a visibility change. Pure, so the rules are
//! covered by `tests/shell_tests.zig`; `jobs.noteVisibleContext` does the
//! round trip and applies the answer.

const glyphwire = @import("glyphwire");

const jobproc = @import("jobproc.zig");

const ContextEntry = glyphwire.protocol.ContextEntry;
const ContextHandle = glyphwire.ContextHandle;

pub const Reading = union(enum) {
    /// Nothing to act on: keep waiting.
    none,
    /// The job has opened a screen: this is it, for `fg` to bring back
    /// later.
    claim: ContextHandle,
    /// This shell is back on top with the job's screen still behind it:
    /// the job was put in the background.
    backgrounded,
};

/// `entries` is the pane's stack top first, `current` this shell's own
/// context, `job_context` the job's screen if it has claimed one, and
/// `moved_out` the contexts the window manager moved out of this pane
/// (`list_contexts`' `moved_out`).
///
/// `top_lineage` is the process that made the context on top and its
/// ancestors up to the job's, nearest first (`jobproc.lineage`): empty
/// when that process isn't one of the job's, or isn't known. That is what
/// says a screen is the job's. Coming up on top while the job runs says
/// nothing by itself: the user may have switched to an older job or to
/// another shell, or moved a program here from another pane, and a
/// program one of those runs opens its screens in this pane too. Claiming
/// one would background this job as soon as the user left that screen.
///
/// The screen claimed is the one nearest the job, not always the one on
/// top: zoe may already have opened gwmd over itself by the time this
/// shell looks, and it is zoe the shell is waiting on.
///
/// A job whose screen was moved out (the host switcher's split-out) is
/// backgrounded: it runs on in a pane of its own, and this shell gets its
/// prompt back rather than waiting on a program it can no longer show.
pub fn read(
    entries: []const ContextEntry,
    current: ContextHandle,
    job_context: ?ContextHandle,
    moved_out: []const ContextHandle,
    top_lineage: []const jobproc.Pid,
) Reading {
    if (job_context) |ctx| {
        for (moved_out) |h| {
            if (h == ctx) return .backgrounded;
        }
    }
    if (entries.len == 0) return .none;
    if (entries[0].context != current) {
        if (job_context != null) return .none;
        var i = top_lineage.len;
        while (i > 0) {
            i -= 1;
            for (entries) |e| {
                if (e.pid == top_lineage[i]) return .{ .claim = e.context };
            }
        }
        return .none;
    }
    // Back on top, but only a switch away if the job's screen is still
    // in the stack behind this one. A program on its way out destroys
    // its context before it is reaped, which also puts this shell back
    // on top; that is an exit in progress, and the caller keeps waiting
    // for the reap instead of announcing a background job.
    const ctx = job_context orelse return .none;
    for (entries[1..]) |entry| {
        if (entry.context == ctx) return .backgrounded;
    }
    return .none;
}
