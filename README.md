# JustDaber

Offline dictation for macOS, in Hebrew, Russian and English. Press a shortcut, speak, press again, and the text appears where you were typing. Speech is transcribed on your Mac; the app contains no network code.

**עברית:** אפליקציית הכתבה ל-Mac בעברית, ברוסית ובאנגלית, שעובדת בלי אינטרנט. התיעוד המלא בעברית: [תכונות](docs/FEATURES.md), [בנייה והתקנה](docs/BUILD.md), [ארכיטקטורה](docs/ARCHITECTURE.md), [יומן שינויים](CHANGELOG.md).

## What it does

- Dictation in one language, or Mix for Hebrew, Russian and English together. Fast switching between languages is still unreliable.
- A personal dictionary, and built-in spellings for product names and biology terms.
- Voice commands for new lines, paragraphs and numbered lists.
- Works with any microphone macOS recognises, and lowers other sound while you speak.
- Does not paste into password fields, or if you moved to another window.
- Text history and keeping recordings are both off until you turn them on.

## Requirements

- A Mac with Apple silicon and macOS 14 or later
- Xcode or Command Line Tools with Swift 5.10 or later, and `cmake`
- About 5 GB of free space for the models
- Optional: FFmpeg from Homebrew, to import audio files

## Build

There is no ready-made download. From the project folder:

```bash
Scripts/setup_vendors.sh
Scripts/setup_models.sh
Scripts/build_app.sh --allow-adhoc
```

The first two download third-party code and models from their publishers. The last one installs to `/Applications/JustDaber.app`. It stops if a JustDaber with a different identifier is already there. To build without installing, add `--stage-only=<new folder>`.

With `--allow-adhoc`, macOS asks for the Accessibility permission again after each build. [BUILD.md](docs/BUILD.md) explains how to sign with a certificate of your own instead.

## Not included

Polish and Smart Check need a helper program, `JustDaberRewriteHelper`, whose source is not in this repository. Without it these two features do not work. Dictation does not need it.

## License

JustDaber's own code is under the [MIT License](LICENSE). Headers from whisper.cpp, ggml, sherpa-onnx and RNNoise keep their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The models are downloaded separately, under the licenses listed there.

Much of the code was written with AI tools. JustDaber is not affiliated with the products named in its vocabulary lists.
