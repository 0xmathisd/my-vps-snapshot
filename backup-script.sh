#!/bin/bash
# backup-env.sh — captures a full "recipe" of the VPS environment
# Usage: sudo ./backup-env.sh /path/to/output-folder

set -euo pipefail

echo "⚠️  Reminder: if you want to include commands from YOUR current session,"
echo "   run 'history -a' in your shell BEFORE running this script."
echo "   (this script can't do it for you since it runs in a subshell)"
echo ""

OUT="${1:-/root/vps-snapshot-$(date +%F)}"
mkdir -p "$OUT"

echo "==> System packages (apt)"
dpkg --get-selections > "$OUT/apt-packages.list"
apt-mark showmanual > "$OUT/apt-packages-manual.list"   # explicitly installed packages (useful to avoid reinstalling everything)

echo "==> APT repositories (PPA, third-party sources)"
cp -r /etc/apt/sources.list "$OUT/sources.list" 2>/dev/null || true
cp -r /etc/apt/sources.list.d "$OUT/sources.list.d" 2>/dev/null || true
cp /etc/apt/trusted.gpg.d/*.gpg "$OUT/" 2>/dev/null || true

echo "==> Python / Node / other package managers"

# pip can be called pip3, pip, or only accessible via python3 -m pip
if command -v pip3 &>/dev/null; then
    pip3 freeze > "$OUT/pip-packages.txt" 2>/dev/null
elif command -v pip &>/dev/null; then
    pip freeze > "$OUT/pip-packages.txt" 2>/dev/null
elif command -v python3 &>/dev/null && python3 -m pip --version &>/dev/null; then
    python3 -m pip freeze > "$OUT/pip-packages.txt" 2>/dev/null
else
    echo "no pip manager detected (pip3/pip/python3 -m pip missing)" > "$OUT/pip-packages.txt"
fi

# npm can be installed via apt (global root) or via nvm in a user's home
# (in the 2nd case, 'npm' doesn't exist for root — we also search in home dirs)
NPM_FOUND=0
if command -v npm &>/dev/null; then
    npm list -g --depth=0 > "$OUT/npm-global-packages.txt" 2>/dev/null
    NPM_FOUND=1
fi
for home in /root /home/*; do
    NVM_NPM="$home/.nvm/versions/node"
    if [ -d "$NVM_NPM" ]; then
        for ver in "$NVM_NPM"/*; do
            [ -x "$ver/bin/npm" ] && "$ver/bin/npm" list -g --depth=0 >> "$OUT/npm-global-packages.txt" 2>/dev/null && NPM_FOUND=1
        done
    fi
done
[ "$NPM_FOUND" -eq 0 ] && echo "no npm detected (neither global nor via nvm)" > "$OUT/npm-global-packages.txt"

# snap: always generate a file, even empty, to distinguish "no packages" from "no snap"
if command -v snap &>/dev/null; then
    snap list > "$OUT/snap-packages.txt" 2>/dev/null
else
    echo "snapd not installed on this system" > "$OUT/snap-packages.txt"
fi

echo "==> Active and enabled systemd services"
systemctl list-unit-files --state=enabled > "$OUT/systemd-enabled.list"
systemctl list-units --type=service --state=running > "$OUT/systemd-running.list"

echo "==> Snapshot of running processes (for reference/diagnostics only)"
ps auxww > "$OUT/processes-snapshot.txt"
ss -tulpn > "$OUT/ports-listening.txt" 2>/dev/null || netstat -tulpn > "$OUT/ports-listening.txt" 2>/dev/null || true

echo "==> Crontabs"
mkdir -p "$OUT/crontabs"
for user in $(cut -f1 -d: /etc/passwd); do
    crontab -l -u "$user" 2>/dev/null > "$OUT/crontabs/$user" || true
done
cp -r /etc/cron.d "$OUT/etc-cron.d" 2>/dev/null || true

echo "==> Bash history (all accessible users)"
mkdir -p "$OUT/bash_history"
# Force writing the current session's history to disk
# (otherwise commands typed in the current session aren't in .bash_history yet)
history -a 2>/dev/null || true
for home in /root /home/*; do
    user=$(basename "$home")
    [ -f "$home/.bash_history" ] && cp "$home/.bash_history" "$OUT/bash_history/$user.bash_history"
done

echo "==> Critical config files (/etc)"
tar -czpf "$OUT/etc-full.tar.gz" /etc 2>/dev/null

echo "==> Users and groups"
cp /etc/passwd /etc/group /etc/shadow "$OUT/" 2>/dev/null  # shadow = hashed passwords, protect this!

echo "==> SSH keys (authorized, not system private keys)"
mkdir -p "$OUT/ssh-authorized-keys"
for home in /root /home/*; do
    [ -f "$home/.ssh/authorized_keys" ] && cp "$home/.ssh/authorized_keys" "$OUT/ssh-authorized-keys/$(basename $home)"
done

echo "==> Firewall (ufw/iptables)"
command -v ufw &>/dev/null && ufw status verbose > "$OUT/ufw-status.txt" 2>/dev/null || true
iptables-save > "$OUT/iptables-rules.txt" 2>/dev/null || true

echo "==> Docker (if present)"
if command -v docker &>/dev/null; then
    docker ps -a > "$OUT/docker-containers.txt"
    docker images > "$OUT/docker-images.txt"
    docker network ls > "$OUT/docker-networks.txt"
fi

echo "==> Home directories (/root and /home/*)"
# Full backup of /root, excluding the current snapshot folder
# (otherwise if $OUT is under /root, tar would try to include itself in a loop)
OUT_BASENAME="$(basename "$OUT")"
tar -czpf "$OUT/data-root.tar.gz" \
    --exclude="$OUT_BASENAME" \
    --exclude="*.tar.gz" \
    -C / root 2>/dev/null
echo "   -> /root backed up"

for home in /home/*; do
    [ -d "$home" ] || continue
    user=$(basename "$home")
    tar -czpf "$OUT/data-home-${user}.tar.gz" -C /home "$user" 2>/dev/null
    echo "   -> $home backed up"
done

echo "==> Application files and web hosting"
for dir in /var/www /opt /srv /etc/nginx/sites-available /etc/apache2/sites-available; do
    name=$(echo "$dir" | tr '/' '-' | sed 's/^-//')
    if [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ]; then
        tar -czpf "$OUT/data-${name}.tar.gz" "$dir" 2>/dev/null
        echo "   -> $dir backed up"
    else
        echo "   -> $dir missing or empty, skipped"
    fi
done

# user home dirs for public_html-style hosting
for home in /home/*; do
    if [ -d "$home/public_html" ]; then
        user=$(basename "$home")
        tar -czpf "$OUT/data-public_html-${user}.tar.gz" "$home/public_html" 2>/dev/null
        echo "   -> $home/public_html backed up"
    fi
done

echo "==> Final compression"
DATESTAMP=$(date +%F_%Hh%M)
ARCHIVE="${OUT}-${DATESTAMP}.tar.gz"
tar -czpf "$ARCHIVE" -C "$(dirname "$OUT")" "$(basename "$OUT")"

echo ""
echo "Snapshot complete: $ARCHIVE"
echo "⚠️  This file contains /etc/shadow and keys — encrypt it or store it somewhere safe."

echo ""
read -p "Delete the uncompressed folder '$OUT'? [y/N] " ANSWER
case "$ANSWER" in
    [yY]|[yY][eE][sS])
        rm -rf "$OUT"
        echo "Folder '$OUT' deleted. Only the archive remains: $ARCHIVE"
        ;;
    *)
        echo "Folder kept: $OUT"
        ;;
esac
