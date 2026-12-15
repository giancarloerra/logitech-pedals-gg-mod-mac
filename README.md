# Logitech Pedals GG Mod Mac

![Pedal dashboard](screenshots/pedal-dashboard.png)

View live pedal output and configure a 3DRap GGKit controller on macOS.

## Temporary and permanent settings

| Button | What it does |
| --- | --- |
| **Apply to Pedals** | **Temporary.** Changes take effect immediately and last until the controller loses power. On restart, it loads its startup profile. |
| **Save Profile…** | **File only.** Saves the settings as a JSON file on your Mac. **Load Profile…** opens the file for editing. |
| **[Write Startup Profile…](#save-a-startup-profile)** | **Permanent.** Stores the settings on the controller. They load at every power-up until you replace them, even on another Mac or with the app closed. |

**On a Mac**, reconnecting resumes live pedal readings only. To reapply a saved file after power-off, manually select **Load Profile…** and then **Apply to Pedals**.

**On Windows**, 3DRap’s GGKit GUI 1.1.0 automatically sends its saved settings each time it connects, or its defaults if it has no valid saved profile.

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
2. Press each pedal to check its **Live** meter. The editable fields start with the app’s defaults, even when the pedals are using a permanent profile.
3. Use **Load Profile…** or enter your settings. Check all fields before applying or writing the profile.

## Save a startup profile

Version **1.3 build 4** successfully saved startup profiles and restarted multiple times on one **3DRap GGKit PCB001C (Rev C)** controller for **Logitech G923 pedals**, running **firmware 1.0.4**.

1. Click **Write Startup Profile…** with the intended draft open.
2. When prompted, unplug until the light goes out and reconnect to the same USB socket. Keep the cable connected through writing and verification. Once **Profile saved permanently** appears, you can unplug the pedals and close the app.

The pedals load the profile the next time they receive USB power, even with the app closed. To drive immediately, unplug until the light goes out and reconnect.

![Startup profile verification](screenshots/startup-profile.png)

## Feedback

More testing on matching controllers is welcome. [Share your results](https://github.com/giancarloerra/logitech-pedals-gg-mod-mac/issues/new) with your board revision, firmware and macOS version.

[MIT License](LICENSE)

---

Neither Logitech nor 3DRap officially supports or endorses this project. Use at your own risk.
