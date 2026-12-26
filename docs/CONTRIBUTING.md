# Contributing to Read Text

Use an Apple silicon Mac running macOS 27 or later, Xcode 27 with its command-line tools selected, Python 3.12 on your PATH and network access. Work from a Git checkout. A downloaded source directory without Git metadata needs its own local Git repository and a reviewed initial commit before packaging.

## Build a local test copy

From the project root, run the following command.

```sh
/bin/zsh -f Scripts/package.sh --candidate
```

The script stages project inputs, builds the pinned native Voicebox dependency and checks notices. It verifies the app’s ad hoc signature, then creates and verifies a DMG in `.build/private-candidate/`. The app has not been notarized by Apple. The candidate has a separate app identity and Keychain service. It is for local testing. Opening the Xcode project alone skips the native packaging step.

Packaging also builds the managed Python socket extension with Xcode and stages the matching HTTP client and license. It verifies the pinned source inputs and runs offline checks without application guards. The first local installation downloads the pinned interpreter. On an older installation, choose **Update Runtime…** for each local service in turn. Verify the actual interpreter, not just the package inventory, with `path/to/venv/bin/python -ISB Tests/python_security.py`. A manually supplied system Python is outside this update path.

For an isolated run, copy the candidate app from the image to a writable test folder. Launch its executable with `READTEXT_LOCAL_ROOT` set to an absolute disposable directory. Grant Accessibility only to the test copy when you need selection access. Quit it and remove its temporary permission after testing. Keep production service folders and model caches separate.

The source copy of `install.sh` is a packaging template. It refuses to run without the build number and DMG digest supplied at packaging time. Candidate scripts accept only `--dmg FILE`. The release script downloads the exact pinned image by default.

Before publishing, build from a clean commit with `/bin/zsh -f Scripts/package.sh`. Keep the build records private. With the release artifacts in `.build/distribution`, run `/bin/bash Tests/distribution.sh "/path/to/previous/Read Text.app"` using a copy from the verified previous DMG. Without an argument, the test reinstalls the current build and misses the cross-version upgrade.

The test runs installer copies under macOS `sandbox-exec` with writes confined to a temporary home and staging directory. It substitutes both Applications folders, app state, preferences, confirmation input and Keychain commands. It disables Finder automation, app launches and downloads. If the sandbox cannot start, use an isolated test Mac that supports it. Never run the packaged installer directly for this test.

## Check a change

Use a separate macOS test account for desktop checks. Run only the checks relevant to the change. These examples need no cloud credentials or model downloads.

```sh
python3.12 -IB Tests/distribution_notices.py
python3.12 -IB Tests/provenance_checks.py
python3.12 -IB Tests/release_checks.py
python3.12 -IB Tests/runtime_guards.py
python3.12 -IB Tests/service_checks.py
python3.12 -IB Tests/isolation_checks.py
python3.12 -IB Tests/installation_checks.py
/bin/bash Tests/distribution.sh --purge-only
READTEXT_SILENT_QA=1 /bin/zsh -f Scripts/check.sh --local-only
```

The [GitHub Actions workflow](../.github/workflows/checks.yml) runs these checks and shell syntax checks on pushes and pull requests to `main`. The service fixtures use temporary files and loopback ports.

The `--purge-only` test uses a temporary home, simulated app state, preferences, confirmation and Keychain commands. A signed stub exercises downgrade protection, migration, replacement, rollback and uninstall without mounting a DMG. If the app changes during rollback, the installer leaves the unexpected copy in place and reports where to recover the previous one. Inspect both copies before retrying.

The candidate test requires a local image and skips the current-build shortcut and full uninstall tests. Run the full distribution test with the release image before publishing.

The last command compiles Swift checks. The `--local-only` suite uses offline audio rendering and fixtures to test localization, selection, segmentation, highlight timing and response handling. It also simulates permission loss, retries and service or configuration changes, and checks that local setup never asks for an OpenAI key. Each run uses a fresh path under `READTEXT_LOCAL_ROOT` or the system temporary directory for service pairing files.

Live speech, device recovery and FFmpeg export checks run separately. Optional audio timing tests need separately supplied recordings. Keep recordings, pairing files, keys, model weights and machine-specific logs out of changes.

