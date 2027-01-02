# Pinger client installer for macOS and Linux

One-line installer and lightweight CLI/background service for [Pinger](https://usepinger.com).
It pings `https://ping.usepinger.com/v1/ping` so your Mac or Linux machine shows as **UP** on
the [dashboard](https://usepinger.com/dashboard), and you get a notification when it stops.

## Install

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)"
```

This installs version 0.2.2. The installer asks for your **Device ID** (the 12-character ID
shown on the dashboard, for example `ab23cd45ef67`). To pass it without a prompt:

```bash
PINGER_DEVICE_ID=ab23cd45ef67 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)"
# or
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)" -- --device-id ab23cd45ef67
```

Requirements: macOS or Linux, `bash` (macOS's built-in bash 3.2 is fine) and `curl`. No Node,
Python or jq is needed.

### What the installer does

1. Checks that you are on macOS or Linux.
2. Reads the Device ID from `--device-id` or `PINGER_DEVICE_ID`. Without either, it keeps the
   Device ID already saved in `~/.config/pinger/config` (no prompt), or, if none is saved, asks
   for one (it reads from your terminal, so it works with `curl | bash` too). The ID is
   trimmed, lowercased and validated.
3. Installs the `pinger` CLI to `~/.local/bin/pinger`. If `~/.local/bin` is not on your `PATH`,
   it adds `export PATH="$HOME/.local/bin:$PATH"` (marked with a `# Added by the Pinger
   installer` comment) to your shell startup file: `~/.zshrc` for zsh, `~/.bash_profile` for
   bash on macOS (or `~/.bash_login`/`~/.profile` if that is what your bash already reads),
   `~/.bashrc` for bash on Linux, and `~/.profile` for other shells. It never adds the line
   twice and skips files that already put `~/.local/bin` on your `PATH`. Open a new terminal
   (or `source` the file it names) to use `pinger` in the current shell. For fish, or if the
   file cannot be written, it prints the command to run instead. Use `--no-modify-path` (or
   `PINGER_NO_MODIFY_PATH=1`) to leave your shell startup files alone.
4. Saves the Device ID to `~/.config/pinger/config` and clears any previous halted state.
5. Sends one test ping right away and prints the result, so the device should flip to **UP**.
6. Registers and starts a background service:
   - **macOS:** launchd agent `~/Library/LaunchAgents/com.usepinger.pinger.plist` (starts at
     login, restarted only if it crashes). launchd runs `~/.local/bin/pinger daemon` directly,
     so System Settings > General > Login Items & Extensions lists it as `pinger`.
   - **Linux:** systemd user service `~/.config/systemd/user/pinger.service`, enabled with
     `systemctl --user`. To keep pinging while you are logged out (for example on a server),
     run `sudo loginctl enable-linger $USER`. Without a systemd user session, pinger runs as a
     background process and the installer prints a `crontab` `@reboot` line that starts it at
     boot.

Re-running the installer upgrades the CLI and keeps the saved Device ID without asking (it
prints `Keeping existing Device ID <Device ID>`). To change the Device ID, run
`pinger set-id <Device ID>`, or re-run the installer with `--device-id <Device ID>` (or
`PINGER_DEVICE_ID`). Use `--no-service` (or `PINGER_SKIP_SERVICE=1`) to install the CLI and
config without a background service.

## Uninstall

```bash
pinger uninstall
```

If `pinger` is not on your `PATH` yet (for example, `zsh: command not found: pinger` in a
terminal that was open during the install), use the full path:

```bash
~/.local/bin/pinger uninstall
```

or the one-line command, which works even if the CLI itself is gone:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)" -- --uninstall
```

This removes the launchd agent or systemd unit, `~/.local/bin/pinger` and `~/.config/pinger/`.
No Device ID is needed. Add `--yes` to skip the confirmation (for example
`pinger uninstall --yes` or `... -- --uninstall --yes`). The `PATH` line the installer added to
your shell startup file is left in place; delete it yourself if you like. You can then delete
the device on the dashboard.

## Commands

| Command | What it does |
| --- | --- |
| `pinger set-id <Device ID>` | Save a new Device ID, clear any halted state, restart the background service and send a test ping. |
| `pinger ping` | Send one ping now and print the HTTP status and the next interval. |
| `pinger status` | Show the Device ID, the install ID, whether pinging is running, stopped or halted (and why), the last ping, the ping interval and the service state. |
| `pinger start` | Start the background service. |
| `pinger stop` | Stop the background service (and any removed-device notifications). It stays stopped after a reboot until `pinger start`. |
| `pinger uninstall [--yes]` | Remove the background service, the CLI and its configuration. |
| `pinger version` | Print the version. |
| `pinger help` | Show help. |

