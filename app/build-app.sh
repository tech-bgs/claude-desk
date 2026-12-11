#!/bin/bash
# 클짱이.app 만들기 (M1 이상 맥, macOS 14 이상, Xcode 명령줄 도구 필요).
# 받아 적기(whisper.cpp)와 무료 AI 엔진(llama.cpp)은 저장소에 없어요.
# /Applications/클짱이.app(릴리스에서 받은 앱)이 있으면 거기서 복사해요.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP=build/클짱이.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/DeskDog "$APP/Contents/MacOS/DeskDog"
cp icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R faces "$APP/Contents/Resources/faces"
cp -R songs "$APP/Contents/Resources/songs"
REL="/Applications/클짱이.app/Contents/Resources"
for part in whisper llm; do
  if [ -d "$REL/$part" ]; then cp -R "$REL/$part" "$APP/Contents/Resources/$part"
  else echo "알림: $REL/$part 이 없어서 빼고 만들었어요."; fi
done
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>클짱이</string>
  <key>CFBundleDisplayName</key><string>클짱이</string>
  <key>CFBundleIdentifier</key><string>local.klzzangi.diy</string>
  <key>CFBundleExecutable</key><string>DeskDog</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.8.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>보드를 누르고 말한 내용을 받아 적으려고 마이크를 써요.</string>
  <key>NSCameraUsageDescription</key><string>자리를 비운 동안에만, 누가 화면을 보는지 웹캠으로 확인해요. 사진은 저장하지 않아요.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>부르는 이름을 알아들으려고 이 맥 안에서만 음성 인식을 써요.</string>
</dict>
</plist>
PLIST
codesign --force --deep -s - "$APP"
echo "만들었어요: $APP"