### Optional local service checks

CI tests the clients with synthetic credentials and simulated responses. For manual checks, use a fresh, disposable V2 installation under this checkout's `.build/` with a regular `.read-text-test` marker file at its root. Prepare the portable interpreter and required model files separately. Never copy production identities, link files from an existing installation or share the directory with a running app.

* `Tests/portable_smoke.py ROOT RESOURCES` checks both prepared services. `RESOURCES` is the matching LocalSpeech resource directory.
* `Tests/retention_checks.py ROOT RESOURCES mlx:normal voicebox:normal` uses synthetic speech and scans the temporary home and service data. Use `manual` for an independent service, `interrupt` for forced termination and `restart` for startup and shutdown only. Run interruption tests only on a disposable copy.
* `Tests/managed_integration.py ROOT MLX_PORT VOICEBOX_PORT` expects two already running test services with distinct temporary loopback ports, separate test identities and cached Qwen weights. Start them with the matching launcher so each runs in its own V2 directory. The client checks both listeners with macOS `lsof` before making requests and verifies the pinned certificate on each connection. For app-owned services set `READTEXT_CONTROL_OWNER=isolated-check` at service launch and keep the control pipes open. This client neither launches nor stops those services.

Run these scripts with `python3.12 -IB`. The first two launch offline children under macOS `sandbox-exec` with writes confined to the test tree and outbound IP connections limited to the selected loopback port. Apply the same isolation when starting a separate pair. Leave live services and their ports alone.

For Swift speech checks, run **one service at a time** to limit memory pressure. Start a dedicated manual service in the same offline sandbox described above, without `READTEXT_CONTROL_OWNER`. Use 28582 for MLX Audio or 28583 for Voicebox. If the port is busy, stop the check and leave the listener alone. Set `ROOT` to the absolute disposable root. Stop the test service before starting the other one.

```sh
# Use voicebox instead of mlx for the Voicebox run.
READTEXT_LOCAL_ROOT="$ROOT" READTEXT_PAIRED_CHECK=1 READTEXT_PAIRED_SPEECH=mlx /bin/zsh -f Scripts/check.sh
```

The script verifies the runtime and listener before launching the client in a sandbox. With Qwen and Serena, it checks two complete streams for sustained signal in memory without playback or export. It cannot assess pronunciation. To test wrong-port rejection, run both isolated services under the same root and omit `READTEXT_PAIRED_SPEECH`. Setting it to `1` also synthesizes on both services and can keep both models in memory. Avoid concurrent readings and stop the test services if memory pressure rises.

For Japanese, replace `mlx` in the command above with `mlx-ja` or `voicebox-ja` for the corresponding single test service. The client requires Qwen 0.6B and the Japanese Ono Anna preset. It synthesizes three fixed passages once each, in memory, without playback or export. It reports first-packet latency, duration, active signal and the longest quiet interval in complete 20 ms windows. Each passage must have at least two seconds of active signal covering at least a third of its duration.

These are signal checks only. They cannot verify spoken content or pronunciation. The offline Japanese sentence test supplies a known boundary and simulated timestamps to check text ranges and seeking. Neither test measures live highlight accuracy, transcribes speech or installs macOS language resources.

For an optional on-device timing diagnostic, use `mlx-ja-timing` or `voicebox-ja-timing` with **ja-JP already installed**. The check never requests language assets. The launcher limits the timing client to five minutes. Stop the separate test service even if the client fails or times out.

After synthesis the client feeds the same in-memory audio to SpeechTranscriber twice, first at the recorded packet intervals and then without delays. It rejects missing, overlapping or out-of-bounds final timings for letters and numbers. It prints the fixed passages' transcriptions, final timing ranges and candidate matches against Japanese tokenizer boundaries. A sentence head counts only if its first token matches. Check repeated characters against the transcript before interpreting these counts. A match can refer to the wrong occurrence.

Each `word` row gives the original UTF-16 offset and length, start and end in audio seconds, when the final range and times became continuously available, and whether the word begins a sentence. Availability is measured in seconds from the start of feeding the analyzer, after setup. These diagnostics do not play audio, evaluate pronunciation or measure the displayed highlight. Coverage and latency vary by system and are excluded from CI.

