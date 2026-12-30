# Coffee for Switchblade

Keep your Mac awake from [Switchblade](https://anoma.ly/switchblade/). It has the same commands as [Coffee for Raycast](https://www.raycast.com/mooxl/coffee).

| Command | What it does |
| --- | --- |
| Caffeinate | Keeps your Mac awake until you stop it |
| Decaffeinate | Lets your Mac sleep again |
| Toggle Caffeinate | Switches between the two |
| Caffeinate for ... | Type `1h 30m` after Tab, or press Return for hours, minutes and seconds |
| Caffeinate Until | Type `5pm` or `17:30` after Tab, or press Return to choose a day too |
| Caffeinate While | Stays awake while an app is running |
| Schedule Caffeination | Type `weekdays 9:00 to 17:00`, then pause, resume or delete it from the list |
| Caffeinate Status | Shows what Coffee is doing |
| Caffeinate Status Menu Bar | Shows or hides the menu bar item |
| Show Sleep Blockers | Lists what keeps your Mac awake, and can stop it |

There is also a **Caffeination Status** widget. Sleep options, the battery limit and automatic starts are in the menu bar item.

## Install

You need macOS 15 or later, Switchblade in `/Applications` and Apple's command line tools.

```sh
git clone https://github.com/lassejlv/switchblade-coffee
cd switchblade-coffee
./install.sh
```

This builds the helper on your Mac, asks you to approve the plugin's permissions, and opens the helper now and at every login. Run it again to update. To remove everything, run `./uninstall.sh`; add `--purge` to delete your schedules and settings too.

## How it works

Switchblade plugins are sandboxed. They can't keep a Mac awake, run in the background or add a menu bar item, so there are two parts:

- `plugin/` is the Switchblade plugin, written in Blood. It draws the lists and forms.
- `helper/` is a small menu bar app, written in Swift. It holds the macOS power assertions that `caffeinate` uses, and runs the schedules.

The plugin talks to the helper at `127.0.0.1:47391`, which other computers can't reach. The helper refuses requests from web pages. Other programs on your Mac can call it.

If the helper isn't open, running a command opens it. If it crashes, macOS restarts it and your session continues.

## Differences from the Raycast version

- **Allow screen saver**, the menu bar icon styles and the AI tools aren't included.
- Schedules must end on the day they start. A schedule that crosses midnight is refused; add one for each day.

## Develop

```sh
# Test the parsing and schedule rules
swiftc -swift-version 5 -parse-as-library helper/Core.swift helper/Tests/CoreTests.swift -o /tmp/coffee-tests && /tmp/coffee-tests

# Rebuild plugin/plugin.wasm, from a clone of github.com/anomalyco/switchblade (needs wasm-ld)
bash scripts/build-plugin.sh /path/to/switchblade-coffee/plugin
```

The commands, time parsing and sleep blocker rules are adapted from [Coffee](https://github.com/raycast/extensions/tree/main/extensions/coffee) by Max Schmidt, used under the MIT license in [THIRD-PARTY.md](THIRD-PARTY.md).
