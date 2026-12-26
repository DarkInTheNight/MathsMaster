#!/usr/bin/env bash
# MathsMaster droplet bootstrap: one command takes a fresh Ubuntu 24.04 / Debian 12 VPS to a running,
# Tailscale-only MathsMaster service. Idempotent: safe to re-run (it is also the update command).
#
#   sudo ./bootstrap.sh --pubkey "ssh-ed25519 AAAA… comment" [--repo URL] [--ref BRANCH] \
#                       [--src DIR] [--swap-gb 2] [--first-token] [--no-snapshots] [--no-tailscale]
#
# What it does (each step is skipped when already done):
#   1. swap file (default 2 GB, only if the box has no swap) + swappiness 10
#   2. apt packages (python3-venv, git, curl, ufw, poppler-utils, ffmpeg, restic, …)
#   3. non-root admin user `deploy` (sudo, key-only) with your public key in authorized_keys
#   4. UFW: deny incoming; allow SSH; allow everything arriving over tailscale0
#   5. Tailscale install + (first run) prints the login link; `tailscale serve` exposes the service on the tailnet only
#   6. the service: source from --src (or git clone of --repo/--ref), then deploy/install.sh
#      (user `mathsmaster`, venv, systemd unit, env file)
#   7. Claude Code (native installer) for the `mathsmaster` user; Node fallback if that fails
#   8. low-memory settings in the env file, nightly restic snapshot timer
#   9. optional --first-token: creates the first device token into /root/mathsmaster-first-token (0600)
#  10. health check + doctor. It never signs in to Claude or Tailscale for you: those are interactive.
set -euo pipefail

PUBKEY="" REPO="https://github.com/DarkInTheNight/MathsMaster.git" REF="main" SRC=""
SWAP_GB=2 FIRST_TOKEN=0 SNAPSHOTS=1 TAILSCALE=1 DEPLOY_USER=deploy
while [ $# -gt 0 ]; do
  case "$1" in
    --pubkey) PUBKEY="$2"; shift 2;;
    --repo) REPO="$2"; shift 2;;
    --ref) REF="$2"; shift 2;;
    --src) SRC="$2"; shift 2;;
    --swap-gb) SWAP_GB="$2"; shift 2;;
    --first-token) FIRST_TOKEN=1; shift;;
    --no-snapshots) SNAPSHOTS=0; shift;;
    --no-tailscale) TAILSCALE=0; shift;;
    -h|--help) sed -n '2,22p' "$0"; exit 0;;
    *) echo "unknown option: $1" >&2; exit 2;;
  esac
done
[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo)" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
step() { printf '\n==> %s\n' "$*"; }

# 1. swap ---------------------------------------------------------------------------------------
step "swap"
if [ -n "$(swapon --show --noheadings)" ]; then
  echo "swap already active: $(swapon --show --noheadings | tr -s ' ' | cut -d' ' -f1,3 | paste -sd,)"
else
  if [ ! -f /swapfile ]; then
    fallocate -l "${SWAP_GB}G" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GB * 1024)) status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
  fi
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "created ${SWAP_GB} GB /swapfile"
fi
echo 'vm.swappiness=10' > /etc/sysctl.d/99-mathsmaster.conf
sysctl -q -p /etc/sysctl.d/99-mathsmaster.conf >/dev/null

# 2. packages -----------------------------------------------------------------------------------
step "packages"
apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip git curl ca-certificates ufw poppler-utils ffmpeg >/dev/null  # poppler: scanned PDFs; ffmpeg: long voice chunking
[ "$SNAPSHOTS" = 1 ] && apt-get install -y -qq restic >/dev/null
python3 -c 'import sys; assert sys.version_info >= (3, 11)' || { echo "Python 3.11+ needed" >&2; exit 1; }

