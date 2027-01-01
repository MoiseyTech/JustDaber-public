# Third-party notices

Inventory of third-party material used by JustDaber, checked on 2026-12-28.
The full license texts for the files copied into this repository are in [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES). No compiled library or model is in this repository. Before sharing a built app, also include the license texts and NOTICE files of everything linked into it, listed below.

## Code linked into or shipped with the app

| Component | Version | License | Copyright / source |
|---|---|---|---|
| whisper.cpp, including ggml | v1.9.6 (`96ec4d9`) | MIT | Copyright (c) 2023-2026 The ggml authors. https://github.com/ggml-org/whisper.cpp |
| llama.cpp, including ggml (in `JustDaberRewriteHelper`, not in this repository) | checkout `7b923e6` | MIT; bundled parts have their own licenses in its `licenses/` and `vendor/` folders | Copyright (c) 2023-2026 The ggml authors. https://github.com/ggml-org/llama.cpp |
| sherpa-onnx | v2.0.4, prebuilt static library without TTS | Apache-2.0 | Copyright (c) 2023 Xiaomi Corporation (C API header). https://github.com/k2-fsa/sherpa-onnx |
| RNNoise and its model data | `372f7b4`, data `0b50c45` | BSD-3-Clause | Jean-Marc Valin; Amazon; Mozilla; Xiph.Org Foundation; Mark Borgerding; Gregor Richards. https://github.com/xiph/rnnoise |

The sherpa-onnx prebuilt archive also contains these libraries. Their licenses were read on the upstream default branches, not at the exact revisions inside the archive.

| Component | License | Source |
|---|---|---|
| ONNX Runtime | MIT, Copyright (c) Microsoft Corporation; has its own third-party notices | https://github.com/microsoft/onnxruntime |
| kaldifst, kaldi-decoder, kaldi-native-fbank | Apache-2.0 | https://github.com/k2-fsa |
| OpenFst | Apache-2.0 | https://www.openfst.org |
| SentencePiece | Apache-2.0 | https://github.com/google/sentencepiece |
| KISS FFT | BSD-3-Clause, Copyright (c) 2003-2010 Mark Borgerding | https://github.com/mborgerding/kissfft |
| utf8proc | MIT, with Unicode data terms | https://github.com/JuliaStrings/utf8proc |

Kaldi-derived code (`kaldi-hmm-gmm`, `kaldi-native-io`) was not checked separately.

## Source files copied into this repository

- `Sources/CWhisper/include/`: whisper.cpp and ggml headers, MIT. [Full text](THIRD_PARTY_LICENSES/whisper.cpp-and-ggml-MIT.txt).
- `Sources/CSherpaOnnx/include/c-api.h`: sherpa-onnx header, Apache-2.0. [Full text](THIRD_PARTY_LICENSES/sherpa-onnx-Apache-2.0.txt).
- `Sources/CRNNoise/include/rnnoise.h`: RNNoise header, BSD-3-Clause; notice kept in the file. [Full text](THIRD_PARTY_LICENSES/rnnoise-BSD-3-Clause.txt).

## Models (downloaded separately, not in this repository or the app bundle)

| Local ID | License on the model page | Source |
|---|---|---|
| `ivrit-turbo-f16` | Apache-2.0 | https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml |
| `ivrit-turbo-q8` | Apache-2.0; **modified**: quantized to Q8_0 locally from `ivrit-turbo-f16` | same |
| `ivrit-large-v3-f16` | Apache-2.0 | https://huggingface.co/ivrit-ai/whisper-large-v3-ggml |
| `whisper-turbo-f16`, `whisper-turbo-q8` | MIT | https://huggingface.co/ggerganov/whisper.cpp, from OpenAI Whisper |
| `zipformer2-he-sherpa-int8` | CC BY 4.0 | Developed by Yakov Kolani; https://huggingface.co/ivrit-ai/zipformer2-66m-streaming-he, mirror of https://huggingface.co/thewh1teagle/zipformer2-66m-streaming-he |
| `dictalm-3.0-1.7b-q4km` | Apache-2.0 | Model by Dicta: https://huggingface.co/dicta-il/DictaLM-3.0-1.7B-Instruct; GGUF conversion: https://huggingface.co/Aminadaven/DictaLM-3.0-1.7B-Instruct-GGUF |
| `qwen3-4b-q4km` | Apache-2.0 | https://huggingface.co/Qwen/Qwen3-4B-GGUF |

## External tool, not shipped

FFmpeg, run from an existing Homebrew installation for audio import. LGPL-2.1-or-later, or GPL when built with GPL parts. https://ffmpeg.org/legal.html

Product names in the vocabulary lists belong to their owners and are used only to spell those names.
