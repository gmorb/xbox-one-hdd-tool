#!/usr/bin/env bash
# Builds every release asset from source.
#
#   ./build.sh 1.5.0
#
# Output in dist/:
#   XboxHddTool-<version>-Setup.msi      installer (Program Files + Start menu)
#   XboxHddTool-<version>-Portable.exe   single-file app, nothing installed
#   XboxHddTool-<version>-Script.zip     PowerShell source edition
#   XboxHddTool-<version>-Manual.pdf     user manual
#   SHA256SUMS.txt
#
# Runs on Debian/Ubuntu (and the GitHub ubuntu-latest runner). Requirements:
#   sudo apt-get install -y mono-devel wixl msitools zip python3-pil python3-reportlab
set -euo pipefail

VERSION="${1:?usage: ./build.sh <version, e.g. 1.5.0>}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
STAGE="$ROOT/.stage"
DIST="$ROOT/dist"
cd "$ROOT"

for tool in mcs wixl zip python3; do
    command -v "$tool" >/dev/null || { echo "Missing $tool. See the requirements at the top of build.sh." >&2; exit 1; }
done
python3 -c "import PIL, reportlab" || { echo "Missing python3-pil or python3-reportlab." >&2; exit 1; }

# The version must match the one inside the app, so the About text, logs and file names agree
grep -q "^\$AppVersion = '$VERSION'" src/XboxHddTool.ps1 || {
    echo "src/XboxHddTool.ps1 does not say \$AppVersion = '$VERSION'. Update it first." >&2; exit 1; }

rm -rf "$STAGE" "$DIST"
mkdir -p "$STAGE" "$DIST"

echo "==> Script: UTF-8 with BOM and CRLF line endings (what Windows PowerShell 5.1 expects)"
python3 - src/XboxHddTool.ps1 "$STAGE/XboxHddTool.ps1" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
if data.startswith(b'\xef\xbb\xbf'):
    data = data[3:]
text = data.decode('utf-8').replace('\r\n', '\n').replace('\n', '\r\n')
open(sys.argv[2], 'wb').write(b'\xef\xbb\xbf' + text.encode('utf-8'))
PY

echo "==> Launcher: version resources, admin manifest, embedded script"
sed "s/@VERSION@/$VERSION/g" launcher/Launcher.cs > "$STAGE/Launcher.cs"
sed "s/@VERSION@/$VERSION/g" launcher/app.manifest > "$STAGE/app.manifest"
python3 launcher/make_res.py assets/app.ico "$STAGE/app.manifest" "$VERSION.0" "$STAGE/app.res"
mcs -target:winexe -platform:anycpu -optimize+ -langversion:5 -sdk:4.5 \
    -win32res:"$STAGE/app.res" -resource:"$STAGE/XboxHddTool.ps1",XboxHddTool.ps1 \
    -r:System.Windows.Forms.dll -out:"$STAGE/XboxHddTool.exe" "$STAGE/Launcher.cs"

echo "==> Manual"
python3 docs/build_manual.py "$VERSION" "$STAGE/manual.pdf"

echo "==> Installer"
cp assets/app.ico "$STAGE/app.ico"
wixl -a x64 -D Version="$VERSION" -D SourceDir="$STAGE" -o "$DIST/XboxHddTool-$VERSION-Setup.msi" installer/XboxHddTool.wxs 2>&1 \
    | grep -v "has no property named 'Platform'" || true
test -s "$DIST/XboxHddTool-$VERSION-Setup.msi"

echo "==> Portable app and manual"
cp "$STAGE/XboxHddTool.exe" "$DIST/XboxHddTool-$VERSION-Portable.exe"
cp "$STAGE/manual.pdf" "$DIST/XboxHddTool-$VERSION-Manual.pdf"

echo "==> Script edition"
Z="$STAGE/XboxHddTool-$VERSION"
mkdir -p "$Z"
cp "$STAGE/XboxHddTool.ps1" "src/Start Xbox HDD Tool.cmd" "$Z/"
cp "$STAGE/manual.pdf" "$Z/Xbox One HDD Tool Manual.pdf"
cp README.md "$Z/README.md"
(cd "$STAGE" && zip -qr "$DIST/XboxHddTool-$VERSION-Script.zip" "XboxHddTool-$VERSION")

echo "==> Checksums"
(cd "$DIST" && sha256sum -- * > SHA256SUMS.txt && cat SHA256SUMS.txt)
rm -rf "$STAGE"
echo "Done: $DIST"
