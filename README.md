<img src="assets/icon.png" width="128" alt="">

# Game Sound Monitor

Hear your console in your headphones. It takes the audio from a USB capture card and plays it in the
headphones you choose, with a volume slider and a level meter. For macOS and Windows.

## Sponsors

- **[mubashirhussain.com](https://mubashirhussain.com)**
- **[Mubashir Gaming](https://www.youtube.com/@mubashirgaming01)** on YouTube

## Download

Get the latest zip from the **Releases** page.

**macOS 14 or newer** (Apple silicon and Intel): `GameSoundMonitor-macOS.zip`

1. Unzip and move *Game Sound Monitor* to Applications.
2. The app is not notarized by Apple, so the first launch is blocked. Open
   *System Settings → Privacy & Security* and choose **Open Anyway**.
3. Allow microphone access (macOS treats a capture card as a microphone).

**Windows 10 or 11** (64-bit): `GameSoundMonitor-Windows-x64.zip`

1. Unzip and run `GameSoundMonitor.exe`. Nothing else to install.
2. The exe is not code-signed, so SmartScreen may warn: **More info → Run anyway**.
3. If there is no sound, allow desktop apps to use the microphone in
   *Settings → Privacy & security → Microphone*.

## Use

Pick the capture card under **Game sound**, your headset under **Headphones**, and press **Start**.
Your choice is remembered. If a device is unplugged, the app waits for that same device and
reconnects. It does not switch to another input on its own.

If the headphones will not start while the capture card and a webcam share one USB hub, plug the
headphones into a different USB port.

## Build

- macOS: `./mac/build.sh` (Xcode command line tools). Output in `dist/`.
- Windows: `dotnet publish windows/GameSoundMonitor.csproj -c Release -r win-x64 --self-contained -p:PublishSingleFile=true` (.NET 8 SDK).
- Icon: `python3 assets/make_icon.py`, then `iconutil -c icns assets/AppIcon.iconset -o assets/AppIcon.icns`.

Pushing a `v*` tag builds both and creates a release.

The Windows build uses [NAudio](https://github.com/naudio/NAudio) (MIT licence).
