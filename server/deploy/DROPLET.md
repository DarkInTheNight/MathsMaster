# Deploying to the DigitalOcean droplet

Target: Ubuntu 24.04, 1 vCPU, 1 GB RAM. The iPad reaches the service over **Tailscale**; nothing is public except SSH.
`bootstrap.sh` does everything that can be automated and is safe to re-run. The generic guide is [../README.md](../README.md).

## One-time access (owner)

DigitalOcean → Droplet → *Access* → *Launch Droplet Console* (no SSH key needed), then paste one line that adds the
operator's **public** key to `root` (the key pair is generated on the operator's machine; the private key never leaves it):

```bash
mkdir -p ~/.ssh && echo 'ssh-ed25519 AAAA… mathsmaster-droplet' >> ~/.ssh/authorized_keys && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys
```

## Run the bootstrap (operator, over SSH)

```bash
ssh -i ~/.ssh/mathsmaster_droplet root@<droplet-ip>
# copy server/ over (works before the branch is merged) ...
tar --exclude=__pycache__ --exclude=.venv -cz server | ssh -i ~/.ssh/mathsmaster_droplet root@<ip> 'mkdir -p /srv/mathsmaster-src && tar -xz -C /srv/mathsmaster-src'
ssh -i ~/.ssh/mathsmaster_droplet root@<ip> "/srv/mathsmaster-src/server/deploy/bootstrap.sh --pubkey '$(cat ~/.ssh/mathsmaster_droplet.pub)' --src /srv/mathsmaster-src --first-token"
# ... or, once merged, let it clone main itself:  bootstrap.sh --pubkey "…" --first-token
```

It: adds a 2 GB swap file (if none), creates the sudo user `deploy` (your key), enables UFW (SSH + `tailscale0` only),
installs Tailscale, the service (`mathsmaster` user, systemd, auto-restart, `journalctl -u mathsmaster`), Claude Code,
low-memory settings (one Claude job and one thread at a time; further jobs queue), a nightly restic snapshot, and runs a health check.
The service binds to `127.0.0.1:8787`; Tailscale Serve publishes it to the tailnet as HTTPS.

## Owner steps after the bootstrap

1. **Tailscale on the droplet.** Open the login link the bootstrap printed (or run `sudo tailscale up --hostname=mathsmaster` on the droplet and open its link), sign in, then re-run the bootstrap once so it runs `tailscale serve --bg 8787`.
   In the Tailscale admin console → *DNS*, turn on **MagicDNS** and **HTTPS Certificates** (needed for `https://mathsmaster.<tailnet>.ts.net`).
2. **Tailscale on the iPad.** Install *Tailscale* from the App Store, sign in with the same account, switch it on. The server URL for the app is `https://mathsmaster.<tailnet>.ts.net` (shown by `tailscale serve status`).
3. **Claude Code login (once, as the service user).** SSH in as `deploy` (or use the console), then:
   ```bash
   sudo -iu mathsmaster
   claude          # follow the prompts: choose "Claude account with subscription", open the link on any device, paste the code back
   # in the Claude session you can type /status to confirm, then /exit
   exit
   ```
   Check: `sudo -u mathsmaster bash -c 'set -a; . /etc/mathsmaster/mathsmaster.env; PATH=$HOME/.local/bin:$PATH /opt/mathsmaster/venv/bin/mathsmaster-server doctor --live'`.
   The login lives only in `/home/mathsmaster/.claude/` on the droplet.
4. **App token.** If the bootstrap ran with `--first-token`, the token is in `/root/mathsmaster-first-token`. In the DigitalOcean console run `cat /root/mathsmaster-first-token`, paste the token into the app (Settings › Server), then `shred -u /root/mathsmaster-first-token`. More devices: `sudo -u mathsmaster bash -c 'set -a; . /etc/mathsmaster/mathsmaster.env; /opt/mathsmaster/venv/bin/mathsmaster-server token add "iPhone"'`. Only a hash is stored on the server.

## Memory

1 GB is tight for Claude Code. The swap file keeps jobs alive; they are slower while swapping. If `journalctl -k | grep -i oom` shows jobs being killed, resize the droplet to 2 GB (DigitalOcean → Resize, CPU/RAM only is reversible) and leave the rest unchanged.

## Updating

`ssh deploy@<ip>` then `sudo /srv/mathsmaster-src/server/deploy/bootstrap.sh --ref main` (a copied, non-git tree is moved aside and main is cloned; the token, data and logins are untouched).

## Alternative to Tailscale

If Tailscale is a problem (e.g. the tailnet's HTTPS certificates cannot be enabled): run it with `--no-tailscale`, point a domain at the droplet and use Caddy (`Caddyfile.example`, README option B). That opens 80/443 and makes the token the only gate.

## Pre-existing software on the first droplet

Before the install the droplet ran `predbot.service` (a trading bot in `/opt/predbot`, crash-looping every 30 s since its API moved). The unit was stopped and disabled; **its files, user and `.env` were left untouched** (`systemctl enable --now predbot` brings it back). Delete `/opt/predbot`, `/home/predbot` and `/etc/systemd/system/predbot.service` yourself if it is truly dead.
