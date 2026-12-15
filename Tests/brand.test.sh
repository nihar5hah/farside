#!/bin/sh
# Render from the editable masters in isolation. Never overwrite project artwork during a test.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
a=iOS/Assets.xcassets
icon="$a/AppIcon.appiconset"
file=$(plutil -extract images.0.filename raw "$icon/Contents.json")
test "$file" = Farside.png
grep -q 'INFOPLIST_KEY_CFBundleDisplayName: Farside' project.yml
grep -q 'PRODUCT_BUNDLE_IDENTIFIER: farside.$(DEVELOPMENT_TEAM:default=preview:lower)' project.yml
cmp Brand/Lockup.svg "$a/Signature.imageset/Signature.svg"
mkdir -p "$tmp/Brand" "$tmp/$icon"
cp Brand/*.svg "$tmp/Brand/"
swiftc -O Brand/Render.swift -o "$tmp/render"
(cd "$tmp" && ./render)
for f in "$tmp/$icon/$file" "$icon/$file"; do
    test "$(sips -g pixelWidth -g pixelHeight -g hasAlpha "$f" | awk '/pixelWidth:|pixelHeight:|hasAlpha:/{print $2}' | paste -sd, -)" = 1024,1024,no
done
for f in "$a/Afterglow.imageset/Afterglow.jpg" Brand/Refraction.jpg Brand/Arc.jpg; do
    test -s "$tmp/$f" && test -s "$f"
done
echo 'Farside brand assets verified'
