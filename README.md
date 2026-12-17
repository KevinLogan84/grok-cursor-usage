# AI Usage Meter

A macOS menu bar app that shows how much of your AI subscriptions you have used — dynamically showing **only the services you actually use** — with a small read-only iPhone viewer included.

![The AI Usage Meter menu](docs/screenshot.png)

- **Dynamic — only your subscriptions.** On first launch, the app detects which supported AI tools are already signed in on your Mac and shows only those meters. If you only use Grok, you only see Grok. Turn any service on or off anytime in the **Services** tab.
- **Supported AI services:**
  - **Grok** (`grok` CLI or optional `Grok.app`)
  - **Grok Build (formerly Cursor)** (Auto, API, and Grok Bot)
  - **Claude** (5-hour and weekly limits via `Claude.app` or Claude Code CLI)
  - **Antigravity** (5-hour and weekly limits via `agy` CLI — displays both **Gemini** and **Claude & GPT** limits when present)
  - **Gemini App** (separate 5-hour and weekly limits via `gemini.google.com/usage`)
  - **ChatGPT / Codex** (5-hour and weekly limits via Codex CLI)
  - **GitHub Copilot** (monthly premium requests via GitHub CLI / Copilot local auth)
- **Built-in connection helpers.** Click any service in the **Services** tab to open the app, run the CLI sign-in command in Terminal, copy the command, or check connection status.
- **Uniform meters & pace.** Every card shows percent used (green below 50%, yellow from 50%, red from 80%), whether you are under, on pace, or over pace for the window (under is green, on pace or <5% over is yellow, 5%+ over is red), and the exact reset countdown in the time zone selected in Settings.
- **Menu bar at a glance.** Shows the active service badge (`GRK`, `BLD`, `CLD`, `AGY`, `GEM`, `GPT`, `COP`), percent, and status dot.
- **Spike Alerts.** Optional notifications when usage climbs during the day (once or at every step from 5% to 50%).
- **No data collection. No login.** You never create an account or enter a password into this app.

Changes are recorded in the [changelog](CHANGELOG.md).

## No Data Collection, No Login — Why It Needs Local Access

This app collects **zero data** and has **no login of its own**:

- **No account, no passwords, no API keys to enter.** You never sign in to AI Usage Meter.
- **No server, no analytics, no telemetry, no tracking.** The app talks directly from your Mac to the AI provider whose usage you enabled — nothing is ever sent to the developer or any third party.
- **Read-only on your Mac.** It never modifies your apps, databases, Keychain items, or CLI auth files, and it never uploads tokens or credentials to iCloud.

### Why macOS or the app asks for local access

AI providers like Cursor, Anthropic, xAI, Google, OpenAI, and GitHub do not offer a public third-party OAuth API for reading personal subscription quota bars. To show your real usage without asking you to paste passwords or cookies into a third-party app, AI Usage Meter reads the **existing local sign-in** that each official app or CLI already keeps on your Mac — and **only for the services you turn on**:

| Service | What it reads locally | Why that access is needed | Where it connects |
| --- | --- | --- | --- |
| **Grok** | `~/.grok/auth.json` (from `grok login`). Optionally `Grok.app` cookies **only** if you turn on **CLI + Grok.app** in Settings and grant Full Disk Access. | `grok` CLI stores your xAI OAuth session in `auth.json`. Full Disk Access is only needed if you opt into reading `Grok.app`'s sandboxed cookie file. | `cli-chat-proxy.grok.com`, `auth.x.ai` (and `grok.com` if `Grok.app` mode is enabled) |
| **Grok Build (formerly Cursor)** | `~/Library/Application Support/Grok Build` (or `Cursor`) `User/globalStorage/state.vscdb` (access token only — refresh token is never read) and, if encrypted, the macOS Keychain item **"Cursor Safe Storage"**. | Grok Build / Cursor encrypts its local access token using Electron Safe Storage backed by your login Keychain. macOS shows a one-time **Allow** prompt so this app can decrypt the token in memory to request your usage. The decrypted token is never written to disk or logged. | `api2.cursor.sh` |
| **Claude** | `~/Library/Application Support/Claude/config.json` (`oauth:tokenCacheV2`) + the macOS Keychain item **"Claude Safe Storage"**, or `~/.claude/.credentials.json` (Claude Code CLI). | `Claude.app` encrypts its OAuth session cache with Electron Safe Storage in your login Keychain. macOS asks once to allow reading **"Claude Safe Storage"** so this app can decrypt the Claude Code bearer token in memory to read your 5-hour and weekly usage windows. The refresh token is never sent. | `api.anthropic.com` |
| **Antigravity** | Runs your locally installed `agy` CLI (`agy -p /usage --output-format json`) with auto-update and browser launch disabled. | Antigravity already manages your Google sign-in locally and exposes a non-interactive `/usage` JSON report for its own quota pool. Calling `agy` avoids touching Google credentials directly. | Local `agy` CLI |
| **Gemini App** | Reads `gemini.google.com` cookies from Safari / Safari Web Apps (requires Full Disk Access), Google Chrome (encrypted via **"Chrome Safe Storage"**), or an optional manual Cookie header stored in your login Keychain. | The consumer Gemini App quota pool (`gemini.google.com/usage`) is separate from Antigravity. Browser cookies are kept strictly in memory (or your Keychain if pasted manually) and never written to disk logs or iCloud. | `gemini.google.com` |
| **ChatGPT / Codex** | `~/.codex/auth.json` (or `$CODEX_HOME/auth.json`) created by `codex login`. | The Codex CLI stores your ChatGPT OAuth access token locally in `auth.json`, which authorizes reading your 5-hour and weekly rate-limit windows. | `chatgpt.com` |
| **GitHub Copilot** | `~/.config/github-copilot/apps.json` or `gh auth token` from GitHub CLI (`gh auth login`). | Uses your existing local GitHub CLI / Copilot OAuth token to read your monthly Copilot premium-request quota. | `api.github.com` |

