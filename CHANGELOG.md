# Changelog

## 1.1.1 - 2026-12-26

### Fixed
- `--setup-cert` failed on UniFi OS Server 5.1.42 with `unrecognized subcommand 'stop'`. The certificate is now loaded by restarting only `unifi-core` inside the container, with a restart of `uosserver.service` as fallback. The web UI is typically back within seconds.

### Note
- `--setup-cert` is now confirmed on a live LXC installation (5.1.42) with an existing certbot certificate. Requesting a new certificate with a Cloudflare token, and the VM version, have not been tried live yet.

## 1.1.0 - 2026-12-26

### Added
- `--setup-cert DOMAIN`: Let's Encrypt certificate via Cloudflare DNS (certbot), imported into UniFi OS automatically after every renewal. An existing certbot certificate is reused. The previous certificate is restored if UniFi OS does not come up with the new one.
- `--check`, `--diagnose` and normal runs report the certificate: expired, expiring within 14 days, or renewed by certbot but never imported.
- Tests for the certificate handling and the host script (`tests/`).

### Fixed
- A long-running process started by the installer could keep the update lock and block the next run.

### Note
- The certificate part is tested with real OpenSSL but simulated Proxmox and UniFi OS, not yet on a live installation.

## 1.0.0 - 2026-11-07

- First version: update with snapshot, health check and automatic rollback, for LXC and VM.
