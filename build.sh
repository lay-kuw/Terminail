#!/bin/bash
# Terminail をビルドする
#   bash build.sh           ビルドだけ（build/Terminail.app）
#   bash build.sh install   ビルドして ~/Applications に入れて起動
#   bash build.sh dmg       ほかの Mac 用の dmg を作る（Apple Silicon 用）
#   bash build.sh uninstall アプリと、設定・macOS が作ったファイルをまとめて消す
set -euo pipefail
cd "$(dirname "$0")"

NAME="Terminail"
OUT="build/$NAME.app"
MODE="${1:-}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)

# アンインストール：ビルドはしない。ログファイルは保存場所を自分で選ぶので、ここでは消さない
if [ "$MODE" = "uninstall" ]; then
  ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" Info.plist)
  pkill -x "$NAME" || true
  sleep 0.5
  # AI モードで足した hooks を、AI の設定から外す（ほかの設定はそのまま）
  for a in "$HOME/Applications/$NAME.app" "/Applications/$NAME.app"; do
    if [ -x "$a/Contents/MacOS/$NAME" ]; then "$a/Contents/MacOS/$NAME" --uninstall-hooks || true; fi
  done
  defaults delete "$ID" >/dev/null 2>&1 || true   # macOS がメモリに覚えている分も消す
  for p in "$HOME/Applications/$NAME.app" "/Applications/$NAME.app" \
           "$HOME/.config/terminail" \
           "$HOME/Library/Preferences/$ID.plist" \
           "$HOME/Library/Saved Application State/$ID.savedState" \
           "$HOME/Library/Caches/$ID"; do
    if [ -e "$p" ]; then
      if rm -rf "$p"; then echo "✦ Removed: $p"; else echo "✗ Could not remove: $p" >&2; fi
    fi
  done
  echo "✦ Uninstalled (log files, notification permission and login item are left as they are)"
  exit 0
fi

# 別の場所で作って、署名までできてから build/ のものと入れかえる（失敗しても、いま動いているアプリはそのまま使える）
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" "${STAGE:-}"' EXIT      # 途中で失敗しても、作業用のフォルダを残さない
APP="$WORK/$NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

compile() {   # compile <arch> <出力先>
  swiftc -O -wmo -swift-version 5 \
    -target "$1-apple-macos13.0" \
    Sources/*.swift \
    -framework AppKit -framework Carbon -framework QuartzCore -framework CoreText \
    -Xlinker -dead_strip \
    -o "$2"
}

echo "✦ compiling..."
# Apple Silicon 専用（Intel 版は入れないぶん軽い）
compile arm64 "$APP/Contents/MacOS/Terminail"
strip -x "$APP/Contents/MacOS/Terminail"   # デバッグ用の情報を削って小さく

cp Info.plist "$APP/Contents/Info.plist"

# アイコン：Resources/AppIcon.png から .icns を作る
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
# 同じ大きさの絵は1枚だけ入れる（32 = 16@2x、256 = 128@2x、512 = 256@2x）。1024 は元の絵をそのまま使う
icon() { sips -z "$1" "$1" Resources/AppIcon.png --out "$ICONSET/icon_$2.png" >/dev/null; }
icon 16 16x16; icon 32 16x16@2x; icon 64 32x32@2x
icon 128 128x128; icon 256 128x128@2x; icon 512 256x256@2x
cp Resources/AppIcon.png "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# 強化ランタイム（--options runtime）付きで署名：ほかのプログラムがこのアプリにコードを差し込むのを防ぐ
# 失敗したら隠さずに止める（署名できていないアプリを入れないように）
if ! codesign --force --options runtime --sign - "$APP" 2>/dev/null; then
  echo "✗ Signing failed (codesign)" >&2
  exit 1
fi
mkdir -p build
rm -rf "$OUT"
mv "$APP" "$OUT"
APP="$OUT"
echo "✦ Built: $APP ($(du -sh "$APP" | cut -f1))"

case "$MODE" in
  install)
    DEST="$HOME/Applications"
    mkdir -p "$DEST"
    pkill -x Terminail || true
    sleep 0.5
    # Terminail の中で実行したときは、pkill が親のアプリを外すので、動いたまま（中の作業も止まらない）
    RUNNING="$(pgrep -a -x Terminail || true)"
    rm -rf "$DEST/$NAME.app"
    cp -R "$APP" "$DEST/"
    open "$DEST/$NAME.app"
    if [ -n "$RUNNING" ]; then
      echo "✦ Installed to $DEST. Quit Terminail (⌘Q) and open it again to use the new version"
    else
      echo "✦ Installed to $DEST and opened"
    fi
    ;;
  dmg)
    DMG="build/$NAME $VERSION.dmg"
    STAGE="$(mktemp -d)"
    cp -R "$APP" "$STAGE/"
    # 開いたら、アプリを Applications（/Applications）にドラッグするだけ。
    # どの Mac にもある /Applications を指すので、作った Mac のユーザ名は dmg に入らない
    ln -s /Applications "$STAGE/Applications"
    rm -f "$DMG"
    hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
    rm -rf "$STAGE"
    echo "✦ dmg: $DMG ($(du -sh "$DMG" | cut -f1))"
    ;;
esac

# install / dmg のあとは、build/ のアプリはもう要らないので片付ける
# （残しておくと Spotlight が同じアプリを2つ見つけてしまう）。ビルドだけ・dev.sh のときは使うので残す
case "$MODE" in install|dmg) rm -rf "$APP" ;; esac