**Other local storage and network activity:**
- **Preferences:** Your enabled services, text size, appearance, and Spike Alert thresholds are stored in standard macOS `UserDefaults`.
- **iCloud (optional, for the iPhone viewer):** Only the latest display numbers (percentages, pace, reset times, and enabled service names) are written to your personal iCloud key-value store. **Sign-in tokens and credentials are never written to iCloud.**
- **Update check:** Once a day, the app makes an unauthenticated GET request to `api.github.com` to check if a newer public release exists. It sends no usage numbers, sign-ins, or account names.

## Install

The Mac app is a Developer ID–signed, Apple-notarized download on [GitHub Releases](https://github.com/KevinLogan84/grok-cursor-usage/releases/latest).

1. Download [AI-Usage-Meter-macOS.zip](https://github.com/KevinLogan84/grok-cursor-usage/releases/latest/download/AI-Usage-Meter-macOS.zip).
2. Unzip it.
3. Drag **AI Usage Meter.app** to `/Applications`.
4. Open it. Look in the menu bar for the two-line usage item (there is no Dock icon).
5. Click it to see your detected subscriptions, or open the **Services** tab to add or connect more AI services.
6. Turn on **Open at Login** in the **Settings** tab.

The iPhone viewer is not in the zip. It is [build from source](#build-from-source) only.

## Requirements

- macOS 14 or later
- At least one supported AI app or CLI signed in on the same Mac

## Using it

- **Usage tab:** Shows only the services you have enabled. Usage reloads at launch, every minute, right after a 5-hour/weekly window resets, and whenever you click **Refresh** (`⌘R`).
- **Services tab:** Toggle any of the 7 AI services on or off. Expand any service to see its status (`Connected`, `Sign in`, or `Setup`) and one-click helpers to open the app, run the sign-in command in Terminal, copy the command, select a Google account slot (`/u/0`–`/u/9`) or paste a Cookie header for Gemini App, or check connection.
- **Settings tab:** Text Size (75%–125%), Appearance (System, Light, Dark), Grok Sign-In mode (when Grok is enabled), Open at Login, Spike Alerts, **Guide**, and **Send Feedback**.

## Troubleshooting

- **macOS asks to use the Keychain ("Cursor Safe Storage", "Claude Safe Storage", or "Chrome Safe Storage"):** Click **Allow** once. The decrypted token stays in memory for the current run and is never written to disk. If you click **Don't Allow**, click **Refresh** later to be asked again.
- **A service shows "Sign in" or "Expired":** Click the inline **Connect** button on its card (or open the **Services** tab) to open the app or run the CLI login command in Terminal, then click **Check Connection** / **Refresh**.
- **Grok.app is signed in, but Grok is blank:** Switch **Grok Sign-In** to **CLI + Grok.app** in **Settings**, then enable this app under **System Settings → Privacy & Security → Full Disk Access**.
- **A bar went blank after it used to work:** Providers do not guarantee private usage endpoints. Check for an **Update** banner at the top of the menu, or check [GitHub Releases](https://github.com/KevinLogan84/grok-cursor-usage/releases/latest) / [open an issue](https://github.com/KevinLogan84/grok-cursor-usage/issues).

## iPhone viewer (optional)

The **GrokCursorUsageIOS** target is read-only. It never signs in to any AI service and only displays the enabled services from the latest snapshot your Mac wrote to your personal iCloud.

Building it requires a paid Apple Developer Program membership, your own bundle IDs, and your own iCloud container:

1. Sign the Mac and iPhone into the same Apple ID.
2. Create an iCloud container in Apple Developer (e.g., `iCloud.com.yourname.grokcursorusage`).
3. Replace `iCloud.com.grokcursorusage` with that container in both entitlements files:
   - `GrokCursorUsage/GrokCursorUsage.entitlements`
   - `GrokCursorUsageIOS/GrokCursorUsageIOS.entitlements`
4. Leave the key-value store identifier as `$(TeamIdentifierPrefix)com.grokcursorusage` in both entitlements files.
5. Select the **GrokCursorUsageIOS** scheme, choose your iPhone, and press `⌘R` (requires iOS 26).

## Build from source

```bash
git clone https://github.com/KevinLogan84/grok-cursor-usage.git
cd grok-cursor-usage
open GrokCursorUsage.xcodeproj
```

1. Select the **GrokCursorUsage** scheme and set **Team** to your Apple ID under **Signing & Capabilities**.
2. If using a free Personal Team, remove the three `icloud` / `ubiquity` keys from `GrokCursorUsage/GrokCursorUsage.entitlements` (everything on the Mac still works; skip the iPhone target).
3. Press `⌘R`.

## Tests

```bash
xcodebuild test -project GrokCursorUsage.xcodeproj -scheme GrokCursorUsage -destination 'platform=macOS' \
  -only-testing:GrokCursorUsageTests CODE_SIGNING_ALLOWED=NO
```

## Feedback

Questions, bugs, or ideas? Email [kevinlogan@mail.grokbot.com](mailto:kevinlogan@mail.grokbot.com), or open an issue on GitHub.

## License

[MIT](LICENSE). Copyright (c) 2026 Kevin Logan.

Not affiliated with, endorsed by, or sponsored by Anysphere (Cursor), xAI (Grok), Anthropic (Claude), Google (Gemini / Antigravity), OpenAI (ChatGPT / Codex), or GitHub (Copilot). All trademarks belong to their respective owners.
