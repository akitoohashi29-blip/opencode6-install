# opencode6 installer (public mirror)

This repository contains only the self-contained one-line installer for the
private `opencode-ipv6-rotator` client. It has no keys, credentials, server
addresses, or UUIDs.

```bash
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v1/install.sh) \
  --server root@YOUR_SERVER_IP
```

or, with an ssh alias from `~/.ssh/config`:

```bash
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v1/install.sh) \
  --server warpserver
```

The installer:

1. checks key-based SSH to the exit server (offers `ssh-keygen` + `ssh-copy-id`);
2. installs the official `opencode` CLI if it is missing;
3. installs an SSH tunnel and a localhost HTTP proxy (rotating IPv6 for
   `opencode.ai` / `models.dev`, normal egress for everything else);
4. installs the guard that rotates the exit on `QuotaExceeded`;
5. adds `warp-hop`, `warp-ip`, and `opencode6-doctor`;
6. starts everything and verifies it end to end.

Then run `opencode`.

Uninstall:

```bash
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v1/install.sh) --uninstall
```

Full documentation lives in the private main repository.
