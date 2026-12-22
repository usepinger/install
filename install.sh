#!/bin/bash
#
# Pinger installer for macOS and Linux (https://usepinger.com).
#
# Last updated: 2026-12-22 14:13 CST
#
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/HEAD/install.sh)"
#
# Non-interactive:
#   PINGER_DEVICE_ID=<Device ID> /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/HEAD/install.sh)"
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/HEAD/install.sh)" -- --device-id <Device ID>
#
# Installs ~/.local/bin/pinger, saves the Device ID in ~/.config/pinger/, registers
# a launchd agent (macOS) or systemd user service (Linux) and sends a test ping.
# Re-running it upgrades the CLI and updates the Device ID.

set -u

CLI_URL_DEFAULT="https://raw.githubusercontent.com/usepinger/install/HEAD/bin/pinger"
DASHBOARD_URL="https://usepinger.com/dashboard"

if [ -t 1 ]; then
  BOLD=$(printf '\033[1m') BLUE=$(printf '\033[34m') RED=$(printf '\033[31m')
  YELLOW=$(printf '\033[33m') GREEN=$(printf '\033[32m') RESET=$(printf '\033[0m')
else
  BOLD="" BLUE="" RED="" YELLOW="" GREEN="" RESET=""
fi

ohai() { printf '%s==>%s %s%s%s\n' "$BLUE" "$RESET" "$BOLD" "$*" "$RESET"; }
warn() { printf '%sWarning%s: %s\n' "$YELLOW" "$RESET" "$*" >&2; }
abort() {
  printf '%sError%s: %s\n' "$RED" "$RESET" "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
Pinger installer for macOS and Linux

Usage: install.sh [--device-id <Device ID>] [--no-service]

Options:
  --device-id <id>   Device ID from $DASHBOARD_URL (or set PINGER_DEVICE_ID).
                     Without it, the installer asks for one.
  --no-service       Install the CLI and config but no background service
                     (same as PINGER_SKIP_SERVICE=1).
  -h, --help         Show this help.
EOF
}

normalize_device_id() {
  printf '%s' "$1" | tr -d '[:space:]' | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

valid_device_id() {
  case "$1" in '' | *[!23456789abcdefghjkmnpqrstuvwxyz]*) return 1 ;; esac
  [ "${#1}" -eq 12 ]
}

DEVICE_ID_HINT="A Device ID is 12 characters: digits 2-9 and lowercase letters except i, l and o."

tty_available() {
  [ -r "$1" ] && (exec <"$1") 2>/dev/null
}

prompt_device_id() {
  local tty="$1" existing="$2" line id tries=0
  exec 3<"$tty" || abort "Cannot read from $tty."
  ohai "Enter your Device ID"
  echo "Find it on $DASHBOARD_URL (12 characters, for example ab23cd45ef67)."
  while :; do
    if [ -n "$existing" ]; then
      printf 'Device ID [%s]: ' "$existing"
    else
      printf 'Device ID: '
    fi
    if ! IFS= read -r line <&3; then
      echo
      exec 3<&-
      abort "No Device ID entered."
    fi
    id=$(normalize_device_id "$line")
    [ -z "$id" ] && id="$existing"
    if valid_device_id "$id"; then
      break
    fi
    tries=$((tries + 1))
    [ "$tries" -ge 5 ] && abort "Too many invalid Device IDs. $DEVICE_ID_HINT"
    warn "'$line' is not a valid Device ID. $DEVICE_ID_HINT"
  done
  exec 3<&-
  DEVICE_ID="$id"
}

fetch_cli() {
  local url="$1" dest="$2"
  curl -fsSL --retry 2 --connect-timeout 15 -o "$dest" "$url" ||
    abort "Failed to download the pinger CLI from $url"
  head -n 1 "$dest" | grep -q '^#!.*bash' || abort "The file downloaded from $url is not the pinger CLI."
  bash -n "$dest" 2>/dev/null || abort "The pinger CLI downloaded from $url failed a syntax check."
}