# 3. deploy user + ssh key ----------------------------------------------------------------------
step "admin user '$DEPLOY_USER'"
id "$DEPLOY_USER" >/dev/null 2>&1 || adduser --disabled-password --gecos "" "$DEPLOY_USER" >/dev/null
usermod -aG sudo "$DEPLOY_USER"
echo "$DEPLOY_USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-$DEPLOY_USER
chmod 440 /etc/sudoers.d/90-$DEPLOY_USER
if [ -n "$PUBKEY" ]; then
  install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh"
  ak="/home/$DEPLOY_USER/.ssh/authorized_keys"
  touch "$ak"; chown "$DEPLOY_USER:$DEPLOY_USER" "$ak"; chmod 600 "$ak"
  grep -qxF "$PUBKEY" "$ak" || echo "$PUBKEY" >> "$ak"
  echo "public key installed for $DEPLOY_USER"
else
  echo "no --pubkey given: $DEPLOY_USER has no key yet"
fi

# 4. firewall (SSH stays open until Tailscale is up) --------------------------------------------
step "firewall"
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow OpenSSH >/dev/null
[ "$TAILSCALE" = 1 ] && ufw allow in on tailscale0 >/dev/null
ufw --force enable >/dev/null
ufw status | sed 's/^/   /'

# 5. tailscale ----------------------------------------------------------------------------------
TS_STATE="skipped"
if [ "$TAILSCALE" = 1 ]; then
  step "tailscale"
  command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
  if tailscale status >/dev/null 2>&1; then
    TS_STATE="up"
    echo "tailscale is logged in: $(tailscale ip -4 | head -1)"
  else
    TS_STATE="needs-login"
    echo "Tailscale needs a one-time login. Open the link below in any browser and sign in:"
    # `up` waits for the login; 15 s is enough to get the link printed, the login completes in the background.
    timeout 15 tailscale up --hostname=mathsmaster --ssh=false 2>&1 | grep -E 'https://' | sed 's/^/   /' || true
  fi
fi

# 6. service ------------------------------------------------------------------------------------
step "service"
if [ -z "$SRC" ]; then
  SRC=/srv/mathsmaster-src
  if [ -d "$SRC/.git" ]; then
    git -C "$SRC" fetch --quiet origin "$REF"
    git -C "$SRC" checkout --quiet -B deploy FETCH_HEAD
  else
    [ -e "$SRC" ] && mv "$SRC" "$SRC.old.$(date +%s)"   # a copied (non-git) tree from a first install
    git clone --quiet --depth 1 --branch "$REF" "$REPO" "$SRC"
  fi
fi
[ -f "$SRC/server/deploy/install.sh" ] || { echo "no server/ in $SRC (is --ref the right branch?)" >&2; exit 1; }
chmod +x "$SRC/server/deploy/install.sh"
( cd "$SRC/server" && ./deploy/install.sh )

# 7. Claude Code --------------------------------------------------------------------------------
step "Claude Code (for the mathsmaster user)"
CLAUDE=/home/mathsmaster/.local/bin/claude
if [ ! -x "$CLAUDE" ]; then
  su - mathsmaster -c 'curl -fsSL https://claude.ai/install.sh | bash' || true
fi
if [ ! -x "$CLAUDE" ]; then
  echo "native installer failed: falling back to npm"
  apt-get install -y -qq nodejs npm >/dev/null
  su - mathsmaster -c 'npm install -g --prefix "$HOME/.local" @anthropic-ai/claude-code'
fi
echo "claude: $(su - mathsmaster -c 'PATH=$HOME/.local/bin:$PATH claude --version' 2>&1 | head -1)"

# 8. low-memory settings + snapshots ------------------------------------------------------------
step "settings"
ENVF=/etc/mathsmaster/mathsmaster.env
setenv() { grep -qE "^$1=" "$ENVF" && sed -i "s|^$1=.*|$1=$2|" "$ENVF" || echo "$1=$2" >> "$ENVF"; }
setenv MM_JOB_CONCURRENCY 1        # 1 GB box: one Claude job at a time (queued)
setenv MM_THREAD_CONCURRENCY 1
setenv MM_CLAUDE_BIN "$CLAUDE"
# The service user must be able to read its own config (doctor, token, restic run as that user).
chgrp mathsmaster /etc/mathsmaster; chmod 750 /etc/mathsmaster
chown root:mathsmaster "$ENVF"; chmod 640 "$ENVF"