The Device ID is not a secret; `pinger status` always shows it in full.

### What a ping sends

Each ping is a `POST` to `https://ping.usepinger.com/v1/ping` with the Device ID in the
`X-Device-Id` header and this JSON body:

```json
{
  "deviceId": "ab23cd45ef67",
  "source": "macos",
  "appVersion": "0.2.2",
  "osVersion": "macOS 15.2",
  "timestamp": "2027-01-02T06:00:00Z",
  "installId": "3f0c9a52-8d1e-4b7a-9c2f-6e5d4a3b2c1d",
  "hostname": "my-mac.local"
}
```

- `installId` is a random lowercase UUID created once per computer and saved in
  `~/.config/pinger/install-id` (mode 600). It stays the same across pings, restarts,
  re-installs and `pinger set-id`, so the dashboard can tell apart two computers that use the
  same Device ID. Installs made before 0.2.2 create it on their next ping; you don't need to
  re-run the installer. `pinger uninstall` deletes it. If it can't be saved, the ping is sent
  without it.
- `hostname` is the computer's hostname (control characters and surrounding spaces removed, at
  most 256 characters).

### Ping interval

The server decides how often to ping. Each accepted ping returns `pingIntervalSeconds`
(between 60 and 86400, default 300), and pinger waits that long before the next one. You set
the interval for the device on the dashboard, not in the CLI.

Network errors, timeouts and server errors (5xx, 429) never stop pinging; pinger just tries
again after the current interval.

### Pointing a test client at a different ping host

By default the Pinger client sends pings to `https://ping.usepinger.com/v1/ping`. On a test
machine you can send them to another host, such as staging, without changing that default
anywhere else:

```bash
# Persisted: the background service reads it on every run.
echo 'ping_url=https://ping-staging.usepinger.com/v1/ping' >> ~/.config/pinger/config
pinger start          # or: pinger ping, to send one now
pinger status         # Ping URL:       https://ping-staging.usepinger.com/v1/ping (override: ...)

# One command only (wins over the config file):
PINGER_PING_URL=https://ping-staging.usepinger.com/v1/ping pinger ping
```

- Priority: `PINGER_PING_URL`, then `ping_url=` (or `PING_URL=`) in `~/.config/pinger/config`,
  then the default.
- The URL must start with `https://`. `http://localhost` and `http://127.0.0.1` are also
  allowed for local development. Pinger refuses to ping with any other value and `pinger status`
  shows it as `INVALID`.
- `pinger status` always shows the active ping URL and where it came from.
- `pinger set-id` keeps the `ping_url` line. Running the installer with `PINGER_PING_URL` set
  also copies it into the launchd agent or systemd unit.
- To go back to production, delete the `ping_url` line and run `pinger start`.

## Recovering after a rejected Device ID (401/403)

If the server answers **401** or **403** (for example, the device was deleted or its Device ID
was rotated), pinger halts immediately: it records the halt in `~/.config/pinger/state` and
sends no more pings, including after a reboot. `pinger status` shows the HTTP status, reason
and time of the halt.

