# Build RemAInder for macOS

Implement a native macOS menu bar app called **RemAInder**, developed by **Vriksh Apps**. It shows how much subscription quota is available for Antigravity CLI (`agy`), OpenAI Codex CLI (`codex`), and Claude Code (`claude`). Build the working app in the repository. Inspect its existing instructions and conventions first. If it is empty, create an Xcode project with a shared scheme, a macOS app target, and a test target. Use Swift, SwiftUI, and AppKit where needed. Target macOS 14 or later for a directly distributed first release. Use native frameworks and Foundation unless a dependency has a clear benefit.

## Menu bar and popover

- Run as a menu bar utility with no Dock icon. Keep the status item visible while the app runs, subject to macOS placement and available space. Show a single compact status item with each enabled provider's icon immediately followed by its quota percentage. Keep the provider order stable and configurable. The default layout should visually read as `[Antigravity icon] 74%   [Codex icon] 62%   [Claude Code icon] 81%`. Use monospaced digits, a sensible hit target, and accessible labels that include provider, window, percentage mode, and freshness.
- Use accurate provider logo assets in the provider slots where permission and approved artwork are available. Keep each asset replaceable in the asset catalog and record its provenance. Provide distinct neutral fallback glyphs for any unavailable asset. Use separate RemAInder artwork for the app icon. Keep provider artwork in its approved form for light and dark appearances.
- The menu bar defaults to **Remaining**. Changing to **Consumed** in Settings should update the menu bar and popover immediately from the cached values. Use the same interpretation everywhere. Display `N/A` when a percentage is unavailable and expose the actual count in the popover when a provider reports count-only quota. Format stale values visibly and show the last successful observation time in the popover.
- Clicking opens a SwiftUI popover with a compact card per enabled provider. Show each reported quota bucket and window, a straightforward progress indicator, and the next reset countdown when known. Include provider-specific **Refresh**, global **Refresh All**, **Settings…**, **About RemAInder**, and **Quit RemAInder**. Keep the last snapshot visible during refresh. If all providers are disabled, keep an app glyph in the menu bar so Settings remains reachable.
- Let the user choose which quota bucket and window each provider shows in the menu bar. Default to a provider's main short window when available, then its main longer window. Choose a deterministic default for Antigravity's model group and label the choice in Settings. A user-selected window can go missing after an update. Show that state explicitly and keep the saved preference.

## Settings

| Section | Controls |
| --- | --- |
| **General** | **Automatic refresh** toggle. **Polling interval** slider, editable numeric value, and a dropdown with **Seconds**, **Minutes**, and **Hours**. Default to **3 minutes**. Include **Refresh when the menu opens** and **Launch at login**. Use `SMAppService.mainApp` for the latter and surface the real registration status. |
| **Providers** | Independent enable toggles for **Antigravity CLI**, **Codex CLI**, and **Claude Code**. Show each detected executable, integration state, and actionable errors. Allow choosing an absolute executable path, running a connection check, and restoring automatic detection. Let users choose provider order and the menu bar quota to display. Include setup and removal controls for the Claude status-line integration. |
| **Display** | **Percentage display** with **Remaining** and **Consumed**. Show percentage mode in the popover and accessible description. Include an optional compact layout for crowded menu bars. Keep icon plus percentage as the default. |
| **Notifications** | Optional low-quota notification per provider, off by default, with an editable remaining-percentage threshold. Notify once per bucket and reset window when usage crosses the threshold. Request permission when first enabled. Skip notifications from stale or unavailable readings. |
| **About** | Show the app name, version, build number, and **Developed by Vriksh Apps**. Make **Vriksh Apps** a real link that opens in the default browser. Also make About available directly from the menu bar popover. |

Implement the polling interval as one canonical duration. Use one-unit slider steps with ranges of 5 to 300 seconds, 1 to 120 minutes, and 1 to 24 hours. Apply the same validation to numeric entry. Use an explicit **Apply** action if a unit change rounds or clamps the effective interval. Show the effective interval before applying, preserve it when a conversion is exact, and reschedule immediately after a committed change. Persist all settings across app launches. Automatic refresh off should stop scheduled polling and automatic launch, menu-open, wake, and reset fetches. Manual refresh and incoming Claude status-line snapshots should still work.

Use this exact About URL:

`https://vriksh.ca/?utm_source=remainder&utm_medium=desktop_app&utm_campaign=remainder_macos&utm_content=about_developer_link`

Use `URLComponents` or an equivalent URL builder. Keep attribution in the outbound link and initialize no in-app analytics SDK.

## Quota integrations

Use the user's existing CLI sign-ins. Each adapter should expose its own availability, diagnostics, and snapshots. Add future providers through the same interface after verifying a real quota surface. Ship the three working integrations below with independent toggles.

### Antigravity CLI

- Invoke `agy usage --json` using the installed executable. The documented shell subcommand starts with v1.5.22. Verify actual output from the installed version when available and capture redacted parser fixtures. Handle the actual output envelope and model-group identifiers.
- Keep quota windows and reset times by model group. Preserve count-only quota and distinguish unsupported auth, CLI too old, missing executable, and temporary failure. Gemini API-key auth lacks this quota command.

