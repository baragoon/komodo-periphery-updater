#!/bin/bash
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin"
export TEST_DIR="$test_dir"
export EXPECTED_SHA TEST_SHA256 TEST_SHA256_KIND
if command -v sha256sum >/dev/null 2>&1; then
  TEST_SHA256="$(command -v sha256sum)"
  TEST_SHA256_KIND=sha256sum
  EXPECTED_SHA="$(printf 'release-binary' | "$TEST_SHA256" | awk '{print $1}')"
else
  TEST_SHA256="$(command -v shasum)"
  TEST_SHA256_KIND=shasum
  EXPECTED_SHA="$(printf 'release-binary' | "$TEST_SHA256" -a 256 | awk '{print $1}')"
fi

cat > "$test_dir/bin/cat" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == /proc/sys/kernel/random/boot_id ]]; then
  [[ "${MISSING_LOCAL_BOOT:-0}" != 1 ]] || exit 1
  echo 11111111-1111-4111-8111-111111111111
else
  exec /bin/cat "$@"
fi
EOF

cat > "$test_dir/bin/curl" <<'EOF'
#!/bin/bash
echo "$*" >> "$TEST_DIR/curl.log"
args="$*"
output=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == -o ]]; then output="$2"; shift 2; else shift; fi
done
if [[ -n "$output" ]]; then printf '%s\n' "$output" >> "$TEST_DIR/curl-files.log"; fi
case "$args" in
  *'/releases/latest'*)
    if [[ "${MISSING_DIGEST:-0}" == 1 ]]; then digest=""; else digest="sha256:$EXPECTED_SHA"; fi
    printf -v content '{"tag_name":"v1.2.3","assets":[{"name":"periphery-x86_64","browser_download_url":"https://example.com/amd64","digest":"%s"},{"name":"periphery-aarch64","browser_download_url":"https://example.com/arm64","digest":"%s"}]}' "$digest" "$digest"
    ;;
  *'https://example.com/'*)
    if [[ "${FAILED_DOWNLOAD:-0}" == 1 ]]; then
      if [[ -n "$output" ]]; then printf partial > "$output"; else printf partial; fi
      exit 1
    fi
    content=release-binary
    [[ "${CORRUPT_DOWNLOAD:-0}" != 1 ]] || content=wrong
    ;;
  *) exit 1 ;;
esac
if [[ -n "$output" ]]; then
  if [[ "${PARTIAL_RETRY:-0}" == 1 ]]; then printf partial > "$output"; fi
  printf '%s' "$content" > "$output"
  if [[ -n "${MOCK_HOST:-}" ]]; then
    printf '%s\n' "$output" > "$TEST_DIR/download.path"
    printf 'download:%s\n' "$output" >> "$TEST_DIR/update-events.log"
  fi
else
  if [[ "${PARTIAL_RETRY:-0}" == 1 ]]; then printf partial; fi
  printf '%s' "$content"
fi
EOF

cat > "$test_dir/bin/ssh" <<'EOF'
#!/bin/bash
echo "$*" >> "$TEST_DIR/ssh.log"
if [[ "$*" == *secret-password* ]]; then echo 'Password exposed in SSH arguments' >&2; exit 1; fi
while [[ "$1" == -* ]]; do
  case "$1" in
    -o|-p) shift 2 ;;
    *) exit 2 ;;
  esac
