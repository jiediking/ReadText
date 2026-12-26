# <img src="Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128.png" width="48" alt="" align="center"> Read Text

**English** · [简体中文](docs/README.zh-CN.md) · [日本語](docs/README.ja.md)

Select text on your Mac and press <kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>R</kbd> to hear it. For English and Chinese, follow along word by word or sentence by sentence in the original window. Your clipboard stays untouched.

## Install on Mac

**Apple silicon · macOS 27 or later** · [Release notes](https://github.com/jiediking/ReadText/releases/tag/v0.1.11) · [SHA-256 checksums](https://github.com/jiediking/ReadText/releases/download/v0.1.11/SHA256SUMS.txt)

**[Download the DMG (v0.1.11)](https://github.com/jiediking/ReadText/releases/download/v0.1.11/Read-Text-0.1.11-macOS-arm64.dmg)** and open it. Drag **Read Text** to **Applications**.

**Install or update in Terminal.** Run the same command again to upgrade. If you already have the current build, it skips the DMG download. The [installer](https://github.com/jiediking/ReadText/releases/latest/download/install.sh) verifies the DMG checksum and app signature before copying Read Text to `/Applications`.

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash
```

Open **Read Text** from **Applications**. This build has not been notarized by Apple. Review any macOS security prompts before continuing.

<details>
<summary><strong>Upgrading and uninstalling</strong></summary>

**Upgrading from v0.1.8?** Use the DMG or Terminal command above. The update menu is available starting with v0.1.9.

Choose **Check for Updates…** from the waveform menu to check GitHub for a newer stable version. If one is available, choose **View Release** to open the official release page. Installer-only changes don’t trigger an update notice. The app never checks in the background or installs updates automatically.

Save any audio you want to keep and quit other copies. Quit Read Text before replacing it from the DMG. The Terminal installer closes and reopens the installed app if it was running. It manages only `/Applications` and the older `~/Applications` location. If selection reading stops after the upgrade, see [Quick help](#quick-help).

**Uninstall the app only.** Keep your settings, Keychain entry, speech runtimes, models and voices for reinstallation.

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash -s -- uninstall
```

**Remove the app and its managed data.** This also works after an ordinary uninstall. It deletes this account’s Read Text settings, local OpenAI key, managed runtimes, caches, voices and models shared by MLX Audio and Voicebox. Cancel if another copy needs them.

**Back up your voices and move personal files out of every listed folder.** Review the paths and estimated size before typing `PURGE` in Terminal. The installer removes the contents of those folders. It can leave unrecognized files under `Local Speech/tools/`. Older installers may skip Python entirely. Keep exported MP3s and external models outside the listed folders. Remove Accessibility access separately in System Settings.

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash -s -- purge
```

</details>

![Illustration of a document with an orange word highlight and a mini player below the menu bar waveform](docs/reading.svg)

*Playback illustration · The blue waveform moves as you listen. Pause, replay or drag the slider without leaving the page.*

<details>
<summary><strong>Build a test copy on your Mac</strong></summary>

You’ll need Xcode 27, its command-line tools, Python 3.12 and internet access. In Terminal, go to the folder you cloned with Git and run this command.

```sh
/bin/zsh -f Scripts/package.sh --candidate && open .build/private-candidate
```

Open the DMG and copy the app to a separate folder you can write to. Launch it from there. This keeps your existing app intact and gives **Read Text Candidate** a place to store local speech data beside it. The app inside the DMG is ad hoc signed and has not been notarized by Apple. See the [build guide](docs/CONTRIBUTING.md).

</details>

## Your first reading

### 1. Choose where speech is generated

On first launch, Read Text opens **Settings → Reading**. If the window doesn’t appear, open the waveform menu and click **Choose a Reading Source**. The default interface language is English. In **App Language**, choose **简体中文** for Simplified Chinese or **日本語** for Japanese. The choice takes effect immediately and is saved for the next launch.

Japanese is available starting with v0.1.10. Changing the interface language keeps your selected voice. Highlighting supports English and Chinese.

| If you want to… | Choose | First step |
| --- | --- | --- |
| Read on your Mac without an API key | **Local → MLX Audio** | Click **Install MLX Audio**. |
| Use Voicebox voices without an API key | **Local → Voicebox** | Click **Install Voicebox**. |
| Use a cloud voice without downloading a model | **OpenAI** | Under **Connection & Permissions**, enter your **Project API Key** and click **Save Key**. |

For **local speech**, start with MLX Audio if you’re unsure. You only need one service. Read Text downloads the runtime for you. Allow 6 GB per service plus space for models.

Once connected, click **Review recommended model…** and download **Qwen3-TTS 0.6B CustomVoice**. Choose a voice for your text’s language, then continue to step 2. Both local services skip the sample.

If you choose **OpenAI**, Read Text saves your key in your Mac’s Keychain. Sample text and selections you read aloud are sent to OpenAI. API charges may apply.

### 2. Allow access to selected text

Read Text uses Accessibility to read your selection and locate it on screen. In **Settings → Connection & Permissions**, check **Accessibility**. If it says **Enabled**, you’re all set. Otherwise follow these steps.

1. If you see **Request Permission**, click it and follow the macOS prompt. If no prompt appears or you’ve already requested access, click **Open Accessibility Settings**.
2. In **System Settings → Privacy & Security**, open **Device Control and Data Access** (called **Accessibility** on some systems). Turn on only the copy you launched (**Read Text** for the release, **Read Text Candidate** for a test build).
3. Return to Read Text. If the status still says **Off**, click **Check Again**.

Local speech is now ready. For OpenAI, open the waveform menu and choose **Skip Sample**, or click **Play Sample** and then **Get Started** when it finishes.

### 3. Try it on this passage

> Morning light ripples across the water. A white heron lifts its wings and takes flight.

Select the two sentences above in your browser or try them in TextEdit. Press **Control + Option + R** or choose **Read Selection** from the waveform menu. Keep the original window in front. Once the highlight appears, you can clear the selection and keep following along.

## While you listen

- **Follow a whole sentence.** In **Settings → Reading → Reading Highlight**, switch from **Word by Word** to **Sentence by Sentence**. The change takes effect immediately.
- **Pause or go back.** The mini player stays visible while paused. Drag the slider to seek, or click the curved arrow to start over.
- **Keep the recording.** After playback stops or finishes, the mini player closes. Open the waveform menu to replay or **Save MP3** before quitting. Choose **Show in Finder** to locate the file.

## Quick help

**I hear speech but see no highlight.** Highlighting supports English and Chinese. Keep the original window in front. macOS may need to download speech resources the first time. Some apps share text without its position on screen. Try the passage above in TextEdit.

**Selection reading stopped after an upgrade.** Open `/Applications/Read Text.app` and check access in [step 2](#2-allow-access-to-selected-text). If the status stays **Off**, click **Check Again** to see the running app’s path.

- If that copy is missing from the list in System Settings, click **+** to add it.
- If its switch is already on, save any audio you need, then quit and reopen that copy.
- If access still fails, quit Read Text. Remove an entry only if you can confirm it belongs to the old version. Reopen the upgraded app and repeat step 2.

**The shortcut does nothing.** Once access is enabled, select the sample passage above. From the waveform menu, choose **Read Selection** or **Read New Selection**. If that works, check **Settings → Keyboard Shortcuts**.

**MP3 export is unavailable.** Saving requires FFmpeg with libmp3lame at `/opt/homebrew/bin/ffmpeg` or `/usr/local/bin/ffmpeg`.

<details>
<summary><strong>Switch services, manage models or repair a local installation</strong></summary>

Switch services from the waveform menu. Automatic management starts only the selected service by default. If startup fails, use **Retry Startup** or **Repair Runtime** when offered. **Update Runtime…** keeps models and voices.

Before updating or repairing a runtime, keep a copy of the previous app and back up your voices. The installer replaces program files. Move any personal files, including saved MP3s, out of those directories first.

**Already using Voicebox?** Upgrading the app keeps your existing runtime. To update Voicebox for v0.1.11, select Voicebox in **Settings → Reading** with automatic management on. Wait for reading and downloads to finish, then choose **Update Runtime…** when offered.

**Going back to an earlier app?** If a runtime update fails verification, Read Text restores the previous components. After a successful update, replacing the app alone leaves the newer runtime in place. If you return to v0.1.10 after updating Voicebox, use **Repair Runtime** as described below.

1. Wait for reading, downloads and installation to finish. Save any recordings you need, quit all copies of Read Text and stop any services you started manually. Restore the previous app from your backup or its original DMG and check Accessibility.
2. If a service won't start, select it in **Settings → Reading** with automatic management on. Choose **Repair Runtime** if offered. This reinstalls the components for that app version and requires internet access and 6 GB of free space. Do not use `purge` or overwrite the entire `Local Speech` folder.

Open **Manage Models…** to add or remove models. Both services can share the same revision from the same repository. Deleting shared files can affect both. The standard app stores local data in `~/Library/Application Support/Read Text/Local Speech/`. The test build uses the separate location described above.

Starting with v0.1.11, **Remove Model…** checks one model folder and moves it to the Trash. Multiple versions, unexpected files, an audio export folder or another app using the service can block removal. Keep personal files outside the model cache.

</details>

## Learn more

[Privacy and data removal](docs/PRIVACY.md) · [Security reports](SECURITY.md) · [Changes](docs/CHANGELOG.md) · [Contributing](docs/CONTRIBUTING.md)

## License

Copyright © 2026 jiediking. The [MIT license](LICENSE) covers original Read Text code. The [app icon](Resources/LocalSpeech/THIRD-PARTY-NOTICES.txt) may be redistributed with Read Text and its source. Standalone use requires separate permission. [Third-party components, models and voices](docs/THIRD-PARTY-NOTICES.md) have their own terms.
