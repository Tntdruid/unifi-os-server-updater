# UniFi OS Server Updater for Proxmox

Safe, scriptable updates for **UniFi OS Server** running in a Proxmox **LXC container** or **VM**.
It takes a snapshot, runs the update, checks that UniFi OS works afterwards and rolls back by itself if the update fails.

Made for installs from the [community-scripts](https://community-scripts.org) `unifi-os-server` (LXC) and
`unifi-os-server-vm` scripts. It should work on any Debian/Ubuntu install of UniFi OS Server.

🇩🇰 [Dansk vejledning](README.da.md)

## Why?

The update button in the UniFi OS web UI often fails with only
*"UniFi OS Server Update Failed – Please try again later"* and never tells you why.
The community scripts install UniFi OS only once and do not have an update function.

One common cause we found: **a custom TLS certificate**. If you upload your own certificate
(for example Let's Encrypt for `unifi.example.com`), the host's `uosserver-service` can no longer connect to the
container on `127.0.0.1`:

```
Supervisor error connecting: WebSocket handshake failed
invalid peer certificate: certificate not valid for name "127.0.0.1"
```

The update request from the UI then never reaches `uosserver-updater`, and the update fails without a reason.
This updater runs the official installer directly, so the broken path does not matter.

## What it does

| Step | |
|---|---|
| 🔍 Detect | Works out whether the ID is an LXC container (`pct`) or a VM (`qm` + guest agent) |
| 📸 Snapshot | `uos_YYYYmmdd_HHMMSS` before every update and keeps the newest 2 |
| 🧹 Free space | Cleans dangling podman images, apt cache, journal and leftover installers |
| ✅ Preflight | Checks disk space and RAM, syncs the clock (VMs) and runs `apt upgrade` for podman and its dependencies |
| ⬇️ Download | Fetches the latest version from Ubiquiti's firmware API, verifies **SHA256** and resumes broken downloads |
| ⏸️ Isolate | Pauses Ubiquiti's own `uosserver-updater` while it runs |
| 🛡️ Detach | Runs as a systemd unit inside the guest, so an SSH drop or timeout cannot stop it halfway |
| ❤️ Verify | Waits until the web UI on `:11443` answers and the running version is the new one |
| ↩️ Rollback | Rolls back to the snapshot automatically if any step fails |

## Install (on the Proxmox host)

```bash
cd /root
curl -fsSLO https://raw.githubusercontent.com/Tntdruid/unifi-os-server-updater/main/uos-host-update.sh
curl -fsSLO https://raw.githubusercontent.com/Tntdruid/unifi-os-server-updater/main/uos-guest-update.sh
chmod +x uos-*.sh
apt install -y jq   # if missing
```

Keep both files in the same folder. The host script copies the guest script into the container or VM on every run.

## Usage

```bash
./uos-host-update.sh <ID> --diagnose   # why does the built-in updater fail?
./uos-host-update.sh <ID> --check      # installed vs. latest version
./uos-host-update.sh <ID>              # update (snapshot + auto-rollback)
```

| Option | |
|---|---|
| `--force` | Reinstall even if already up to date, or if the installed version cannot be detected |
| `--no-snapshot` | For storage without snapshot support (take a vzdump backup yourself first) |
| `--no-rollback` | Keep the failed state for debugging |
| `--no-os-upgrade` | Skip `apt upgrade` inside the guest |
| `--keep N` | Number of `uos_*` snapshots to keep (default 2) |
| `--timeout MIN` | Max minutes to wait for the update (default 60) |

Example output:

```
[guest] Web UI answers (HTTP 200)
[guest] ===== Update to 5.1.42 completed
[guest] Result: updated (5.1.21 -> 5.1.42)
SUCCESS: UniFi OS Server is on 5.1.42
```

### Automatic weekly updates

```bash
echo '0 4 * * 0 root /root/uos-host-update.sh <ID> >> /var/log/uos-host-update.log 2>&1' > /etc/cron.d/uos-update
```

### Without the host script

Inside the container or VM, as root:

```bash
install -m 0755 uos-guest-update.sh /usr/local/sbin/uos-guest-update
uos-guest-update --diagnose
uos-guest-update --run      # detaches into systemd and follows the log; Ctrl+C only stops viewing
```

Run this way, the script takes **no** snapshot, so make one yourself. The log is in `/var/log/uos-update.log`.

## Requirements

- Proxmox VE with `jq` on the host
- LXC: the privileged container with `/dev/net/tun` that the community script creates
- VM: `qemu-guest-agent` running in the guest (the community VM script enables it)
- Snapshots need storage that supports them (ZFS, LVM-thin, Ceph, qcow2)

## Disclaimer

This is not an official Ubiquiti or community-scripts project. It runs Ubiquiti's own installer, and you use it at your own risk.
Keep the snapshot until you have checked that everything works.

## License

MIT
