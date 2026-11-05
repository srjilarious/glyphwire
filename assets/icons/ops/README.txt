State glyphs for salacommander's background operation queue: the
Ctrl+J operations pane draws one per job, and the bar shows `ops/ask`
when a job is waiting on an answer. glyphwire-host registers every .png
under assets/icons/ by its path minus the extension, so these are
`ops/running`, `ops/paused` and so on.

32x32 PNGs from the KDE Oxygen icon theme (https://github.com/KDE/oxygen-icons),
fetched from the dereferenced mirror https://github.com/pasnox/oxygen-icons-png
(oxygen/32x32), same source and license as ../filetype/oxygen/ -- see
../filetype/oxygen/README.txt and ../filetype/oxygen/LICENSE.txt (GNU LGPL v3,
with that file's section 5 GUI exception). Normalized to 8-bit RGBA on import.

Files here (name -> upstream icon):
  running.png    actions/media-playback-start.png
  paused.png     actions/media-playback-pause.png
  queued.png     actions/view-history.png     (an hourglass)
  ask.png        status/dialog-warning.png
  done.png       actions/dialog-ok-apply.png  (a green tick)
  failed.png     actions/process-stop.png
  cancelled.png  actions/dialog-cancel.png
