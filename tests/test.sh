#!/usr/bin/env bash
#
# Test suite for install.sh and bin/pinger.  Run with: bash tests/test.sh
#
# Every test runs with a throwaway HOME (mktemp -d), a minimal environment
# (env -i), a local mock API (tests/mock_server.py) and stub launchctl,
# systemctl, loginctl and sleep commands that only log their arguments, so
# nothing touches the real launchd/systemd session, the real HOME or the real API.
# osascript and notify-send are stubbed too (logged to $H/.stub/notify.log), so no
# real desktop notification is ever shown; PINGER_NOW_EPOCH mocks the clock.

REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP_ROOT=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/pinger-tests.XXXXXX")" && pwd -P)
MOCK_DIR="$TMP_ROOT/mock"
FAKEBIN="$TMP_ROOT/fakebin"
NL='
'
PASS=0
FAIL=0
FAILED=""
CURRENT=""
MOCK_PID=""

ID1=ab23cd45ef67
ID2=zz98yx76wv54
ID3=hjkmnpqrstuv

cleanup() {
  if [ -n "$MOCK_PID" ]; then
    kill "$MOCK_PID" 2>/dev/null
    wait "$MOCK_PID" 2>/dev/null
  fi
  case "$TMP_ROOT" in */pinger-tests.*) rm -rf "$TMP_ROOT" ;; esac
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------

ok() {
  PASS=$((PASS + 1))
  printf '  ok    %s\n' "$1"
}

bad() {
  FAIL=$((FAIL + 1))
  FAILED="$FAILED$NL  [$CURRENT] $1"
  printf '  FAIL  %s\n' "$1"
  if [ -n "${2:-}" ]; then printf '%s\n' "$2" | sed 's/^/          | /'; fi
}

check() {
  local desc="$1"
  shift
  if "$@"; then ok "$desc"; else bad "$desc"; fi
}

assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected: '$2'${NL}actual:   '$3'"; fi
}

assert_contains() {
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "missing: '$3'${NL}in:${NL}$2" ;;
  esac
}

assert_not_contains() {
  case "$2" in
    *"$3"*) bad "$1" "unexpected: '$3'${NL}in:${NL}$2" ;;
    *) ok "$1" ;;
  esac
}

file_text() { cat "$1" 2>/dev/null; }

begin() {
  CURRENT="$1"
  printf '\n%s\n' "$1"
}

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

write_stubs() {
  mkdir -p "$FAKEBIN"
  cat >"$FAKEBIN/launchctl" <<'EOF'
#!/bin/sh
echo "launchctl $*" >>"${STUB_LOG:-/dev/null}"
loaded="${STUB_STATE:?}/launchd-loaded"
case "$1" in
  bootstrap | load) : >"$loaded" ;;
  bootout | unload) if [ -f "$loaded" ]; then rm -f "$loaded"; else exit 3; fi ;;
  print | list) [ -f "$loaded" ] || exit 113 ;;
esac
exit 0
EOF
  cat >"$FAKEBIN/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>"${STUB_LOG:-/dev/null}"
if [ -n "${STUB_NO_SYSTEMD:-}" ]; then
  echo "Failed to connect to bus: No medium found" >&2
  exit 1
fi
active="${STUB_STATE:?}/systemd-active"
verb=""
for a in "$@"; do
  case "$a" in -*) ;; *) verb="$a"; break ;; esac
done
case "$verb" in
  start | restart) : >"$active" ;;
  stop) rm -f "$active" ;;
  is-active) [ -f "$active" ] || exit 3 ;;
esac
exit 0
EOF
  cat >"$FAKEBIN/loginctl" <<'EOF'
#!/bin/sh
echo "loginctl $*" >>"${STUB_LOG:-/dev/null}"
echo "Linger=no"
EOF
  cat >"$FAKEBIN/sleep" <<'EOF'
#!/bin/sh
echo "sleep $*" >>"${STUB_LOG:-/dev/null}"
exit 0
EOF
  # Notifier stubs: log one line per call; fail when $STUB_STATE/notify-fail exists.
  for n in osascript notify-send terminal-notifier-stub; do
    cat >"$FAKEBIN/$n" <<EOF
