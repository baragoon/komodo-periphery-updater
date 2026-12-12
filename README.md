# Komodo Periphery Auto-Updater

Automatically checks for new Komodo releases and updates periphery binaries on remote Linux hosts.

## Features

- Monitors [moghtech/komodo](https://github.com/moghtech/komodo/releases) for published stable releases
- Downloads and deploys periphery binaries to remote hosts
- Supports Linux `x86_64` (amd64) and `aarch64` (arm64) architectures
- Supports Synology DSM hosts (treated like standard Linux)
- Auto-installs missing dependencies (`bash`, `curl`, `jq`, `ssh`)
- Checks the installed and running binary digests before updating
- Skips hosts already running the latest version
- Restarts remote periphery services after update
- Records the last fully verified release

## Usage

### Basic

```bash
export PERIPHERY_HOSTS="user@host1 user@host2"
./periphery-updater.sh
```

### With Custom SSH Ports

Specify ports using `user@host:port` format:

```bash
export PERIPHERY_HOSTS="user@host1:22 user@host2:2222"
./periphery-updater.sh
```

### With Per-Host Sudo Passwords

Specify passwords per host in the format `user@host:port:password`:

```bash
export PERIPHERY_HOSTS="user@host1:2222:pass1 user@host2::pass2 user@host3:22 root@host4"
./periphery-updater.sh
```

- `user@host1:2222:pass1` - port 2222, password "pass1"
- `user@host2::pass2` - default SSH port, password "pass2"
- `user@host3:22` - port 22, passwordless sudo (must be configured)
- `root@host4` - root user, no sudo needed

### With GitHub Token (Recommended)

Avoid API rate limits:

```bash
export PERIPHERY_HOSTS="user@host1 user@host2"
export GITHUB_TOKEN="ghp_your_token_here"
./periphery-updater.sh
```

### As Komodo Post-Deploy Script

Configure in Komodo Core to run after deployments.

### Exit status

Hosts that cannot be reached over SSH are skipped and checked again on the
next run. They do not cause a nonzero exit status, even if the latest tag is
recorded. Update failures and other errors still cause a nonzero exit status.

If the updater changes its own host, it leaves the restart pending rather than
restarting the service that may be running the Komodo stage. After the stage
completes, restart that host's periphery service separately, then run the
updater again to verify it and record the release. Pending restarts do not
cause a nonzero exit status. If either boot ID cannot be read, the updater
refuses the host rather than risk restarting the local service.
Each target sharing the updater's boot ID is processed separately and treated
as local, including containers with independent services on the same kernel.

## Configuration

All settings can be overridden via environment variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `PERIPHERY_HOSTS` | *(required)* | Space-separated SSH targets: `"user@host1 user@host2:2222 user@host3:2222:password"` (ports and passwords optional) |
| `GITHUB_TOKEN` | *(optional)* | GitHub personal access token (recommended) |
| `GITHUB_OWNER` | `moghtech` | GitHub repository owner |
| `GITHUB_REPO` | `komodo` | GitHub repository name |
| `STATE_FILE` | `~/.local/komodo/periphery-updater.last_tag` | Tracks last deployed version |
| `PERIPHERY_BIN_PATH` | `/usr/local/bin/periphery` | Remote binary install path |
| `PERIPHERY_SERVICE` | `periphery` | Remote systemd service name |
| `REMOTE_SUDO` | `sudo` | Command for privilege escalation (set `""` if root) |

## Requirements

### On Host (where script runs)

- `bash`
- `curl`
- `jq`
- `ssh` (with key-based auth to remote hosts)

> The script auto-installs missing dependencies using `apt-get`, `yum`, or `brew`.

### On Remote Hosts

- `bash`
- `curl`
- `systemctl`
- Permissions to install binaries and restart service (via sudo or root)

## SSH Setup

Ensure passwordless SSH key authentication:

```bash
# Generate key if needed
ssh-keygen -t ed25519 -C "komodo-updater"

# Copy to remote hosts
ssh-copy-id user@host1
ssh-copy-id -p 2222 user@host2  # with custom port

# Test
ssh -o BatchMode=yes user@host1 echo ok
ssh -o BatchMode=yes -p 2222 user@host2 echo ok  # with custom port
```

## Sudo Configuration

For non-root users, you have two options:

### Option 1: Passwordless Sudo (Recommended for Automation)

Configure on remote hosts:

```bash
# Unrestricted
sudo echo "username ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/periphery-updater

# Or more restrictive (recommended)
echo "username ALL=(ALL) NOPASSWD: /usr/bin/true, /usr/bin/install, /bin/systemctl, /usr/bin/sha256sum /proc/*/exe, /usr/bin/shasum -a 256 /proc/*/exe" | sudo tee /etc/sudoers.d/periphery-updater
```

Adjust command paths for the remote host and include the available hash tool.
Reading a root-owned service's `/proc/<pid>/exe` requires root privileges.
The install and systemctl permissions above are powerful and are not a security
boundary for untrusted users.

Then run without `REMOTE_SUDO_PASSWORD`:

```bash
export PERIPHERY_HOSTS="user@host1 user@host2"
./periphery-updater.sh
```

### Option 2: Sudo with Password

If passwordless sudo is not an option, provide the password in `PERIPHERY_HOSTS`:

```bash
export PERIPHERY_HOSTS="user@host1:password user@host2:2222:mypass"
./periphery-updater.sh
```

> Note: Passing passwords via environment variables is less secure. Prefer passwordless sudo for automation.

## Example: Automated Schedule

### Cron (every 6 hours)

```bash
crontab -e
```

Add:

```
0 */6 * * * PERIPHERY_HOSTS="user@host1 user@host2:2222" GITHUB_TOKEN="ghp_..." /path/to/periphery-updater.sh >> /var/log/periphery-updater.log 2>&1
```

### Systemd Timer

**periphery-updater.service:**

```ini
[Unit]
Description=Komodo Periphery Updater

[Service]
Type=oneshot
Environment="PERIPHERY_HOSTS=user@host1 user@host2:2222"
Environment="GITHUB_TOKEN=ghp_..."
ExecStart=/usr/local/bin/periphery-updater.sh
StandardOutput=journal
StandardError=journal
```

**periphery-updater.timer:**

```ini
[Unit]
Description=Run Komodo Periphery Updater every 6 hours

[Timer]
OnBootSec=5min
OnUnitActiveSec=6h

[Install]
WantedBy=timers.target
```

Enable:

```bash
sudo systemctl enable --now periphery-updater.timer
```

## Synology DSM

Synology DSM hosts are fully supported and treated like any other Linux host. The script will:

1. Detect the architecture (x86_64 or aarch64)
2. Check the current periphery version
3. Download and install the binary if needed
4. Restart the periphery systemd service

Ensure your DSM host has systemd and the periphery service configured.

## Troubleshooting

### Check last deployed version

```bash
cat ~/.local/komodo/periphery-updater.last_tag
```

### Force re-check

```bash
rm ~/.local/komodo/periphery-updater.last_tag
./periphery-updater.sh
```

### Test SSH connectivity

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 user@host1 'uname -m'

# With custom port
ssh -o BatchMode=yes -o ConnectTimeout=10 -p 2222 user@host1 'uname -m'
```

### View remote periphery version

```bash
ssh user@host1 '/usr/local/bin/periphery --version'
```

### Skip version check (force update)

The script compares the installed and running binaries with the release digest.
To force an update, manually remove the installed binary.

## License

Use freely. Based on Komodo project requirements.
