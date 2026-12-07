# opencode6 installer (public mirror)

This repository contains only the self-contained one-line installer for the
private `opencode-ipv6-rotator` client. It has no keys, credentials, UUIDs, or
server addresses.

```bash
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v2.1/install.sh) \
  --server root@YOUR_SERVER_IP --panel-client YOUR_PANEL_CLIENT_EMAIL
```

or, with an ssh alias from `~/.ssh/config`:

```bash
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v2.1/install.sh) \
  --server warpserver --panel-client YOUR_PANEL_CLIENT_EMAIL
```

The installer:

1. checks key-based SSH to the exit server (offers `ssh-keygen` + `ssh-copy-id`);
2. reads one client profile from the server's x-ui database over SSH;
3. installs the official `opencode` CLI if it is missing;
4. installs xray and writes the client config with mode `600`;
5. installs the guard that rotates the exit on `QuotaExceeded`;
6. adds `warp-hop`, `warp-ip`, `opencode-unlimited-hop`, and
   `opencode-unlimited-doctor`;
7. starts everything and verifies it end to end.

Then run `opencode`.

Uninstall:

```bash
bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v2.1/install.sh) --uninstall
```

Full documentation lives in the private main repository.
