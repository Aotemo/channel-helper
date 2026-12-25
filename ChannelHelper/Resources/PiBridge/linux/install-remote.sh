#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]:-$0}")"
[[ $(uname -s) == Linux && $EUID != 0 ]] || { echo 'Run as a Linux desktop or SSH user, not root.' >&2; exit 1; }
/usr/bin/python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || { echo 'Python 3.10+ required.' >&2; exit 1; }
systemctl --user show-environment >/dev/null

config="$HOME/.config"
units="$config/systemd/user"
changed=0
install_file() {
    local src="$1" dst="$2" mode="$3"
    mkdir -p "$(dirname "$dst")"
    if [[ ! -f "$dst" ]] || ! cmp -s "$src" "$dst"; then
        install -m "$mode" "$src" "$dst"
        changed=1
    fi
}

mkdir -p "$config/pi-preview" "$config/pi-remote-bridge" "$units" "$config/user-tmpfiles.d"
install_file pi_bridge.py "$HOME/.local/bin/pi_bridge.py" 700
install_file pi-fetch-image "$HOME/.local/bin/pi-fetch-image" 700
install_file pi-open-image "$HOME/.local/bin/pi-open-image" 700
install_file preview.py "$HOME/.local/lib/pi-preview/preview.py" 700
if [[ ! -e "$config/pi-preview/roots.txt" ]]; then
    printf '%s\n' '~/Videos' '~/Pictures' > "$config/pi-preview/roots.txt"
    chmod 600 "$config/pi-preview/roots.txt"
fi
install_file pi-preview.service "$units/pi-preview.service" 600
install_file pi-clipboard-clean.service "$units/pi-clipboard-clean.service" 600
install_file pi-clipboard-clean.timer "$units/pi-clipboard-clean.timer" 600

cleanup="$config/user-tmpfiles.d/pi-clipboard.conf"
rule="d /tmp/pi-clipboard-$EUID 0700 - - 1d"
if [[ ! -f "$cleanup" ]] || ! grep -Fxq "$rule" "$cleanup"; then
    printf '%s\n' "$rule" >> "$cleanup"
    chmod 600 "$cleanup"
fi
systemctl --user daemon-reload
systemctl --user enable pi-preview.service pi-clipboard-clean.timer
if [[ $changed == 1 ]] || ! systemctl --user is-active --quiet pi-preview.service; then
    systemctl --user restart pi-preview.service
fi
if [[ $changed == 1 ]] || ! systemctl --user is-active --quiet pi-clipboard-clean.timer; then
    systemctl --user restart pi-clipboard-clean.timer
fi
touch "$config/pi-remote-bridge/enabled"
chmod 600 "$config/pi-remote-bridge/enabled"
echo 'Pi Bridge Linux services ready'