To recover, copy the Device ID from the [dashboard](https://usepinger.com/dashboard) and run:

```bash
pinger set-id <Device ID>
```

This clears the halt, restarts the background service and sends a test ping. You don't need to
reinstall. If the Device ID didn't change, run `pinger set-id` with the same ID.

### Notification when the device was removed from your dashboard

If you delete the device on the dashboard but leave the Pinger client on the computer, the
server rejects its Device ID and the Pinger client shows a desktop notification:

> **Pinger**: This computer's Pinger client was removed from your dashboard and isn't sending
> pings. Reinstall it or remove it from this computer. To remove it: pinger uninstall

- **When:** only when the server rejects the Device ID (HTTP 401 or 403). Network errors,
  timeouts, DNS or TLS failures, 5xx, 429 and other errors such as 404 never trigger it.
- **Schedule:** one notification at the first rejection, one reminder 1 hour later, then one
  per day. A rejection seen by `pinger ping`, `pinger set-id` or the installer is already
  reported in the terminal, so it counts as the first one and the desktop reminders follow.
  The schedule is kept in `~/.config/pinger/state`, so restarts and reboots don't cause a
  burst of notifications.
- **How it keeps running while halted:** the background service (launchd agent or systemd user
  service) stays up in a halted mode. It never pings; it only checks the saved state and the
  clock every 15 minutes at most. It starts again at login or boot as usual.
- **Reset:** as soon as a ping is accepted again (after `pinger set-id` or reinstalling), the
  schedule resets.
- **Turn it off:** `pinger stop` stops the notifications; `pinger uninstall` removes the Pinger
  client and everything it saved.
- **Where it shows:** macOS uses `osascript` (or `terminal-notifier` if installed); macOS may
  still block it if notifications are turned off. Linux uses `notify-send`, which needs a
  desktop session, so over SSH, on headless servers or without `notify-send` nothing is shown.
  A failed notification never affects the Pinger client. Each notification (or attempt) is
  logged in `~/.config/pinger/pinger.log`.

### Notification when a new version is available

About once a day, while it is pinging normally, the Pinger client's background service checks
`https://usepinger.com/cli/latest.json` for the latest released version. If it is newer than
the installed version, it shows one desktop notification for that version:

> **Pinger**: A new version of the Pinger client (X.Y.Z) is available. Rerun the install
> command from usepinger.com to update.

- **Notify only:** the Pinger client never updates itself. To update, rerun the
  [install command](#install); it keeps your saved Device ID.
- **Once per version:** each newer version is shown once, even across restarts and reboots.
  A still newer release gets its own notification. Older or equal versions are ignored, and
  versions are compared numerically (`0.10.0` is newer than `0.9.0`).
- **Schedule:** at most one check every 20 to 28 hours (randomized, about once a day), with a
  short timeout. The time of the last check and the last notified version are kept in
  `~/.config/pinger/state` (`update_last_check_epoch`, `update_next_check_epoch`,
  `update_notified_version`).
- **Never in the way:** a failed check (no network, timeout, HTTP error, missing file or a
  response without a valid version) is silent, waits for the next day's check and never
  affects pinging or the removed-device notification.
- **Not while halted or stopped:** there are no update checks while pinging is halted (the
  removed-device notification already tells you to reinstall), after `pinger stop`, or
  without a valid Device ID. `pinger ping`, `pinger status` and `pinger set-id` don't check.
- **Where it shows:** the same way as the removed-device notification above (`osascript` or
  `terminal-notifier` on macOS, `notify-send` on Linux). Each check and notification (or
  attempt) is logged in `~/.config/pinger/pinger.log`.

## Files

| Path | Contents |
| --- | --- |
| `~/.local/bin/pinger` | The CLI. |
| `~/.config/pinger/config` | `device_id=<Device ID>` (plain text) and, on a test machine, an optional `ping_url=<URL>`. |
| `~/.config/pinger/install-id` | This computer's install ID, sent as `installId` with every ping. |
| `~/.config/pinger/state` | Running/stopped/halted state, halt reason, last ping result, the server-driven ping interval, the removed-device notification schedule and the new-version check. |
| `~/.config/pinger/pinger.log` | Service log (kept small automatically). |
| `~/Library/LaunchAgents/com.usepinger.pinger.plist` | launchd agent (macOS). |
| `~/.config/systemd/user/pinger.service` | systemd user service (Linux). |

If `XDG_CONFIG_HOME` is set to an absolute path, `~/.config` above becomes `$XDG_CONFIG_HOME`.

## Development

```bash
bash tests/test.sh
```

The tests run every scenario against a temporary `HOME`, a local mock API
(`tests/mock_server.py`, needs `python3`) and stub `launchctl`/`systemctl`/`sleep` commands, so
they never touch your real launchd/systemd session, config or the production API. They cover
install, reinstall (keeping the saved Device ID), the LaunchAgent and version pins, the
automatic `PATH` setup, `install.sh --uninstall`, the `installId`/`hostname` ping fields and the install ID file, the server-driven interval, halting on 401/403, recovery with `set-id`, `status`,
retries on network/5xx/429 errors, the removed-device notification schedule and the
new-version notification (with a mocked clock, a mock `latest.json` and stub
`osascript`/`notify-send`, so no real notification is shown and the real website is never
contacted).

Environment variables for testing: `PINGER_PING_URL` (ping URL; see above), `PINGER_API_URL` (older name for the same thing, used by the tests), `PINGER_CLI_URL` (where
`install.sh` downloads the CLI), `PINGER_LATEST_URL` (where the Pinger client checks for a new
version), `PINGER_SKIP_SERVICE=1` (no background service),
`PINGER_NO_MODIFY_PATH=1` (no shell startup file changes).
