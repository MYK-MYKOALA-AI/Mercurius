# Mercurius desktop package contents

The top-level LICENSE covers Mercurius. The Rust dependency list and copies of
their notices are under `licenses/rust/`. This package contains no speech models.
Those are separate downloads with their own terms.

Some Rust crates publish without their licence text. The build adds reviewed
copies of the upstream terms and copyright lines to their folders. It stops on
any crate or version that has not been reviewed.

| Package | Application | Native libraries beside it |
| --- | --- | --- |
| Windows x64 | mercurius.exe | sherpa-onnx-c-api.dll, onnxruntime.dll, onnxruntime_providers_shared.dll |
| Linux x64 and arm64 | mercurius | libsherpa-onnx-c-api.so, libonnxruntime.so |

## Speech libraries

[sherpa-onnx 2.0.4](https://github.com/k2-fsa/sherpa-onnx/tree/v2.0.4)
is under Apache 2.0. See Apache-2.0.txt. Its C API contains the recognizer
core and dependencies that do not appear as separate files in the package.

The [core build](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/sherpa-onnx/csrc/CMakeLists.txt)
and [dependency definitions](https://github.com/k2-fsa/sherpa-onnx/tree/v2.0.4/cmake)
identify Kaldi native fbank, Kaldi native IO, Kaldi decoder, Kaldi HMM GMM,
kaldifst, OpenFst, KISS FFT, simple-sentencepiece, utf8proc, nlohmann/json
and hclust-cpp. Sherpa-dependencies.txt identifies their source revisions
and carries the copyright and licence information. The same notice set is
included across targets even where the linker omits unused code.

[ONNX Runtime 1.28.2](https://github.com/microsoft/onnxruntime/tree/v1.28.2)
and its Windows provider support library use the MIT licence in
ONNX-Runtime-MIT.txt. The upstream ThirdPartyNotices.txt covers embedded
dependencies including Eigen, Protocol Buffers, RE2, Abseil and nlohmann/json.
It includes notices for optional upstream configurations as well.

## Inputs checked 2026-12-30

The default [sherpa-onnx-sys shared archives](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.4)
were inspected without running their binaries. Archive SHA-256 values follow.

| Archive | SHA-256 |
| --- | --- |
| sherpa-onnx-v2.0.4-win-x64-shared-MT-Release-lib.tar.bz2 | 895a0160132486804490370626028fc97eac9c2fa3fcf6284b838ebbe4d15050 |
| sherpa-onnx-v2.0.4-linux-x64-shared-lib.tar.bz2 | aa6c181dc00285bb56ad0c9d7dcce77e536d44e265f96cb87da29cc8761ab242 |
| sherpa-onnx-v2.0.4-linux-aarch64-shared-cpu-lib.tar.bz2 | 1d2aa0aa974438cca101bb7cbf54995bf305ac0f6992d058f2b3fe29b5c2008c |

Recheck these notices when changing native versions or substituting libraries.
