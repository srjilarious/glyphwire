// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! salacommander's colours and popup styles, in one place so every part
//! that draws (`ui.zig`, `paneview.zig`, `keybar.zig`, the ops pane, the
//! path field) names the same role for the same part of the screen.

const glyphwire = @import("glyphwire");
const finderpopup = @import("applib").finderpopup;
const palette_mod = @import("applib").palette;
const Color = glyphwire.Color;

// Every colour is a theme role the host resolves against this context's
// theme -- the window's, or `salacommander.conf.lua`'s `theme` -- so the
// names below just say which role each part of the screen is.
const role = Color.role;

pub const bg_pane = role(.bg);
/// Every other listing row, a shade up from `bg_pane` so a wide pane's
/// name and size columns stay on one line for the eye. Kept below the
/// header/footer shade: a stripe shouldn't read as chrome.
pub const bg_row_alt = role(.table_alt_row_bg);
pub const bg_header = role(.table_header_bg);
pub const bg_footer = role(.status_bg);
pub const bg_title_active = role(.title_bg);
pub const bg_title_inactive = role(.title_inactive_bg);
/// A pane's tab strip, and its tabs that aren't shown (zoe's roles).
pub const bg_tab_bar = role(.tab_bar_bg);
pub const bg_tab = role(.tab_bg);
pub const bg_cursor = role(.list_cursor_bg);
pub const bg_cursor_inactive = role(.list_cursor_inactive_bg);
pub const fg_cursor = role(.list_cursor_fg);
pub const fg_cursor_inactive = role(.list_cursor_inactive_fg);
pub const bg_bar = role(.keybar_bg);
/// The Ctrl+` shell panel: darker than a pane, so it reads as a terminal
/// dropped over the file manager rather than as part of it.
pub const bg_shell = role(.shell_bg);
pub const bg_bar_label = role(.keybar_label_bg);
pub const bg_dialog = role(.dialog_bg);
pub const bg_dialog_title = role(.dialog_title_bg);
pub const bg_dialog_danger = role(.danger_bg);
pub const bg_input = role(.input_bg);
pub const bg_button_focus = role(.button_focus_bg);
pub const bg_button = role(.button_bg);

pub const fg_title_active = role(.title_fg);
pub const fg_title_inactive = role(.title_inactive_fg);
pub const fg_header = role(.table_header);
pub const fg_file = role(.file);
pub const fg_dir = role(.dir);
pub const fg_link = role(.symlink);
pub const fg_exec = role(.exec);
pub const fg_other = role(.special);
pub const fg_marked = role(.marked);
pub const fg_detail = role(.fg_dim);
/// A git-ignored name (`gitmarks.zig`), as gw-ls dims one.
pub const fg_ignored = role(.hidden);
pub const fg_ignored_dir = role(.hidden_dir);
pub const fg_footer = role(.status_fg);
pub const fg_bar_key = role(.keybar_key);
pub const fg_bar_label = role(.keybar_label);
pub const fg_message = role(.message);
pub const fg_dialog = role(.dialog_fg);
/// The Alt+D field's dim hint: gw-shell's autosuggestion colour.
pub const fg_hint = role(.suggestion);
// The Alt+D field's Tab dropdown, in zoe's `:` line path menu colours.
pub const bg_menu = role(.popup_bg);
pub const bg_menu_selected = role(.popup_selected_bg);
pub const fg_menu = role(.popup_label);
pub const fg_menu_dir = role(.popup_kind);
// The operations pane: a job's progress bar, and its state in words.
// The accent rather than a button colour: the selected row's highlight
// is `button_focus_bg`, and a bar on it would vanish. A paused job's bar
// is the warning colour.
pub const bg_progress = role(.accent);
pub const bg_progress_paused = role(.diag_warning);
pub const bg_progress_empty = role(.input_bg);
pub const fg_ok = role(.success);
pub const fg_error = role(.message_error);
pub const fg_warn = role(.diag_warning);

// The F3 finder popup (`applib/finderpopup.zig`, zoe's Ctrl+P): the
// panes' text colours, directories in their blue, and wider than zoe's --
// a file manager's search is rooted wherever the pane happens to be, so
// its paths run longer.
pub const finder_style: finderpopup.Style = .{
    .selected_bg = bg_cursor,
    .selected_fg = fg_cursor,
    .text_fg = fg_file,
    .dim_fg = fg_detail,
    .dir_fg = fg_dir,
    .empty_text = "Nothing matches",
    .max_cols = 100,
    .max_rows = 20,
};

/// Alt+Down's directory history: the palette's list widget, dropped
/// over the active pane, as wide as the finder may be since what it
/// lists is paths.
pub const history_style: palette_mod.Style = blk: {
    var s = palette_style;
    s.empty_text = "No other directories this session";
    s.max_cols = finder_style.max_cols;
    break :blk s;
};

/// The Ctrl+Shift+P command palette (`applib/palette.zig`): the finder's
/// colours, in the palette's own top-anchored shape.
pub const palette_style: palette_mod.Style = blk: {
    var s = palette_mod.default_style;
    s.selected_bg = finder_style.selected_bg;
    s.selected_fg = finder_style.selected_fg;
    s.text_fg = finder_style.text_fg;
    s.dim_fg = finder_style.dim_fg;
    break :blk s;
};
