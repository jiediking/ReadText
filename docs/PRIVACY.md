# Read Text privacy guide

This guide describes the code in this source tree. For a packaged build, use the documentation for that version.

## Selections and highlighting

When you choose **Read Selection** or press the global shortcut, Read Text uses macOS Accessibility to read the selection in the frontmost app. It may also read related text, ranges, and screen coordinates locally to position highlights, check spaces around links, and identify footnotes. Reading a selection leaves the clipboard alone. The player menu may display the source application and an excerpt of up to 140 characters. Hide the menu before screen sharing if that text is sensitive.

The bundled launcher filters a Voicebox 0.7.2 backend log that otherwise includes the input text. Managed service output is discarded. Manual launches can still show diagnostic messages. Local services can write model caches, profile data, temporary files and logs. Checks on specific speech paths cannot establish that all third-party engines, versions or crash reports are free of text.

With Accessibility permission, Read Text asks a running Brave browser to prepare character positions. This request can stay active when you switch apps, which can increase Brave’s resource use. Preparation only checks and requests the browser’s application-level layout setting. It does not inspect tabs, pages or selections. Read Text tries to restore the setting it enabled on exit or when it detects permission loss. macOS may already block changes after revocation.

Highlighting uses the synthesized audio. macOS may download language resources as needed. This process works without recording from the microphone.

To revoke access, turn off Read Text in **System Settings → Privacy & Security → Accessibility**. Read Text checks permission before sending each selection segment. When it detects revocation, it cancels pending and unfinished selection requests, discards retries and removes highlighting. Requests already sent remain with the recipient. Granting access again requires a fresh reading action. Completed audio remains available for playback and export. Built-in voice previews use sample text and remain available. To stop playback, use **Stop** in the player.

## Where your text goes

- **OpenAI** receives the processed text, voice settings, and reading instructions when you use it to read. A preview sends sample text. The app may connect ahead of time. Check the selected service before reading sensitive material. See [OpenAI API data controls](https://platform.openai.com/docs/guides/your-data).
- **MLX Audio and Voicebox** receive the text on your Mac. Neither needs an OpenAI key. With automatic service management on, Read Text may send a fixed greeting to the selected local model to prepare it. This step reads no selection and discards the audio. If a local service fails, the app keeps your text local. Switching services clears the previous service’s retry content.
- **Download sources** include GitHub, PyPI, and Hugging Face. Installation and model management require network access. Model searches may send search terms, model names, or repository identifiers. Third-party components may download resources as needed, even with a local service selected.

## What stays on your Mac

| Data | Where it lives and how to remove it |
| --- | --- |
| OpenAI key | A local, non-syncing Keychain item. An ordinary uninstall keeps this item. Remove it under **Settings → Connection & Permissions** or use the installer’s confirmed `purge` command. Deleting the local copy leaves the key active with the provider. |
| Reading and retry data | The app keeps the current session’s playback and retry data in memory. You can replay after stopping. Quitting ends the session. |
| Temporary audio | PCM files in `ReadText-Recordings` in the system temporary directory support replay and export. The app attempts deletion when it releases a recording. After an unexpected exit, the next launch removes only idle recordings owned by the current user that match the expected structure. Protected files may remain, as may files left behind if you never reopen the app. |
| Saved MP3 files | You choose the destination folder. Delete exports in Finder. Temporary audio cleanup leaves exports intact. |
| Local services and models | The default folder is `~/Library/Application Support/Read Text/Local Speech/`. It contains runtimes, pairing data, third-party service databases, and the model cache. Check for sharing warnings before deleting models in **Manage Models…**. |
| Settings and logs | Preferences store your language, shortcuts, service, model, voice, and other choices. Diagnostics may include timings and text positions. Review logs before sharing them. Keep keys, pairing files, databases, private selections, and recordings out of bug reports. |

Uninstalling the app leaves some local resources behind. To remove local services entirely, back up any models and voices you need, quit the app, check that no other software uses the folder, then remove the relevant files in Finder. Third-party retention can vary by component version and feature.

[Back to Read Text](../README.md)
