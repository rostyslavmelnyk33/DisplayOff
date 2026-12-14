<p align="center"><img src="docs/icon.png" width="128" alt="DisplayOff icon"></p>

<h1 align="center">DisplayOff</h1>

<p align="center">
A tiny macOS menu bar app that turns off your MacBook's screen while an external monitor is connected,<br>
and lets you arrange your displays without opening System Settings.
</p>

<p align="center">
<a href="https://github.com/rostyslavmelnyk33/DisplayOff/releases/latest/download/DisplayOff.dmg"><b>Download DisplayOff.dmg</b></a><br><br>
<a href="https://github.com/rostyslavmelnyk33/DisplayOff/releases"><img src="https://img.shields.io/github/downloads/rostyslavmelnyk33/DisplayOff/total?color=4A7DFF" alt="Downloads"></a>
<a href="LICENSE"><img src="https://img.shields.io/github/license/rostyslavmelnyk33/DisplayOff?color=665EFF" alt="License"></a>
</p>

<p align="center"><img src="docs/menu.png" width="280" alt="The DisplayOff menu: a switch for each display and tiles for arranging them"></p>

## What it does

- **Turns any display off with a switch.** The lid stays open, so you keep the built-in keyboard and trackpad.
- **Turns it back on by itself** a few seconds after the last external monitor is unplugged. The last working screen can't be turned off.
- **Gives the screen back when you close the lid**, so it lights up wherever you open the lid next, even after you unplug the monitor and walk away.
- **Arranges displays right in the menu.** Click the arrow, then drag a tile to where the screen is on your desk. Hold <kbd>⌥</kbd> or <kbd>⌘</kbd> to snap edges and centers into perfect alignment.
- **Touch Bar button.** Under the arrow, **Touch Bar Button** adds a Quick Action that turns the built-in screen on or off. Tap it in the Touch Bar, or give it a key combination.
- **Launches at login** if you want it to.

Free, no account, no tracking, no network access.

## Requirements

- A Mac with Apple silicon (M1 or later)
- macOS 13 Ventura or later

## Install

**With the disk image**

1. Download [DisplayOff.dmg](https://github.com/rostyslavmelnyk33/DisplayOff/releases/latest/download/DisplayOff.dmg), open it and drag DisplayOff to Applications.
2. Open DisplayOff. macOS will block it the first time, because the app isn't notarized by Apple (that needs a paid developer account).
3. Go to **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway**. You only need to do this once.

**With Homebrew**

```sh
brew tap rostyslavmelnyk33/displayoff https://github.com/rostyslavmelnyk33/DisplayOff
brew install --cask rostyslavmelnyk33/displayoff/displayoff
```

Then open DisplayOff and allow it once, as in steps 2 and 3 above. `brew upgrade` installs new versions.

**With a script**

```sh
curl -fsSL https://raw.githubusercontent.com/rostyslavmelnyk33/DisplayOff/main/install.sh | bash
```

This [script](install.sh) downloads the same disk image and copies the app to Applications.

**From source**

```sh
git clone https://github.com/rostyslavmelnyk33/DisplayOff.git
cd DisplayOff
scripts/build.sh
open build/DisplayOff.app
```

The app has no window. Look for the laptop icon in the menu bar.

## Touch Bar and keyboard shortcut

1. Open the menu, click the arrow, then **Touch Bar Button**. This adds a Quick Action called *Toggle Built-in Display*.
2. In **System Settings → Keyboard → Touch Bar Settings**, click **Customize Control Strip** and drag the **Quick Actions** button into the Touch Bar.
3. Tap **Quick Actions**, then **Toggle Built-in Display**.

If it isn't listed, turn it on in **Privacy & Security → Extensions → Touch Bar**. To use a key combination instead, set one in **Keyboard Shortcuts → Services → General**.

## Commands

DisplayOff also takes commands as links, so Shortcuts, Raycast, Alfred or a script can use it:

```sh
open -g displayoff://toggle   # built-in screen on or off
open -g displayoff://on
open -g displayoff://off
open -g displayoff://all-on   # every display on
```

## If the screen stays black

The app checks every second that at least one screen works, and a separate guard process turns the displays back on if the app crashes. If something still goes wrong:

1. Plug the external monitor back in and turn the built-in display on from the menu.
2. Close the lid for a few seconds and open it again.
3. Restart the Mac.

The app records what it did in the system log. If the screen stayed black, run this in Terminal and include the output when you [open an issue](https://github.com/rostyslavmelnyk33/DisplayOff/issues):

```sh
log show --last 2h --predicate 'subsystem == "local.displayoff"'
```

## How it works

macOS has no public way to turn a single display off, so DisplayOff uses the private function `CGSConfigureDisplayEnabled`. A future macOS update may break it. Arranging displays uses the public `CGConfigureDisplayOrigin`.

The app is about a thousand lines of Objective-C with no dependencies. The logic lives in [`core.h`](Sources/core.h) and [`arrange.h`](Sources/arrange.h), and `tests/run.sh` checks it against a simulated set of displays.

## Uninstall

Turn off **Launch at Login** (under the arrow in the menu), quit the app and move it to the Trash. If you used Homebrew, run `brew uninstall --cask displayoff` instead of moving it to the Trash.

## Thanks

[displayplacer](https://github.com/jakehilborn/displayplacer) and [blackoutd](https://github.com/toobuntu/blackoutd) document how macOS behaves when displays are turned off.

## License

[MIT](LICENSE). Made by rs.
