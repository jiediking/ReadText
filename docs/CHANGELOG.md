# Changelog

## Unreleased

- Choose **Check for Updates…** in the waveform menu to check for a newer stable version. Open the GitHub release page with **View Release**. The app does not check in the background or install updates automatically.
- The `purge` preview now lists recognized Python installations, partial downloads, service directories and caches. The installer checks for changed files, linked folders and the configured export folder before removal. It preserves unrelated tools and files alongside managed models.
- The rollback test now checks that the restored interpreter points to the same file even when macOS gives the temporary folder two different paths.
- Add automated checks for the installer, local services, Swift reading behavior, notices and build provenance. Local Swift checks render audio offline without opening a sound device.

## Installer update · 2026-12-18

The [updated installer](https://github.com/jiediking/ReadText/commit/0f234048c881771406fcad1c0b132671b5620191) skips downloads for the current build and supports app-only removal and confirmed data removal. The installer and checksums changed. The v0.1.8 app and DMG stayed the same.

## [v0.1.8](https://github.com/jiediking/ReadText/releases/tag/v0.1.8) · Build 46 · 2026-12-18

First public release for Apple silicon Macs running macOS 27 or later.

### Reading

- Read selected text through OpenAI, MLX Audio or Voicebox and switch services from the menu bar. Local reading works without a cloud key.
- Choose word or sentence highlighting. Preserve the opening highlight when returning to Brave and keep paused playback available in the mini player.
- Replay or save completed audio after stopping. Retry an interrupted reading from the beginning.

### Local services

- Show installation and model download progress. Reuse compatible shared Qwen files and recover a missing model revision when it can be verified.
- Offer runtime updates for older installations and keep models and voices during repair.
- Install UniDic Lite with Voicebox and verify Japanese text conversion before accepting the installation.

### Privacy and security

- Recheck Accessibility before sending more selected text and cancel pending selection reads when permission is lost.
- Apply the upstream HTTP and native resolver corrections during managed Python installation. Offer runtime updates for both local services even when their package versions already match.
- Add network and archive checks to managed Python entry points. Disable the automatic Open JTalk dictionary download.

[Return to Read Text](../README.md)