done
host="$1"
shift
case "$1" in
  'cat /proc/sys/kernel/random/boot_id')
    [[ "${MOCK_UNREACHABLE:-0}" != 1 ]] || exit 255
    [[ "$host" != *offline-boot ]] || exit 255
    case "$host" in
      *local*) echo 11111111-1111-4111-8111-111111111111 ;;
      *unknown-boot*) : ;;
      *) echo 22222222-2222-4222-8222-222222222222 ;;
    esac
    ;;
  'id -u')
    [[ "$host" != *offline-id ]] || exit 255
    [[ "$host" != *bad-id ]] || exit 1
    case "$host" in *root*) echo 0 ;; *) echo 1000 ;; esac
    ;;
  'sudo -n true'|'custom-sudo -n true')
    [[ "$host" != *offline-sudo ]] || exit 255
    [[ "$host" != *bad-sudo ]] || exit 1
    ;;
  'uname -m')
    [[ "$host" != *offline-arch ]] || exit 255
    case "$host" in *unsupported*) echo mips ;; *) echo x86_64 ;; esac
    ;;
  'sha256sum /usr/local/bin/periphery'*)
    [[ "$host" != *offline-hash ]] || exit 255
    case "$host" in *needs-update*) echo old ;; *) echo "$EXPECTED_SHA  /usr/local/bin/periphery" ;; esac
    ;;
  *'systemctl is-active --quiet'*)
    [[ "$host" != *offline-active ]] || exit 255
    [[ "$host" != *inactive ]]
    ;;
  *'systemctl show '*)
    [[ "$host" != *offline-pid ]] || exit 255
    [[ "$1" != *--value* ]] || { echo "systemctl: unrecognized option '--value'" >&2; exit 1; }
    case "$host" in *bad-initial-pid*) echo MainPID=invalid ;; *) echo MainPID=123 ;; esac
    ;;
  *'sha256sum /proc/123/exe'*)
    [[ "$host" != *offline-live ]] || exit 255
    if [[ "$host" == *restricted* && "$1" != 'sudo -n sha256sum '* ]]; then exit 1; fi
    [[ "$host" != *shasum-only* && "$host" != *offline-fallback* ]] || exit 127
    case "$host" in *old-live*) echo old ;; *unknown-live*) exit 1 ;; *) echo "$EXPECTED_SHA  /proc/123/exe" ;; esac
    ;;
  *'shasum -a 256 /proc/123/exe'*)
    if [[ "$host" == *restricted* && "$1" != 'sudo -n shasum '* ]]; then exit 1; fi
    [[ "$host" != *offline-fallback* ]] || exit 255
    [[ "$host" != *unknown-live* ]] || exit 1
    echo "$EXPECTED_SHA  /proc/123/exe"
    ;;
  URL=*)
    export MOCK_HOST="$host"
    bash -c "$*"
    ;;
  *) echo "Unexpected SSH command: $1" >&2; exit 1 ;;
esac
EOF

cat > "$test_dir/bin/sha256sum" <<'EOF'
#!/bin/bash
if [[ $# -eq 1 && "$1" != /proc/123/exe && -f "$1" ]]; then
  printf 'verify:%s\n' "$1" >> "$TEST_DIR/update-events.log"
fi
if [[ "${1:-}" == /proc/123/exe ]]; then
  echo "${MOCK_HOST:-}" >> "$TEST_DIR/post-restart-hash.log"
  if [[ "${MOCK_HOST:-}" == *bad-post-restart ]]; then
    echo "wrong-digest  /proc/123/exe"
  else
    echo "$EXPECTED_SHA  /proc/123/exe"
  fi
elif [[ "${FAILED_HASH:-0}" == 1 ]]; then
  exit 1
elif [[ "$TEST_SHA256_KIND" == sha256sum ]]; then
  exec "$TEST_SHA256" "$@"
else
  exec "$TEST_SHA256" -a 256 "$@"
fi
EOF

cat > "$test_dir/bin/sudo" <<'EOF'
#!/bin/bash
case "$1" in
  -S)
    shift
    [[ "$1" == -p ]] && shift 2
    IFS= read -r password
    [[ "$password" == secret-password || "$password" == 'secret-password*' ]] || exit 1
    echo password-received >> "$TEST_DIR/sudo.log"
    ;;
  -n) shift ;;
esac
if [[ "${MOCK_HOST:-}" == *restricted* ]]; then
  case "$1" in install|systemctl|sha256sum|shasum) ;; *) exit 1 ;; esac
fi
printf '%s\n' "$*" >> "$TEST_DIR/sudo-commands.log"
exec "$@"
EOF

