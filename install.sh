#!/bin/bash
#
# Pinger installer for macOS and Linux (https://usepinger.com).
#
# Last updated: 2027-01-02 00:29 CST
#
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)"
#
# Non-interactive:
#   PINGER_DEVICE_ID=<Device ID> /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)"
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)" -- --device-id <Device ID>
#
# Uninstall (works even when pinger is not on your PATH; add --yes to skip the confirmation):
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/usepinger/install/v0.2.2/install.sh)" -- --uninstall
#
# Installs ~/.local/bin/pinger (a downloaded CLI must match the pinned SHA-256),
# adds ~/.local/bin to your PATH in your shell startup file if needed, saves the
# Device ID in ~/.config/pinger/ (directory 700, files 600), registers a launchd
# agent (macOS) or systemd user service (Linux) and sends a test ping.
# Re-running it upgrades the CLI and keeps the saved Device ID without asking; pass
# --device-id <Device ID> (or PINGER_DEVICE_ID) to replace it, or run
# `pinger set-id <Device ID>` later.

set -u

INSTALLER_VERSION="0.2.2"
# Pinned to the release tag matching INSTALLER_VERSION, so the CLI version matches the installer.
CLI_URL_DEFAULT="https://raw.githubusercontent.com/usepinger/install/v0.2.2/bin/pinger"
# SHA-256 of bin/pinger at that tag. A downloaded CLI must match it exactly.
CLI_SHA256_DEFAULT="326207667c12be397e845cb75d13ae9edcc8a3291a5e5faf05cf0034ba253b1a"
DASHBOARD_URL="https://usepinger.com/dashboard"
NL='
'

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
Pinger installer for macOS and Linux (version $INSTALLER_VERSION)

Usage: install.sh [--device-id <Device ID>] [--no-service] [--no-modify-path]
       install.sh --uninstall [--yes]

Options:
  --device-id <id>   Device ID from $DASHBOARD_URL (or set PINGER_DEVICE_ID).
                     Without it, the installer keeps the Device ID already saved
                     in ~/.config/pinger/config, or asks for one if none is saved.
                     To change a saved Device ID, pass --device-id or run
                     'pinger set-id <Device ID>'.
  --no-service       Install the CLI and config but no background service
                     (same as PINGER_SKIP_SERVICE=1).
  --no-modify-path   Do not add ~/.local/bin to your PATH in your shell startup
                     file; print how to do it instead (same as PINGER_NO_MODIFY_PATH=1).
  --uninstall        Remove the background service, the pinger CLI and its
                     configuration (runs 'pinger uninstall'). No Device ID needed.
  -y, --yes          With --uninstall: skip the confirmation.
  -h, --help         Show this help.
EOF
}

# Prints a path under $HOME as ~/... so messages match what the user would type.
tilde_path() {
  case "$1" in
    "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;;
    *) printf '%s' "$1" ;;
  esac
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
  local tty="$1" line id tries=0
  exec 3<"$tty" || abort "Cannot read from $tty."
  ohai "Enter your Device ID"
  echo "Find it on $DASHBOARD_URL (12 characters, for example ab23cd45ef67)."
  while :; do
    printf 'Device ID: '
    if ! IFS= read -r line <&3; then
      echo
      exec 3<&-
      abort "No Device ID entered."
    fi
    id=$(normalize_device_id "$line")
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

# Prints the SHA-256 of a file (lowercase hex), using shasum (macOS) or sha256sum (Linux).
sha256_of() {
  local out
  if command -v shasum >/dev/null 2>&1; then
    out=$(shasum -a 256 "$1" 2>/dev/null) || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum "$1" 2>/dev/null) || return 1
  else
    return 2
  fi
  printf '%s' "${out%% *}" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

# The SHA-256 the downloaded CLI must have. PINGER_CLI_SHA256 is only honored together
# with a custom PINGER_CLI_URL (tests); the default download always uses the pinned hash.
expected_cli_sha256() {
  if [ -n "${PINGER_CLI_URL:-}" ] && [ -n "${PINGER_CLI_SHA256:-}" ]; then
    printf '%s' "$PINGER_CLI_SHA256" | LC_ALL=C tr '[:upper:]' '[:lower:]'
  else
    printf '%s' "$CLI_SHA256_DEFAULT"
  fi
}

verify_cli_sha256() {
  local url="$1" file="$2" expected actual rc
  expected=$(expected_cli_sha256)
  actual=$(sha256_of "$file")
  rc=$?
  [ "$rc" -eq 2 ] && abort "Cannot verify the pinger CLI downloaded from $url: neither 'shasum' nor 'sha256sum' is installed. Install one of them and re-run the installer."
  [ "$rc" -eq 0 ] && [ -n "$actual" ] || abort "Could not compute the SHA-256 of the pinger CLI downloaded from $url."
  [ "$actual" = "$expected" ] ||
    abort "The pinger CLI downloaded from $url failed SHA-256 verification (expected $expected, got $actual). Nothing was installed."
}

