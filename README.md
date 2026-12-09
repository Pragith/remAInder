# RemAInder

Native macOS 14+ menu bar utility by Vriksh Apps. Displays subscription quota from existing Antigravity CLI, Codex CLI, and Claude Code sign-ins. Open the menu bar item to inspect quota windows, reset countdowns in days, hours, and minutes, and provider diagnostics. Use the arrows in the **Order** column under **Settings → Providers** to arrange providers in the dropdown and menu bar. The gear opens Settings, including the About tab.

## Build and run

Open the checked-in Xcode project and select the shared **RemAInder** scheme, or run:

```sh
xcodebuild -project RemAInder.xcodeproj -scheme RemAInder -configuration Debug -derivedDataPath build -destination 'platform=macOS' build
open build/Build/Products/Debug/RemAInder.app
xcodebuild -project RemAInder.xcodeproj -scheme RemAInder -configuration Debug -derivedDataPath build -destination 'platform=macOS' test
```

Regenerate the project with XcodeGen using `xcodegen generate` after changing the target files in `project.yml`. To open a simulated popover without accessing any CLI account, quit an existing instance and use:

```sh
open build/Build/Products/Debug/RemAInder.app --args --mock --show-popover
```

## Provider setup

| Provider | Setup | Quota source |
| --- | --- | --- |
| Antigravity CLI | Install `agy` 1.5.22+ and sign in with a Google account. | `agy usage --json` |
| Codex CLI | Install `codex` and sign in to ChatGPT. | Read-only Codex App Server over stdio |
| Claude Code | Sign in with an eligible subscription or gateway, open **Settings → Providers**, click the Claude Code gear, and click the plus icon under **Status Line**, then use a Claude session. | Status-line events. Refresh reads the latest local snapshot. |

You can override the detected executable for each provider. For Claude, install the app at its permanent path before adding the status line. Setup previews the command and wraps an existing user-level status line. If a project or managed policy overrides the user configuration, use **Manual Setup** and follow the active configuration. Remove the integration from Settings before relocating the app. Interactive and background Claude `/usage` refresh are unavailable pending verification of the terminal output.

Launch at Login opens macOS Login Items when approval is needed. Enabling a low-quota alert requests native notification access and opens Notifications settings if access was previously denied. Settings are local. Versioned quota readings live under `~/Library/Application Support/RemAInder`. The Claude helper writes only supported quota fields and the observation time. The debug mock uses separate preferences and leaves provider sign-ins and quota files alone. The Vriksh link carries campaign parameters and the app contains no analytics SDK.

## Artwork

The app icon is original RemAInder artwork. Provider slots fall back to Apple's SF Symbols. Place approved provider artwork in named image sets `Provider-antigravity`, `Provider-codex`, and `Provider-claude` in the asset catalog if permission is obtained. Provide appropriate appearance variants and record the source and terms here.

## Distribution

The Debug app is locally runnable with ad-hoc signing. The release packaging script builds a Universal 2 app. For public direct distribution, pass a Developer ID Application identity and a configured `notarytool` keychain profile. The script signs, notarizes, staples, and verifies the result before creating the final ZIP.

```sh
./Scripts/package-macos.sh
DEVELOPER_ID_APPLICATION='Developer ID Application: …' NOTARY_PROFILE='…' ./Scripts/package-macos.sh
```
