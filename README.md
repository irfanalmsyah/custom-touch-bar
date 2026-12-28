# Custom Touch Bar

A personal Touch Bar display for macOS. It shows the current Spotify song: cover, title, artist, album, year, timed lyrics and progress.

## Build and test

```bash
./build.sh
"./Custom Touch Bar.app/Contents/MacOS/CustomTouchBar" --test
```

The test needs internet access.

## Install

```bash
launchctl bootout gui/$(id -u)/local.customtouchbar
ditto "Custom Touch Bar.app" ~/Applications/"Custom Touch Bar.app"
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.customtouchbar.plist
```

Load the login entry again after each new build. macOS ties it to one build and can block a different one.

macOS can ask for Spotify access again after each new build.

The login entry is `~/Library/LaunchAgents/local.customtouchbar.plist`. On a new Mac, create it with the label `local.customtouchbar`, `RunAtLoad` set to true, and the full path of `CustomTouchBar` inside the app. Then load it:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.customtouchbar.plist
```

## Use

Tap the display to show the normal Touch Bar for 5 seconds.

## Settings

Show lyrics 0.3 seconds earlier. Use a negative number to show them later:

```bash
defaults write local.customtouchbar offset -float 0.3
```

## Limits

- macOS stops drawing the Touch Bar after 75 seconds without input. No app setting changes this.
- The app uses private Apple functions, so a macOS update can break it.
- Lyrics come from [LRCLIB](https://lrclib.net). The year comes from Spotify's public embed page.
