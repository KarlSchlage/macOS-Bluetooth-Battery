# Bluetooth Battery

<img src="icon/AppIcon.png" width="128" alt="">

A menu bar app for the batteries in your Bluetooth accessories: AirPods, keyboards, mice, trackpads, game controllers.

The menu bar shows a small symbol for the device and its charge, for example ⌨︎ `40 %`:

- By default it's the device with the **lowest charge**.
- If that device is charging (AirPods in their case, a keyboard on its cable), it moves on to the next lowest.
- If everything is charging, it shows the lowest one with a ⚡︎.
- At the level where macOS itself warns (usually 20 %), the number turns red.

Click it to see every connected device that reports a battery, lowest first:

- Each device has its symbol, its charge, and under its name the time left: **Charging · full in about 40 min**, **About 3 h of use left** or **About 12 days left**. While it's still learning how fast a device drains, it says **Estimating time left…**; slow-draining keyboards and mice can take a few days of use.
- AirPods show each earbud and the case: `L 34 % · R 41 % · Case 56 %`
- The device shown in the menu bar is marked. **Click a device** to keep it in the menu bar instead of the lowest one (it gets a pin); click it again, or choose **Show Lowest Charge in Menu Bar**, to go back.
- **Open at Login** is on from the first launch; untick it in the menu.

## Updates

From version 1.2, Bluetooth Battery checks GitHub once a day for a new release. It never interrupts you: a new version shows up as **Install Bluetooth Battery X…** at the bottom of its menu, with a badge, and a small dot next to the percentage in the menu bar. Choose it to see what's new, then **Install and Relaunch**: it downloads the new version, checks it, replaces itself and restarts. To check yourself, choose **Check for Updates…**. To stop the daily check, untick **Check for Updates Automatically**.

If you have 1.0 or 1.1, download 1.2 once by hand. Updates are automatic after that.

## Install

1. **[Download Bluetooth-Battery.dmg](https://github.com/KarlSchlage/macOS-Bluetooth-Battery/releases/latest/download/Bluetooth-Battery.dmg)** (or see [all releases](https://github.com/KarlSchlage/macOS-Bluetooth-Battery/releases))
2. Open it and drag **Bluetooth Battery** onto **Applications**.
3. Open Bluetooth Battery from Applications. The first time, macOS may say it can't verify the app (it isn't from the App Store): go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**. You only do this once.

It starts automatically at login; untick **Open at Login** in its menu to stop that. Needs macOS 13 or later.

Tip: hold ⌘ and drag the icon to move it.

## How the time left works

macOS doesn't estimate time left for accessories, so Bluetooth Battery learns it. Every minute it notes each device's level, and from the moments the level drops it works out how fast that device drains.

- Only **use time** counts: time while the Mac is awake and the device is connected. A night asleep or a week in a drawer doesn't make a mouse look like it lasts forever.
- Short times are shown as use time (*About 3 h of use left*). Longer ones are turned into days at your usual use, from how much of the day the device has been in use (*About 12 days left*).
- It needs a drop of at least 2 % and half an hour of use before it guesses. A slow-draining mouse can take a day or two before it shows a time.
- A charge, or a level that goes up, starts the learning over.
- While charging it uses macOS's own time to full when the device reports one, otherwise how fast the level rises.

## Where the levels come from

macOS keeps every Bluetooth accessory that reports a battery as a power source, the same list `pmset -g accps` prints. Bluetooth Battery reads that list through IOKit.

Some headsets, such as the Yealink BH76, are connected for audio but never send their level to macOS that way. Many of them offer the standard Battery service over Bluetooth LE as well, so for a connected device that macOS has no level for, Bluetooth Battery looks for it over Bluetooth LE and reads it there. It only does this for your own connected headsets and headphones, recognised by name or by their Bluetooth address, never other people's devices, and never a keyboard, mouse or other input device. This is why it asks for Bluetooth access the first time; say no, and everything else still works. Such headsets don't say whether they're charging.

Devices that report a battery neither way can't be shown.

## Build it yourself

Needs Apple's developer tools (`xcode-select --install`). Then:

```bash
./build.sh                 # build, install to ~/Applications and start
./build.sh --no-install    # just build into build/
./make-dmg.sh              # build dist/Bluetooth-Battery.dmg
```

To see what the app sees from a terminal:

```bash
~/Applications/"Bluetooth Battery.app"/Contents/MacOS/BluetoothBattery --dump
```
