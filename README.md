# remAInder

See how much of your AI coding quota is left, right from the macOS menu bar.

[Download](https://github.com/Pragith/remAInder/releases/latest) · [Changelog](CHANGELOG.md) · [Report an issue](https://github.com/Pragith/remAInder/issues/new)

## Install

1. Download the `.dmg` from [Releases](https://github.com/Pragith/remAInder/releases).
2. Open it and drag **remAInder** to **Applications**.
3. Launch the installed copy from Applications and eject the disk image.

Requires macOS 14 or later. The same disk image works on Apple silicon and Intel Macs. Keep the app in Applications so macOS can launch it from a stable location and Claude’s status-line command can keep finding it.

## Features

- Show remaining or consumed quota, with reset countdowns and time of the last reading.
- Pick a quota window for each provider and reorder providers in **Settings → Providers**.
- Set an automatic refresh interval, enable low-quota alerts, or launch at login.
- Review cached readings and provider diagnostics from the menu bar.

## Supported tools

| Tool | Setup |
| --- | --- |
| Antigravity CLI | Install `agy` 1.5.22 or later and sign in with a Google account. |
| Codex CLI | Install `codex` and sign in to ChatGPT. |
| Claude Code | Sign in with an eligible subscription or gateway. In **Settings → Providers**, click the Claude Code gear and set up **Status Line**. Use a Claude session to get a reading. |

You can override an executable from its provider settings. For Claude Code, install remAInder at its permanent path before setting up the status line. If you move the app, remove and reinstall its status-line hook.

## Build from source

Open `RemAInder.xcodeproj` in Xcode and run the **RemAInder** scheme, or use:

```sh
xcodebuild -project RemAInder.xcodeproj -scheme RemAInder -destination 'platform=macOS' test
./Scripts/package-macos.sh
```

The packaging script writes a Universal 2 DMG and a SHA-256 checksum to `dist/`. Set `DEVELOPER_ID_APPLICATION` and `NOTARY_PROFILE` to sign and notarize a distribution build. Without those credentials, it produces an ad-hoc signed build for local installation.

Use `--mock --show-popover` as launch arguments to try the interface with sample quota readings. Regenerate the Xcode project with `xcodegen generate` after changing `project.yml`.

## Privacy

Quota readings and preferences stay on your Mac. remAInder uses your existing CLI sign-ins, stores no CLI credentials, and contains no analytics SDK. The About link includes campaign parameters for the developer website.
