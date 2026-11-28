#!/usr/bin/env bash
# Builds an UNSIGNED XDisplayLite.ipa for 32-bit iPads (iOS 9.x) - no Mac, no Xcode needed.
# Works on Linux x86_64, WSL2 (Ubuntu) on Windows, and GitHub Actions ubuntu runners.
# Needs: bash, curl, git, tar, bzip2, python3. Downloads ~1 GB of tools once (cached in ./.toolchain).
set -euo pipefail
cd "$(dirname "$0")"
TC="${TC:-$PWD/.toolchain}"
mkdir -p "$TC"

echo "[1/5] compiler + Apple linker (conda-forge: clang, ld64)"
if [ ! -x "$TC/mm/bin/micromamba" ]; then
  mkdir -p "$TC/mm"
  curl -fsSL -o "$TC/mm.tar.bz2" https://conda.anaconda.org/conda-forge/linux-64/micromamba-2.10.0-0.tar.bz2
  tar -xjf "$TC/mm.tar.bz2" -C "$TC/mm"
fi
export MAMBA_ROOT_PREFIX="$TC/root"
ENVDIR="$MAMBA_ROOT_PREFIX/envs/cc"
if [ ! -x "$ENVDIR/bin/clang" ]; then
  "$TC/mm/bin/micromamba" create -y -q -n cc -c conda-forge clang ld64_osx-64 cctools_osx-64 ldid
fi
export PATH="$ENVDIR/bin:$PATH"
command -v ldid >/dev/null || "$TC/mm/bin/micromamba" install -y -q -n cc -c conda-forge ldid
export PATH="$ENVDIR/bin:$PATH"
LD=x86_64-apple-darwin13.4.0-ld

echo "[2/5] iOS 9.3 SDK (theos/sdks)"
SDK="$TC/sdks/iPhoneOS9.3.sdk"
if [ ! -d "$SDK" ]; then
  git clone -q --depth 1 --filter=blob:none --no-checkout https://github.com/theos/sdks "$TC/sdks"
  (cd "$TC/sdks" && git sparse-checkout init --cone && git sparse-checkout set iPhoneOS9.3.sdk && git checkout -q)
fi
# That SDK lacks the liblaunch stub that libSystem re-exports; an empty one is enough for linking.
if [ ! -f "$SDK/usr/lib/system/liblaunch.tbd" ]; then
  cat > "$SDK/usr/lib/system/liblaunch.tbd" <<'TBD'
---
archs:                 [ armv7, armv7s, arm64, i386, x86_64 ]
platform:              ios
install-name:          /usr/lib/system/liblaunch.dylib
current-version:       1
compatibility-version: 1
exports:
  - archs:              [ armv7, armv7s, arm64, i386, x86_64 ]
    symbols:            [ ]
...
TBD
fi

echo "[3/5] compile (armv7, iOS 9.0+)"
OUT=build; APP="$OUT/Payload/XDisplayLite.app"
rm -rf "$OUT"; mkdir -p "$APP"
clang --target=armv7-apple-ios9.0 -isysroot "$SDK" -fobjc-arc -O2 -Wall -x objective-c -c XDisplay.m -o "$OUT/XDisplay.o"

echo "[4/5] link"
"$LD" -arch armv7 -ios_version_min 9.0 -syslibroot "$SDK" -lSystem -lobjc \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore -framework ImageIO \
  "$OUT/XDisplay.o" -o "$APP/XDisplayLite" 2> "$OUT/link.log" || { grep -v "built for iOS Simulator" "$OUT/link.log"; exit 1; }
# (the "built for iOS Simulator" warnings come from the old SDK's untagged .tbd stubs and are harmless)

echo "[5/5] package (two IPAs: unsigned for Sideloadly, fake-signed for jailbroken + AppSync Unified)"
cp Info.plist Icon-76.png Icon-152.png "$APP/"
printf 'APPL????' > "$APP/PkgInfo"
pack() {   # pack <out.ipa>
python3 - "$1" <<'PY'
import os, sys, zipfile
root = "build"
with zipfile.ZipFile(os.path.join(root, sys.argv[1]), "w", zipfile.ZIP_DEFLATED) as z:
    for d, _, files in os.walk(os.path.join(root, "Payload")):
        for f in sorted(files):
            p = os.path.join(d, f)
            zi = zipfile.ZipInfo(os.path.relpath(p, root))
            zi.external_attr = (0o755 if f == "XDisplayLite" else 0o644) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, open(p, "rb").read())
PY
}
pack XDisplayLite.ipa
cat > "$OUT/ent.plist" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>application-identifier</key><string>com.xdlite.ipad</string>
	<key>get-task-allow</key><true/>
</dict></plist>
ENT
ldid -S"$OUT/ent.plist" "$APP/XDisplayLite"
pack XDisplayLite-jailbreak.ipa
rm -f "$OUT/XDisplay.o" "$OUT/ent.plist"
echo "Built: $PWD/$OUT/XDisplayLite.ipa           (unsigned: install with Sideloadly / AltServer, which sign it with your Apple ID)"
echo "       $PWD/$OUT/XDisplayLite-jailbreak.ipa  (fake-signed: only for a JAILBROKEN iPad with AppSync Unified)"
