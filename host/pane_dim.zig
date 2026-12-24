// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Pane dimming: a pane that isn't where you're typing is drawn a little
//! faded, so the one that is stands out. `host.conf.lua` picks when:
//!
//! - `pane_dim_inactive`: every pane but the focused one, always.
//! - `pane_dim_unfocused_window`: every pane of a window
//!   that has lost the OS keyboard focus, the focused one included.
//! - `pane_dim_percent`: how far, as a percent of the way from each
//!   colour to the dim target (20 by default; 0 turns it off).
//! - `pane_dim_toward`: the target, `"background"` (the default: the
//!   pane's theme `bg`) or `"black"`.
//!
//! Both switches are on by default: the other panes are dimmed all the
//! time, and the focused one too once the window loses focus. Both off,
//! or a percent of 0, is no dimming at all. The host's command palette
//! turns it off and on again for the session (`toggled`).
//!
//! The renderer draws the target colour over the pane's rect at
//! `percent` opacity, after everything the pane's context drew. That is
//! the same as mixing every colour in the pane that far toward it,
//! images and the idle caret included. Toward the background a pane
//! fades on light and dark themes alike; toward black it always goes
//! darker, which on a light theme reads as greyer. The dividers, the
//! focus highlight, the window scrollbar, the manager's raised overlay
//! and the host's own modals are drawn after it, or apart from it, and
//! stay at full colour.
//!
//! Pure: `render.zig` asks `alpha` per pane, so the rule has unit tests.

const std = @import("std");

/// What a dimmed pane's colours move toward (`pane_dim_toward`).
pub const Toward = enum { background, black };

pub const Config = struct {
    /// `pane_dim_inactive`: dim every pane but the focused one.
    inactive: bool = true,
    /// `pane_dim_unfocused_window`: dim every pane, the focused one
    /// included, while the window doesn't have the keyboard.
    unfocused_window: bool = true,
    /// `pane_dim_percent`: how far toward `toward`, already clamped to
    /// `[percent_min, percent_max]`.
    percent: f32 = percent_default,
    /// `pane_dim_toward`: the pane's theme background, or black.
    toward: Toward = .background,

    /// Whether anything is ever dimmed.
    pub fn dims(self: Config) bool {
        return self.percent > 0 and (self.inactive or self.unfocused_window);
    }
};

/// The command palette's "Toggle Pane Dimming": `current` with dimming
/// off if it was on, else back to what `host.conf.lua` set
/// (`configured`). When that is itself no dimming there is nothing to go
/// back to, and the inactive panes dim, by the default percent if the
/// config's is 0.
pub fn toggled(current: Config, configured: Config) Config {
    var next = configured;
    if (current.dims()) {
        next.inactive = false;
        next.unfocused_window = false;
    } else if (!configured.dims()) {
        next.inactive = true;
        if (next.percent <= 0) next.percent = percent_default;
    }
    return next;
}

pub const percent_default: f32 = 20;
pub const percent_min: f32 = 0;
/// Past this a dimmed pane stops being readable, which is not what
/// dimming is for.
pub const percent_max: f32 = 90;

/// The opacity of the dimming wash over one pane: 0 for none.
/// `pane_focused` is whether this pane takes the session's input,
/// `window_focused` whether the window it is drawn in has the OS
/// keyboard focus.
pub fn alpha(cfg: Config, pane_focused: bool, window_focused: bool) f32 {
    const dim = (cfg.inactive and !pane_focused) or (cfg.unfocused_window and !window_focused);
    if (!dim) return 0;
    return std.math.clamp(cfg.percent, percent_min, percent_max) / 100;
}