path_hint() {
  local bin_dir="$1" rc
  case ":${PATH:-}:" in *":$bin_dir:"*) return 0 ;; esac
  case "$(basename "${SHELL:-sh}")" in
    zsh) rc="~/.zshrc" ;;
    bash) if [ "$OS" = Darwin ]; then rc="~/.bash_profile"; else rc="~/.bashrc"; fi ;;
    fish)
      ohai "$bin_dir is not on your PATH. Add it with:"
      echo "    fish_add_path $bin_dir"
      return 0
      ;;
    *) rc="~/.profile" ;;
  esac
  ohai "$bin_dir is not on your PATH. Add it with:"
  # shellcheck disable=SC2016
  echo "    echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> $rc"
  echo "    export PATH=\"\$HOME/.local/bin:\$PATH\""
}

linger_hint() {
  local user
  [ "$OS" = Linux ] || return 0
  [ "${PINGER_SKIP_SERVICE:-}" = 1 ] && return 0
  command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1 || return 0
  user=$(id -un 2>/dev/null)
  if command -v loginctl >/dev/null 2>&1 &&
    loginctl show-user "$user" --property=Linger 2>/dev/null | grep -q '^Linger=yes'; then
    return 0
  fi
  ohai "To keep pinging while you are logged out (for example on a server), run:"
  echo "    sudo loginctl enable-linger $user"
}