### Codex CLI

- Start one reusable `codex app-server` subprocess over stdio. Use newline-delimited JSON RPC and the `initialize` request followed by the `initialized` notification. Query `account/rateLimits/read`. Prefer `rateLimitsByLimitId` when present and support the older `rateLimits` response.
- Read actual window durations and reset timestamps from the response. Merge sparse `account/rateLimits/updated` events by bucket without dropping other known fields. Keep periodic reads for changes across sessions and devices. Reconnect with bounded backoff after the subprocess exits. Use account update events where available to clear or rebind account-scoped readings. Keep this connection read-only with no conversations or model turns.

### Claude Code

- Use the documented `statusLine` JSON integration as the default source. Add a small local helper that extracts the supported `rate_limits` windows and reset timestamps from stdin and atomically publishes only those fields and observation metadata. Preserve the existing status-line command, its stdin, its stdout, and its exit behavior through an explicit, reversible setup flow. If a safe automatic merge cannot be verified for the current config, present manual setup instructions. Re-read live settings before updating or uninstalling the integration so later user changes survive.
- Consume the local snapshots as events. Claude Code can omit a quota window, including before a session's first API response and after a window resets. Keep missing values unknown. Concurrent sessions and delayed writes must never replace a newer observation with an older one. An inactive session can leave the last reading stale, so make that state obvious.
- Provide a user-initiated **Refresh from Claude CLI** when the installed version can be read reliably through a short-lived local PTY and the official `/usage` command. Bound time and output, close the process promptly, validate the parser with real captured fixtures, and never send a model prompt. If the CLI opens onboarding, sign-in, or an unexpected screen, surface an actionable state and exit. Keep PTY refresh manual by default. A separate opt-in **Background Claude refresh** may use the polling interval if this integration passes live verification. Keep the status-line path operational independently of the PTY path.

## Scheduling, state, and privacy

- Load the last known snapshots at launch. For polling sources, fetch on launch, on wake when due, when opening the popover if older than the freshness threshold, and shortly after a reported reset. Start with a **60-second** menu-open freshness threshold. Keep schedule and latency controls separate. Compute countdowns locally and wait for a new observation before displaying a reset quota.
- Use one refresh coordinator with at most one in-flight fetch per provider. Cancel or ignore superseded results on disable, account/source change, or quit. Apply bounded request deadlines and jittered retry backoff on transient failures. Honor provider retry timing when exposed. Pause scheduled work during system sleep and coalesce overdue work on wake.
- Store a small Codable snapshot in Application Support with stable provider, bucket and window IDs, normalized percentage or count values, reset time, source, and observation time. Keep raw precision until display. Derive the complementary percentage only from known values. Preserve last good values through temporary errors. Clear or isolate incompatible cached data when account or source changes are detected. Use atomic writes and version cached data.
- Resolve CLI paths without assuming a Finder-launched app inherits the interactive shell's PATH. Check standard install paths and honor the explicit override. Invoke binaries directly with argument arrays and a neutral working directory. Keep stdout and stderr bounded and drained off the main thread. Keep credentials with the provider tools. Store no browser cookies, tokens, prompt contents, or full status-line payloads. Include local, redacted diagnostics that show versions, source, last successful fetch, and error reason.

## Verification and deliverables

- Add fixture-based tests for each provider, including multiple buckets, missing windows, count-only quota, sparse Codex updates, and unknown reset times. Test percent conversion, polling unit conversion, interval changes, provider disable behavior, stale and reset states, concurrent refresh coalescing, Claude status-line preservation, and the exact About URL.
- Build and run the test target with `xcodebuild` where Xcode is available. Verify menu bar readability in light and dark mode and test each locally installed, authenticated provider. Include a clearly labeled mock-data launch mode for development and UI verification without accounts. Report exactly which integrations were fixture-tested and which were verified against live CLIs.
- Deliver the buildable app source, a short README with setup and build/test commands, and a usable Debug app build if the environment supports it. Finish the implementation and verification in this run. Report environment limitations explicitly.

## References

- [Google Antigravity CLI quota command](https://antigravity.google/docs/cli/commands/usage/)
- [OpenAI Codex App Server protocol and account rate limits](https://learn.chatgpt.com/docs/app-server)
- [Codex account protocol and sparse update semantics](https://github.com/openai/codex/blob/main/codex-rs/app-server-protocol/src/protocol/v2/account.rs)
- [Claude Code status-line JSON and update behavior](https://code.claude.com/docs/en/statusline)
- [Claude Code authentication and brand guidance](https://code.claude.com/docs/en/legal-and-compliance)
- [OpenAI brand guidelines](https://openai.com/brand/)
- [Apple Service Management](https://developer.apple.com/documentation/servicemanagement/smappservice)
- [Google Analytics campaign URL parameters](https://support.google.com/analytics/answer/10917952?hl=en)
