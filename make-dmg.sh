#!/bin/zsh
set -euo pipefail

# 生成「拖入应用程序」式安装镜像。依赖 dmgbuild：python3 -m pip install --user dmgbuild
ROOT="${0:A:h}"
cd "$ROOT"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
OUT="Wattch-$VERSION.dmg"

./build.sh

rm -f "$OUT"
python3 -m dmgbuild -s dmg-settings.py "Wattch $VERSION" "$OUT"
echo "Built: $ROOT/$OUT"