cat > "$test_dir/bin/systemctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$TEST_DIR/systemctl.log"
case "$1" in
  restart)
    printf 'restart:%s\n' "$2" >> "$TEST_DIR/update-events.log"
    [[ "$MOCK_HOST" != *disconnect-update ]] || exit 255
    [[ "$MOCK_HOST" != *update-failure ]]
    ;;
  is-active) [[ "$MOCK_HOST" != *restart-inactive ]] ;;
  show)
    [[ "$*" != *--value* ]] || { echo "systemctl: unrecognized option '--value'" >&2; exit 1; }
    case "$MOCK_HOST" in *bad-post-pid*) echo MainPID=0 ;; *) echo MainPID=123 ;; esac
    ;;
  *) exit 1 ;;
esac
EOF

cat > "$test_dir/bin/install" <<'EOF'
#!/bin/bash
[[ $# -eq 4 && "$1" == -m && "$2" == 0755 && -f "$3" ]] || exit 1
cp "$3" "$TEST_DIR/installed-artifact"
printf 'install:%s:%s\n' "$3" "$4" >> "$TEST_DIR/update-events.log"
echo installed >> "$TEST_DIR/install.log"
EOF
cat > "$test_dir/bin/sleep" <<'EOF'
#!/bin/bash
:
EOF
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export STATE_FILE="$test_dir/state"

run_case() {
  local name="$1" hosts="$2" expected_status="$3" expected_text="$4" expected_state="$5"
  local output status
  if [[ "${KEEP_STATE:-0}" != 1 ]]; then rm -f "$STATE_FILE"; fi
  rm -f "$test_dir/ssh.log" "$test_dir/curl.log" "$test_dir/curl-files.log" "$test_dir/install.log" "$test_dir/systemctl.log" "$test_dir/sudo.log" "$test_dir/sudo-commands.log" \
    "$test_dir/download.path" "$test_dir/installed-artifact" "$test_dir/update-events.log" "$test_dir/post-restart-hash.log"
  if output="$(cd "$test_dir" && PERIPHERY_HOSTS="$hosts" bash "$repo_dir/periphery-updater.sh" 2>&1)"; then
    status=0
  else
    status=$?
  fi
  if [[ "$status" != "$expected_status" || "$output" != *"$expected_text"* || "$output" == *secret-password* ]]; then
    echo "FAIL: $name (exit $status)"
    echo "$output"
    exit 1
  fi
  if [[ "$expected_state" == absent ]]; then
    [[ ! -e "$STATE_FILE" ]] || { echo "FAIL: $name recorded unverified state"; exit 1; }
  else
    [[ -f "$STATE_FILE" && "$(cat "$STATE_FILE")" == "$expected_state" ]] || { echo "FAIL: $name did not record expected state"; exit 1; }
  fi
  echo "PASS: $name"
}

assert_curl_options() {
  local option
  for option in '--connect-timeout 15' '--max-time 120' '--retry 3' '--retry-max-time 300'; do
    if grep -v -- "$option" "$test_dir/curl.log"; then
      echo "FAIL: curl request missing $option"
      exit 1
    fi
  done
}

run_case "unavailable password host" "user@offline-boot:2222:secret-password root@healthy" 0 "Could not connect to host user@offline-boot; skipping." v1.2.3
run_case "unavailable without password" "user@offline-boot root@healthy" 0 "Already up-to-date" v1.2.3
run_case "disconnect during user probe" "user@offline-id:secret-password" 0 "Could not connect to host user@offline-id; skipping." v1.2.3
run_case "disconnect during sudo check" "user@offline-sudo" 0 "Could not connect to host user@offline-sudo; skipping." v1.2.3
run_case "disconnect during architecture probe" "user@offline-arch:secret-password" 0 "Could not connect to host user@offline-arch; skipping." v1.2.3
run_case "disconnect during hash probe" "root@offline-hash" 0 "Could not connect to host root@offline-hash; skipping." v1.2.3
run_case "disconnect during service probe" "root@offline-active" 0 "Could not connect to host root@offline-active; skipping." v1.2.3
run_case "disconnect during PID probe" "root@offline-pid" 0 "Could not connect to host root@offline-pid; skipping." v1.2.3
run_case "disconnect during live hash probe" "root@offline-live" 0 "Could not connect to host root@offline-live; skipping." v1.2.3
run_case "disconnect during fallback hash probe" "root@offline-fallback" 0 "Could not connect to host root@offline-fallback; skipping." v1.2.3
MOCK_UNREACHABLE=1 run_case "record tag with unreachable host" "root@needs-update" 0 "Could not connect to host root@needs-update; skipping." v1.2.3
KEEP_STATE=1 run_case "retry host with unchanged tag" "root@needs-update" 0 "Updated on root@needs-update" v1.2.3
run_case "user probe failure" "user@bad-id:secret-password" 1 "Could not determine user on host user@bad-id." absent
run_case "sudo failure" "user@bad-sudo" 1 "sudo requires password" absent
run_case "unsupported architecture" "root@unsupported" 1 "Unsupported arch: mips" absent
run_case "unknown local identity" "root@unknown-boot" 1 "refusing an unsafe update" absent
MISSING_LOCAL_BOOT=1 run_case "missing local identity" "root@healthy" 1 "refusing an unsafe update" absent
run_case "update failure with unavailable host" "root@offline-boot user@needs-update-update-failure:secret-password" 1 "Update failed on user@needs-update-update-failure" absent
run_case "disconnect after update starts" "root@needs-update-disconnect-update" 1 "Update failed on root@needs-update-disconnect-update" absent
run_case "successful update with unavailable host" "root@offline-boot user@needs-update:secret-password" 0 "Updated on user@needs-update" v1.2.3
run_case "verified download precedes install and restart" "root@needs-update" 0 "Updated on root@needs-update" v1.2.3
download_path="$(cat "$test_dir/download.path")"
expected_events="$(printf 'download:%s\nverify:%s\ninstall:%s:%s\nrestart:%s\n' \
  "$download_path" "$download_path" "$download_path" /usr/local/bin/periphery periphery)"
if [[ "$(cat "$test_dir/update-events.log")" != "$expected_events" || "$(cat "$test_dir/installed-artifact")" != release-binary ]]; then
  echo "FAIL: verified artifact was not installed before restart"
  exit 1
fi
run_case "empty port password" "user@needs-update::secret-password" 0 "Updated on user@needs-update" v1.2.3
[[ -f "$test_dir/sudo.log" ]] || { echo "FAIL: empty port password was not passed to sudo"; exit 1; }
run_case "explicit port password" "user@needs-update:2222:secret-password" 0 "Updated on user@needs-update" v1.2.3
grep -q -- '-p 2222 user@needs-update' "$test_dir/ssh.log" || { echo "FAIL: SSH port was not passed"; exit 1; }
touch "$test_dir/user@needs-update:secret-password-expanded"
run_case "wildcard password" "user@needs-update:secret-password*" 0 "Updated on user@needs-update" v1.2.3
REMOTE_SUDO=custom-sudo run_case "configured sudo probe" "user@healthy" 0 "Already up-to-date" v1.2.3
grep -q 'custom-sudo -n true' "$test_dir/ssh.log" || { echo "FAIL: configured sudo was not used"; exit 1; }
run_case "restricted sudo live digest" "user@restricted" 0 "Already up-to-date" v1.2.3
grep -q 'sudo -n sha256sum /proc/123/exe' "$test_dir/ssh.log" || { echo "FAIL: live digest did not use sudo"; exit 1; }
run_case "restricted sudo fallback digest" "user@restricted-shasum-only" 0 "Already up-to-date" v1.2.3
grep -q 'sudo -n shasum -a 256 /proc/123/exe' "$test_dir/ssh.log" || { echo "FAIL: fallback digest did not use sudo"; exit 1; }
run_case "restricted sudo post-restart digest" "user@restricted-needs-update" 0 "Updated on user@restricted-needs-update" v1.2.3
grep -q '^sha256sum /proc/123/exe$' "$test_dir/sudo-commands.log" || { echo "FAIL: post-restart digest did not use sudo"; exit 1; }
run_case "DSM systemd reports current service" "user@dsm:secret-password" 0 "Already up-to-date" v1.2.3
[[ ! -e "$test_dir/systemctl.log" ]] || { echo "FAIL: current DSM service was restarted"; exit 1; }
run_case "DSM systemd verifies restart" "user@dsm-needs-update:secret-password" 0 "Updated on user@dsm-needs-update" v1.2.3
grep -q '^user@dsm-needs-update$' "$test_dir/post-restart-hash.log" || { echo "FAIL: DSM running binary was not verified"; exit 1; }
run_case "invalid initial PID" "root@bad-initial-pid" 0 "Updated on root@bad-initial-pid" v1.2.3
run_case "invalid PID after restart" "root@needs-update-bad-post-pid" 1 "Update failed on root@needs-update-bad-post-pid" absent
[[ ! -e "$test_dir/post-restart-hash.log" ]] || { echo "FAIL: invalid PID was hashed"; exit 1; }
MISSING_DIGEST=1 run_case "digest fallback" "root@needs-update" 0 "Updated on root@needs-update" v1.2.3
if [[ "$(grep -cF -- 'https://example.com/amd64' "$test_dir/curl.log")" != 2 ]]; then
  echo "FAIL: digest fallback download not exercised"
  exit 1
fi
assert_curl_options
PARTIAL_RETRY=1 MISSING_DIGEST=1 run_case "partial retries are isolated" "root@needs-update" 0 "Updated on root@needs-update" v1.2.3
while IFS= read -r curl_file; do
  [[ ! -e "$curl_file" ]] || { echo "FAIL: temporary download was not removed"; exit 1; }
done < "$test_dir/curl-files.log"
MISSING_DIGEST=1 FAILED_DOWNLOAD=1 run_case "partial digest download" "root@needs-update" 1 "Failed to resolve digest for periphery-x86_64" absent
[[ ! -e "$test_dir/install.log" ]] || { echo "FAIL: installed after digest download failed"; exit 1; }
while IFS= read -r curl_file; do
  [[ ! -e "$curl_file" ]] || { echo "FAIL: failed download was not removed"; exit 1; }
done < "$test_dir/curl-files.log"
MISSING_DIGEST=1 FAILED_HASH=1 run_case "failed digest calculation" "root@needs-update" 1 "Failed to resolve digest for periphery-x86_64" absent
CORRUPT_DOWNLOAD=1 run_case "download digest mismatch" "root@needs-update" 1 "Downloaded binary digest mismatch." absent
[[ ! -e "$test_dir/install.log" ]] || { echo "FAIL: installed corrupt binary"; exit 1; }
download_path="$(cat "$test_dir/download.path")"
expected_events="$(printf 'download:%s\nverify:%s\n' "$download_path" "$download_path")"
[[ "$(cat "$test_dir/update-events.log")" == "$expected_events" ]] || { echo "FAIL: restarted after digest mismatch"; exit 1; }
assert_curl_options
run_case "inactive service" "root@inactive" 0 "Updated on root@inactive" v1.2.3
run_case "unknown live executable" "root@unknown-live" 0 "Updated on root@unknown-live" v1.2.3
run_case "outdated live executable" "root@old-live" 0 "Updated on root@old-live" v1.2.3
run_case "failed restart" "root@restart-inactive" 1 "Update failed on root@restart-inactive" absent
run_case "post-restart digest mismatch" "root@needs-update-bad-post-restart" 1 "Update failed on root@needs-update-bad-post-restart" absent
grep -q '^root@needs-update-bad-post-restart$' "$test_dir/post-restart-hash.log" || { echo "FAIL: post-restart digest not checked"; exit 1; }
run_case "shared boot ID targets" "root@local-one root@local-needs-update root@healthy" 0 "Restart pending on root@local-needs-update" absent
grep -q 'root@local-one id -u' "$test_dir/ssh.log" || { echo "FAIL: first shared-boot target not processed"; exit 1; }
grep -q 'root@local-needs-update id -u' "$test_dir/ssh.log" || { echo "FAIL: second shared-boot target not processed"; exit 1; }
[[ ! -e "$test_dir/systemctl.log" ]] || { echo "FAIL: shared-boot target was restarted"; exit 1; }
run_case "shared boot ID target failure" "root@local-one root@local-bad-id" 1 "Could not determine user on host root@local-bad-id." absent
run_case "local update remains pending" "root@local-needs-update" 0 "Restart pending on root@local-needs-update" absent
[[ ! -e "$test_dir/systemctl.log" ]] || { echo "FAIL: local restart was scheduled"; exit 1; }
