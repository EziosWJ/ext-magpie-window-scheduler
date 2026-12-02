<div align="center">
  <img src="web/icon.svg" width="96" height="96" alt="Codex 5-Hour Window icon">
  <h1>Codex 5-Hour Window</h1>
  <p><strong>Weekly Codex window schedules, verified end to end.</strong></p>
  <p>An Extension Host plugin that inspects Codex 5-hour quota windows through a local Magpie gateway and sends one pinned warmup when a window is idle.</p>
  <p>
    <a href="https://github.com/EziosWJ/ext-magpie-window-scheduler/releases/tag/v0.1"><img src="https://img.shields.io/badge/version-v0.1-blue" alt="Version v0.1"></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT License"></a>
    <a href="https://github.com/EziosWJ/Extension-Host"><img src="https://img.shields.io/badge/Extension_Host-%3E%3D0.1.0-5A6CF3" alt="Extension Host &gt;= 0.1.0"></a>
    <a href="https://github.com/EziosWJ/ext-magpie-window-scheduler/releases"><img src="https://img.shields.io/badge/platform-Linux-FCC624?logo=linux&amp;logoColor=black" alt="Linux"></a>
  </p>
  <p>English · <a href="README.zh-CN.md">简体中文</a></p>
</div>

![Codex 5-Hour Window overview](docs/screenshots/overview.png)

Codex 5-Hour Window is a Lua + web plugin for Extension Host. Each Codex account can have weekly and one-time schedules. At trigger time the plugin reads the account's 5-hour quota window; when the window is idle it sends a single pinned `codex/gpt-6-luna` request, then re-reads the quota to confirm that a new 5-hour window actually started. Tasks and run history live in the plugin's SQLite database.

## Features

- **Weekly schedules per account** — Create multiple host-local time slots for each Codex account and enable them independently.
- **One-time schedules** — Pick a host-local date and time, then reschedule or cancel while the task is waiting. Finished tasks are grouped under a collapsed section.
- **Manual Run now** — Trigger the same check-and-warmup flow for weekly tasks, including disabled tasks.
- **Quota inspection and confirmation** — Reads the 5-hour window before sending and re-reads it afterwards. Post-send outcomes are `New window confirmed`, `Sent, awaiting confirmation`, or `Result unknown`; pre-send checks can skip an active window or fail with a reason.
- **Anti-overlap lock per account** — In-flight runs and same-minute triggers are rejected or recorded as overlaps, so one account never receives concurrent warmups.
- **Persistent history** — Tasks and runs are stored in SQLite, including trigger source, HTTP status, token usage, reset time, and the inferred window start.
- **Connection check** — Lists Codex accounts and their 5-hour / 7-day quota windows without sending a message.

## Requirements

- A Linux host running Extension Host `>= 0.1.0` (standalone `ext` or GoDesk).
- `curl >= 8.3` on the host. The plugin uses `--variable` and `--expand-header` so the API key never appears in process arguments.
- A local Magpie gateway (default `http://127.0.0.1:3425`) with at least one enabled Codex account and readable quota cards.
- Magpie and Extension Host run on the same machine. The plugin calls Magpie from the Lua backend; the browser only talks to Extension Host.

## Installation and usage

1. Download `de.jianwang.magpie-window-scheduler-0.1.0.zip` from [Releases](https://github.com/EziosWJ/ext-magpie-window-scheduler/releases), or build it from source with `ext pkg` (output lands in `dist/`).
2. Install the ZIP in GoDesk's **Extensions** page or the `ext` management page (`/host/`), then enable and start it.
3. Configure `magpieUrl` and `magpieKey` in the extension settings. The default URL targets a local gateway at `http://127.0.0.1:3425`.
4. Open the plugin, switch to **Accounts**, and select **Check connection**. Verify the target Codex account and its 5-hour / 7-day windows.
5. Open **Schedules** and select an account. For **Weekly**, choose a host-local time and weekdays, then enable the task when ready. For **Once**, choose a host-local date and time starting from the next minute, then select **Create and enable**.

A one-time task is marked as missed if the host is down at its scheduled time or the callback arrives after its scheduled minute. On restart, weekly schedules and future one-time tasks resume. Interrupted runs are finalized as cancelled, `Sent, awaiting confirmation`, or `Result unknown` according to their stage. Run history stays available after a task is deleted.

## Configuration

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `magpieUrl` | string | `http://127.0.0.1:3425` | Base URL of the Magpie gateway. A trailing `/v1` is stripped. Plain HTTP is accepted only for `127.0.0.1`, `localhost`, and `[::1]`; any other host must use HTTPS. |
| `magpieKey` | string (secret) | — | Bearer token for the gateway. Must be non-empty and contain no whitespace or control characters. Stored as a secret. |

Both fields have English labels and descriptions in `manifest.json`, with Simplified Chinese translations under `locales["zh-CN"]`.

## Trigger and window verification

1. **Read before send.** At the scheduled time, or on **Run now**, the plugin reads `/v1/magpie/quotas` for the target account and refreshes once through `/v1/magpie/quotas/refresh` if needed. A reading must be fresh (no older than 90 seconds), match exactly one Codex subscription card and one 5-hour window, and carry no error, deferred, or cached `asOf` state.
2. **Decide.** Remaining quota below 100% means the window is already active, so the run is skipped. Exactly 100% remaining (zero used) is treated as idle and the plugin proceeds. Stale readings, duplicate cards, and missing windows block the send.
3. **Send.** The account is pinned with `X-Magpie-Account`; the request uses a unique `X-Magpie-Session`, `model: codex/gpt-6-luna`, `reasoning_effort: low`, and the fixed message `只回复 OK` (“reply OK only”). It is sent to `/v1/chat/completions` with a 35-second timeout.
4. **Confirm.** The plugin re-reads the quota. Positive 5-hour usage observed after the send is recorded as **New window confirmed**; when the reset time matches the send window, the inferred window start is shown too. If the quota has not moved yet, the run stays **Sent, awaiting confirmation**. Timeouts, transport errors, malformed 2xx responses, HTTP 408, and 5xx responses are recorded as **Result unknown**.
5. **Serialize.** A per-account in-memory lock plus a same-minute database check prevents overlap. Scheduled overlaps are recorded and skipped; a manual run returns a conflict. Editing the task or changing gateway settings cancels an in-flight check. Other clients may use the same account, so decisions rely only on the quota state the plugin can read.

## Development and verification

Building requires Go and the [Extension Host](https://github.com/EziosWJ/Extension-Host) source for `ext`; the Lua regression cases need Lua 5.1.

```sh
ext dev                 # run the plugin against a local development host
ext validate --strict . # marketplace metadata and package checks
ext pkg                 # build dist/de.jianwang.magpie-window-scheduler-0.1.0.zip
lua tests/window.lua    # quota-window classification regression cases
```

The web UI is plain HTML, CSS, and JavaScript with no build step. When embedded, it follows the host theme; standalone, it follows the system color scheme.

## License

[MIT](LICENSE).
