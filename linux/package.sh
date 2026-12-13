#!/bin/sh
set -eu
umask 022
cd "$(dirname "$0")/.."
mkdir -p dist
staging=$(mktemp -d)
trap 'rm -rf -- "$staging"' EXIT
app="$staging/ReforgerModDownloader"
mkdir -p "$app/lib"
install -m 755 linux/ReforgerModDownloader "$app/ReforgerModDownloader"
cp dashboard-core.ps1 download-web.ps1 kofi-base64.txt make-preset.ps1 page.html preset-manager.ps1 preset-scenarios.ps1 \
   state.ps1 terrain-cover-base64.txt trim-config.ps1 watchdog.ps1 workshop-api.ps1 version.txt repository.txt LICENSE NOTICE "$app/lib/"
(cd "$app/lib" && printf '%s\n' * > .package-files)
epoch=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || printf '0')}
tar --sort=name --mtime="@$epoch" --owner=0 --group=0 --numeric-owner \
    -czf dist/ReforgerModDownloader-linux-x64.tar.gz -C "$staging" ReforgerModDownloader
