# Changelog

The release workflow copies a version's section into its GitHub Release notes.

## 1.1.0

### Fixed

- Opening another file no longer keeps the previous file's transcript, which
  could be exported under the new file's name.
- Undo no longer reaches back into the previous text after a new transcription
  or a timestamps switch, and the find bar no longer leaves stale matches on it.
- Progress could jump back to "Reading audio…" after recognition had started.
- Reading a long film no longer sends the window tens of thousands of progress
  updates.
- A file that macOS opens but finds no audio in (an unusual codec in a `.ts`,
  for example) is now handed to the built-in FFmpeg instead of failing.
- Files opened from Finder or the Dock while a transcription runs, or ones the
  app can't read, now say why nothing happened.
- Models copied into the Models folder show up without restarting the app.
- MPEG audio tracks (`.mpg`) show their codec in the Audio picker.

### New

- **Your work is protected**: the app asks before quitting, opening another
  file or transcribing again would throw away a transcript you haven't saved or
  copied, or a transcription that is still running.
- **Find in the transcript** with ⌘F (also ⌘G, ⇧⌘G and ⌘E).
- **Text size**: View → Bigger Text (⌘+), Smaller Text (⌘−), Actual Size (⌘0).
  The size is remembered.
- The Dock icon shows the progress of a running transcription.
- The **Copy** button (⇧⌘C) confirms with a checkmark.
- Click the folder under the file name, or use File → Show in Finder, to
  reveal the file.
- The loaded model is released after 10 minutes of inactivity, giving the
  memory back to other apps on 8 GB Macs.
- Command line: `--version`, and a clear error for an unknown `--language`.

## 1.0.0

First release of the native macOS app: whisper.cpp and the Large v3 Turbo model
built in, audio and video in any common format, drag and drop, timestamps,
multiple audio tracks, live output, and `.txt`, `.srt` and `.vtt` export.
