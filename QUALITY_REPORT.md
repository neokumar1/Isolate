# Verification report

## Current main

`main` at `c26cceb` (after #2–#7) was verified by hosted [Build & Test run 52902525192](https://github.com/neokumar1/Isolate/actions/runs/52902525192). Both jobs passed with the pinned model (`model-htdemucs-v1`, SHA-256 `c497133349d2396a2e865827255d9ceeecc8ce0bee6e25febcac7b04187adc37`):

| Hosted job | Result |
| --- | --- |
| `macos-26` | **210 tests, 4 skipped, 0 failures** |
| `macos-15` | **210 tests, 9 skipped, 0 failures** |

macOS 26 requires real model inference. macOS 15 allows the verified refusal of its incompatible Core ML runtime, so inference tests skip there. The public [v1.3.2 release](https://github.com/neokumar1/Isolate/releases/tag/v1.3.2) remains the Latest download; its publication checks are on that release and in [CHANGELOG.md](CHANGELOG.md).

## Remaining verification

1. **Separation on real macOS 14 and 15 Macs is unverified.** Hosted machines show Core ML's CPU path is wrong there. Which path a real Mac uses depends on its hardware, so separation may work or may be refused with a clear message. Isolate refuses paths that fail its model check. Test on a physical macOS 14 or 15 Mac, or raise the minimum to macOS 26.
2. **Signing.** Builds are ad-hoc signed and not notarized, and the README walks through first-launch approval. Check the downloaded DMG's first launch on macOS 15 or later and on macOS 14.
3. **Listening.** Reconstruction measures alignment and scale, not how good the stems sound. Listen to representative music before announcing.
4. **Not automated:** physical output-device switching (Bluetooth, USB), media keys and the menu bar controller, double-click reset on macOS 26 (hosted runners there drop synthetic clicks; verified on 15 and 27), and the in-place upgrade from a real pre-1.3 library.
5. **Distribution follow-up.** A clean Homebrew install and the browser-download Gatekeeper flow still need testing on another Mac. See [RELEASE.md](RELEASE.md) and [LAUNCH.md](LAUNCH.md).