#!/bin/sh
printf '%s' "$n" >>"\${STUB_STATE:?}/notify.log"
for a in "\$@"; do printf ' [%s]' "\$a" >>"\$STUB_STATE/notify.log"; done
echo >>"\$STUB_STATE/notify.log"
[ -f "\$STUB_STATE/notify-fail" ] && exit 1
exit 0
EOF
  done
  chmod +x "$FAKEBIN"/*
}

start_mock() {
  local i=0
  mkdir -p "$MOCK_DIR"
  python3 "$REPO/tests/mock_server.py" "$MOCK_DIR" "$REPO/bin/pinger" &
  MOCK_PID=$!
  while [ ! -s "$MOCK_DIR/port" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$MOCK_DIR/port" ] || {
    echo "mock server did not start" >&2
    exit 1
  }
  MOCK_BASE="http://127.0.0.1:$(cat "$MOCK_DIR/port")"
  MOCK_URL="$MOCK_BASE/v1/ping"
  MOCK_LATEST_URL="$MOCK_BASE/cli/latest.json"
}

mock_set() { echo "$*" >"$MOCK_DIR/response"; }
mock_count() { if [ -f "$MOCK_DIR/requests.log" ]; then wc -l <"$MOCK_DIR/requests.log" | tr -d ' '; else echo 0; fi; }
mock_last() { tail -n 1 "$MOCK_DIR/requests.log" 2>/dev/null; }
mock_reset() {
  : >"$MOCK_DIR/requests.log"
  : >"$MOCK_DIR/latest_requests.log"
  rm -f "$MOCK_DIR/latest"
  mock_set 200 300
}

# new_home [Darwin|Linux]: fresh temp HOME, stub state and mock.
new_home() {
  H=$(mktemp -d "$TMP_ROOT/home.XXXXXX")
  mkdir -p "$H/.stub"
  STUB_LOG="$H/.stub/calls.log"
  : >"$STUB_LOG"
  TEST_OS="${1:-Darwin}"
  PINGER="$H/.local/bin/pinger"
  CONFIG="$H/.config/pinger/config"
  STATE="$H/.config/pinger/state"
  PLIST="$H/Library/LaunchAgents/com.usepinger.pinger.plist"
  UNIT="$H/.config/systemd/user/pinger.service"
  mock_reset
}

# run [VAR=value ...] command [args]: isolated environment for the code under test.
run() {
  env -i HOME="$H" PATH="$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" TMPDIR="$TMP_ROOT" \
    SHELL=/bin/zsh PINGER_OS="$TEST_OS" PINGER_API_URL="$MOCK_URL" PINGER_LATEST_URL="$MOCK_LATEST_URL" \
    STUB_LOG="$STUB_LOG" STUB_STATE="$H/.stub" PINGER_TERMINAL_NOTIFIER="$FAKEBIN/no-terminal-notifier" "$@"
}

install_id() {
  OUT=$(run bash "$REPO/install.sh" --device-id "$1" 2>&1)
  RC=$?
}

state_of() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | tail -n 1; }

state_put() {
  { grep -v "^$1=" "$STATE" 2>/dev/null; echo "$1=$2"; } >"$STATE.new" && mv "$STATE.new" "$STATE"
}

stub_calls() { file_text "$STUB_LOG"; }
clear_stub_log() { : >"$STUB_LOG"; }

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

t_safety() {
  begin "safety: stubs shadow real service managers, mock is local"
  local resolved
  new_home Darwin
  resolved=$(run sh -c 'command -v launchctl; command -v systemctl; command -v sleep; command -v osascript; command -v notify-send')
  assert_eq "launchctl, systemctl, sleep, osascript and notify-send resolve to stubs" \
    "$FAKEBIN/launchctl${NL}$FAKEBIN/systemctl${NL}$FAKEBIN/sleep${NL}$FAKEBIN/osascript${NL}$FAKEBIN/notify-send" "$resolved"
  assert_contains "mock API is on 127.0.0.1" "$MOCK_URL" "http://127.0.0.1:"
  assert_contains "mock latest.json is on 127.0.0.1" "$MOCK_LATEST_URL" "http://127.0.0.1:"
  assert_contains "temp HOME is under the test root" "$H" "$TMP_ROOT/"
}

t_syntax() {
  begin "syntax and portability"
  check "bash -n install.sh" bash -n "$REPO/install.sh"
  check "bash -n bin/pinger" bash -n "$REPO/bin/pinger"
  check "bash -n tests/test.sh" bash -n "$REPO/tests/test.sh"
  check "bin/pinger is executable" test -x "$REPO/bin/pinger"
  local hits
  hits=$(grep -nE 'declare -A|local -A|mapfile|readarray|\$\{[A-Za-z_]+(,,|\^\^)|;;&|\|&|coproc|printf -v .*%\(' \
    "$REPO/install.sh" "$REPO/bin/pinger")
  assert_eq "no bash 4+ features in install.sh or bin/pinger" "" "$hits"
  assert_contains "default ping endpoint is ping.usepinger.com" \
    "$(grep '^DEFAULT_API_URL=' "$REPO/bin/pinger")" 'DEFAULT_API_URL="https://ping.usepinger.com/v1/ping"'
  hits=$(grep -rn 'api\.usepinger\.com/v1/ping' "$REPO/install.sh" "$REPO/bin" "$REPO/README.md")
  assert_eq "no references to the old api.usepinger.com ping endpoint" "" "$hits"
  if command -v shellcheck >/dev/null 2>&1; then
    check "shellcheck install.sh bin/pinger" shellcheck -S warning "$REPO/install.sh" "$REPO/bin/pinger"
  else
    echo "  skip  shellcheck (not installed)"
  fi
}

t_cli_basics() {
  begin "pinger version / help"
  new_home Darwin
  OUT=$(run "$REPO/bin/pinger" version)
  assert_eq "version" "pinger 0.2.2" "$OUT"
  OUT=$(run "$REPO/bin/pinger" help)
  for c in "set-id <Device ID>" "ping" "status" "start" "stop" "uninstall" "version"; do
    assert_contains "help lists '$c'" "$OUT" "  $c"
  done
  OUT=$(run "$REPO/bin/pinger" bogus 2>&1)
  RC=$?
  assert_eq "unknown command exits 1" 1 "$RC"
  OUT=$(run PINGER_OS=FreeBSD "$REPO/bin/pinger" status 2>&1)
  RC=$?
  assert_eq "unsupported OS exits 1" 1 "$RC"
  OUT=$(run "$REPO/bin/pinger" ping 2>&1)
  RC=$?
  assert_eq "ping without a Device ID exits 1" 1 "$RC"
  assert_eq "ping without a Device ID sends nothing" 0 "$(mock_count)"
}

t_install_macos() {
  begin "install.sh --device-id on macOS (launchd)"
  new_home Darwin
  install_id "$ID1"
  assert_eq "installer exits 0" 0 "$RC"
  check "CLI installed and executable" test -x "$PINGER"
  check "installed CLI matches bin/pinger" cmp -s "$PINGER" "$REPO/bin/pinger"
  assert_contains "config has plain-text Device ID" "$(file_text "$CONFIG")" "device_id=$ID1"
  assert_eq "state is active" active "$(state_of state)"
  assert_eq "server interval stored" 300 "$(state_of ping_interval_seconds)"
  check "LaunchAgent plist written" test -f "$PLIST"
  local plist
  plist=$(file_text "$PLIST")
  assert_contains "plist label" "$plist" "<string>com.usepinger.pinger</string>"
  assert_contains "plist runs '$PINGER daemon'" "$plist" "<string>$PINGER</string>"
  local args
  args=$(printf '%s\n' "$plist" | sed -n '/<key>ProgramArguments<\/key>/,/<\/array>/p' |
    sed -n 's/^ *<string>\(.*\)<\/string> *$/\1/p')
  assert_eq "ProgramArguments is exactly [pinger path, daemon]" "$PINGER${NL}daemon" "$args"
  assert_eq "first ProgramArguments entry is the pinger CLI" "$PINGER" "$(printf '%s\n' "$args" | head -n 1)"
  assert_not_contains "ProgramArguments does not start /bin/bash" "$args" "bash"
  if [ -x /usr/bin/plutil ]; then
    assert_eq "plutil reads ProgramArguments.0 as the pinger CLI" "$PINGER" \
      "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$PLIST" 2>/dev/null)"
    assert_eq "plutil reads ProgramArguments.1 as daemon" "daemon" \
      "$(/usr/bin/plutil -extract ProgramArguments.1 raw -o - "$PLIST" 2>/dev/null)"
  fi
  assert_eq "installed CLI is mode 755" "-rwxr-xr-x" "$(ls -l "$PINGER" | cut -c1-10)"
  assert_eq "installed CLI shebang is #!/usr/bin/env bash" "#!/usr/bin/env bash" "$(head -n 1 "$PINGER")"
  # launchd's default PATH is /usr/bin:/bin; the CLI must run directly (no bash in front).
  local direct
  direct=$(env -i HOME="$H" PATH=/usr/bin:/bin "$PINGER" version 2>&1)
  assert_eq "CLI runs directly under launchd's PATH=/usr/bin:/bin" "pinger 0.2.2" "$direct"
  assert_contains "plist RunAtLoad" "$plist" "<key>RunAtLoad</key>"
  assert_contains "plist KeepAlive only on failure" "$plist" "<key>SuccessfulExit</key>"
  assert_contains "plist passes API override" "$plist" "<string>$MOCK_URL</string>"
  assert_contains "plist logs to config dir" "$plist" "<string>$H/.config/pinger/pinger.log</string>"
  if [ -x /usr/bin/plutil ]; then check "plist passes plutil -lint" /usr/bin/plutil -lint -s "$PLIST"; fi
  assert_contains "launchctl bootstrap called" "$(stub_calls)" \
    "launchctl bootstrap gui/$(id -u) $PLIST"
  assert_not_contains "systemctl never called on macOS" "$(stub_calls)" "systemctl"
  assert_eq "exactly one test ping sent" 1 "$(mock_count)"
  local req
  req=$(mock_last)
  assert_contains "ping has X-Device-Id header" "$req" "x-device-id=$ID1"
  assert_contains "ping body has deviceId" "$req" "\"deviceId\":\"$ID1\""
  assert_contains "ping body has source macos" "$req" '"source":"macos"'
  assert_contains "ping body has appVersion" "$req" '"appVersion":"0.2.2"'
  assert_contains "ping body has osVersion" "$req" '"osVersion":"'
  assert_contains "ping body has ISO timestamp" "$req" '"timestamp":"20'
  assert_contains "ping goes to /v1/ping" "$req" "POST /v1/ping "
  assert_contains "installer reports accepted ping" "$OUT" "OK: ping accepted"
  assert_contains "installer reports success" "$OUT" "Pinger is installed and running."
  assert_contains "installer reports PATH update" "$OUT" "Added $H/.local/bin to your PATH in ~/.zshrc"
  assert_contains "PATH line written to ~/.zshrc" "$(file_text "$H/.zshrc")" 'export PATH="$HOME/.local/bin:$PATH"'
  assert_contains "installer says to open a new terminal" "$OUT" "Open a new terminal window"
  assert_contains "installer says how to source the file" "$OUT" "source ~/.zshrc"
}

t_install_linux() {
  begin "install.sh --device-id=<id> on Linux (systemd --user)"
  new_home Linux
  OUT=$(run bash "$REPO/install.sh" "--device-id=$ID1" 2>&1)
  RC=$?
  assert_eq "installer exits 0" 0 "$RC"
  check "systemd unit written" test -f "$UNIT"
  local unit
  unit=$(file_text "$UNIT")
  assert_contains "unit runs daemon" "$unit" "\"$PINGER\" daemon"
  assert_contains "unit restarts only on failure" "$unit" "Restart=on-failure"
  assert_contains "unit passes API override" "$unit" "PINGER_API_URL=$MOCK_URL"
  assert_contains "unit WantedBy default.target" "$unit" "WantedBy=default.target"
  assert_contains "systemctl daemon-reload" "$(stub_calls)" "systemctl --user daemon-reload"
  assert_contains "systemctl enable" "$(stub_calls)" "systemctl --user enable pinger.service"
  assert_contains "systemctl restart" "$(stub_calls)" "systemctl --user restart pinger.service"
  assert_not_contains "launchctl never called on Linux" "$(stub_calls)" "launchctl"
  assert_eq "one test ping" 1 "$(mock_count)"
  assert_contains "ping body has source linux" "$(mock_last)" '"source":"linux"'
  assert_contains "linger hint printed" "$OUT" "loginctl enable-linger"
}

t_install_id_sources() {
  begin "install.sh Device ID sources and validation"
  new_home Darwin
  OUT=$(run PINGER_DEVICE_ID="  AB23CD45EF67 " bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "PINGER_DEVICE_ID install exits 0" 0 "$RC"
  assert_contains "env Device ID trimmed and lowercased" "$(file_text "$CONFIG")" "device_id=$ID1"

  new_home Darwin
  OUT=$(run bash "$REPO/install.sh" --device-id abc 2>&1)
  RC=$?
  assert_eq "too-short Device ID rejected" 1 "$RC"
  assert_contains "clear invalid Device ID message" "$OUT" "Invalid Device ID 'abc'"
  check "nothing installed for invalid Device ID" test ! -e "$PINGER"
  OUT=$(run bash "$REPO/install.sh" --device-id ab23cd45ef6o 2>&1)
  RC=$?
  assert_eq "Device ID with ambiguous 'o' rejected" 1 "$RC"
  assert_eq "no ping for invalid Device IDs" 0 "$(mock_count)"

  new_home Darwin
  printf 'not-valid\n  ZZ98YX76WV54  \n' >"$H/tty"
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "interactive install exits 0" 0 "$RC"
  assert_contains "invalid prompt answer is re-prompted" "$OUT" "'not-valid' is not a valid Device ID"
  assert_contains "prompted Device ID normalized and saved" "$(file_text "$CONFIG")" "device_id=$ID2"
  assert_contains "prompted Device ID used for ping" "$(mock_last)" "x-device-id=$ID2"

  new_home Darwin
  OUT=$(run PINGER_TTY=/nonexistent/tty bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "no Device ID and no terminal fails" 1 "$RC"
  assert_contains "explains how to pass a Device ID" "$OUT" "PINGER_DEVICE_ID=<Device ID>"

  new_home Darwin
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" /bin/bash -c "$(cat "$REPO/install.sh")" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "bash -c \"\$(curl ...)\" --device-id form exits 0" 0 "$RC"
  assert_contains "bash -c form saves Device ID" "$(file_text "$CONFIG")" "device_id=$ID1"

  new_home Darwin
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" bash -s -- --device-id "$ID2" <"$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "piped (curl | bash -s) form exits 0" 0 "$RC"
  assert_contains "piped form saves Device ID" "$(file_text "$CONFIG")" "device_id=$ID2"
}

t_install_download() {
  begin "install.sh downloads the CLI when run outside a checkout"
  new_home Darwin
  mkdir -p "$H/dl"
  cp "$REPO/install.sh" "$H/dl/install.sh"
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "installer exits 0" 0 "$RC"
  assert_contains "reports download" "$OUT" "Downloading the pinger CLI from $MOCK_BASE/cli"
  check "downloaded CLI matches bin/pinger" cmp -s "$PINGER" "$REPO/bin/pinger"

  new_home Darwin
  mkdir -p "$H/dl"
  cp "$REPO/install.sh" "$H/dl/install.sh"
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/missing" bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "failed download aborts" 1 "$RC"
  check "nothing installed after failed download" test ! -e "$PINGER"
}

t_reinstall() {
  begin "re-running install.sh upgrades, keeps or replaces the Device ID"
  new_home Darwin
  install_id "$ID1"
  state_put state halted
  state_put halted_http_status 401
  state_put halted_reason "Invalid Device ID"
  echo "# old" >>"$PINGER"
  clear_stub_log
  install_id "$ID2"
  assert_eq "re-install exits 0" 0 "$RC"
  assert_contains "reports upgrade" "$OUT" "Upgraded $PINGER"
  check "CLI replaced with current version" cmp -s "$PINGER" "$REPO/bin/pinger"
  assert_contains "Device ID updated" "$(file_text "$CONFIG")" "device_id=$ID2"
  assert_eq "halted state cleared" active "$(state_of state)"
  assert_eq "halted metadata removed" "" "$(state_of halted_http_status)"
  assert_contains "service reloaded" "$(stub_calls)" "launchctl bootstrap"
  assert_contains "test ping uses new Device ID" "$(mock_last)" "x-device-id=$ID2"

  OUT=$(run PINGER_TTY=/nonexistent/tty bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "non-interactive re-install without an ID keeps the existing one" 0 "$RC"
  assert_contains "existing Device ID reused" "$OUT" "Keeping existing Device ID $ID2"

  # A terminal is available, but a valid Device ID is saved: keep it, do not prompt.
  printf '%s\n' "$ID3" >"$H/tty"
  mock_reset
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "re-install with a terminal exits 0" 0 "$RC"
  assert_contains "says it keeps the existing Device ID" "$OUT" "Keeping existing Device ID $ID2"
  assert_contains "explains how to change it" "$OUT" "pinger set-id <Device ID>"
  assert_not_contains "does not prompt for a Device ID" "$OUT" "Enter your Device ID"
  assert_not_contains "does not show the Device ID prompt" "$OUT" "Device ID ["
  assert_contains "saved Device ID unchanged" "$(file_text "$CONFIG")" "device_id=$ID2"
  assert_not_contains "terminal answer ignored" "$(file_text "$CONFIG")" "$ID3"
  assert_contains "test ping uses the kept Device ID" "$(mock_last)" "x-device-id=$ID2"

  # Explicit PINGER_DEVICE_ID / --device-id still override the saved one.
  OUT=$(run PINGER_TTY="$H/tty" PINGER_DEVICE_ID="$ID3" bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "PINGER_DEVICE_ID re-install exits 0" 0 "$RC"
  assert_not_contains "PINGER_DEVICE_ID does not keep the old ID" "$OUT" "Keeping existing Device ID"
  assert_contains "PINGER_DEVICE_ID replaces the saved Device ID" "$(file_text "$CONFIG")" "device_id=$ID3"
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "--device-id re-install exits 0" 0 "$RC"
  assert_contains "--device-id replaces the saved Device ID" "$(file_text "$CONFIG")" "device_id=$ID1"
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" --device-id bogus 2>&1)
  RC=$?
  assert_eq "invalid --device-id still rejected on re-install" 1 "$RC"
  assert_contains "saved Device ID kept after rejected --device-id" "$(file_text "$CONFIG")" "device_id=$ID1"

  # An invalid saved Device ID does not count: the installer prompts.
  echo "device_id=not-a-valid-id" >"$CONFIG"
  printf '%s\n' "$ID2" >"$H/tty"
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "re-install with an invalid saved ID exits 0" 0 "$RC"
  assert_contains "prompts when the saved Device ID is invalid" "$OUT" "Enter your Device ID"
  assert_not_contains "invalid saved ID is not kept" "$OUT" "Keeping existing Device ID"
  assert_contains "prompted Device ID saved" "$(file_text "$CONFIG")" "device_id=$ID2"
}

t_versioning() {
  begin "version 0.2.2 and pinned install URLs"
  assert_eq "bin/pinger PINGER_VERSION is 0.2.2" 'PINGER_VERSION="0.2.2"' \
    "$(grep '^PINGER_VERSION=' "$REPO/bin/pinger")"
  assert_eq "install.sh INSTALLER_VERSION is 0.2.2" 'INSTALLER_VERSION="0.2.2"' \
    "$(grep '^INSTALLER_VERSION=' "$REPO/install.sh")"
  assert_eq "CLI_URL_DEFAULT pinned to v0.2.2" \
    'CLI_URL_DEFAULT="https://raw.githubusercontent.com/usepinger/install/v0.2.2/bin/pinger"' \
    "$(grep '^CLI_URL_DEFAULT=' "$REPO/install.sh")"
  local hits
  hits=$(grep -n 'usepinger/install/HEAD' "$REPO/install.sh" "$REPO/README.md" "$REPO/bin/pinger")
  assert_eq "no HEAD install URLs left" "" "$hits"
  hits=$(grep -c 'raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh' "$REPO/README.md")
  check "README uses the v0.2.2 install URL" test "$hits" -ge 4
  assert_contains "README uninstall one-liner uses v0.2.2" "$(file_text "$REPO/README.md")" \
    'install/v0.2.2/install.sh)" -- --uninstall'
  assert_contains "install.sh header uninstall one-liner uses v0.2.2" "$(head -n 20 "$REPO/install.sh")" \
    'install/v0.2.2/install.sh)" -- --uninstall'
  assert_contains "install.sh has a Last updated stamp" "$(head -n 6 "$REPO/install.sh")" "# Last updated: 20"
  new_home Darwin
  OUT=$(run bash "$REPO/install.sh" --help 2>&1)
  assert_contains "installer help shows version" "$OUT" "version 0.2.2"
  assert_contains "installer help mentions pinger set-id" "$OUT" "pinger set-id <Device ID>"

  # Without PINGER_CLI_URL and outside a checkout, the installer downloads from the pin.
  mkdir -p "$H/dl" "$H/fakecurl"
  cp "$REPO/install.sh" "$H/dl/install.sh"
  printf '#!/bin/sh\necho "curl $*" >>"%s/.stub/curl.log"\nexit 22\n' "$H" >"$H/fakecurl/curl"
  chmod +x "$H/fakecurl/curl"
  OUT=$(env -i HOME="$H" PATH="$H/fakecurl:$FAKEBIN:/usr/bin:/bin" TMPDIR="$TMP_ROOT" SHELL=/bin/zsh \
    PINGER_OS=Darwin bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "installer aborts when the pinned download fails" 1 "$RC"
  assert_contains "installer downloads the CLI from the v0.2.2 tag" "$(file_text "$H/.stub/curl.log")" \
    "https://raw.githubusercontent.com/usepinger/install/v0.2.2/bin/pinger"
}

# fake_curl_setup: $H/dl/install.sh (outside a checkout) and a curl stub in $H/fakecurl that
# logs its arguments and saves $FAKE_CLI_SRC to the -o destination (stands in for GitHub).
fake_curl_setup() {
  mkdir -p "$H/dl" "$H/fakecurl"
  cp "$REPO/install.sh" "$H/dl/install.sh"
  cat >"$H/fakecurl/curl" <<EOF
#!/bin/sh
echo "curl \$*" >>"$H/.stub/curl.log"
dest=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) dest="\$2"; shift 2 ;; *) shift ;; esac
done
[ -n "\$dest" ] && cp "\$FAKE_CLI_SRC" "\$dest"
EOF
  chmod +x "$H/fakecurl/curl"
}

file_sha256() { shasum -a 256 "$1" | cut -d ' ' -f 1; }

t_sha256() {
  begin "install.sh verifies the SHA-256 of the downloaded CLI"
  local pinned real tampered nosha f
  pinned=$(sed -n 's/^CLI_SHA256_DEFAULT="\(.*\)"$/\1/p' "$REPO/install.sh")
  real=$(file_sha256 "$REPO/bin/pinger")
  assert_eq "CLI_SHA256_DEFAULT is the SHA-256 of bin/pinger" "$real" "$pinned"
  check "CLI_SHA256_DEFAULT is 64 lowercase hex characters" \
    sh -c 'printf "%s" "$1" | grep -Eqx "[0-9a-f]{64}"' sh "$pinned"
  tampered="$TMP_ROOT/pinger-tampered"
  { cat "$REPO/bin/pinger"; echo 'echo tampered >/dev/null'; } >"$tampered"
  check "tampered CLI still passes bash -n (only the hash can catch it)" bash -n "$tampered"

  # Default (pinned) download with the genuine CLI: verified and installed.
  new_home Darwin
  fake_curl_setup
  OUT=$(run PATH="$H/fakecurl:$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_CLI_SRC="$REPO/bin/pinger" \
    bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "genuine pinned download installs (exit 0)" 0 "$RC"
  assert_contains "downloads from the pinned v0.2.2 URL" "$(file_text "$H/.stub/curl.log")" \
    "https://raw.githubusercontent.com/usepinger/install/v0.2.2/bin/pinger"
  check "installed CLI matches bin/pinger" cmp -s "$PINGER" "$REPO/bin/pinger"
  assert_contains "Device ID saved" "$(file_text "$CONFIG")" "device_id=$ID1"

  # Default download with a tampered CLI: rejected before anything is installed.
  new_home Darwin
  fake_curl_setup
  OUT=$(run PATH="$H/fakecurl:$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_CLI_SRC="$tampered" \
    bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "tampered pinned download aborts (exit 1)" 1 "$RC"
  assert_contains "explains the SHA-256 mismatch" "$OUT" "failed SHA-256 verification"
  assert_contains "shows the expected hash" "$OUT" "expected $pinned"
  assert_contains "shows the actual hash" "$OUT" "got $(file_sha256 "$tampered")"
  check "nothing installed after a mismatch" test ! -e "$PINGER"
  check "no config written after a mismatch" test ! -e "$CONFIG"
  assert_eq "no test ping after a mismatch" 0 "$(mock_count)"
  assert_eq "no temporary download left behind" "" "$(ls "$TMP_ROOT" | grep '^pinger-cli\.')"

  # PINGER_CLI_SHA256 cannot loosen the default download (it needs PINGER_CLI_URL).
  new_home Darwin
  fake_curl_setup
  OUT=$(run PATH="$H/fakecurl:$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_CLI_SRC="$tampered" \
    PINGER_CLI_SHA256="$(file_sha256 "$tampered")" bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "PINGER_CLI_SHA256 alone does not bypass the pinned hash" 1 "$RC"
  assert_contains "still a SHA-256 mismatch" "$OUT" "failed SHA-256 verification"
  check "nothing installed" test ! -e "$PINGER"

  # Custom PINGER_CLI_URL: verified against the pinned hash unless PINGER_CLI_SHA256 is set.
  new_home Darwin
  mkdir -p "$H/dl"
  cp "$REPO/install.sh" "$H/dl/install.sh"
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" PINGER_CLI_SHA256="$(printf '%064d' 0)" \
    bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "custom URL with a mismatched PINGER_CLI_SHA256 aborts" 1 "$RC"
  assert_contains "custom URL mismatch explained" "$OUT" "failed SHA-256 verification"
  check "nothing installed after a custom URL mismatch" test ! -e "$PINGER"
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" PINGER_CLI_SHA256="$(printf '%s' "$real" | tr '[:lower:]' '[:upper:]')" \
    bash "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "custom URL with a matching PINGER_CLI_SHA256 installs (case-insensitive)" 0 "$RC"
  check "custom URL CLI installed" cmp -s "$PINGER" "$REPO/bin/pinger"

  # No shasum or sha256sum: refuse to install an unverified CLI.
  new_home Darwin
  fake_curl_setup
  nosha="$TMP_ROOT/nosha-bin"
  if [ ! -d "$nosha" ]; then
    mkdir -p "$nosha"
    for f in /usr/bin/* /bin/* /usr/sbin/* /sbin/*; do
      case "$(basename "$f")" in sha*sum* | sha256* | shasum*) continue ;; esac
      [ -e "$nosha/$(basename "$f")" ] || ln -s "$f" "$nosha/$(basename "$f")"
    done
  fi
  assert_eq "test PATH has no SHA-256 tool" "" \
    "$(PATH="$H/fakecurl:$FAKEBIN:$nosha" sh -c 'command -v shasum; command -v sha256sum')"
  OUT=$(run PATH="$H/fakecurl:$FAKEBIN:$nosha" FAKE_CLI_SRC="$REPO/bin/pinger" \
    "$nosha/bash" "$H/dl/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "no SHA-256 tool aborts (exit 1)" 1 "$RC"
  assert_contains "explains that shasum or sha256sum is needed" "$OUT" "neither 'shasum' nor 'sha256sum' is installed"
  check "nothing installed without a SHA-256 tool" test ! -e "$PINGER"
}

mode_of() { ls -ld "$1" 2>/dev/null | cut -c1-10; }

t_permissions() {
  begin "config directory is 700 and its files are 600"
  local d
  grep -q '^umask 077$' "$REPO/bin/pinger"
  check "bin/pinger runs with umask 077" test $? -eq 0

  # Installing under a permissive umask still yields private config files.
  new_home Darwin
  OUT=$(run sh -c 'umask 022; exec bash "$1" --device-id "$2"' sh "$REPO/install.sh" "$ID1" 2>&1)
  RC=$?
  assert_eq "macOS install under umask 022 exits 0" 0 "$RC"
  d="$H/.config/pinger"
  assert_eq "macOS: config dir is 700" "drwx------" "$(mode_of "$d")"
  assert_eq "macOS: config is 600" "-rw-------" "$(mode_of "$d/config")"
  assert_eq "macOS: state is 600" "-rw-------" "$(mode_of "$d/state")"
  run sh -c 'umask 022; exec "$1" ping' sh "$PINGER" >/dev/null 2>&1
  assert_eq "macOS: pinger.log is 600" "-rw-------" "$(mode_of "$d/pinger.log")"
  assert_eq "no temporary files left" "" "$(ls -a "$d" | grep '\.tmp\.')"
  assert_eq "LaunchAgent plist is 644" "-rw-r--r--" "$(mode_of "$PLIST")"
  assert_contains "plist sets launchd Umask 077 (63) for pinger.log" "$(file_text "$PLIST")" \
    "<key>Umask</key>${NL}  <integer>63</integer>"

  # A daemon writes its pid file as 600.
  mock_set 200 300
  run sh -c 'umask 022; PINGER_DAEMON_MAX_LOOPS=1 exec "$1" daemon' sh "$PINGER" >/dev/null 2>&1 &
  local i=0 daemon_pid=$!
  while [ ! -f "$d/daemon.pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  if [ -f "$d/daemon.pid" ]; then
    assert_eq "daemon.pid is 600" "-rw-------" "$(mode_of "$d/daemon.pid")"
  else
    ok "daemon.pid is 600 (daemon exited before it could be checked; covered by the upgrade check)"
  fi
  wait "$daemon_pid"

  # Upgrading an install made before 0.2.1 (755/644) tightens the permissions.
  chmod 755 "$d"
  : >"$d/daemon.pid"
  : >"$d/state.tmp.12345"
  chmod 644 "$d/config" "$d/state" "$d/pinger.log" "$d/daemon.pid" "$d/state.tmp.12345"
  OUT=$(run sh -c 'umask 022; exec bash "$1"' sh "$REPO/install.sh" 2>&1)
  RC=$?
  assert_eq "re-install exits 0" 0 "$RC"
  assert_eq "upgrade: config dir tightened to 700" "drwx------" "$(mode_of "$d")"
  assert_eq "upgrade: config tightened to 600" "-rw-------" "$(mode_of "$d/config")"
  assert_eq "upgrade: state tightened to 600" "-rw-------" "$(mode_of "$d/state")"
  assert_eq "upgrade: pinger.log tightened to 600" "-rw-------" "$(mode_of "$d/pinger.log")"
  assert_eq "upgrade: stale temp file tightened to 600" "-rw-------" "$(mode_of "$d/state.tmp.12345")"
  # daemon.pid is removed if stale; if present it must be private.
  if [ -e "$d/daemon.pid" ]; then
    assert_eq "upgrade: daemon.pid tightened to 600" "-rw-------" "$(mode_of "$d/daemon.pid")"
  else
    ok "upgrade: stale daemon.pid removed"
  fi

  # Any pinger command (here status) tightens existing loose permissions too.
  chmod 755 "$d"
  chmod 644 "$d/config" "$d/state"
  run "$PINGER" status >/dev/null 2>&1
  assert_eq "status: config dir tightened to 700" "drwx------" "$(mode_of "$d")"
  assert_eq "status: config tightened to 600" "-rw-------" "$(mode_of "$d/config")"
  assert_eq "status: state tightened to 600" "-rw-------" "$(mode_of "$d/state")"

  # Linux (systemd --user) and a custom XDG_CONFIG_HOME.
  new_home Linux
  OUT=$(run XDG_CONFIG_HOME="$H/xdg" sh -c 'umask 022; exec bash "$1" --device-id "$2"' sh "$REPO/install.sh" "$ID1" 2>&1)
  RC=$?
  assert_eq "Linux install under umask 022 exits 0" 0 "$RC"
  d="$H/xdg/pinger"
  assert_eq "Linux: config dir is 700" "drwx------" "$(mode_of "$d")"
  assert_eq "Linux: config is 600" "-rw-------" "$(mode_of "$d/config")"
  assert_eq "Linux: state is 600" "-rw-------" "$(mode_of "$d/state")"
  assert_eq "Linux: systemd unit is 644" "-rw-r--r--" "$(mode_of "$H/xdg/systemd/user/pinger.service")"
  assert_contains "systemd unit sets UMask=0077" "$(file_text "$H/xdg/systemd/user/pinger.service")" "UMask=0077"
}

# ping_body: JSON body of the last ping the mock received.
ping_body() { mock_last | sed 's/^.* body=//'; }
# json_field <json> <key>: string value of a top-level key ("" if missing), via python3.
json_field() {
  printf '%s' "$1" | python3 -c 'import json,sys; v=json.load(sys.stdin).get(sys.argv[1]); print("" if v is None else v)' "$2" 2>/dev/null
}
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'

t_install_identity() {
  begin "installId and hostname: generated once, private, sent with every ping"
  local d iid iid2 body host
  new_home Darwin
  d="$H/.config/pinger"
  OUT=$(run sh -c 'umask 022; exec bash "$1" --device-id "$2"' sh "$REPO/install.sh" "$ID1" 2>&1)
  RC=$?
  assert_eq "install under umask 022 exits 0" 0 "$RC"
  check "install-id file created" test -f "$d/install-id"
  assert_eq "install-id is 600" "-rw-------" "$(mode_of "$d/install-id")"
  assert_eq "config dir is 700" "drwx------" "$(mode_of "$d")"
  iid=$(file_text "$d/install-id")
  check "install-id is a lowercase UUID v4" sh -c 'printf "%s\n" "$1" | grep -Eq "$2"' sh "$iid" "$UUID_RE"
  body=$(ping_body)
  check "test ping body is valid JSON" sh -c 'printf "%s" "$1" | python3 -c "import json,sys; json.load(sys.stdin)"' sh "$body"
  assert_eq "test ping sends the saved installId" "$iid" "$(json_field "$body" installId)"
  host=$(run sh -c 'hostname' | tr -d '\000-\037' | cut -c1-256)
  assert_eq "test ping sends the machine hostname" "$host" "$(json_field "$body" hostname)"
  assert_eq "deviceId is still sent" "$ID1" "$(json_field "$body" deviceId)"
  assert_contains "X-Device-Id header is still sent" "$(mock_last)" "x-device-id=$ID1"
  assert_not_contains "config file does not hold the install ID" "$(file_text "$CONFIG")" "$iid"

  # Stable across invocations, set-id, a re-install and the daemon.
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "pinger ping reuses the installId" "$iid" "$(json_field "$(ping_body)" installId)"
  run "$PINGER" set-id "$ID2" >/dev/null 2>&1
  assert_eq "set-id keeps the installId" "$iid" "$(json_field "$(ping_body)" installId)"
  assert_eq "set-id pings with the new Device ID" "$ID2" "$(json_field "$(ping_body)" deviceId)"
  OUT=$(run bash "$REPO/install.sh" 2>&1)
  assert_eq "re-install keeps the installId" "$iid" "$(file_text "$d/install-id")"
  assert_eq "re-install ping sends the same installId" "$iid" "$(json_field "$(ping_body)" installId)"
  mock_reset
  run PINGER_DAEMON_MAX_LOOPS=1 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "daemon ping sends the same installId" "$iid" "$(json_field "$(ping_body)" installId)"
  assert_contains "status shows the installId" "$(run "$PINGER" status 2>&1)" "Install ID:     $iid"

  # Upgrading from a version without install IDs: created lazily on the next ping.
  rm -f "$d/install-id"
  assert_contains "status before the next ping says it is not created yet" \
    "$(run "$PINGER" status 2>&1)" "Install ID:     not created yet"
  run sh -c 'umask 022; exec "$1" ping' sh "$PINGER" >/dev/null 2>&1
  check "upgrade: install-id created on the next ping" test -f "$d/install-id"
  assert_eq "upgrade: install-id is 600" "-rw-------" "$(mode_of "$d/install-id")"
  iid2=$(file_text "$d/install-id")
  check "upgrade: new install ID is a UUID v4" sh -c 'printf "%s\n" "$1" | grep -Eq "$2"' sh "$iid2" "$UUID_RE"
  assert_eq "upgrade: ping sends the new installId" "$iid2" "$(json_field "$(ping_body)" installId)"
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "upgrade: next ping reuses it" "$iid2" "$(json_field "$(ping_body)" installId)"
  assert_eq "no temporary files left" "" "$(ls -a "$d" | grep '\.tmp\.')"

  # An existing valid ID is kept as is; a corrupt one is replaced; loose permissions are tightened.
  printf 'legacy_ID-0123456789\n' >"$d/install-id"
  chmod 644 "$d/install-id"
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "existing valid install ID is kept" "legacy_ID-0123456789" "$(json_field "$(ping_body)" installId)"
  assert_eq "loose install-id tightened to 600" "-rw-------" "$(mode_of "$d/install-id")"
  printf 'not a valid id!\n' >"$d/install-id"
  run "$PINGER" ping >/dev/null 2>&1
  iid2=$(file_text "$d/install-id")
  check "corrupt install-id replaced with a UUID v4" sh -c 'printf "%s\n" "$1" | grep -Eq "$2"' sh "$iid2" "$UUID_RE"
  assert_eq "ping sends the replacement installId" "$iid2" "$(json_field "$(ping_body)" installId)"

  # If the ID cannot be saved, the ping is still sent, without an unstable installId.
  rm -f "$d/install-id"
  mkdir "$d/install-id"
  OUT=$(run "$PINGER" ping 2>&1)
  RC=$?
  assert_eq "ping still succeeds when the install ID cannot be saved" 0 "$RC"
  body=$(ping_body)
  assert_eq "no installId sent when it cannot be saved" "" "$(json_field "$body" installId)"
  assert_eq "hostname still sent" "$host" "$(json_field "$body" hostname)"
  assert_contains "the problem is logged" "$(file_text "$d/pinger.log")" "could not read or save the install ID"
  rmdir "$d/install-id"

  # Uninstall removes it.
  run "$PINGER" uninstall --yes >/dev/null 2>&1
  check "uninstall removes install-id and the config dir" test ! -e "$d"

  # Linux with a custom XDG_CONFIG_HOME.
  new_home Linux
  OUT=$(run XDG_CONFIG_HOME="$H/xdg" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "Linux install exits 0" 0 "$RC"
  iid=$(file_text "$H/xdg/pinger/install-id")
  assert_eq "Linux: install-id is 600" "-rw-------" "$(mode_of "$H/xdg/pinger/install-id")"
  body=$(ping_body)
  assert_eq "Linux: ping sends the installId" "$iid" "$(json_field "$body" installId)"
  assert_eq "Linux: ping sends the hostname" "$host" "$(json_field "$body" hostname)"
  assert_eq "Linux: source is linux" "linux" "$(json_field "$body" source)"
}

t_interval() {
  begin "HTTP 200 stores the server-driven interval; daemon sleeps for it"
  new_home Darwin
  install_id "$ID1"
  mock_set 200 120
  OUT=$(run "$PINGER" ping 2>&1)
  RC=$?
  assert_eq "ping exits 0" 0 "$RC"
  assert_contains "ping prints HTTP status and interval" "$OUT" "HTTP 200 accepted; next ping in 120s"
  assert_eq "interval 120 stored" 120 "$(state_of ping_interval_seconds)"
  mock_set 200 900
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "changed interval 900 stored" 900 "$(state_of ping_interval_seconds)"
  mock_set 200 5
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "interval below 60 clamped" 60 "$(state_of ping_interval_seconds)"
  mock_set 200 999999
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "interval above 86400 clamped" 86400 "$(state_of ping_interval_seconds)"

  mock_set 200 600
  state_put last_ping_epoch 0
  clear_stub_log
  local before
  before=$(mock_count)
  OUT=$(run PINGER_DAEMON_MAX_LOOPS=3 "$PINGER" daemon 2>&1)
  RC=$?
  assert_eq "daemon exits 0 after max loops" 0 "$RC"
  assert_eq "daemon sent 3 pings" $((before + 3)) "$(mock_count)"
  assert_eq "daemon slept the server interval between pings" \
    "sleep 600${NL}sleep 600" "$(grep '^sleep' "$STUB_LOG")"
  check "daemon removed its pid file" test ! -e "$H/.config/pinger/daemon.pid"

  mock_set 200 1200
  clear_stub_log
  run PINGER_DAEMON_MAX_LOOPS=2 "$PINGER" daemon >/dev/null 2>&1
  check "daemon waits out the rest of the interval after a restart" \
    grep -Eq '^sleep (59[0-9]|600)$' "$STUB_LOG"
  assert_contains "daemon uses the updated interval" "$(stub_calls)" "sleep 1200"
  assert_eq "updated interval stored" 1200 "$(state_of ping_interval_seconds)"
  assert_not_contains "no service stop for 200s" "$(stub_calls)" "bootout"
}

# halt_checks <status> <expected reason> <expected service call|-none>: shared post-halt assertions.
# A manual rejection restarts the installed service in halted mode; the daemon keeps running.
halt_checks() {
  local status="$1" reason="$2" svc_call="$3" before
  assert_eq "state halted" halted "$(state_of state)"
  assert_eq "halted HTTP status recorded" "$status" "$(state_of halted_http_status)"
  assert_eq "halted reason recorded" "$reason" "$(state_of halted_reason)"
  check "halted timestamp recorded" test -n "$(state_of halted_at)"
  check "first rejection time recorded" test -n "$(state_of orphan_first_seen_epoch)"
  if [ "$svc_call" = -none ]; then
    assert_not_contains "daemon does not stop its own service" "$(stub_calls)" "bootout"
    assert_not_contains "daemon does not stop its systemd unit" "$(stub_calls)" "stop"
  else
    assert_contains "installed service restarted in halted mode ($svc_call)" "$(stub_calls)" "$svc_call"
  fi

  mock_set 200 300
  before=$(mock_count)
  clear_stub_log
  OUT=$(run "$PINGER" ping 2>&1)
  RC=$?
  assert_eq "pinger ping refuses while halted (exit 2)" 2 "$RC"
  assert_contains "halted notice explains recovery" "$OUT" "pinger set-id <Device ID>"
  OUT=$(run PINGER_DAEMON_MAX_LOOPS=5 "$PINGER" daemon 2>&1)
  RC=$?
  assert_eq "halted daemon exits 0 after max loops" 0 "$RC"
  OUT=$(run "$PINGER" start 2>&1)
  RC=$?
  assert_eq "pinger start refuses while halted (exit 2)" 2 "$RC"
  assert_eq "no requests while halted" "$before" "$(mock_count)"
  assert_not_contains "service not restarted while halted" "$(stub_calls)" "bootstrap"
  assert_not_contains "systemd service not restarted while halted" "$(stub_calls)" "restart"
  assert_contains "daemon logs why it is not pinging" "$(file_text "$H/.config/pinger/pinger.log")" "pinging is halted"
  check "halted daemon sleeps between local checks" grep -q '^sleep ' "$STUB_LOG"
}

t_halt_401_ping() {
  begin "HTTP 401 from 'pinger ping' halts immediately (macOS)"
  new_home Darwin
  install_id "$ID1"
  mock_set 401
  clear_stub_log
  local before
  before=$(mock_count)
  OUT=$(run "$PINGER" ping 2>&1)
  RC=$?
  assert_eq "ping exits 2 on 401" 2 "$RC"
  assert_eq "exactly one request" $((before + 1)) "$(mock_count)"
  assert_contains "reports rejection" "$OUT" "ERROR: the server rejected Device ID $ID1 (HTTP 401: Invalid Device ID)"
  halt_checks 401 "Invalid Device ID" "launchctl bootstrap gui/$(id -u) $PLIST"
}

t_halt_403_daemon() {
  begin "HTTP 403 inside the daemon halts immediately (macOS)"
  new_home Darwin
  install_id "$ID1"
  mock_set 403
  state_put last_ping_epoch 0
  clear_stub_log
  local before
  before=$(mock_count)
  OUT=$(run PINGER_DAEMON_MAX_LOOPS=5 "$PINGER" daemon 2>&1)
  RC=$?
  assert_eq "daemon exits 0 after halt (no KeepAlive relaunch)" 0 "$RC"
  assert_eq "daemon made exactly one request" $((before + 1)) "$(mock_count)"
  assert_not_contains "daemon did not wait a ping interval after the rejection" "$(stub_calls)" "sleep 300"
  check "daemon removed its pid file" test ! -e "$H/.config/pinger/daemon.pid"
  halt_checks 403 "Forbidden" -none
}

t_halt_linux() {
  begin "HTTP 401 in the daemon and 403 from 'pinger ping' halt on Linux"
  new_home Linux
  install_id "$ID1"
  mock_set 401
  state_put last_ping_epoch 0
  clear_stub_log
  local before
  before=$(mock_count)
  run PINGER_DAEMON_MAX_LOOPS=5 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "daemon made exactly one request" $((before + 1)) "$(mock_count)"
  halt_checks 401 "Invalid Device ID" -none

  new_home Linux
  install_id "$ID1"
  mock_set 403
  clear_stub_log
  OUT=$(run "$PINGER" ping 2>&1)
  RC=$?
  assert_eq "ping exits 2 on 403" 2 "$RC"
  halt_checks 403 "Forbidden" "systemctl --user restart pinger.service"
}

t_set_id() {
  begin "pinger set-id recovers from a halt"
  new_home Darwin
  install_id "$ID1"
  mock_set 401
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "precondition: halted" halted "$(state_of state)"

  mock_set 200 240
  clear_stub_log
  local before
  before=$(mock_count)
  OUT=$(run "$PINGER" set-id "  ZZ98YX76WV54 " 2>&1)
  RC=$?
  assert_eq "set-id exits 0" 0 "$RC"
  assert_contains "Device ID updated (normalized)" "$(file_text "$CONFIG")" "device_id=$ID2"
  assert_eq "state active" active "$(state_of state)"
  assert_eq "halted metadata cleared" "" "$(state_of halted_reason)$(state_of halted_http_status)$(state_of halted_at)"
  assert_contains "reports cleared halt" "$OUT" "Cleared the halted state"
  assert_contains "reports test ping result" "$OUT" "HTTP 200 accepted; next ping in 240s"
  assert_contains "service restarted" "$(stub_calls)" "launchctl bootstrap gui/$(id -u) $PLIST"
  assert_eq "one test ping" $((before + 1)) "$(mock_count)"
  assert_contains "test ping uses new Device ID" "$(mock_last)" "x-device-id=$ID2"

  state_put last_ping_epoch 0
  before=$(mock_count)
  run PINGER_DAEMON_MAX_LOOPS=2 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "daemon resumes pinging" $((before + 2)) "$(mock_count)"
  assert_eq "resumed pings all use the new Device ID" 0 \
    "$(tail -n 2 "$MOCK_DIR/requests.log" | grep -vc "x-device-id=$ID2")"

  before=$(mock_count)
  OUT=$(run "$PINGER" set-id "not-an-id" 2>&1)
  RC=$?
  assert_eq "invalid set-id exits 1" 1 "$RC"
  assert_contains "invalid set-id explains format" "$OUT" "12 characters"
  assert_contains "invalid set-id keeps Device ID" "$(file_text "$CONFIG")" "device_id=$ID2"
  OUT=$(run "$PINGER" set-id 2>&1)
  RC=$?
  assert_eq "empty set-id exits 1" 1 "$RC"
  assert_eq "no request for invalid set-id" "$before" "$(mock_count)"

  mock_set 401
  clear_stub_log
  OUT=$(run "$PINGER" set-id "$ID3" 2>&1)
  RC=$?
  assert_eq "set-id with a rejected Device ID exits 2" 2 "$RC"
  assert_eq "halted again" halted "$(state_of state)"
  assert_not_contains "rejected Device ID: no 'service loaded' claim" "$OUT" "Background service:"
  before=$(mock_count)
  run PINGER_DAEMON_MAX_LOOPS=3 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "rejected Device ID: background service sends no pings" "$before" "$(mock_count)"
}

t_status() {
  begin "pinger status"
  new_home Darwin
  install_id "$ID1"
  OUT=$(run "$PINGER" status 2>&1)
  assert_contains "plain-text Device ID" "$OUT" "Device ID:      $ID1"
  assert_contains "running" "$OUT" "State:          running"
  assert_contains "last ping status" "$OUT" "(HTTP 200, accepted)"
  assert_contains "server interval" "$OUT" "Ping interval:  300s (set by server)"
  assert_contains "service state" "$OUT" "launchd agent com.usepinger.pinger loaded"
  assert_contains "config path" "$OUT" "Config:         $CONFIG"

  mock_set 401
  run "$PINGER" ping >/dev/null 2>&1
  OUT=$(run "$PINGER" status 2>&1)
  assert_contains "Device ID still plain text when halted" "$OUT" "Device ID:      $ID1"
  assert_contains "halted with reason" "$OUT" "State:          halted (HTTP 401: Invalid Device ID"
  assert_contains "service stays loaded in halted mode" "$OUT" "launchd agent com.usepinger.pinger loaded"
  assert_contains "status shows the notification schedule" "$OUT" "Notifications:  removed-device notification shown 1 time(s); next in about 60 min"

  mock_set 200 300
  run "$PINGER" set-id "$ID1" >/dev/null 2>&1
  run "$PINGER" stop >/dev/null 2>&1
  OUT=$(run "$PINGER" status 2>&1)
  assert_contains "stopped" "$OUT" "State:          stopped"

  new_home Linux
  OUT=$(run "$REPO/bin/pinger" status 2>&1)
  assert_contains "status before setup" "$OUT" "Device ID:      not set"
  assert_contains "no ping yet" "$OUT" "Last ping:      never"
  install_id "$ID2"
  OUT=$(run "$PINGER" status 2>&1)
  assert_contains "Linux service state" "$OUT" "systemd user service pinger.service active"
  assert_contains "Linux running" "$OUT" "State:          running"
}

# run_noapi [VAR=value ...] command: like run, but without the tests' PINGER_API_URL.
run_noapi() { run env -u PINGER_API_URL "$@"; }

t_ping_url() {
  begin "ping URL override (PINGER_PING_URL and ping_url in the config)"
  local dead="http://127.0.0.1:1/v1/ping" staging="https://ping-staging.usepinger.com/v1/ping"
  new_home Darwin
  install_id "$ID1"
  assert_eq "installer exits 0" 0 "$RC"

  # Default (status only: the tests never contact the production server).
  OUT=$(run_noapi "$PINGER" status 2>&1)
  assert_contains "default ping URL shown in status" "$OUT" "Ping URL:       https://ping.usepinger.com/v1/ping (default)"

  # PINGER_PING_URL environment override.
  OUT=$(run_noapi PINGER_PING_URL="$staging" "$PINGER" status 2>&1)
  assert_contains "status shows the PINGER_PING_URL override" "$OUT" \
    "Ping URL:       $staging (override: environment variable PINGER_PING_URL)"
  mock_reset
  OUT=$(run PINGER_API_URL="$dead" PINGER_PING_URL="$MOCK_URL" "$PINGER" ping 2>&1)
  assert_eq "ping with PINGER_PING_URL exits 0" 0 "$?"
  assert_eq "PINGER_PING_URL wins over PINGER_API_URL" 1 "$(mock_count)"
  assert_contains "ping prints the overridden URL" "$OUT" "Pinging $MOCK_URL"

  # ping_url in the config file (used by the background service on a test machine).
  printf 'ping_url=%s\n' "$MOCK_URL" >>"$CONFIG"
  OUT=$(run_noapi "$PINGER" status 2>&1)
  assert_contains "status shows the config override" "$OUT" \
    "Ping URL:       $MOCK_URL (override: ping_url in $CONFIG)"
  mock_reset
  OUT=$(run_noapi "$PINGER" ping 2>&1)
  assert_eq "ping with config ping_url exits 0" 0 "$?"
  assert_eq "config ping_url is used" 1 "$(mock_count)"
  mock_reset
  state_put last_ping_epoch 0
  run_noapi PINGER_DAEMON_MAX_LOOPS=1 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "daemon uses config ping_url" 1 "$(mock_count)"
  assert_contains "daemon logs the config ping URL" "$(file_text "$H/.config/pinger/pinger.log")" "endpoint $MOCK_URL"

  # set-id keeps the override; the agent does not copy a config override.
  mock_reset
  run_noapi "$PINGER" set-id "$ID2" >/dev/null 2>&1
  assert_contains "set-id keeps ping_url" "$(file_text "$CONFIG")" "ping_url=$MOCK_URL"
  assert_contains "set-id saves the new Device ID" "$(file_text "$CONFIG")" "device_id=$ID2"
  assert_eq "set-id test ping went to the config ping_url" 1 "$(mock_count)"
  assert_not_contains "plist does not copy a config override" "$(file_text "$PLIST")" "PINGER_PING_URL"
  assert_not_contains "plist has no PINGER_API_URL for a config override" "$(file_text "$PLIST")" "PINGER_API_URL"

  # PING_URL (upper case) is accepted too.
  sed -e '/^ping_url=/d' "$CONFIG" >"$CONFIG.new" && mv "$CONFIG.new" "$CONFIG"
  printf 'PING_URL=%s\n' "$MOCK_URL" >>"$CONFIG"
  mock_reset
  run_noapi "$PINGER" ping >/dev/null 2>&1
  assert_eq "config PING_URL is used" 1 "$(mock_count)"

  # The environment wins over the config.
  sed -e '/^PING_URL=/d' "$CONFIG" >"$CONFIG.new" && mv "$CONFIG.new" "$CONFIG"
  printf 'ping_url=%s\n' "$dead" >>"$CONFIG"
  mock_reset
  OUT=$(run_noapi PINGER_PING_URL="$MOCK_URL" "$PINGER" ping 2>&1)
  assert_eq "env over config: ping exits 0" 0 "$?"
  assert_eq "PINGER_PING_URL wins over config ping_url" 1 "$(mock_count)"
  OUT=$(run_noapi PINGER_PING_URL="$staging" "$PINGER" status 2>&1)
  assert_contains "status shows the env override over the config" "$OUT" "Ping URL:       $staging (override: environment variable PINGER_PING_URL)"

  # Invalid overrides are rejected with a clear error and nothing is sent.
  local bad
  for bad in "http://example.com/v1/ping" "ping.usepinger.com" "ftp://ping.usepinger.com/v1/ping" "https://" "https://bad host/v1/ping"; do
    mock_reset
    OUT=$(run_noapi PINGER_PING_URL="$bad" "$PINGER" ping 2>&1)
    RC=$?
    assert_eq "invalid PINGER_PING_URL '$bad': exits 1" 1 "$RC"
    assert_contains "invalid PINGER_PING_URL '$bad': clear error" "$OUT" "invalid ping URL '$bad' (from environment variable PINGER_PING_URL): it must start with https://"
    assert_eq "invalid PINGER_PING_URL '$bad': nothing sent" 0 "$(mock_count)"
  done
  OUT=$(run_noapi PINGER_PING_URL="http://localhost:1/v1/ping" "$PINGER" status 2>&1)
  assert_contains "http://localhost is allowed for local development" "$OUT" "Ping URL:       http://localhost:1/v1/ping (override"

  sed -e '/^ping_url=/d' "$CONFIG" >"$CONFIG.new" && mv "$CONFIG.new" "$CONFIG"
  printf 'ping_url=http://ping-staging.usepinger.com/v1/ping\n' >>"$CONFIG"
  mock_reset
  OUT=$(run_noapi "$PINGER" ping 2>&1)
  assert_eq "invalid config ping_url: ping exits 1" 1 "$?"
  assert_contains "invalid config ping_url: clear error" "$OUT" "invalid ping URL 'http://ping-staging.usepinger.com/v1/ping' (from ping_url in $CONFIG)"
  OUT=$(run_noapi "$PINGER" set-id "$ID1" 2>&1)
  assert_eq "invalid config ping_url: set-id exits 1" 1 "$?"
  OUT=$(run_noapi "$PINGER" start 2>&1)
  assert_eq "invalid config ping_url: start exits 1" 1 "$?"
  run_noapi PINGER_DAEMON_MAX_LOOPS=1 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "invalid config ping_url: daemon exits 1" 1 "$?"
  assert_contains "invalid config ping_url: daemon logs why" "$(file_text "$H/.config/pinger/pinger.log")" "daemon not started: invalid ping URL"
  assert_eq "invalid config ping_url: nothing sent" 0 "$(mock_count)"
  OUT=$(run_noapi "$PINGER" status 2>&1)
  assert_eq "invalid config ping_url: status still works" 0 "$?"
  assert_contains "status flags the invalid ping URL" "$OUT" "Ping URL:       INVALID: http://ping-staging.usepinger.com/v1/ping"
  OUT=$(run_noapi "$PINGER" stop 2>&1)
  assert_eq "invalid config ping_url: stop still works" 0 "$?"

  # install.sh with PINGER_PING_URL passes it to the background service.
  new_home Linux
  OUT=$(run_noapi PINGER_PING_URL="$MOCK_URL" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_eq "install with PINGER_PING_URL exits 0" 0 "$?"
  assert_eq "install test ping went to PINGER_PING_URL" 1 "$(mock_count)"
  assert_contains "unit passes PINGER_PING_URL" "$(file_text "$UNIT")" "PINGER_PING_URL=$MOCK_URL"
  new_home Darwin
  OUT=$(run_noapi PINGER_PING_URL="$MOCK_URL" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_contains "plist passes PINGER_PING_URL" "$(file_text "$PLIST")" "<key>PINGER_PING_URL</key>"
}

t_transient() {
  begin "network errors, 500 and 429 do not halt"
  new_home Darwin
  install_id "$ID1"
  mock_set 200 120
  run "$PINGER" ping >/dev/null 2>&1
  clear_stub_log

  OUT=$(run PINGER_API_URL=http://127.0.0.1:1/v1/ping "$PINGER" ping 2>&1)
  RC=$?
  assert_eq "network error: ping exits 1" 1 "$RC"
  assert_contains "network error reported" "$OUT" "network error (could not connect to server)"
  assert_eq "network error: not halted" active "$(state_of state)"

  state_put last_ping_epoch 0
  OUT=$(run PINGER_API_URL=http://127.0.0.1:1/v1/ping PINGER_DAEMON_MAX_LOOPS=3 "$PINGER" daemon 2>&1)
  RC=$?
  assert_eq "daemon keeps going through network errors" 0 "$RC"
  assert_eq "daemon retried at the current interval" "sleep 120${NL}sleep 120" "$(grep '^sleep' "$STUB_LOG")"
  assert_eq "network errors: still not halted" active "$(state_of state)"

  local code before
  for code in 500 429; do
    mock_set "$code"
    before=$(mock_count)
    OUT=$(run "$PINGER" ping 2>&1)
    RC=$?
    assert_eq "HTTP $code: ping exits 1" 1 "$RC"
    assert_contains "HTTP $code reported" "$OUT" "HTTP $code"
    state_put last_ping_epoch 0
    run PINGER_DAEMON_MAX_LOOPS=3 "$PINGER" daemon >/dev/null 2>&1
    assert_eq "HTTP $code: daemon kept pinging" $((before + 4)) "$(mock_count)"
    assert_eq "HTTP $code: not halted" active "$(state_of state)"
    assert_eq "HTTP $code: interval unchanged" 120 "$(state_of ping_interval_seconds)"
  done
  assert_not_contains "service never stopped for transient errors" "$(stub_calls)" "bootout"
}

t_stop_start() {
  begin "pinger stop / start"
  new_home Darwin
  install_id "$ID1"
  clear_stub_log
  OUT=$(run "$PINGER" stop 2>&1)
  assert_eq "stop sets state stopped" stopped "$(state_of state)"
  assert_contains "stop unloads launchd job" "$(stub_calls)" "launchctl bootout"
  local before
  before=$(mock_count)
  run PINGER_DAEMON_MAX_LOOPS=3 "$PINGER" daemon >/dev/null 2>&1
  assert_eq "daemon does not ping while stopped" "$before" "$(mock_count)"
  clear_stub_log
  OUT=$(run "$PINGER" start 2>&1)
  RC=$?
  assert_eq "start exits 0" 0 "$RC"
  assert_eq "start sets state active" active "$(state_of state)"
  assert_contains "start loads launchd job" "$(stub_calls)" "launchctl bootstrap"
}

t_uninstall() {
  begin "pinger uninstall"
  new_home Darwin
  install_id "$ID1"
  OUT=$(run PINGER_TTY=/nonexistent/tty "$PINGER" uninstall 2>&1)
  RC=$?
  assert_eq "uninstall without --yes and no terminal refuses" 1 "$RC"
  check "CLI still present" test -x "$PINGER"
  clear_stub_log
  OUT=$(run "$PINGER" uninstall --yes 2>&1)
  RC=$?
  assert_eq "uninstall --yes exits 0" 0 "$RC"
  check "CLI removed" test ! -e "$PINGER"
  check "config dir removed" test ! -e "$H/.config/pinger"
  check "plist removed" test ! -e "$PLIST"
  assert_contains "launchd job unloaded" "$(stub_calls)" "launchctl bootout"

  new_home Linux
  install_id "$ID1"
  clear_stub_log
  OUT=$(run "$PINGER" uninstall --yes 2>&1)
  RC=$?
  assert_eq "Linux uninstall exits 0" 0 "$RC"
  check "unit removed" test ! -e "$UNIT"
  assert_contains "unit disabled" "$(stub_calls)" "systemctl --user disable pinger.service"
  assert_contains "service stopped" "$(stub_calls)" "systemctl --user stop pinger.service"
}

# path_line_count <file>: number of PATH lines for ~/.local/bin in a startup file.
path_line_count() {
  if [ -f "$1" ]; then grep -c '^export PATH="$HOME/.local/bin:$PATH"$' "$1"; else echo 0; fi
}

t_path_setup() {
  begin "install.sh adds ~/.local/bin to PATH in the shell startup file"
  local marker="# Added by the Pinger installer"
  new_home Darwin
  install_id "$ID1"
  assert_eq "zsh: exactly one PATH line in ~/.zshrc" 1 "$(path_line_count "$H/.zshrc")"
  assert_contains "zsh: block marked with a comment" "$(file_text "$H/.zshrc")" "$marker"
  check "zsh: no other startup file created" test ! -e "$H/.zprofile" -a ! -e "$H/.bash_profile" -a ! -e "$H/.profile"
  OUT=$(run zsh -c ". \"$H/.zshrc\"; command -v pinger" 2>/dev/null) &&
    assert_eq "sourcing ~/.zshrc puts pinger on PATH" "$PINGER" "$OUT"

  install_id "$ID1"
  assert_eq "re-run exits 0" 0 "$RC"
  assert_eq "re-run does not duplicate the PATH line" 1 "$(path_line_count "$H/.zshrc")"
  assert_eq "re-run does not duplicate the marker" 1 "$(grep -c "$marker" "$H/.zshrc")"
  assert_contains "re-run reports existing PATH setup" "$OUT" "~/.zshrc already adds $H/.local/bin to your PATH"

  new_home Darwin
  printf '# my settings\nexport PATH="$HOME/.local/bin:$PATH"' >"$H/.zshrc"
  install_id "$ID1"
  assert_eq "user's own PATH line is not duplicated" 1 "$(path_line_count "$H/.zshrc")"
  assert_not_contains "no marker added next to the user's own line" "$(file_text "$H/.zshrc")" "$marker"

  new_home Darwin
  printf 'alias ll="ls -l"' >"$H/.zshrc"
  install_id "$ID1"
  assert_contains "existing content kept" "$(file_text "$H/.zshrc")" 'alias ll="ls -l"'
  assert_eq "block starts on its own line after a file without a trailing newline" 1 "$(path_line_count "$H/.zshrc")"

  new_home Darwin
  OUT=$(run PATH="$H/.local/bin:$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "already on PATH: installer exits 0" 0 "$RC"
  check "already on PATH: ~/.zshrc not created" test ! -e "$H/.zshrc"
  assert_not_contains "already on PATH: no PATH message" "$OUT" "to your PATH"

  new_home Darwin
  OUT=$(run PINGER_NO_MODIFY_PATH=1 bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  check "PINGER_NO_MODIFY_PATH=1: ~/.zshrc not created" test ! -e "$H/.zshrc"
  assert_contains "PINGER_NO_MODIFY_PATH=1: prints the manual hint" "$OUT" ">> ~/.zshrc"
  new_home Darwin
  OUT=$(run bash "$REPO/install.sh" --device-id "$ID1" --no-modify-path 2>&1)
  check "--no-modify-path: ~/.zshrc not created" test ! -e "$H/.zshrc"

  new_home Darwin
  OUT=$(run SHELL=/bin/bash bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_eq "bash on macOS: PATH line in ~/.bash_profile" 1 "$(path_line_count "$H/.bash_profile")"
  assert_contains "bash on macOS: reports ~/.bash_profile" "$OUT" "PATH in ~/.bash_profile"
  check "bash on macOS: ~/.zshrc untouched" test ! -e "$H/.zshrc"

  new_home Darwin
  echo "# existing" >"$H/.profile"
  OUT=$(run SHELL=/bin/bash bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_eq "bash on macOS with only ~/.profile: PATH line in ~/.profile" 1 "$(path_line_count "$H/.profile")"
  check "bash on macOS with only ~/.profile: no ~/.bash_profile created" test ! -e "$H/.bash_profile"

  new_home Linux
  OUT=$(run SHELL=/bin/bash bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_eq "bash on Linux: PATH line in ~/.bashrc" 1 "$(path_line_count "$H/.bashrc")"

  new_home Linux
  OUT=$(run SHELL=/bin/sh bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_eq "other shells: PATH line in ~/.profile" 1 "$(path_line_count "$H/.profile")"

  new_home Darwin
  OUT=$(run SHELL=/usr/local/bin/fish bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  assert_contains "fish: prints fish_add_path hint" "$OUT" "fish_add_path $H/.local/bin"
  check "fish: no fish config written" test ! -e "$H/.config/fish"

  new_home Darwin
  echo "# read-only" >"$H/.zshrc"
  chmod 444 "$H/.zshrc"
  install_id "$ID1"
  assert_eq "read-only ~/.zshrc: installer still exits 0" 0 "$RC"
  assert_eq "read-only ~/.zshrc: file unchanged" "# read-only" "$(file_text "$H/.zshrc")"
  assert_contains "read-only ~/.zshrc: warns" "$OUT" "Could not update ~/.zshrc"
  assert_contains "read-only ~/.zshrc: falls back to the manual hint" "$OUT" "export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc"
  chmod 644 "$H/.zshrc"

  new_home Darwin
  OUT=$(run ZDOTDIR="$H/missing/dir" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "uncreatable startup file: installer still exits 0" 0 "$RC"
  assert_contains "uncreatable startup file: warns" "$OUT" "Could not update ~/missing/dir/.zshrc"
  assert_contains "uncreatable startup file: still reports success" "$OUT" "Pinger is installed and running."
}

t_install_uninstall() {
  begin "install.sh --uninstall"
  new_home Darwin
  install_id "$ID1"
  OUT=$(run PINGER_TTY=/nonexistent/tty bash "$REPO/install.sh" --uninstall 2>&1)
  RC=$?
  assert_eq "--uninstall without --yes and no terminal refuses" 1 "$RC"
  check "CLI still present after refusal" test -x "$PINGER"
  printf 'n\n' >"$H/tty"
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" --uninstall 2>&1)
  RC=$?
  assert_eq "--uninstall answered 'n' aborts" 1 "$RC"
  check "CLI still present after 'n'" test -x "$PINGER"
  printf 'y\n' >"$H/tty"
  clear_stub_log
  OUT=$(run PINGER_TTY="$H/tty" bash "$REPO/install.sh" --uninstall 2>&1)
  RC=$?
  assert_eq "--uninstall answered 'y' exits 0" 0 "$RC"
  assert_contains "delegates to the installed CLI" "$OUT" "Running $PINGER uninstall"
  check "CLI removed" test ! -e "$PINGER"
  check "config dir removed" test ! -e "$H/.config/pinger"
  check "plist removed" test ! -e "$PLIST"
  assert_contains "launchd job unloaded" "$(stub_calls)" "launchctl bootout"
  assert_eq "PATH line left in ~/.zshrc" 1 "$(path_line_count "$H/.zshrc")"
  assert_contains "mentions the PATH line was left" "$OUT" "left in place"
  assert_eq "no ping during uninstall" 1 "$(mock_count)"

  new_home Linux
  install_id "$ID1"
  clear_stub_log
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" /bin/bash -c "$(cat "$REPO/install.sh")" -- --uninstall --yes 2>&1)
  RC=$?
  assert_eq "bash -c \"\$(curl ...)\" -- --uninstall --yes exits 0 (Linux)" 0 "$RC"
  check "Linux: CLI removed" test ! -e "$PINGER"
  check "Linux: config dir removed" test ! -e "$H/.config/pinger"
  check "Linux: unit removed" test ! -e "$UNIT"
  assert_contains "Linux: unit disabled" "$(stub_calls)" "systemctl --user disable pinger.service"

  new_home Darwin
  install_id "$ID1"
  rm -f "$PINGER"
  clear_stub_log
  OUT=$(run bash "$REPO/install.sh" --uninstall --yes 2>&1)
  RC=$?
  assert_eq "missing CLI with leftovers: exits 0" 0 "$RC"
  assert_contains "missing CLI: lists leftovers" "$OUT" "$H/.config/pinger"
  check "missing CLI: config dir removed" test ! -e "$H/.config/pinger"
  check "missing CLI: plist removed" test ! -e "$PLIST"
  assert_contains "missing CLI: launchd job unloaded" "$(stub_calls)" "launchctl bootout"
  check "missing CLI: nothing re-installed" test ! -e "$PINGER"

  new_home Darwin
  install_id "$ID1"
  rm -f "$PINGER"
  mkdir -p "$H/dl"
  cp "$REPO/install.sh" "$H/dl/install.sh"
  OUT=$(run PINGER_CLI_URL="$MOCK_BASE/cli" bash "$H/dl/install.sh" --uninstall --yes 2>&1)
  RC=$?
  assert_eq "missing CLI outside a checkout: downloads it and exits 0" 0 "$RC"
  check "missing CLI outside a checkout: config dir removed" test ! -e "$H/.config/pinger"

  new_home Darwin
  OUT=$(run PINGER_TTY=/nonexistent/tty bash "$REPO/install.sh" --uninstall 2>&1)
  RC=$?
  assert_eq "nothing installed: exits 0 without a Device ID or terminal" 0 "$RC"
  assert_contains "nothing installed: says so" "$OUT" "Pinger is not installed"
  assert_eq "nothing installed: no service manager calls" "" "$(stub_calls)"
  assert_eq "nothing installed: no ping" 0 "$(mock_count)"

  OUT=$(run bash "$REPO/install.sh" --yes 2>&1)
  RC=$?
  assert_eq "--yes without --uninstall is rejected" 1 "$RC"
  OUT=$(run bash "$REPO/install.sh" --help 2>&1)
  assert_contains "--help documents --uninstall" "$OUT" "--uninstall"
}

t_background_fallback() {
  begin "Linux without a systemd user session falls back to a background process"
  new_home Linux
  OUT=$(run STUB_NO_SYSTEMD=1 PINGER_DAEMON_MAX_LOOPS=1 bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "installer exits 0" 0 "$RC"
  assert_contains "explains the fallback" "$OUT" "no systemd user session is available"
  assert_contains "suggests cron @reboot" "$OUT" "@reboot \"$PINGER\" daemon"
  check "no unit file written" test ! -e "$UNIT"
  local i=0
  while { [ "$(mock_count)" -lt 2 ] || [ -e "$H/.config/pinger/daemon.pid" ]; } && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  assert_eq "background daemon pinged" 2 "$(mock_count)"
  check "background daemon exited and removed its pid file" test ! -e "$H/.config/pinger/daemon.pid"
}

t_skip_service_and_xdg() {
  begin "PINGER_SKIP_SERVICE / --no-service and XDG_CONFIG_HOME"
  new_home Darwin
  OUT=$(run bash "$REPO/install.sh" --device-id "$ID1" --no-service 2>&1)
  RC=$?
  assert_eq "--no-service install exits 0" 0 "$RC"
  assert_eq "no launchctl calls" "" "$(grep launchctl "$STUB_LOG")"
  check "no plist written" test ! -e "$PLIST"
  assert_eq "test ping still sent" 1 "$(mock_count)"

  new_home Darwin
  OUT=$(run XDG_CONFIG_HOME="$H/xdg" bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "XDG install exits 0" 0 "$RC"
  assert_contains "config under XDG_CONFIG_HOME" "$(file_text "$H/xdg/pinger/config")" "device_id=$ID1"
  assert_contains "plist pins the config dir for launchd" "$(file_text "$PLIST")" "<string>$H/xdg/pinger</string>"
}

# ---------------------------------------------------------------------------
# Removed-device (orphaned) notification
# ---------------------------------------------------------------------------

T0=1800000000
notify_log() { file_text "$H/.stub/notify.log"; }
notify_count() { if [ -f "$H/.stub/notify.log" ]; then wc -l <"$H/.stub/notify.log" | tr -d ' '; else echo 0; fi; }
pinger_log() { file_text "$H/.config/pinger/pinger.log"; }
# tick <epoch> [VAR=value ...]: two daemon loops at a mocked time (a ping plus a halted-mode check).
tick() {
  local t="$1"
  shift
  run PINGER_NOW_EPOCH="$t" PINGER_DAEMON_MAX_LOOPS=2 "$@" "$PINGER" daemon >/dev/null 2>&1
}

t_orphan_schedule() {
  begin "removed-device notification: first, +1 hour, then daily (macOS, osascript)"
  new_home Darwin
  install_id "$ID1"
  mock_set 401
  state_put last_ping_epoch 0
  local before
  before=$(mock_count)
  tick $T0
  assert_eq "401 in the daemon: one request" $((before + 1)) "$(mock_count)"
  assert_eq "401 in the daemon: halted" halted "$(state_of state)"
  assert_eq "first rejection: exactly one notification" 1 "$(notify_count)"
  assert_eq "first rejection time stored (epoch)" $T0 "$(state_of orphan_first_seen_epoch)"
  assert_eq "last notified time stored (epoch)" $T0 "$(state_of orphan_last_notified_epoch)"
  assert_eq "count stored" 1 "$(state_of orphan_notify_count)"
  local n
  n=$(notify_log)
  assert_contains "macOS uses osascript display notification" "$n" "osascript [-e] [on run argv]"
  assert_contains "notification title is Pinger" "$n" "[Pinger]"
  assert_contains "notification body" "$n" "[This computer's Pinger client was removed from your dashboard and isn't sending pings. Reinstall it or remove it from this computer. To remove it: pinger uninstall]"
  assert_contains "notification logged" "$(pinger_log)" "notification 1: removed-device desktop notification sent (osascript)"

  before=$(mock_count)
  tick $((T0 + 60))
  tick $((T0 + 1800))
  tick $((T0 + 3599))
  assert_eq "no second notification before 1 hour" 1 "$(notify_count)"
  assert_eq "halted daemon never pings" "$before" "$(mock_count)"
  tick $((T0 + 3600))
  assert_eq "reminder at +1 hour" 2 "$(notify_count)"
  tick $((T0 + 3700))
  tick $((T0 + 3600 + 86399))
  assert_eq "no third notification before 24 hours after the reminder" 2 "$(notify_count)"
  tick $((T0 + 3600 + 86400))
  assert_eq "daily notification after 24 hours" 3 "$(notify_count)"
  tick $((T0 + 3600 + 86400 + 43200))
  assert_eq "no extra notification within the day" 3 "$(notify_count)"
  tick $((T0 + 3600 + 2 * 86400))
  assert_eq "next daily notification" 4 "$(notify_count)"
  assert_eq "count is 4" 4 "$(state_of orphan_notify_count)"
  assert_eq "still no pings while halted" "$before" "$(mock_count)"
  assert_eq "each notification logged" 4 "$(pinger_log | grep -c 'removed-device desktop notification sent')"

  # Restart / reboot: launchd RunAtLoad starts the daemon again; no burst.
  local last
  last=$(state_of orphan_last_notified_epoch)
  clear_stub_log
  tick $((last + 10))
  tick $((last + 20))
  tick $((last + 30))
  assert_eq "no burst after daemon restarts/reboot" 4 "$(notify_count)"
  OUT=$(run PINGER_NOW_EPOCH=$((last + 10)) PINGER_DAEMON_MAX_LOOPS=1 "$PINGER" daemon 2>&1)
  assert_eq "halted daemon sleeps at most 15 minutes between checks" "sleep 900" "$(grep '^sleep' "$STUB_LOG" | tail -n 1)"
  clear_stub_log
  tick $((last + 86400 - 100))
  assert_eq "halted daemon sleeps only until the next notification is due" "sleep 100" "$(grep '^sleep' "$STUB_LOG" | tail -n 1)"
  tick $((last + 86400))
  assert_eq "daily notification still on schedule after restarts" 5 "$(notify_count)"

  # Clock going backwards: no early notification, wait restarts from now.
  tick $((last - 5000))
  assert_eq "clock moved backwards: no notification" 5 "$(notify_count)"
  assert_eq "clock moved backwards: last notified reset to now" $((last - 5000)) "$(state_of orphan_last_notified_epoch)"
  tick $((last - 5000 + 86399))
  assert_eq "clock moved backwards: still waits a full day" 5 "$(notify_count)"

  # A successful ping resets everything.
  mock_set 200 300
  OUT=$(run PINGER_NOW_EPOCH=$((T0 + 9 * 86400)) "$PINGER" set-id "$ID1" 2>&1)
  assert_eq "set-id with an accepted ping clears halt" active "$(state_of state)"
  assert_eq "schedule reset: no first-seen" "" "$(state_of orphan_first_seen_epoch)"
  assert_eq "schedule reset: no last-notified" "" "$(state_of orphan_last_notified_epoch)"
  assert_eq "schedule reset: no count" "" "$(state_of orphan_notify_count)"
  mock_set 401
  state_put last_ping_epoch 0
  tick $((T0 + 10 * 86400))
  assert_eq "after a reset, a new rejection notifies right away" 6 "$(notify_count)"
  assert_eq "after a reset, count starts at 1" 1 "$(state_of orphan_notify_count)"

  # A plain accepted ping (not set-id) also resets the schedule.
  state_put state active
  mock_set 200 300
  run "$PINGER" ping >/dev/null 2>&1
  assert_eq "accepted ping resets the schedule" "" "$(state_of orphan_notify_count)$(state_of orphan_first_seen_epoch)"
}

t_orphan_manual() {
  begin "removed-device notification: manual ping / installer test ping, pinger stop"
  new_home Darwin
  install_id "$ID1"
  mock_set 401
  clear_stub_log
  OUT=$(run PINGER_NOW_EPOCH=$T0 "$PINGER" ping 2>&1)
  assert_eq "manual 401: no desktop notification (the terminal shows the error)" 0 "$(notify_count)"
  assert_contains "manual 401: mentions the reminder and uninstall" "$OUT" "pinger uninstall"
  assert_eq "manual 401 counts as the first notification" 1 "$(state_of orphan_notify_count)"
  assert_contains "manual 401: logged" "$(pinger_log)" "notification 1: shown in the terminal"
  assert_contains "manual 401: installed service restarted in halted mode" "$(stub_calls)" "launchctl bootstrap"
  local before
  before=$(mock_count)
  tick $T0
  tick $((T0 + 1000))
  assert_eq "no duplicate notification right after a manual 401" 0 "$(notify_count)"
  tick $((T0 + 3600))
  assert_eq "desktop reminder 1 hour after a manual 401" 1 "$(notify_count)"
  assert_eq "no pings while halted" "$before" "$(mock_count)"

  # pinger stop while halted: no notifications, daemon exits, stays halted.
  clear_stub_log
  OUT=$(run "$PINGER" stop 2>&1)
  assert_eq "stop keeps the halt" halted "$(state_of state)"
  assert_contains "stop unloads the service" "$(stub_calls)" "launchctl bootout"
  OUT=$(run "$PINGER" status 2>&1)
  assert_contains "status shows notifications off" "$OUT" "Notifications:  off (stopped with 'pinger stop')"
  tick $((T0 + 3600 + 86400))
  tick $((T0 + 3600 + 5 * 86400))
  assert_eq "no notifications after pinger stop" 1 "$(notify_count)"
  OUT=$(run "$PINGER" start 2>&1)
  RC=$?
  assert_eq "start still refuses while halted" 2 "$RC"

  # Stopped first, then a manual 401: no service start, no notifications.
  new_home Darwin
  install_id "$ID1"
  run "$PINGER" stop >/dev/null 2>&1
  mock_set 401
  clear_stub_log
  run PINGER_NOW_EPOCH=$T0 "$PINGER" ping >/dev/null 2>&1
  assert_eq "stopped then 401: halted" halted "$(state_of state)"
  assert_not_contains "stopped then 401: service not started" "$(stub_calls)" "bootstrap"
  tick $((T0 + 7200))
  assert_eq "stopped then 401: no notifications" 0 "$(notify_count)"

  # Installed with --no-service: a manual 401 never installs a service.
  new_home Darwin
  run bash "$REPO/install.sh" --device-id "$ID1" --no-service >/dev/null 2>&1
  mock_set 401
  clear_stub_log
  run "$PINGER" ping >/dev/null 2>&1
  check "--no-service: no plist written by a manual 401" test ! -e "$PLIST"
  assert_eq "--no-service: no launchctl calls" "" "$(stub_calls)"

  # Installer test ping rejected: one terminal message, reminders later, no duplicates.
  new_home Darwin
  mock_set 401
  OUT=$(run PINGER_NOW_EPOCH=$T0 bash "$REPO/install.sh" --device-id "$ID1" 2>&1)
  RC=$?
  assert_eq "installer with a rejected Device ID exits 1" 1 "$RC"
  assert_eq "installer rejection: no desktop notification" 0 "$(notify_count)"
  assert_eq "installer rejection recorded once" 1 "$(state_of orphan_notify_count)"
  tick $((T0 + 60))
  assert_eq "installer rejection: no duplicate from the daemon" 0 "$(notify_count)"
  mock_set 200 300
  install_id "$ID1"
  assert_eq "reinstall keeps the saved Device ID and resets the schedule" "" "$(state_of orphan_notify_count)"
  run "$PINGER" uninstall --yes >/dev/null 2>&1
  check "uninstall removes the state (and schedule)" test ! -e "$H/.config/pinger"
}

t_orphan_classification() {
  begin "removed-device notification: only 401/403 trigger it"
  new_home Darwin
  install_id "$ID1"
  local code
  for code in 500 502 503 429 400 404 405; do
    mock_set "$code"
    state_put last_ping_epoch 0
    tick $T0
    tick $((T0 + 7200))
    assert_eq "HTTP $code: not halted" active "$(state_of state)"
    assert_eq "HTTP $code: no notification" 0 "$(notify_count)"
    assert_eq "HTTP $code: no schedule state" "" "$(state_of orphan_first_seen_epoch)$(state_of orphan_notify_count)"
  done
  state_put last_ping_epoch 0
  tick $T0 PINGER_API_URL=http://127.0.0.1:1/v1/ping
  assert_eq "network error: not halted" active "$(state_of state)"
  assert_eq "network error: no notification" 0 "$(notify_count)"
  state_put last_ping_epoch 0
  tick $T0 PINGER_API_URL=https://nonexistent.invalid/v1/ping
  assert_eq "DNS failure: no notification" 0 "$(notify_count)"
  assert_eq "network errors: no schedule state" "" "$(state_of orphan_first_seen_epoch)$(state_of orphan_notify_count)"

  # Timeout: a server that accepts the connection but never answers.
  local port pid
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  python3 -c 'import socket,time,sys; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1",int(sys.argv[1]))); s.listen(5); c=s.accept(); time.sleep(60)' "$port" &
  pid=$!
  sleep 0.3
  mkdir -p "$H/fastcurl"
  printf '#!/bin/sh\nexec /usr/bin/curl "$@" --max-time 1\n' >"$H/fastcurl/curl"
  chmod +x "$H/fastcurl/curl"
  state_put last_ping_epoch 0
  tick $T0 PINGER_API_URL="http://127.0.0.1:$port/v1/ping" PATH="$H/fastcurl:$FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin"
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  assert_contains "timeout recorded as a network error" "$(state_of last_ping_result)" "request timed out"
  assert_eq "timeout: no notification" 0 "$(notify_count)"
  assert_eq "timeout: not halted" active "$(state_of state)"

  # 401 and 403 do trigger it.
  mock_set 403
  state_put last_ping_epoch 0
  tick $T0
  assert_eq "HTTP 403 triggers the notification" 1 "$(notify_count)"
  new_home Darwin
  install_id "$ID1"
  mock_set 401
  state_put last_ping_epoch 0
  tick $T0
  assert_eq "HTTP 401 triggers the notification" 1 "$(notify_count)"
}

t_orphan_linux() {
  begin "removed-device notification on Linux (notify-send) and notifier failures"
  new_home Linux
  install_id "$ID1"
  mock_set 401
  state_put last_ping_epoch 0
  tick $T0 XDG_RUNTIME_DIR="$H/run"
  assert_eq "Linux: one notification" 1 "$(notify_count)"
  assert_contains "Linux uses notify-send with title and body" "$(notify_log)" \
    "notify-send [--app-name=Pinger] [Pinger] [This computer's Pinger client was removed from your dashboard"
  assert_not_contains "Linux never calls osascript" "$(notify_log)" "osascript"
  assert_not_contains "Linux daemon does not stop its unit" "$(stub_calls)" "stop --no-block"

  # notify-send missing: silent no-op, logged, schedule still advances.
  tick $((T0 + 3600)) XDG_RUNTIME_DIR="$H/run" PINGER_NOTIFY_SEND="$H/missing/notify-send"
  assert_eq "missing notify-send: nothing shown" 1 "$(notify_count)"
  assert_contains "missing notify-send: logged" "$(pinger_log)" "notification 2: removed-device desktop notification not shown (notify-send is not installed)"
  assert_eq "missing notify-send: schedule still advances" 2 "$(state_of orphan_notify_count)"

  # No session bus (SSH, cron, headless): skipped silently.
  tick $((T0 + 3600 + 86400))
  assert_eq "no DBUS/XDG_RUNTIME_DIR: notify-send not called" 1 "$(notify_count)"
  assert_contains "no session: logged" "$(pinger_log)" "no desktop session"

  # notify-send fails: no crash, daemon keeps going.
  : >"$H/.stub/notify-fail"
  OUT=$(run PINGER_NOW_EPOCH=$((T0 + 3600 + 2 * 86400)) PINGER_DAEMON_MAX_LOOPS=2 DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent "$PINGER" daemon 2>&1)
  RC=$?
  assert_eq "failing notify-send: daemon still exits cleanly" 0 "$RC"
  assert_eq "failing notify-send was attempted" 2 "$(notify_count)"
  assert_contains "failing notify-send: logged" "$(pinger_log)" "not shown (notify-send failed"
  assert_eq "failing notify-send: still halted, schedule advanced" "halted 4" "$(state_of state) $(state_of orphan_notify_count)"
  rm -f "$H/.stub/notify-fail"

  # macOS: failing osascript and terminal-notifier preference.
  new_home Darwin
  install_id "$ID1"
  mock_set 401
  state_put last_ping_epoch 0
  : >"$H/.stub/notify-fail"
  OUT=$(run PINGER_NOW_EPOCH=$T0 PINGER_DAEMON_MAX_LOOPS=3 "$PINGER" daemon 2>&1)
  RC=$?
  assert_eq "failing osascript: daemon exits cleanly" 0 "$RC"
  assert_eq "failing osascript: attempted once" 1 "$(notify_count)"
  assert_contains "failing osascript: logged" "$(pinger_log)" "not shown (osascript failed"
  rm -f "$H/.stub/notify-fail"
  tick $((T0 + 3600)) PINGER_TERMINAL_NOTIFIER="$FAKEBIN/terminal-notifier-stub"
  assert_contains "terminal-notifier is preferred when present" "$(notify_log | tail -n 1)" \
    "terminal-notifier-stub [-title] [Pinger] [-message] [This computer's Pinger client"
  tick $((T0 + 3600 + 86400)) PINGER_OSASCRIPT="$H/missing/osascript"
  assert_contains "no notifier available: logged as not shown" "$(pinger_log)" "not shown (no notifier available)"
}

# ---------------------------------------------------------------------------
# New-version ("update available") notification
# ---------------------------------------------------------------------------

# latest_set <http status|redirect> <body>: what the mock serves at /cli/latest.json.
latest_set() { printf '%s\n%s' "$1" "$2" >"$MOCK_DIR/latest"; }
latest_count() { if [ -f "$MOCK_DIR/latest_requests.log" ]; then wc -l <"$MOCK_DIR/latest_requests.log" | tr -d ' '; else echo 0; fi; }
update_notify_count() {
  if [ -f "$H/.stub/notify.log" ]; then grep -c 'A new version of the Pinger client' "$H/.stub/notify.log"; else echo 0; fi
}
# utick <epoch> [VAR=value ...]: one daemon loop (a ping, then the update check) at a mocked time.
utick() {
  local t="$1"
  shift
  run PINGER_NOW_EPOCH="$t" PINGER_DAEMON_MAX_LOOPS=1 "$@" "$PINGER" daemon >/dev/null 2>&1
  RC=$?
}
update_state_reset() {
  { grep -v '^update_' "$STATE" 2>/dev/null; true; } >"$STATE.new" && mv "$STATE.new" "$STATE"
  rm -f "$H/.stub/notify.log"
}
LATEST_JSON_INSTALL='"install":"/bin/bash -c \"$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v9.9.9/install.sh)\""'

t_update_semver() {
  begin "update check: semver comparison"
  local lib="$TMP_ROOT/semver_lib.sh" a b want got
  sed -n -e '/^valid_semver() {/,/^}/p' -e '/^semver_gt() {/,/^}/p' "$REPO/bin/pinger" >"$lib"
  # shellcheck disable=SC1090
  . "$lib"
  for a in 0.2.0 1.2.3 10.20.30 0.0.0 007.08.09 999999999.0.1; do
    if valid_semver "$a"; then ok "valid version: $a"; else bad "valid version: $a"; fi
  done
  for a in "" v1.2.3 1.2 1.2.3.4 1.2.3-beta 1.2.x " 1.2.3" "1.2.3 " 1..3 1234567890.0.0 "1.2.3
4.5.6"; do
    if valid_semver "$a"; then bad "invalid version rejected: '$a'"; else ok "invalid version rejected: '$a'"; fi
  done
  while read -r a b want; do
    if semver_gt "$a" "$b"; then got=newer; else got=no; fi
    assert_eq "$a > $b" "$want" "$got"
  done <<'EOF'
0.10.0 0.9.0 newer
0.9.0 0.10.0 no
0.2.0 0.2.0 no
0.2.1 0.2.0 newer
0.3.0 0.2.9 newer
1.0.0 0.99.99 newer
0.1.9 0.2.0 no
0.2.0 0.10.0 no
08.09.10 8.9.9 newer
008.009.010 8.9.10 no
2.0.0 10.0.0 no
EOF
  if semver_gt bogus 0.1.0; then bad "invalid version is never newer"; else ok "invalid version is never newer"; fi
}

t_update_notify() {
  begin "update check: newer version notifies once per version, about once a day"
  new_home Darwin
  latest_set 200 "{\"version\":\"0.3.0\",$LATEST_JSON_INSTALL}"
  install_id "$ID1"
  assert_eq "installer test ping does not check for updates" 0 "$(latest_count)"
  OUT=$(run PINGER_NOW_EPOCH=$T0 "$PINGER" ping 2>&1)
  OUT=$(run PINGER_NOW_EPOCH=$T0 "$PINGER" status 2>&1)
  assert_eq "pinger ping/status do not check for updates" 0 "$(latest_count)"
  local pings next n
  pings=$(mock_count)
  utick $T0
  assert_eq "daemon exits cleanly" 0 "$RC"
  assert_eq "ping still sent" $((pings + 1)) "$(mock_count)"
  assert_eq "latest.json fetched once" 1 "$(latest_count)"
  assert_eq "newer version: one notification" 1 "$(update_notify_count)"
  n=$(notify_log)
  assert_contains "notification title is Pinger" "$n" "[Pinger]"
  assert_contains "notification body names the version" "$n" \
    "[A new version of the Pinger client (0.3.0) is available. Rerun the install command from usepinger.com to update.]"
  assert_eq "notified version saved" 0.3.0 "$(state_of update_notified_version)"
  assert_eq "check time saved" $T0 "$(state_of update_last_check_epoch)"
  next=$(state_of update_next_check_epoch)
  check "next check is 20 to 28 hours later" test "$next" -ge $((T0 + 72000)) -a "$next" -le $((T0 + 100800))
  assert_contains "notification logged" "$(pinger_log)" \
    "update check: version 0.3.0 is available (running 0.2.2); desktop notification sent (osascript)"
  assert_eq "check fetches /cli/latest.json" "GET /cli/latest.json" "$(file_text "$MOCK_DIR/latest_requests.log")"

  utick $((T0 + 3600))
  assert_eq "1 hour later: no new check" 1 "$(latest_count)"
  utick $((T0 + 72000 - 1))
  assert_eq "just under 20 hours later: no new check" 1 "$(latest_count)"
  assert_eq "pings continue meanwhile" $((pings + 3)) "$(mock_count)"
  utick $((T0 + 100800))
  assert_eq "28 hours later: checked again" 2 "$(latest_count)"
  assert_eq "same newer version: not notified again" 1 "$(update_notify_count)"
  assert_contains "already-notified version logged" "$(pinger_log)" "version 0.3.0 is available (already notified)"

  # Many restarts and days later, still the same version: still one notification.
  for n in 2 3 4 5; do
    utick $((T0 + n * 100800))
  done
  assert_eq "restarts over several days: checked each day" 6 "$(latest_count)"
  assert_eq "restarts over several days: still one notification" 1 "$(update_notify_count)"

  # An even newer version notifies once; 0.10.0 sorts above 0.9.0 and 0.3.0.
  latest_set 200 '{"version":"0.10.0"}'
  utick $((T0 + 6 * 100800))
  assert_eq "newer version 0.10.0: notified" 2 "$(update_notify_count)"
  assert_contains "0.10.0 named in the notification" "$(notify_log | tail -n 1)" "(0.10.0)"
  assert_eq "notified version is 0.10.0" 0.10.0 "$(state_of update_notified_version)"
  utick $((T0 + 7 * 100800))
  assert_eq "0.10.0 again: not notified again" 2 "$(update_notify_count)"
  latest_set 200 '{"version":"0.9.0"}'
  utick $((T0 + 8 * 100800))
  assert_eq "0.9.0 after 0.10.0: ignored" 2 "$(update_notify_count)"
  assert_eq "notified version stays 0.10.0" 0.10.0 "$(state_of update_notified_version)"

  # set-id keeps the update state; the next newer version still notifies once.
  OUT=$(run PINGER_NOW_EPOCH=$((T0 + 8 * 100800 + 60)) "$PINGER" set-id "$ID2" 2>&1)
  assert_eq "set-id keeps the notified version" 0.10.0 "$(state_of update_notified_version)"
  assert_eq "set-id keeps the check time" $((T0 + 8 * 100800)) "$(state_of update_last_check_epoch)"
  latest_set redirect '{"version":"1.0.0"}'
  utick $((T0 + 9 * 100800))
  assert_eq "redirected latest.json is followed" 3 "$(update_notify_count)"
  assert_contains "1.0.0 named in the notification" "$(notify_log | tail -n 1)" "(1.0.0)"

  # Clock moved backwards: check right away instead of never.
  latest_set 200 '{"version":"1.0.0"}'
  n=$(latest_count)
  utick $((T0 + 100))
  assert_eq "clock moved backwards: checked again" $((n + 1)) "$(latest_count)"
  assert_eq "clock moved backwards: schedule restarts from now" $((T0 + 100)) "$(state_of update_last_check_epoch)"
  assert_eq "clock moved backwards: no repeat notification" 3 "$(update_notify_count)"

  # Damaged next-check value: falls back to about 24 hours after the last check.
  state_put update_last_check_epoch $T0
  state_put update_next_check_epoch garbage
  n=$(latest_count)
  utick $((T0 + 86400 - 1))
  assert_eq "damaged next-check: no check before 24 hours" "$n" "$(latest_count)"
  utick $((T0 + 86400))
  assert_eq "damaged next-check: checks at 24 hours" $((n + 1)) "$(latest_count)"

  OUT=$(run "$PINGER" uninstall --yes 2>&1)
  check "uninstall removes the state file with the update keys" test ! -e "$STATE"
}

t_update_ignored() {
  begin "update check: older/equal versions and failures are ignored silently"
  local body pings
  new_home Darwin
  install_id "$ID1"
  for body in '{"version":"0.2.2"}' '{"version":"0.1.9"}' '{"version":"0.0.1"}'; do
    update_state_reset
    latest_set 200 "$body"
    pings=$(mock_count)
    utick $T0
    assert_eq "$body: daemon exits 0" 0 "$RC"
    assert_eq "$body: ping sent" $((pings + 1)) "$(mock_count)"
    assert_eq "$body: no notification" 0 "$(update_notify_count)"
    assert_eq "$body: no notified version" "" "$(state_of update_notified_version)"
    assert_eq "$body: check time saved" $T0 "$(state_of update_last_check_epoch)"
  done
  assert_contains "up to date is logged" "$(pinger_log)" "latest version is 0.2.2; pinger 0.2.2 is up to date"

  local spec code
  for spec in "200|not json at all" "200|{\"install\":\"x\"}" "200|{\"version\":\"v0.3.0\"}" \
    "200|{\"version\":\"0.3\"}" "200|{\"version\":\"0.3.0-beta\"}" "200|{\"version\":\"\"}" "200|" \
    "200|{\"version\":0.3}" "404|{\"version\":\"0.3.0\"}" "500|{\"version\":\"0.3.0\"}" \
    "301|{\"version\":\"0.3.0\"}" "missing|"; do
    code="${spec%%|*}"
    body="${spec#*|}"
    update_state_reset
    if [ "$code" = missing ]; then rm -f "$MOCK_DIR/latest"; else latest_set "$code" "$body"; fi
    pings=$(mock_count)
    utick $T0
    assert_eq "$spec: daemon exits 0" 0 "$RC"
    assert_eq "$spec: ping sent" $((pings + 1)) "$(mock_count)"
    assert_eq "$spec: still pinging" active "$(state_of state)"
    assert_eq "$spec: no notification" 0 "$(update_notify_count)"
    assert_eq "$spec: no notified version" "" "$(state_of update_notified_version)"
    assert_eq "$spec: check time saved even though it failed" $T0 "$(state_of update_last_check_epoch)"
  done
  assert_contains "failure logged quietly" "$(pinger_log)" "update check: could not get the latest version"
  assert_contains "404 logged" "$(pinger_log)" "(HTTP 404)"

  # A failed check is not retried before the next day.
  latest_set 500 x
  update_state_reset
  utick $T0
  local n
  n=$(latest_count)
  latest_set 200 '{"version":"0.3.0"}'
  utick $((T0 + 3600))
  utick $((T0 + 7200))
  assert_eq "failed check: not retried within hours" "$n" "$(latest_count)"
  utick $((T0 + 100800))
  assert_eq "failed check: retried the next day" $((n + 1)) "$(latest_count)"
  assert_eq "next day's newer version notifies" 1 "$(update_notify_count)"

  # Network failure (nothing listening) and a missing curl are silent too.
  update_state_reset
  pings=$(mock_count)
  utick $T0 PINGER_LATEST_URL=http://127.0.0.1:1/cli/latest.json
  assert_eq "network failure: daemon exits 0" 0 "$RC"
  assert_eq "network failure: ping sent" $((pings + 1)) "$(mock_count)"
  assert_eq "network failure: no notification" 0 "$(update_notify_count)"
  assert_eq "network failure: check time saved" $T0 "$(state_of update_last_check_epoch)"
  assert_contains "network failure logged" "$(pinger_log)" "could not connect to server"

  # Failing notifier: the version is recorded, so it is never retried.
  update_state_reset
  latest_set 200 '{"version":"0.4.0"}'
  : >"$H/.stub/notify-fail"
  utick $T0
  assert_eq "failing notifier: daemon exits 0" 0 "$RC"
  assert_eq "failing notifier: attempted once" 1 "$(update_notify_count)"
  assert_eq "failing notifier: version recorded" 0.4.0 "$(state_of update_notified_version)"
  assert_contains "failing notifier: logged" "$(pinger_log)" "version 0.4.0 is available (running 0.2.2); desktop notification not shown"
  utick $((T0 + 100800))
  assert_eq "failing notifier: not attempted again" 1 "$(update_notify_count)"
  rm -f "$H/.stub/notify-fail"
}

t_update_skipped() {
  begin "update check: skipped while halted, stopped or without a Device ID"
  new_home Darwin
  install_id "$ID1"
  latest_set 200 '{"version":"0.3.0"}'
  mock_set 401
  state_put last_ping_epoch 0
  tick $T0
  assert_eq "401: halted" halted "$(state_of state)"
  assert_eq "401: removed-device notification shown" 1 "$(notify_count)"
  tick $((T0 + 3600))
  tick $((T0 + 3600 + 86400))
  tick $((T0 + 3600 + 5 * 86400))
  assert_eq "halted: never fetches latest.json" 0 "$(latest_count)"
  assert_eq "halted: no update notification" 0 "$(update_notify_count)"
  assert_eq "halted: no update check time" "" "$(state_of update_last_check_epoch)"
  assert_eq "halted: removed-device schedule unaffected" 4 "$(state_of orphan_notify_count)"

  # Recovery: once pinging again, the update check runs.
  mock_set 200 300
  OUT=$(run PINGER_NOW_EPOCH=$((T0 + 6 * 86400)) "$PINGER" set-id "$ID1" 2>&1)
  utick $((T0 + 6 * 86400 + 600))
  assert_eq "after set-id: update check runs" 1 "$(latest_count)"
  assert_eq "after set-id: update notification shown" 1 "$(update_notify_count)"

  new_home Darwin
  install_id "$ID1"
  latest_set 200 '{"version":"0.3.0"}'
  OUT=$(run "$PINGER" stop 2>&1)
  utick $T0
  assert_eq "stopped: daemon exits 0" 0 "$RC"
  assert_eq "stopped: never fetches latest.json" 0 "$(latest_count)"
  assert_eq "stopped: no notification" 0 "$(notify_count)"

  new_home Darwin
  latest_set 200 '{"version":"0.3.0"}'
  mkdir -p "$(dirname "$CONFIG")"
  echo "device_id=bad" >"$CONFIG"
  utick $T0
  assert_eq "no valid Device ID: never fetches latest.json" 0 "$(latest_count)"
}

t_update_linux() {
  begin "update check: Linux notify-send"
  new_home Linux
  install_id "$ID1"
  latest_set 200 '{"version":"0.3.0"}'
  utick $T0 DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent
  assert_contains "Linux uses notify-send" "$(notify_log)" \
    "notify-send [--app-name=Pinger] [Pinger] [A new version of the Pinger client (0.3.0) is available."
  new_home Linux
  install_id "$ID1"
  latest_set 200 '{"version":"0.3.0"}'
  utick $T0
  assert_eq "no desktop session: daemon exits 0" 0 "$RC"
  assert_eq "no desktop session: nothing shown" 0 "$(notify_count)"
  assert_eq "no desktop session: version recorded" 0.3.0 "$(state_of update_notified_version)"
  assert_contains "no desktop session: logged" "$(pinger_log)" "desktop notification not shown (no desktop session"
}

t_update_source() {
  begin "update check: version source"
  assert_eq "default latest.json URL" 'DEFAULT_LATEST_URL="https://usepinger.com/cli/latest.json"' \
    "$(grep '^DEFAULT_LATEST_URL=' "$REPO/bin/pinger")"
  local curl_line
  curl_line=$(grep -n -- '--connect-timeout 5 --max-time 10' "$REPO/bin/pinger")
  check "update check uses a short curl timeout" test -n "$curl_line"
  assert_contains "update check follows at most 3 redirects" "$curl_line" "--max-redirs 3"
}

t_real_env_untouched() {
  begin "real environment untouched"
  assert_eq "real LaunchAgent plist state unchanged" "$REAL_PLIST_BEFORE" "$(ls -l "$REAL_HOME/Library/LaunchAgents/com.usepinger.pinger.plist" 2>&1)"
  # A real Pinger client may be running and rewrite its own state/log every minute, so
  # compare the file names, the config contents and look for test Device IDs instead of mtimes.
  assert_eq "real ~/.config/pinger files and config unchanged" "$REAL_CONFIG_BEFORE" "$(real_config_snapshot)"
  assert_eq "no test Device IDs or test notifications in the real state/log" "" \
    "$(grep -l -e "$ID1" -e "$ID2" -e "$ID3" "$REAL_HOME/.config/pinger/state" "$REAL_HOME/.config/pinger/pinger.log" 2>/dev/null)"
  assert_eq "real ~/.local/bin/pinger state unchanged" "$REAL_BIN_BEFORE" "$(ls -l "$REAL_HOME/.local/bin/pinger" 2>&1)"
  assert_eq "real shell startup files unchanged" "$REAL_RC_BEFORE" "$(rc_snapshot)"
}

real_config_snapshot() {
  ls -a "$REAL_HOME/.config/pinger" 2>&1 | grep -v '\.tmp\.'
  cksum "$REAL_HOME/.config/pinger/config" 2>&1
}

rc_snapshot() {
  local f
  for f in .zshrc .zprofile .bash_profile .bash_login .bashrc .profile; do
    cksum "$REAL_HOME/$f" 2>&1
  done
}

# ---------------------------------------------------------------------------

command -v python3 >/dev/null 2>&1 || {
  echo "python3 is required for the mock API server" >&2
  exit 1
}
command -v curl >/dev/null 2>&1 || {
  echo "curl is required" >&2
  exit 1
}

REAL_HOME="$HOME"
REAL_PLIST_BEFORE=$(ls -l "$REAL_HOME/Library/LaunchAgents/com.usepinger.pinger.plist" 2>&1)
REAL_CONFIG_BEFORE=$(real_config_snapshot)
REAL_BIN_BEFORE=$(ls -l "$REAL_HOME/.local/bin/pinger" 2>&1)
REAL_RC_BEFORE=$(rc_snapshot)

write_stubs
start_mock
echo "Pinger tests (mock API at $MOCK_URL, temp root $TMP_ROOT)"

t_safety
t_syntax
t_cli_basics
t_install_macos
t_install_linux
t_install_id_sources
t_install_download
t_reinstall
t_versioning
t_sha256
t_permissions
t_install_identity
t_interval
t_halt_401_ping
t_halt_403_daemon
t_halt_linux
t_set_id
t_status
t_ping_url
t_transient
t_stop_start
t_uninstall
t_path_setup
t_install_uninstall
t_background_fallback
t_skip_service_and_xdg
t_orphan_schedule
t_orphan_manual
t_orphan_classification
t_orphan_linux
t_update_semver
t_update_notify
t_update_ignored
t_update_skipped
t_update_linux
t_update_source
t_real_env_untouched

echo
echo "========================================"
if [ "$FAIL" -eq 0 ]; then
  echo "PASS: $PASS checks passed, 0 failed"
  exit 0
fi
echo "FAIL: $FAIL of $((PASS + FAIL)) checks failed:$FAILED"
exit 1
