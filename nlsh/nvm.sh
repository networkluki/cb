#!/usr/bin/env bash
# Written by networkluki
set -euo pipefail

log() { printf '%s\n' "$*"; }

log "[*] Installing nvm..."
if [ ! -d "$HOME/.nvm" ]; then
  curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
else
  log "[i] nvm already installed"
fi

# ----------------------------
# Load nvm (nounset-safe)
# ----------------------------
export NVM_DIR="$HOME/.nvm"

# nvm refuses to activate while ~/.npmrc sets a custom prefix, so remove a
# ~/.npm-global prefix before loading nvm (a timestamped backup is kept).
NPMRC="$HOME/.npmrc"
if [ -f "$NPMRC" ] && grep -Eq '^[[:space:]]*prefix[[:space:]]*=.*\.npm-global' "$NPMRC"; then
  NPMRC_BACKUP="$NPMRC.bak.$(date +%Y%m%d%H%M%S)"
  cp -p -- "$NPMRC" "$NPMRC_BACKUP"
  log "[*] Removing npm custom prefix from $NPMRC (nvm prefers its own prefix; backup: $NPMRC_BACKUP)..."
  sed -i -E '/^[[:space:]]*prefix[[:space:]]*=.*\.npm-global/d' "$NPMRC"
fi

# nvm is not fully nounset-safe in all code paths
set +u
# shellcheck disable=SC1090
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
# shellcheck disable=SC1090
[ -s "$NVM_DIR/bash_completion" ] && . "$NVM_DIR/bash_completion"
set -u 2>/dev/null || true

log "[*] Verifying nvm..."
command -v nvm >/dev/null || {
  log "[!] nvm not found in PATH (did nvm.sh load correctly?)"
  exit 1
}

# ----------------------------
# Install + use Node LTS
# ----------------------------
log "[*] Installing Node.js LTS..."
# Extra robust: keep nounset off while running nvm commands
set +u
nvm install --lts
nvm use --lts
set -u 2>/dev/null || true

log "[*] Node and npm versions:"
node -v
npm -v

# ----------------------------
# npm defaults (safe + useful)
# ----------------------------
log "[*] Applying npm defaults..."
npm config set fund false
npm config set audit true
npm config set save-prefix '~'

# ----------------------------
# Verification
# ----------------------------
log ""
log "====== VERIFICATION ======"
log "node path:"
command -v node || true
log "node -v: $(node -v)"
log "npm -v:  $(npm -v)"
log ""
log "npm prefix:"
npm config get prefix
log ""
log "npm config list:"
npm config list
log ""
log "[✓] Installation complete"
log "Tip: open a new terminal or run: source ~/.bashrc"
