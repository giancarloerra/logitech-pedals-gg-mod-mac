# Logitech Pedals GG Mod Mac

Live pedal meters, session settings and startup profiles for 3DRap GGKit controllers.

![Pedal dashboard](screenshots/pedal-dashboard.png)

## Download and build

Apple Silicon, macOS 14 or later and a Swift 6 toolchain. [Apple’s command-line tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools)

1. Extract the [source ZIP](https://github.com/giancarloerra/logitech-pedals-gg-mod-mac/archive/refs/heads/main.zip).
2. Save `blueLogitechRevC.bin` beside `Info.plist` in the extracted folder. [Download the Rev C firmware from 3DRap](https://www.3drap.it/downloads/files/logikit/software/blueLogitechRevC.bin)
3. Run these commands in Terminal from that folder.

```sh
ggkit_app="GGKit Pedals.app"
mkdir -p "$ggkit_app/Contents/MacOS" "$ggkit_app/Contents/Resources" "Firmware reference" &&
cp Info.plist "$ggkit_app/Contents/Info.plist" &&
cp blueLogitechRevC.bin "$ggkit_app/Contents/Resources/" &&
xcrun swiftc -swift-version 6 -warnings-as-errors -O -target arm64-apple-macos14.0 \
  GGKitApp.swift GGKitProtocol.swift GGKitSerial.swift GGKitFirmwareImage.swift GGKitFirmwareWriter.swift \
  -o "$ggkit_app/Contents/MacOS/GGKitPedals" &&
codesign --force --sign - "$ggkit_app" &&
codesign --verify --strict "$ggkit_app"
```

Keep `GGKit Pedals.app` beside the `Firmware reference` folder.

## Use

1. Connect the GGKit by USB, open the app and click **Connect**. Approve USB access if macOS prompts. [Apple’s USB accessory guidance](https://support.apple.com/en-us/102282)
2. The meters show live pedal output. Use **Load Profile…** or enter the full set of settings in the draft.
3. **Apply to Pedals** uses the draft for the current session. **Save Profile…** exports it to JSON.

## Save a startup profile

Version **1.3 build 4** successfully saved startup profiles and restarted multiple times on one **3DRap GGKit PCB001C (Rev C)** controller for **Logitech G923 pedals**, running **firmware 1.0.4**.

1. Click **Write Startup Profile…** with the intended draft open.
2. When prompted, unplug until the light goes out and reconnect to the same USB socket. Leave it connected until the app confirms verification or says the profile is already in flash.
3. Unplug and reconnect once more. Check the live meters when the pedals return.

![Startup profile verification](screenshots/startup-profile.png)

## Feedback

More testing on matching controllers is welcome. [Share your results](https://github.com/giancarloerra/logitech-pedals-gg-mod-mac/issues/new) with your board revision, firmware and macOS version.

[MIT License](LICENSE)

---

Neither Logitech nor 3DRap officially supports or endorses this project. Use at your own risk.
