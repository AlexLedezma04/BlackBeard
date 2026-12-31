#!/bin/sh
# Removes what install.sh put in place. Your settings in ~/.local/share/BlackBeard stay.
#   ./uninstall.sh                 from ~/.local
#   sudo ./uninstall.sh --system   from /usr/local
set -eu
if [ "${1:-}" = "--system" ]; then
    prefix=/usr/local
elif [ $# -eq 0 ]; then
    prefix=${HOME:?HOME is not set}/.local
else
    echo "usage: $0 [--system]" >&2
    exit 2
fi
icons=$prefix/share/icons/hicolor
rm -f "$prefix/bin/blackbeard" "$prefix/share/applications/blackbeard.desktop" "$icons/256x256/apps/blackbeard.png"
rm -rf "$prefix/lib/blackbeard"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$prefix/share/applications" || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$icons" || true
echo "BlackBeard is removed from $prefix."