main() {
  local device_id_arg="" os_name xdg config_dir bin_dir bin_path existing="" tty
  local script_src script_dir cli_src="" cli_url tmp_cli="" old_version="" new_version rc

  while [ $# -gt 0 ]; do
    case "$1" in
      --device-id)
        [ $# -ge 2 ] || abort "--device-id requires a value."
        device_id_arg="$2"
        shift 2
        ;;
      --device-id=*)
        device_id_arg="${1#--device-id=}"
        shift
        ;;
      --no-service)
        export PINGER_SKIP_SERVICE=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      --) shift ;;
      *) abort "Unknown option: $1 (see --help)" ;;
    esac
  done

  OS="${PINGER_OS:-$(uname -s 2>/dev/null)}"
  case "$OS" in
    Darwin) os_name=macOS ;;
    Linux) os_name=Linux ;;
    *) abort "Pinger's installer supports macOS and Linux only (detected: ${OS:-unknown}). See https://usepinger.com for other platforms." ;;
  esac
  [ -n "${HOME:-}" ] || abort "\$HOME is not set."
  command -v curl >/dev/null 2>&1 || abort "curl is required. Install curl and re-run the installer."
  [ "$(id -u)" = 0 ] && warn "Running as root: Pinger will be installed for the root user only."

  xdg="${XDG_CONFIG_HOME:-}"
  case "$xdg" in /*) ;; *) xdg="$HOME/.config" ;; esac
  config_dir="${PINGER_CONFIG_DIR:-$xdg/pinger}"
  bin_dir="$HOME/.local/bin"
  bin_path="$bin_dir/pinger"

  ohai "Installing Pinger for $os_name"

  if [ -f "$config_dir/config" ]; then
    existing=$(normalize_device_id "$(sed -n 's/^device_id=//p' "$config_dir/config" | tail -n 1)")
    valid_device_id "$existing" || existing=""
  fi

  tty="${PINGER_TTY:-/dev/tty}"
  if [ -n "$device_id_arg" ]; then
    DEVICE_ID=$(normalize_device_id "$device_id_arg")
    valid_device_id "$DEVICE_ID" || abort "Invalid Device ID '$device_id_arg'. $DEVICE_ID_HINT Copy it from $DASHBOARD_URL."
  elif [ -n "${PINGER_DEVICE_ID:-}" ]; then
    DEVICE_ID=$(normalize_device_id "$PINGER_DEVICE_ID")
    valid_device_id "$DEVICE_ID" || abort "Invalid PINGER_DEVICE_ID '$PINGER_DEVICE_ID'. $DEVICE_ID_HINT Copy it from $DASHBOARD_URL."
  elif tty_available "$tty"; then
    prompt_device_id "$tty" "$existing"
  elif [ -n "$existing" ]; then
    DEVICE_ID="$existing"
    ohai "Keeping the existing Device ID $DEVICE_ID"
  else
    abort "No Device ID given and no terminal to ask for one. Re-run with PINGER_DEVICE_ID=<Device ID> or --device-id <Device ID>."
  fi

  script_src="${BASH_SOURCE[0]:-}"
  if [ -z "${PINGER_CLI_URL:-}" ] && [ -n "$script_src" ] && [ -f "$script_src" ]; then
    script_dir=$(cd "$(dirname "$script_src")" && pwd)
    [ -f "$script_dir/bin/pinger" ] && cli_src="$script_dir/bin/pinger"
  fi
  if [ -n "$cli_src" ]; then
    ohai "Using the pinger CLI from $cli_src"
  else
    cli_url="${PINGER_CLI_URL:-$CLI_URL_DEFAULT}"
    ohai "Downloading the pinger CLI from $cli_url"
    tmp_cli=$(mktemp "${TMPDIR:-/tmp}/pinger-cli.XXXXXX") || abort "Could not create a temporary file."
    trap 'rm -f "$tmp_cli"' EXIT
    fetch_cli "$cli_url" "$tmp_cli"
    cli_src="$tmp_cli"
  fi

  [ -x "$bin_path" ] && old_version=$("$bin_path" version 2>/dev/null | sed -n 's/^pinger //p')
  mkdir -p "$bin_dir" || abort "Could not create $bin_dir."
  cp "$cli_src" "$bin_dir/.pinger.tmp.$$" &&
    chmod 755 "$bin_dir/.pinger.tmp.$$" &&
    mv -f "$bin_dir/.pinger.tmp.$$" "$bin_path" ||
    {
      rm -f "$bin_dir/.pinger.tmp.$$"
      abort "Could not install $bin_path."
    }
  new_version=$("$bin_path" version 2>/dev/null | sed -n 's/^pinger //p')
  if [ -n "$old_version" ]; then
    ohai "Upgraded $bin_path ($old_version -> ${new_version:-unknown})"
  else
    ohai "Installed $bin_path (${new_version:-unknown})"
  fi

  ohai "Setting Device ID $DEVICE_ID, starting the background service and sending a test ping"
  "$bin_path" set-id "$DEVICE_ID"
  rc=$?

  echo
  case "$rc" in
    0)
      ohai "${GREEN}Pinger is installed and running.${RESET}"
      echo "Your device should now show as UP on $DASHBOARD_URL"
      ;;
    2)
      printf '%sError%s: %s\n' "$RED" "$RESET" "The server rejected Device ID $DEVICE_ID, so pinging is halted." >&2
      echo "Pinger is installed. Copy the correct Device ID from $DASHBOARD_URL and run:"
      echo "    $bin_path set-id <Device ID>"
      ;;
    3)
      warn "The test ping failed (network or server error). The background service keeps retrying."
      ;;
    *)
      abort "Pinger was installed to $bin_path but could not be configured (exit code $rc)."
      ;;
  esac

  path_hint "$bin_dir"
  linger_hint
  ohai "Next steps"
  echo "    pinger status              Check the Device ID, state and last ping"
  echo "    pinger set-id <Device ID>  Change the Device ID or recover after a rejection"
  echo "    pinger help                All commands"

  [ "$rc" -eq 2 ] && exit 1
  exit 0
}

# With `bash -c "$(curl ...)" --device-id <id>`, bash puts the first argument in $0.
case "$0" in -*) set -- "$0" "$@" ;; esac

main "$@"
