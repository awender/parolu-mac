# Parolu!

Native Esperanto document reader, library and audiobook creator for Apple platforms. The Apple port uses SwiftUI, PDFKit, AVFoundation, and the same Vera model and Esperanto pronunciation reference as Parolu! for Windows.

## Build and verification

The shared Xcode project is generated from `project.yml` by pinned XcodeGen 2.44.1. The schemes are `Parolu-macOS` and `Parolu-iOS`. The app bundle ID is `hu.ilei.parolu.app`. macOS 14+ is configured for Apple Silicon because the Microsoft 1.31.1 NuGet Apple desktop binary contains only arm64. iOS and iPadOS 17+ share one device application with targeted device families 1 and 2. The Apple targets do not declare an Apple development team.

The Windows release entry point is `python Tools/transfer.py submit-reviewed` after the reviewed candidate commit. It captures the current, byte-identical central model and configuration and the supplied classics. It transfers encrypted inputs by content ID to the candidate workflow. The GitHub workflow verifies the encrypted payload and the embedded resource hashes. The release key stays in the local ignored build directory and the repository's encrypted Actions secret. The encrypted transport protects the supplied content in the public repository. Transfer is for internal verification.

The workflow builds on the stable Xcode supplied by GitHub's `macos-26` image. It runs exact phoneme and ID fixtures, offline inference into memory, document and export checks and native Mac/iPhone/iPad UI tests. It captures actual reader, classics, library and export screens. It then builds the Release app, checks the mounted DMG and the real ARM64 device IPA, and returns encrypted outputs. The release entry point follows the exact CI run, retrieves, verifies and installs its outputs in local `DIST`. The `retrieve --run-id RUN --commit SHA` subcommand can resume a separate retrieval. The script retains verified output in staging when a prior DIST exists.

The DMG uses ad hoc signing. The IPA is a candidate for end-user re-signing with their own Apple account. The embedded Vera extension uses Apple's speech-provider API. Compatibility with Personal Team provisioning, VoiceOver selection, and physical-device installation require separate verification.

### Public release distribution

After review, validation, local DIST retrieval and cleanup, run `python Tools/transfer.py publish-dist --push-reviewed` as the final release command. It fast-forwards `origin/main` to the verified commit and proceeds to upload automatically. For a retry or when the verified source is already on `origin/main`, omit `--push-reviewed`. Use `--dist <verified-directory>` when publishing from verified staging. Use the existing GitHub CLI login with read access to the development repository and release write access to `awender/parolu-mac-releases`. The command uses `Config/PublicRelease.md` by default. Keep the third-party source and notice links available independently of development repository visibility.

The command publishes the verified DMG and shared iPhone/iPad IPA to the [public distribution repository](https://github.com/awender/parolu-mac-releases) under the actual bundle version. It verifies both anonymous `releases/latest/download/` links and retains previous versions. The existing verified DIST can be reused after a publication failure.

## Source and licenses

Parolu! application source is proprietary. The [application license](LICENSE) is bundled with the installers. The Esperanto logic, original artwork and shipped fixture expectations were adapted from the Windows Parolu! reference at `df10687593f945f9b2f7fe14ee7daf40c72fda99`. The Vera phonemizer derives from ONNX Player revision `7993acecf3d014dcbf22b6ca6a0b2ff8cadd1727`. The `simple.doc` fixture originates from Apache POI.

- [Microsoft ONNX Runtime package 1.31.1](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.31.1)
- [ZIPFoundation 0.9.20](https://github.com/weichsel/ZIPFoundation/tree/0.9.20) and [SwiftSoup 2.8.8](https://github.com/scinfu/SwiftSoup/tree/2.8.8)
- [swift-cmark 0.8.0](https://github.com/swiftlang/swift-cmark/tree/0.8.0)
- [Tesseract 5.5.2 Apple packaging](https://github.com/lexiaoyao20/tesseract-Apple/tree/5.5.2), [Tesseract source](https://github.com/tesseract-ocr/tesseract), [Esperanto OCR data](https://github.com/tesseract-ocr/tessdata_fast)
- [LAME Apple packaging 3.100.3](https://github.com/BB9z/LAME-xcframework/tree/3.100.3) and [LAME source](https://lame.sourceforge.io/)

The supplied Vera model and EPUBs are independent build inputs. Third-party components retain their own licenses. The public release notes identify the corresponding source of the bundled LAME framework.
