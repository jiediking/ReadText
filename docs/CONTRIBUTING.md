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

The source copy of `install.sh` is a packaging template. It refuses to run without the build number and DMG digest supplied at packaging time. Candidate scripts accept only `--dmg FILE`. The release script downloads the exact pinned image by default. Before publishing, run `/bin/bash Tests/distribution.sh` with the release artifacts in `.build/distribution` on an isolated Mac. The test substitutes a temporary Applications folder, app state, preferences, confirmation input and Keychain commands.

## Check a change

Use a separate macOS test account for desktop checks. Run only the checks relevant to the change. These examples need no cloud credentials or model downloads.

```sh
python3.12 -IB Tests/distribution_notices.py
python3.12 -IB Tests/provenance_checks.py
python3.12 -IB Tests/runtime_guards.py
python3.12 -IB Tests/service_checks.py
python3.12 -IB Tests/installation_checks.py
/bin/bash Tests/distribution.sh --purge-only
READTEXT_SILENT_QA=1 /bin/zsh -f Scripts/check.sh --local-only
```

The [GitHub Actions workflow](../.github/workflows/checks.yml) runs these checks and shell syntax checks on pushes and pull requests to `main`. The service fixtures use temporary files and loopback ports. The `--purge-only` test uses a temporary home, simulated app state, preferences, confirmation and Keychain commands. It needs no DMG and exercises removal after the app is gone. Run the full distribution test on an isolated Mac before publishing.

The last command compiles Swift checks. The `--local-only` suite uses offline audio rendering. CI also sets `READTEXT_LOCAL_ROOT` to a disposable folder on the runner. Optional audio timing tests need separately supplied recordings. Keep recordings, pairing files, keys, model weights and machine-specific logs out of changes.

When changing the portable Python archive, update its release name and the installer’s Python checks together. Verify the original archive checksum before recording the first 32 bytes, the executable SHA-256 and the sorted directory layout used in `managed_python`. The small distribution fixture substitutes its own layout and executable hashes. Check the actual archive separately before release.

## Propose a change

Describe what the user did, what happened and what you expected. Use a short invented passage to reproduce a reading issue. Include the macOS version, app revision and provider. Add a regression test if possible. Keep the English, Simplified Chinese and Japanese READMEs in sync. Use the exact labels shown in the app. Document any new download, license or data destination.

See [security reporting](../SECURITY.md) before sharing diagnostic information. [Return to Read Text](../README.md).
