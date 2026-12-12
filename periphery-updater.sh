#!/bin/bash
set -euo pipefail

##############################################################################
# Periphery Auto-Update Script (runs on Core host OS)
# Monitors moghtech/komodo releases, downloads periphery binaries to remote
# Linux hosts (amd64/arm64), restarts periphery systemd service.
#
# A local service restart can kill the Komodo stage before its result is
# reported. Local changes are therefore left pending for a separate restart.
##############################################################################

GITHUB_OWNER="${GITHUB_OWNER:-moghtech}"
GITHUB_REPO="${GITHUB_REPO:-komodo}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"

PERIPHERY_HOSTS="${PERIPHERY_HOSTS:-}"
STATE_FILE="${STATE_FILE:-${HOME}/.local/komodo/periphery-updater.last_tag}"
PERIPHERY_BIN_PATH="${PERIPHERY_BIN_PATH:-/usr/local/bin/periphery}"
PERIPHERY_SERVICE="${PERIPHERY_SERVICE:-periphery}"
REMOTE_SUDO="${REMOTE_SUDO:-sudo}"
##############################################################################
# Check for required commands and auto-install if missing
##############################################################################
check_requirements() {
  local missing=()
  local required=("bash" "curl" "jq" "ssh")

  for cmd in "${required[@]}"; do
    if ! command -v "$cmd" &>/dev/null; then
      missing+=("$cmd")
    fi
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    return 0
  fi

  echo "WARNING: Missing commands: ${missing[*]}"
  echo "Attempting auto-install..."

  # Detect package manager
  local pm_cmd=""
  local install_cmd=""
  local pkg_names=()

  if command -v apt-get &>/dev/null; then
    pm_cmd="apt-get"
    install_cmd="sudo apt-get update && sudo apt-get install -y"
    for cmd in "${missing[@]}"; do
      case "$cmd" in
        bash) pkg_names+=("bash") ;;
        curl) pkg_names+=("curl") ;;
        jq) pkg_names+=("jq") ;;
        ssh) pkg_names+=("openssh-client") ;;
      esac
    done
  elif command -v yum &>/dev/null; then
    pm_cmd="yum"
    install_cmd="sudo yum install -y"
    for cmd in "${missing[@]}"; do
      case "$cmd" in
        bash) pkg_names+=("bash") ;;
        curl) pkg_names+=("curl") ;;
        jq) pkg_names+=("jq") ;;
        ssh) pkg_names+=("openssh-clients") ;;
      esac
    done
  elif command -v brew &>/dev/null; then
    pm_cmd="brew"
    install_cmd="brew install"
    for cmd in "${missing[@]}"; do
      case "$cmd" in
        bash) pkg_names+=("bash") ;;
        curl) pkg_names+=("curl") ;;
        jq) pkg_names+=("jq") ;;
        ssh) pkg_names+=("openssh") ;;
      esac
    done
  else
    echo "ERROR: Unable to detect package manager (apt-get, yum, brew not found)."
    echo "Please manually install: ${missing[*]}"
    exit 1
  fi

  echo "Using $pm_cmd to install: ${pkg_names[*]}"
  if eval "$install_cmd ${pkg_names[*]}"; then
    echo "✓ Installation successful"
    # Verify again
    local still_missing=()
    for cmd in "${required[@]}"; do
      if ! command -v "$cmd" &>/dev/null; then
        still_missing+=("$cmd")
      fi
    done
    if [[ ${#still_missing[@]} -gt 0 ]]; then
      echo "ERROR: Still missing: ${still_missing[*]}"
      exit 1
    fi
  else
    echo "ERROR: Installation failed. Please manually install: ${missing[*]}"
    exit 1
  fi
}

check_requirements

if [[ -z "$PERIPHERY_HOSTS" ]]; then
  echo "PERIPHERY_HOSTS is empty; nothing to do."
  exit 0
fi

mkdir -p "$(dirname "$STATE_FILE")"

api_get() (
  local url="$1" tmp
  if ! tmp="$(mktemp)"; then
    echo "Failed to create a temporary file for release metadata." >&2
    return 1
  fi
  trap 'rm -f "$tmp"' EXIT
  if [[ -n "$GITHUB_TOKEN" ]]; then
    curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-max-time 300 \
      -H "Accept: application/vnd.github+json" \
      -H "Authorization: Bearer ${GITHUB_TOKEN}" \
      -o "$tmp" "$url" || return 1
  else
    curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-max-time 300 \
      -H "Accept: application/vnd.github+json" \
      -o "$tmp" "$url" || return 1
  fi
  cat "$tmp"
)

echo "Checking latest Komodo release..."
release_json="$(api_get "https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/releases/latest")"
latest_tag="$(echo "$release_json" | jq -r '.tag_name')"
if [[ -z "$latest_tag" || "$latest_tag" == "null" ]]; then
  echo "Failed to resolve latest tag."
  exit 1
fi

last_tag=""
if [[ -f "$STATE_FILE" ]]; then
  last_tag="$(cat "$STATE_FILE" || true)"
fi

echo "Latest tag: $latest_tag (previously: ${last_tag:-none})"

amd64_url="$(echo "$release_json" | jq -r '.assets[] | select(.name=="periphery-x86_64") | .browser_download_url')"
arm64_url="$(echo "$release_json" | jq -r '.assets[] | select(.name=="periphery-aarch64") | .browser_download_url')"

if [[ -z "$amd64_url" || "$amd64_url" == "null" || -z "$arm64_url" || "$arm64_url" == "null" ]]; then
  echo "Release $latest_tag missing expected assets."
  exit 1
fi

echo "Assets found:"
echo "  x86_64: $amd64_url"
echo "  aarch64: $arm64_url"

# Expected sha256 of each asset. The binary's own --version output is not
# reliable (v2.3.4 still reports 2.3.3), so compare file hashes instead.
# GitHub exposes the hash as .digest; fall back to hashing a download.
sha256_stdin() {
  if command -v sha256sum &>/dev/null; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

asset_sha() (
  local name="$1" url="$2" sha tmp
  sha="$(echo "$release_json" | jq -r --arg n "$name" '.assets[] | select(.name==$n) | .digest // empty')"
  if [[ -z "$sha" ]]; then
    if ! tmp="$(mktemp)"; then
      echo "Failed to create a temporary file for $name." >&2
      return 1
    fi
    trap 'rm -f "$tmp"' EXIT
    if ! curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-max-time 300 -o "$tmp" "$url" ||
        ! sha="$(sha256_stdin < "$tmp")"; then
      echo "Failed to resolve digest for $name." >&2
      return 1
    fi
  elif [[ "$sha" == sha256:* ]]; then
    sha="${sha#sha256:}"
  else
    echo "Unsupported digest for $name." >&2
    return 1
  fi
  if [[ ! "$sha" =~ ^[[:xdigit:]]{64}$ ]]; then
    echo "Invalid SHA-256 digest for $name." >&2
    return 1
  fi
  sha="$(printf '%s' "$sha" | tr '[:upper:]' '[:lower:]')"
  echo "$sha"
)

amd64_sha=""
arm64_sha=""

all_ok=1
updated=0
pending=0
deferred_hosts=()
local_boot_id="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"

##############################################################################
# remote_priv <ssh_opts> <ssh_host> <is_root> <password> <command string>
# Runs a command on the remote host with privileges: directly if root,
# otherwise via sudo (password sent on stdin, never on the command line).
##############################################################################
remote_priv() {
  local opts="$1" target="$2" root="$3" pw="$4" cmd="$5"
  if [[ "$root" == "1" ]]; then
    ssh $opts "$target" "$cmd"
  elif [[ -n "$pw" ]]; then
    printf '%s\n' "$pw" | ssh $opts "$target" "$REMOTE_SUDO -S -p '' $cmd"
  else
    ssh $opts "$target" "$REMOTE_SUDO -n $cmd"
  fi
}

##############################################################################
# process_host <host-entry> <pass>
#   pass 1: normal hosts; the host we are running on is deferred
#   pass 2: deferred (local) host, restart left pending
# Never returns non-zero; failures set all_ok=0.
##############################################################################
process_host() {
  local host="$1"
  local pass="$2"

  # Parse host entry: user@host[:port[:password]]
  local ssh_host="$host"
  local ssh_port=""
  local ssh_password=""  # No default password
  local remainder first_part

  if [[ "$host" == *:* ]]; then
    ssh_host="${host%%:*}"
    remainder="${host#*:}"

    if [[ "$remainder" == *:* ]]; then
      # Format: user@host:port:password or user@host::password
      first_part="${remainder%%:*}"
      ssh_password="${remainder#*:}"
      if [[ "$first_part" =~ ^[0-9]+$ ]]; then
        ssh_port="$first_part"
      elif [[ -n "$first_part" ]]; then
        # first_part is actually a password (no port specified)
        ssh_password="$first_part"
      fi
    else
      # Format: user@host:port or user@host:password
      if [[ "$remainder" =~ ^[0-9]+$ ]]; then
        ssh_port="$remainder"
      else
        ssh_password="$remainder"
      fi
    fi
  fi

  local ssh_opts="-o BatchMode=yes -o ConnectTimeout=10"
  if [[ -n "$ssh_port" ]]; then
    ssh_opts="$ssh_opts -p $ssh_port"
  fi

  # A shared boot ID may also identify a separate container on this kernel.
  local is_self=0
  local remote_boot_id ssh_status
  if remote_boot_id="$(ssh $ssh_opts "$ssh_host" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"; then
    :
  else
    ssh_status=$?
    if [[ $ssh_status -eq 255 ]]; then
      echo "Could not connect to host $ssh_host; skipping."
      return 0
    fi
    remote_boot_id=""
  fi
  local boot_id_pattern='^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'
  if [[ ! "$local_boot_id" =~ $boot_id_pattern || ! "$remote_boot_id" =~ $boot_id_pattern ]]; then
    echo "Could not determine whether $ssh_host is local; refusing an unsafe update."
    all_ok=0
    return 0
  fi
  if [[ -n "$local_boot_id" && "$remote_boot_id" == "$local_boot_id" ]]; then
    is_self=1
  fi

  if [[ $is_self -eq 1 && "$pass" == "1" ]]; then
    echo "---- Host: $ssh_host shares the local boot ID; deferring to the end ----"
    deferred_hosts+=("$host")
    return 0
  fi

  local label="$ssh_host"
  [[ -n "$ssh_port" ]] && label="$label (port $ssh_port"
  if [[ -n "$ssh_password" ]]; then
    if [[ -n "$ssh_port" ]]; then label="$label, with password)"; else label="$label (with password)"; fi
  elif [[ -n "$ssh_port" ]]; then
    label="$label)"
  fi
  [[ $is_self -eq 1 ]] && label="$label [local]"
  echo "---- Host: $label ----"

  # Check if user is root or has passwordless sudo
  local remote_user_check
  if remote_user_check="$(ssh $ssh_opts "$ssh_host" 'id -u' 2>/dev/null)"; then
    :
  else
    ssh_status=$?
    if [[ $ssh_status -eq 255 ]]; then
      echo "Could not connect to host $ssh_host; skipping."
    else
      echo "Could not determine user on host $ssh_host."
      all_ok=0
    fi
    return 0
  fi
  if [[ ! "$remote_user_check" =~ ^[0-9]+$ ]]; then
    echo "Could not determine user on host $ssh_host."
    all_ok=0
    return 0
  fi
  local is_root=0
  if [[ "$remote_user_check" == "0" ]]; then
    is_root=1
  fi

  # If not root, check if sudo works without password or if password is provided
  if [[ $is_root -eq 0 && -z "$ssh_password" ]]; then
    if ssh $ssh_opts "$ssh_host" "$REMOTE_SUDO -n true" 2>/dev/null; then
      :
    else
      ssh_status=$?
      if [[ $ssh_status -eq 255 ]]; then
        echo "Could not connect to host $ssh_host; skipping."
      else
        echo "sudo requires password; provide it in PERIPHERY_HOSTS as user@host:password or user@host:port:password"
        all_ok=0
      fi
      return 0
    fi
  fi

  local remote_arch
  if remote_arch="$(ssh $ssh_opts "$ssh_host" 'uname -m' 2>/dev/null)"; then
    :
  else
    ssh_status=$?
    if [[ $ssh_status -eq 255 ]]; then
      echo "Could not connect to host $ssh_host; skipping."
    else
      echo "Could not probe host $ssh_host."
      all_ok=0
    fi
    return 0
  fi
  if [[ -z "$remote_arch" ]]; then
    echo "Could not probe host $ssh_host."
    all_ok=0
    return 0
  fi

  local asset_url expected_sha
  case "$remote_arch" in
    x86_64|amd64)
      asset_url="$amd64_url"
      if [[ -z "$amd64_sha" ]] && ! amd64_sha="$(asset_sha periphery-x86_64 "$amd64_url")"; then
        all_ok=0
        return 0
      fi
      expected_sha="$amd64_sha"
      ;;
    aarch64|arm64)
      asset_url="$arm64_url"
      if [[ -z "$arm64_sha" ]] && ! arm64_sha="$(asset_sha periphery-aarch64 "$arm64_url")"; then
        all_ok=0
        return 0
      fi
      expected_sha="$arm64_sha"
      ;;
    *)
      echo "Unsupported arch: $remote_arch"
      all_ok=0
      return 0
      ;;
  esac

  echo "Arch: $remote_arch; checking binary and service..."

  local binary_ok=0 remote_sha="" binary_arg service_arg
  binary_arg="$(printf '%q' "$PERIPHERY_BIN_PATH")"
  service_arg="$(printf '%q' "$PERIPHERY_SERVICE")"
  if remote_sha="$(ssh $ssh_opts "$ssh_host" "sha256sum $binary_arg 2>/dev/null || shasum -a 256 $binary_arg 2>/dev/null")"; then
    remote_sha="${remote_sha%% *}"
    [[ "$remote_sha" == "$expected_sha" ]] && binary_ok=1
  else
    ssh_status=$?
    if [[ $ssh_status -eq 255 ]]; then
      echo "Could not connect to host $ssh_host; skipping."
      return 0
    fi
  fi

  local active=0 live_sha="" main_pid=""
  if remote_priv "$ssh_opts" "$ssh_host" "$is_root" "$ssh_password" \
      "systemctl is-active --quiet $service_arg" 2>/dev/null; then
    active=1
  else
    ssh_status=$?
    if [[ $ssh_status -eq 255 ]]; then
      echo "Could not connect to host $ssh_host; skipping."
      return 0
    fi
  fi
  if [[ $active -eq 1 && $binary_ok -eq 1 ]]; then
    if main_pid="$(remote_priv "$ssh_opts" "$ssh_host" "$is_root" "$ssh_password" \
        "systemctl show $service_arg --property MainPID" 2>/dev/null)" &&
        [[ "$main_pid" == MainPID=* ]]; then
      main_pid="${main_pid#MainPID=}"
      if [[ "$main_pid" =~ ^[0-9]+$ && "$main_pid" != "0" ]]; then
        if live_sha="$(remote_priv "$ssh_opts" "$ssh_host" "$is_root" "$ssh_password" \
            "sha256sum /proc/$main_pid/exe 2>/dev/null")"; then
          live_sha="${live_sha%% *}"
        else
          ssh_status=$?
          if [[ $ssh_status -eq 255 ]]; then
            echo "Could not connect to host $ssh_host; skipping."
            return 0
          fi
          if live_sha="$(remote_priv "$ssh_opts" "$ssh_host" "$is_root" "$ssh_password" \
              "shasum -a 256 /proc/$main_pid/exe 2>/dev/null")"; then
            live_sha="${live_sha%% *}"
          else
            ssh_status=$?
            if [[ $ssh_status -eq 255 ]]; then
              echo "Could not connect to host $ssh_host; skipping."
              return 0
            fi
          fi
        fi
      fi
    else
      ssh_status=$?
      if [[ $ssh_status -eq 255 ]]; then
        echo "Could not connect to host $ssh_host; skipping."
        return 0
      fi
    fi
  fi

  local restart_only=0
  if [[ $binary_ok -eq 1 && $active -eq 1 && "$live_sha" == "$expected_sha" ]]; then
    echo "Already up-to-date (installed and running binary match $latest_tag), skipping."
    return 0
  elif [[ $binary_ok -eq 1 ]]; then
    echo "Binary is current but the running service is inactive or unverified; restarting only..."
    restart_only=1
  else
    echo "Binary differs from release $latest_tag; updating..."
  fi

  if { printf '%s\n' "$ssh_password"; cat <<'EOF'
set -euo pipefail
tmp=""
trap 'if [[ -n "$tmp" ]]; then rm -f "$tmp"; fi' EXIT
if [[ "$RESTART_ONLY" != "1" ]]; then
  tmp="$(mktemp)"
  curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 --retry-max-time 300 "$URL" -o "$tmp"
  if command -v sha256sum >/dev/null 2>&1; then
    actual_sha="$(sha256sum "$tmp")"
  else
    actual_sha="$(shasum -a 256 "$tmp")"
  fi
  if [[ "${actual_sha%% *}" != "$EXPECTED_SHA" ]]; then
    echo "Downloaded binary digest mismatch." >&2
    exit 1
  fi
fi

run() {
  if [[ "$IS_ROOT" == "1" ]]; then
    "$@"
  elif [[ -n "${SUDO_PASSWORD:-}" ]]; then
    printf '%s\n' "$SUDO_PASSWORD" | "$SUDO_CMD" -S -p '' "$@"
  else
    "$SUDO_CMD" -n "$@"
  fi
}

if [[ "$RESTART_ONLY" != "1" ]]; then
  run install -m 0755 "$tmp" "$BIN"
fi

if [[ "$IS_SELF" != "1" ]]; then
  run systemctl restart "$SERVICE"
  sleep 2
  systemctl is-active --quiet "$SERVICE"
  pid="$(systemctl show "$SERVICE" --property MainPID)"
  [[ "$pid" == MainPID=* ]]
  pid="${pid#MainPID=}"
  [[ "$pid" =~ ^[0-9]+$ && "$pid" != "0" ]]
  if command -v sha256sum >/dev/null 2>&1; then
    actual_sha="$(run sha256sum "/proc/$pid/exe")"
  else
    actual_sha="$(run shasum -a 256 "/proc/$pid/exe")"
  fi
  [[ "${actual_sha%% *}" == "$EXPECTED_SHA" ]]
fi
EOF
  } | ssh $ssh_opts "$ssh_host" \
      URL="$(printf '%q' "$asset_url")" \
      BIN="$(printf '%q' "$PERIPHERY_BIN_PATH")" \
      SERVICE="$(printf '%q' "$PERIPHERY_SERVICE")" \
      SUDO_CMD="$(printf '%q' "$REMOTE_SUDO")" \
      EXPECTED_SHA="$expected_sha" \
      IS_ROOT="$is_root" \
      IS_SELF="$is_self" \
      RESTART_ONLY="$restart_only" \
      "bash -c $(printf '%q' 'IFS= read -r SUDO_PASSWORD; export SUDO_PASSWORD; exec bash -s')"
  then
    if [[ $is_self -eq 1 ]]; then
      echo "Restart pending on $ssh_host; restart $PERIPHERY_SERVICE after this stage has completed."
      pending=$((pending + 1))
    else
      echo "✓ Updated on $ssh_host"
      updated=$((updated + 1))
    fi
  else
    echo "✗ Update failed on $ssh_host"
    all_ok=0
  fi
  return 0
}

IFS=$' \t\n' read -r -d '' -a hosts <<< "$PERIPHERY_HOSTS" || true
for host in "${hosts[@]+"${hosts[@]}"}"; do
  process_host "$host" 1
done

for host in "${deferred_hosts[@]+"${deferred_hosts[@]}"}"; do
  process_host "$host" 2
done

echo ""
echo "Summary: updated=$updated pending=$pending"

if [[ "$all_ok" -eq 1 ]]; then
  if [[ "$pending" -eq 0 ]]; then
    echo "$latest_tag" > "$STATE_FILE"
    echo "✓ Success. Recorded: $latest_tag"
  else
    echo "Restart pending; state not updated (will verify next run)."
  fi
  exit 0
fi

echo "✗ Failures detected; state not updated (will retry next run)"
exit 1