fetch_cli() {
  local url="$1" dest="$2"
  curl -fsSL --retry 2 --connect-timeout 15 -o "$dest" "$url" ||
    abort "Failed to download the pinger CLI from $url"
  verify_cli_sha256 "$url" "$dest"
  head -n 1 "$dest" | grep -q '^#!.*bash' || abort "The file downloaded from $url is not the pinger CLI."
  bash -n "$dest" 2>/dev/null || abort "The pinger CLI downloaded from $url failed a syntax check."
}

PATH_MARKER="# Added by the Pinger installer (https://usepinger.com)"

# The PATH value to write: $HOME/.local/bin stays relative to $HOME.
path_expr() {
  case "$1" in
    "$HOME"/*) printf '$HOME/%s' "${1#"$HOME"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# Prints the startup file a new terminal of the user's shell reads, or "fish".
shell_rc_file() {
  local home="$HOME"
  case "$(basename "${SHELL:-sh}")" in
    zsh)
      # Interactive zsh (every new Terminal window, login or not) reads .zshrc.
      printf '%s/.zshrc' "${ZDOTDIR:-$home}"
      ;;
    bash)
      if [ "$OS" = Darwin ]; then
        # Terminal.app starts bash as a login shell, which reads only the first of
        # these that exists. Creating ~/.bash_profile would hide an existing ~/.profile.
        if [ -f "$home/.bash_profile" ]; then
          printf '%s/.bash_profile' "$home"
        elif [ -f "$home/.bash_login" ]; then
          printf '%s/.bash_login' "$home"
        elif [ -f "$home/.profile" ]; then
          printf '%s/.profile' "$home"
        else
          printf '%s/.bash_profile' "$home"
        fi
      else
        printf '%s/.bashrc' "$home"
      fi
      ;;
    fish) printf 'fish' ;;
    *) printf '%s/.profile' "$home" ;;
  esac
}

# True if the file already sets up PATH for the directory (our block or the user's own line).
rc_has_path() {
  local rc="$1" dir="$2" rel
  [ -f "$rc" ] || return 1
  grep -qF "$PATH_MARKER" "$rc" 2>/dev/null && return 0
  rel="${dir#"$HOME"/}"
  grep 'PATH' "$rc" 2>/dev/null | grep -v '^[[:space:]]*#' |
    grep -qF -e "$dir" -e "\$HOME/$rel" -e "\${HOME}/$rel" -e "~/$rel"
}

path_hint() {
  local bin_dir="$1" rc="$2" expr
  expr=$(path_expr "$bin_dir")
  if [ "$rc" = fish ]; then
    ohai "$bin_dir is not on your PATH. Add it with:"
    echo "    fish_add_path $bin_dir"
    return 0
  fi
  ohai "$bin_dir is not on your PATH. Add it with:"
  echo "    echo 'export PATH=\"$expr:\$PATH\"' >> $(tilde_path "$rc")"
  echo "    export PATH=\"$expr:\$PATH\""
}

# Adds bin_dir to PATH in the user's shell startup file, once. Never fails the
# install: if the file cannot be written, it prints the manual steps instead.
setup_path() {
  local bin_dir="$1" rc rc_show expr
  case ":${PATH:-}:" in *":$bin_dir:"*) return 0 ;; esac
  rc=$(shell_rc_file)
  if [ "$rc" = fish ] || [ "${PINGER_NO_MODIFY_PATH:-}" = 1 ]; then
    path_hint "$bin_dir" "$rc"
    return 0
  fi
  rc_show=$(tilde_path "$rc")
  expr=$(path_expr "$bin_dir")

  if rc_has_path "$rc" "$bin_dir"; then
    ohai "$rc_show already adds $bin_dir to your PATH"
  else
    # (No `! { ...; } >>file` here: bash ignores the `!` when the redirection fails.)
    if { [ ! -e "$rc" ] || [ -w "$rc" ]; } && {
      # Start on a new line if the file does not end with one.
      [ -s "$rc" ] && [ -n "$(tail -c 1 "$rc" 2>/dev/null)" ] && echo
      echo
      echo "$PATH_MARKER"
      echo "export PATH=\"$expr:\$PATH\""
    } 2>/dev/null >>"$rc"; then
      ohai "Added $bin_dir to your PATH in $rc_show"
    else
      warn "Could not update $rc_show to add $bin_dir to your PATH."
      path_hint "$bin_dir" "$rc"
      return 0
    fi
  fi
  echo "Open a new terminal window to use the pinger command, or run this in the current one:"
  echo "    source $rc_show"
  echo "Until then, run it as $(tilde_path "$bin_dir")/pinger."
}

# Sets CLI_SRC to a copy of the pinger CLI: bin/pinger next to this script when run
# from a checkout, otherwise a temporary download.
obtain_cli() {
  local script_src script_dir cli_url
  CLI_SRC=""
  script_src="${BASH_SOURCE[0]:-}"
  if [ -z "${PINGER_CLI_URL:-}" ] && [ -n "$script_src" ] && [ -f "$script_src" ]; then
    script_dir=$(cd "$(dirname "$script_src")" && pwd)
    [ -f "$script_dir/bin/pinger" ] && CLI_SRC="$script_dir/bin/pinger"
  fi
  if [ -n "$CLI_SRC" ]; then
    ohai "Using the pinger CLI from $CLI_SRC"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || abort "curl is required. Install curl and re-run the installer."
  cli_url="${PINGER_CLI_URL:-$CLI_URL_DEFAULT}"
  ohai "Downloading the pinger CLI from $cli_url"
  TMP_CLI=$(mktemp "${TMPDIR:-/tmp}/pinger-cli.XXXXXX") || abort "Could not create a temporary file."
  trap 'rm -f "$TMP_CLI"' EXIT
  fetch_cli "$cli_url" "$TMP_CLI"
  CLI_SRC="$TMP_CLI"
}

# install.sh --uninstall: runs the installed CLI's uninstall. If the CLI is gone but
# its service or config is left over, runs the same uninstall from a fresh copy.
run_uninstall() {
  local yes="$1" bin_path="$2" config_dir="$3" xdg="$4" rc f leftovers=""
  set --
  [ -n "$yes" ] && set -- --yes

  if [ -x "$bin_path" ]; then
    ohai "Running $bin_path uninstall"
    "$bin_path" uninstall "$@"
    rc=$?
  else
    for f in "$config_dir" "$HOME/Library/LaunchAgents/com.usepinger.pinger.plist" \
      "$xdg/systemd/user/pinger.service"; do
      [ -e "$f" ] && leftovers="$leftovers    $f$NL"
    done
    if [ -z "$leftovers" ]; then
      ohai "Pinger is not installed (no $bin_path, configuration or background service found). Nothing to remove."
      return 0
    fi
    ohai "$bin_path is missing, but these Pinger files are still here:"
    printf '%s' "$leftovers"
    obtain_cli
    /bin/bash "$CLI_SRC" uninstall "$@"
    rc=$?
  fi

  if [ "$rc" -eq 0 ]; then
    rc=$(shell_rc_file)
    if [ "$rc" != fish ] && [ -f "$rc" ] && grep -qF "$PATH_MARKER" "$rc" 2>/dev/null; then
      echo "The PATH line the installer added to $(tilde_path "$rc") was left in place; remove it if you no longer need it."
    fi
    return 0
  fi
  return "$rc"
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
  local uninstall="" yes="" old_version="" new_version rc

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
      --no-modify-path)
        export PINGER_NO_MODIFY_PATH=1
        shift
        ;;
      --uninstall)
        uninstall=1
        shift
        ;;
      -y | --yes)
        yes=1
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
  [ -n "$yes" ] && [ -z "$uninstall" ] && abort "--yes is only used with --uninstall (see --help)."

  xdg="${XDG_CONFIG_HOME:-}"
  case "$xdg" in /*) ;; *) xdg="$HOME/.config" ;; esac
  config_dir="${PINGER_CONFIG_DIR:-$xdg/pinger}"
  bin_dir="$HOME/.local/bin"
  bin_path="$bin_dir/pinger"

  if [ -n "$uninstall" ]; then
    [ -z "$device_id_arg" ] || abort "--device-id cannot be combined with --uninstall."
    ohai "Uninstalling Pinger from $os_name"
    run_uninstall "$yes" "$bin_path" "$config_dir" "$xdg"
    exit $?
  fi

  command -v curl >/dev/null 2>&1 || abort "curl is required. Install curl and re-run the installer."
  [ "$(id -u)" = 0 ] && warn "Running as root: Pinger will be installed for the root user only."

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
  elif [ -n "$existing" ]; then
    # Reinstall/upgrade: keep the saved Device ID without prompting, even with a terminal.
    DEVICE_ID="$existing"
    ohai "Keeping existing Device ID $DEVICE_ID"
    echo "To change it, run 'pinger set-id <Device ID>' or re-run the installer with --device-id <Device ID>."
  elif tty_available "$tty"; then
    prompt_device_id "$tty"
  else
    abort "No Device ID given and no terminal to ask for one. Re-run with PINGER_DEVICE_ID=<Device ID> or --device-id <Device ID>."
  fi

  obtain_cli

  [ -x "$bin_path" ] && old_version=$("$bin_path" version 2>/dev/null | sed -n 's/^pinger //p')
  mkdir -p "$bin_dir" || abort "Could not create $bin_dir."
  cp "$CLI_SRC" "$bin_dir/.pinger.tmp.$$" &&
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

  setup_path "$bin_dir"
  linger_hint
  ohai "Next steps"
  echo "    pinger status              Check the Device ID, state and last ping"
  echo "    pinger set-id <Device ID>  Change the Device ID or recover after a rejection"
  echo "    pinger help                All commands"

  [ "$rc" -eq 2 ] && exit 1
  exit 0
}

# With `bash -c "$(curl ...)" --device-id <id>` (or --uninstall), bash puts the first argument in $0.
case "$0" in -*) set -- "$0" "$@" ;; esac

main "$@"
