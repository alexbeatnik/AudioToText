# AudioToText

A native macOS app that turns speech in audio and video files into text. It runs
entirely on your Mac and doesn't need Homebrew, Python, ffmpeg, a terminal or any
downloads. Install it and it works, offline.

Everything is inside the app:

- [whisper.cpp](https://github.com/ggml-org/whisper.cpp), which uses the GPU (Metal) on Apple Silicon;
- the **Large v3 Turbo** speech model (`ggml-large-v3-turbo-q5_0`, 574 MB);
- audio and video decoding by macOS itself (AVFoundation), plus a small,
  decode-only [FFmpeg](https://ffmpeg.org) for the containers macOS can't open.

## Features

- **Audio and video**: `mp3`, `m4a`, `aac`, `wav`, `aiff`, `caf`, `flac`, `ogg`,
  `opus`, `mp4`, `mov`, `m4v`, `3gp`, and also `mkv`, `webm`, `avi`, `wma`,
  `wmv`, `flv`, `mpg`, `ts`, `m2ts`, `ac3`, `ape`, `wv` and more (AC3, E-AC3,
  DTS, TrueHD, Vorbis and WMA audio included). **Drag a file** onto the window or
  the Dock icon, use **Open With → AudioToText**, or press ⌘O.
- **Timestamps**: every line can start with when it was said, e.g.
  `[01:23] …` (or `[1:01:23]` for media over an hour). Turn them on or off with
  the **Timestamps** switch.
- **Films with several audio tracks** (dubs, voice-overs, the original): an
  **Audio** picker lists them by language and title and selects the file's
  default track. When the track names its language, the **Language** setting
  follows it.
- **About 100 languages**, with auto-detection; Ukrainian and English are first
  in the list. Speech is always transcribed in the language spoken (no translation).
- **Live output**: text appears while recognition runs, with a progress bar, a
  timer and an estimate of the time left. A long run can be stopped at any time
  and keeps the text recognized so far.
- **Edit, search and export**: the transcript is editable, ⌘F finds text in
  it, and View → Bigger/Smaller Text (⌘+, ⌘−) sets its size. Save it as plain
  text (`.txt`, including your edits) or export subtitles (`.srt`, `.vtt`) with
  timings.
- **Nothing gets lost by accident**: the app asks before quitting, opening
  another file or transcribing again would discard a transcript you haven't
  saved or copied, or stop a transcription that is still running.
- **Built-in Large v3 Turbo model**: no setup and no downloads. Power users can
  add other whisper.cpp `.bin` models (**Transcription → Add Model File…**). A
  model picker appears once there is more than one. The last-used model and
  language are remembered.
- Prevents the Mac from sleeping during a long transcription, shows its
  progress on the Dock icon, and bounces the icon when it finishes in the
  background. After 10 minutes of inactivity the model is unloaded to free
  memory.

Formats macOS plays are decoded by macOS itself. For the rest (`mkv`, `avi`,
`webm`, `wma`…) the app runs its own copy of FFmpeg, built with audio
demuxers and decoders only. It is a separate program inside the app, licensed
under the LGPL; the license and the exact source it was built from are in
`AudioToText.app/Contents/Resources/Licenses/FFmpeg`.

## Install

1. Download `AudioToText-<version>.dmg` from
   [Releases](https://github.com/alexbeatnik/AudioToText/releases).
2. Open it and drag **AudioToText** to **Applications**.
3. First launch: if the release isn't notarized, macOS will say it can't verify
   the app. Click **Done**, then open **System Settings → Privacy & Security** and
   click **Open Anyway**. Or run this once:

   ```sh
   xattr -dr com.apple.quarantine /Applications/AudioToText.app
   ```

4. Drop in a file and press **Transcribe**. There's nothing to download or set up.

The DMG is about 550 MB, almost all of it the speech model. Requires **macOS 14 Sonoma or later**. The app is universal and runs on Apple
Silicon (M-series, A-series MacBook) and Intel. Apple Silicon is much faster.

### Speed

On an M1, a 90-second clip takes about 25 seconds, including loading the model.
The model stays loaded between runs (until the app has been idle for 10
minutes), so later files start right away. The first transcription after installing or updating is slower (up to a minute),
because macOS compiles whisper's GPU kernels once and caches them.

## Command line

The same binary can transcribe without opening a window:

```sh
/Applications/AudioToText.app/Contents/MacOS/AudioToText --transcribe talk.mp4 --language uk --format srt > talk.srt
```

It uses the built-in model by default. Run with `--help` to see all options
(`--model`, `--language`, `--track`, `--list-tracks`, `--format txt|srt|vtt`,
`--timestamps`, `--cpu`, `--version`).

```sh
AudioToText --transcribe film.mkv --list-tracks       # 1* Ukrainian — …, 2  English …
AudioToText --transcribe film.mkv --track 2 --timestamps
```

## Build from source

Needs only the Xcode **Command Line Tools** (`xcode-select --install`). Full
Xcode isn't required. Three inputs are fetched automatically, all pinned by
checksum: whisper.cpp as a prebuilt XCFramework (SwiftPM), the speech model from
Hugging Face (`scripts/fetch-model.sh`, cached in `.build/models`), and the
FFmpeg source, which `scripts/build-ffmpeg.sh` compiles into a decode-only
binary (a few minutes the first time, then cached in `.build/ffmpeg`). None of
them is committed to git.

```sh
make app        # universal, ad-hoc signed dist/AudioToText.app with the model inside
make run        # build and open it
make install    # build and copy to /Applications
make dmg        # dist/AudioToText-<version>.dmg and .zip
make check      # build + format lint + tests (same as CI)
make clean
```

`make app ARCHS=arm64` builds for Apple Silicon only, which is faster during
development. `make app MODEL=large-v3-turbo` bundles the full-precision model
(1.6 GB) instead of the compact one.

## Releases

GitHub Actions builds every push to `main` (the DMG is attached to the workflow
run). The app's version comes from the [`VERSION`](VERSION) file. To publish a
release, set the new version there, describe the changes under a matching
heading in [`CHANGELOG.md`](CHANGELOG.md), commit, and push a tag with the same
number:

```sh
git tag v1.1.0
git push origin v1.1.0
```

The [Release workflow](.github/workflows/release.yml) checks that the tag
matches `VERSION`, runs the tests, builds the universal app with the model
inside, transcribes a test sentence with it, then packages a DMG and zip and
attaches them to a GitHub Release for that tag, with that version's changelog
as the release notes.

By default the app is ad-hoc signed, so users need the one-time **Open Anyway**
step above. To ship a signed and notarized build that opens with no warning, add
these repository secrets (requires an Apple Developer account):
`MACOS_CERTIFICATE_P12` (base64 of a *Developer ID Application* .p12),
`MACOS_CERTIFICATE_PASSWORD`, `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`,
`NOTARY_PASSWORD` (an app-specific password).
