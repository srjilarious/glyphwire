// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Anki card mining for gw-read: gw-yomi's `anki` (the note, its fields
//! rendered as HTML, the AnkiConnect request and reply) plus gw-read's
//! `Job`, which sends it (`anki_job.zig`).

const anki = @import("gw_yomi").anki;

pub const Source = anki.Source;
pub const FieldMap = anki.FieldMap;
pub const default_fields = anki.default_fields;
pub const default_url = anki.default_url;
pub const default_deck = anki.default_deck;
pub const default_model = anki.default_model;
pub const jpod_audio_url = anki.jpod_audio_url;
pub const jpod_missing_md5 = anki.jpod_missing_md5;
pub const Image = anki.Image;
pub const AudioState = anki.AudioState;
pub const Note = anki.Note;
pub const fieldValue = anki.fieldValue;
pub const previewValue = anki.previewValue;
pub const writeHtml = anki.writeHtml;
pub const furigana = anki.furigana;
pub const audioUrl = anki.audioUrl;
pub const isJpodUrl = anki.isJpodUrl;
pub const Target = anki.Target;
pub const buildAddNote = anki.buildAddNote;
pub const buildAction = anki.buildAction;
pub const Reply = anki.Reply;
pub const parseReply = anki.parseReply;

pub const Job = @import("anki_job.zig").Job;

/// A byte span of a card's sentence.
pub const Span = struct { start: usize, end: usize };

/// The span `[start, end)` of `old`, carried over to `new` after one edit
/// of the sentence in the card editor (fixing what OCR got wrong:
/// furigana read in with the kanji, say). The edit is whatever lies
/// between the two texts' common prefix and common suffix, both cut back
/// to whole UTF-8 characters. An edit wholly before the span shifts it,
/// one after leaves it, and one inside it grows or shrinks it. Null when
/// the edit crosses one of the span's ends, or leaves it empty: there's
/// no telling what the span should be then. wns-reader's `carrySpan`,
/// in bytes rather than codepoints.
pub fn carrySpan(old: []const u8, new: []const u8, start: usize, end: usize) ?Span {
    var prefix: usize = 0;
    while (prefix < old.len and prefix < new.len and old[prefix] == new[prefix]) prefix += 1;
    // Back to the start of the character the texts first differ in: two
    // kanji sharing lead bytes aren't a shared character.
    while (prefix > 0 and prefix < old.len and isContinuation(old[prefix])) prefix -= 1;
    var suffix: usize = 0;
    while (suffix < old.len - prefix and suffix < new.len - prefix and
        old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
    // Forward to a character start, so the suffix is whole characters.
    while (suffix > 0 and isContinuation(old[old.len - suffix])) suffix -= 1;

    // The edit replaced old[prefix, changed_end) with new[prefix, new.len - suffix).
    // Whenever the span sits after or around the edit, it is at least as
    // long as what the edit removed, so the shifted ends never underflow.
    const changed_end = old.len - suffix;
    const carried: Span = if (changed_end <= start)
        .{ .start = start + new.len - old.len, .end = end + new.len - old.len }
    else if (prefix >= end)
        .{ .start = start, .end = end }
    else if (prefix >= start and changed_end <= end)
        .{ .start = start, .end = end + new.len - old.len }
    else
        return null;
    return if (carried.end > carried.start) carried else null;
}

fn isContinuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}