Use `mlx-ja-sentences` or `voicebox-ja-sentences` for the separate sentence experiment, with the same isolation, installed resource and timeout. It recognizes the original three passages and one additional passage as packets arrive. Two consecutive active 20 ms windows provide the opening estimate. Check the first recognized text against the original opening. Later candidates need a unique prefix at a timed run boundary immediately after the previous sentence's ending. Matching stops at a missing, ambiguous or out-of-order boundary. A provisional match needs two consecutive observations.

After each stream the client replays the same in-memory audio twice at the recorded pace, including initial and final delays. Replay order alternates. The control uses normal recognition. The pause replay requests finalization through a point 100 ms into silence after 360 ms of quiet following speech. It skips the request if the same packet already contains another active window. Packet delivery continues independently.

Each `cut` records the target frame, triggering packet, request time and amount of audio received. The phase is checked retrospectively. `quiet` means the request preceded the observed resumption. `resumed` means the request fell behind. `open` means there was no confirmed resumption, including trailing silence. A request can occur inside a sentence. Exclude pairs with analyzer input or end-marker drift over 20 ms. Never attribute a gain to an internal pause solely from an earlier final result, especially after an open or delayed request.

The `arrivals` row pairs cumulative audio seconds with elapsed request time. The repeated final length marks the end of input. Each `sentence` row shows the UTF-16 offset and estimated onset in audio seconds. The simulated playback deadline, first observation and readiness are seconds from the request. The estimate includes buffering and stalls. The opening uses signal detection time. Later rows can include stable provisional results. Each `final updates` entry pairs an audio end with its arrival time. Compare `ready` on the `confirmation` rows for the same sentence. Finalizing the preceding sentence alone cannot establish when the next one became available.

Conflicts include an unconfirmed opening, an opening time discrepancy over 150 ms, a first run entirely inside sustained quiet, or a resumption more than 150 ms from the run start between the previous word's end and this run's end. Quiet never selects a sentence. An opening or relevant resumption is uncertain if the energy check is missing or differs by over 150 ms. `priorOK` requires all earlier heads to be free of conflicts, uncertainty and withdrawals at or after the deadline. A missing or unreliable next boundary leaves expiry unknown until playback ends.

A `candidate` passes these checks through the current head, has a known unexpired interval and is final within 300 ms of its original deadline. This retrospective screen cannot establish alignment. The experiment never draws a highlight or changes the app's language routes.

A separate `proposal` preserves the original conflict. A confirmed later head inside a single completed pause may move forward by more than 150 ms and at most 600 ms. Both detectors must confirm two active windows within the first lexical run. Readiness waits for both checks and the final match. The interval must still be open at that time. Moving a deadline can reduce reported lag without accelerating recognition.

When changing the portable Python archive, update its release name and the installer’s Python checks together. Verify the original archive checksum before recording the first 32 bytes, the executable SHA-256 and the sorted directory layout used in `managed_python`. The small distribution fixture substitutes its own layout and executable hashes. Check the actual archive separately before release.

## Verify a public release

From a checkout containing both referenced commits, run the following read-only check. It uses the public GitHub API and downloads the three assets over HTTPS. It never runs the downloaded installer.

```sh
python3.12 -IB Scripts/check-release.py v0.1.8
```

The release notes should link **Source commit** and **installer revision** to full GitHub commit IDs. Use the same ID for both when the script ships with the app. The check compares the source link with the remote tag, verifies that the installer commit is available on GitHub and reproduces the script with the tagged version, build and downloaded DMG digest. It checks the asset names, GitHub digests and checksum file. This does not prove how the DMG was built. Keep the build record and run the signature and installation checks separately.

For an installer-only update, record the verified DMG SHA-256 beforehand. After updating the script, checksums and installer link, run the same command with `--expected-dmg` followed by that saved digest. Without this comparison the check only establishes current consistency.

## Propose a change

Describe what the user did, what happened and what you expected. Use a short invented passage to reproduce a reading issue. Include the macOS version, app revision and provider. Add a regression test if possible. Keep the English, Simplified Chinese and Japanese READMEs in sync. Use the exact labels shown in the app. Document any new download, license or data destination.

See [security reporting](../SECURITY.md) before sharing diagnostic information. [Return to Read Text](../README.md).
