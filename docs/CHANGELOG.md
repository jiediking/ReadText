# Changelog

## [v0.1.11](https://github.com/jiediking/ReadText/releases/tag/v0.1.11) · Build 49 · 2026-12-26

- **Remove Model…** checks the model folder before moving it to the Trash. Removal stops if Read Text finds unexpected files, multiple revisions or an active transfer. Removing a shared model affects both MLX Audio and Voicebox.
- Runtime updates check for saved MP3s in folders they would replace and keep the previous components until the new ones pass verification and the service starts successfully. Local services also recover more reliably after an unexpected app exit.
- New and updated Voicebox installations use Transformers 5.27.0 with Qwen compatibility fixes. Upgrading the app alone keeps the existing runtime. To update it separately, select Voicebox in **Settings → Reading** with automatic management on, then choose **Update Runtime…** when available.
- English, Simplified Chinese and Japanese instructions explain how to restore Accessibility access after an upgrade. Synchronized highlighting still supports English and Chinese.

## [v0.1.10](https://github.com/jiediking/ReadText/releases/tag/v0.1.10) · Build 48 · 2026-12-18

- Choose **日本語** in **Settings → App Language**. The interface switches immediately and remembers your choice on the next launch. Changing the interface language keeps your reading service and voice. Synchronized highlighting still supports English and Chinese.
- The menu now wraps update details and stacks the read and replay buttons when a long keyboard shortcut leaves too little room.

## [v0.1.9](https://github.com/jiediking/ReadText/releases/tag/v0.1.9) · Build 47 · 2026-12-18

- Choose **Check for Updates…** in the waveform menu to check for a newer stable version. Open the GitHub release page with **View Release**. The app does not check in the background or install updates automatically.
- If you use v0.1.8, upgrade with the DMG or the Terminal installer. The v0.1.8 app has no update menu.
- Offline CI checks cover the installer, local services, reading behavior, notices, build provenance and release verification. Distribution tests run installer copies in a temporary directory with macOS write restrictions.

## Installer update · 2026-12-18

The [updated installer](https://github.com/jiediking/ReadText/commit/0f234048c881771406fcad1c0b132671b5620191) skips downloads for the current build and supports app-only removal and confirmed data removal. The installer and checksums changed. The v0.1.8 app and DMG stayed the same.

The installer also [checks app identity](https://github.com/jiediking/ReadText/commit/cddb3ad46b06d4bcfc02274375369af0ea2ccc6a) before replacement, rollback and removal. The `purge` preview lists recognized Python installations, partial downloads, service directories and caches. The installer checks for changed files, linked folders and the configured export folder before removal. These protections also apply to the v0.1.9 installer.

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
