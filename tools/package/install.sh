#!/bin/sh
# Installs BlackBeard: the app with its helpers, the menu entry and the icon.
#   ./install.sh                 for you only, into ~/.local (no root needed)
#   sudo ./install.sh --system   for every user, into /usr/local
set -eu
umask 022
here=$(cd "$(dirname "$0")" && pwd)
if [ "${1:-}" = "--system" ]; then
    prefix=/usr/local
elif [ $# -eq 0 ]; then
    prefix=${HOME:?HOME is not set}/.local
else
    echo "usage: $0 [--system]" >&2
    exit 2
fi
if [ ! -f "$here/blackbeard" ] || [ ! -d "$here/bin" ]; then
    echo "blackbeard and its bin folder were not found next to install.sh" >&2
    exit 1
fi
# The app looks for its helpers in the bin folder next to it, so they stay together.
app=$prefix/lib/blackbeard
icons=$prefix/share/icons/hicolor
mkdir -p "$prefix/bin" "$prefix/lib" "$prefix/share/applications" "$icons/256x256/apps"
rm -rf "$app"
mkdir "$app"
cp -R "$here/blackbeard" "$here/bin" "$here/licenses" "$here/uninstall.sh" "$app/"
chmod -R u=rwX,go=rX "$app"
ln -sf "$app/blackbeard" "$prefix/bin/blackbeard"
install -m 644 "$here/blackbeard.png" "$icons/256x256/apps/blackbeard.png"
# The full path in Exec works even when ~/.local/bin is not in PATH.
sed "s|^Exec=.*|Exec=\"$prefix/bin/blackbeard\"|" "$here/blackbeard.desktop" > "$prefix/share/applications/blackbeard.desktop"
chmod 644 "$prefix/share/applications/blackbeard.desktop"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$prefix/share/applications" || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$icons" || true
echo "BlackBeard is installed in $app. Find it in your applications menu, or run: $prefix/bin/blackbeard"
echo "To remove it, run: $app/uninstall.sh${1:+ $1}"
case ":$PATH:" in
    *":$prefix/bin:"*) ;;
    *) echo "Note: $prefix/bin is not in your PATH, so the blackbeard command needs its full path." ;;
esac