if [ "$SNAPSHOTS" = 1 ]; then
  [ -f /home/mathsmaster/.restic-pass ] || {
    head -c 32 /dev/urandom | base64 > /home/mathsmaster/.restic-pass
    chown mathsmaster:mathsmaster /home/mathsmaster/.restic-pass; chmod 600 /home/mathsmaster/.restic-pass; }
  [ -f /etc/mathsmaster/restic.env ] || printf 'RESTIC_REPOSITORY=/var/lib/mathsmaster-snapshots\nRESTIC_PASSWORD_FILE=/home/mathsmaster/.restic-pass\n' > /etc/mathsmaster/restic.env
  chown root:mathsmaster /etc/mathsmaster/restic.env; chmod 640 /etc/mathsmaster/restic.env
  install -d -o mathsmaster -g mathsmaster -m 700 /var/lib/mathsmaster-snapshots
  [ -f /var/lib/mathsmaster-snapshots/config ] || su mathsmaster -s /bin/bash -c 'set -a; . /etc/mathsmaster/restic.env; restic init' >/dev/null
  install -m 644 "$SRC"/server/deploy/mathsmaster-snapshot.{service,timer} /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable --now mathsmaster-snapshot.timer >/dev/null 2>&1
fi
systemctl restart mathsmaster

# 9. first device token -------------------------------------------------------------------------
TOKEN_FILE=/root/mathsmaster-first-token
if [ "$FIRST_TOKEN" = 1 ] && [ ! -e "$TOKEN_FILE" ]; then
  step "first device token"
  has=$(su mathsmaster -s /bin/bash -c 'set -a; . /etc/mathsmaster/mathsmaster.env; /opt/mathsmaster/venv/bin/mathsmaster-server token list' | grep -c . || true)
  if [ "$has" -gt 0 ]; then
    echo "device tokens already exist: not creating another (use: sudo -u mathsmaster mathsmaster-server token add NAME)"
  else
    umask 077
    su mathsmaster -s /bin/bash -c 'set -a; . /etc/mathsmaster/mathsmaster.env; /opt/mathsmaster/venv/bin/mathsmaster-server token add "iPad"' > "$TOKEN_FILE"
    echo "token written to $TOKEN_FILE (root only). Read it ONCE in the DigitalOcean console: cat $TOKEN_FILE ; then: shred -u $TOKEN_FILE"
  fi
fi

# 10. tailscale serve + health ------------------------------------------------------------------
step "exposing the service on the tailnet only"
if [ "$TAILSCALE" = 1 ] && [ "$TS_STATE" = up ]; then
  tailscale serve --bg 8787 2>&1 | sed 's/^/   /' || echo "   tailscale serve failed: enable HTTPS certificates in the Tailscale admin console (DNS page) and re-run"
else
  echo "   (after Tailscale login, re-run this script: it will run 'tailscale serve --bg 8787')"
fi

step "health check"
for i in 1 2 3 4 5 6 7 8 9 10; do
  curl -fsS http://127.0.0.1:8787/v1/health >/dev/null 2>&1 && break || sleep 1
done
curl -fsS http://127.0.0.1:8787/v1/health && echo
echo "port 8787 listens on: $(ss -ltnH 'sport = :8787' | awk '{print $4}' | paste -sd' ')  (must be 127.0.0.1 only)"
su mathsmaster -s /bin/bash -c 'set -a; . /etc/mathsmaster/mathsmaster.env; PATH=/home/mathsmaster/.local/bin:$PATH /opt/mathsmaster/venv/bin/mathsmaster-server doctor' || true

cat <<MSG

== Done. Still to do by hand (see server/deploy/DROPLET.md):
   Tailscale: $TS_STATE   (login link above; then re-run this script once)
   Claude:    ssh deploy@<ip> → sudo -iu mathsmaster → claude   (one interactive /login)
MSG
