# EchoBar

A small Mac menu bar app for your Amazon Echo speakers. It signs in to Amazon by itself, so you don't need Home Assistant, Xcode or anything else.

- A volume slider for every Echo and every speaker group (a group slider sets all its speakers to the same level)
- "All speakers" − / + to turn everything down or up together
- Play / pause, next and previous, with the song, artist and album art
- An "Ask Alexa" box: type anything you'd say to Alexa ("play Arijit Singh", "play my Discover Weekly") and pick a speaker or group

Adding a song to the queue isn't possible: Alexa itself has no "play next" or "add to queue".

## Install

1. Open `EchoBar.dmg` and drag EchoBar into Applications.
2. Open EchoBar from Applications. Because it isn't signed by an Apple-registered developer, macOS will block it the first time.
3. Open System Settings > Privacy & Security, scroll down to the message about EchoBar and click **Open Anyway**, then confirm.
4. A speaker icon appears in the menu bar. Click it, pick your Amazon site (India is the default) and click **Sign in with Amazon**.
5. Sign in on Amazon's own page in the window that opens, including any code Amazon asks for. The window closes by itself when you're done.

EchoBar keeps only a sign-in token, in your Mac's Keychain. It never sees or stores your password. It appears in your Amazon account's device list as "<your name>'s EchoBar"; removing it there, or choosing Sign out in EchoBar, ends its access.

To start EchoBar when you log in: System Settings > General > Login Items > add EchoBar.

## If something goes wrong

- **"Amazon asked EchoBar to sign in again"**: sign in again from the menu.
- **A speaker doesn't change volume**: check it's online in the Alexa app.
- **Nothing shows as playing**: Amazon only reports what's playing on speakers that are currently playing music.
- **After an update, EchoBar asks you to sign in again**: expected; each new build gets a new signature, so the Keychain treats it as a new app.

EchoBar uses the same private web endpoints as the Alexa app and the open-source Home Assistant Alexa integration. Amazon can change them without notice, which can break EchoBar until it's updated.

## Building it yourself

On a Mac with Xcode installed, `./Packaging/make-dmg.sh` builds `dist/EchoBar.dmg`. Each push to `main` also builds it on GitHub and attaches it to the "latest" release.

## Icons

`Packaging/Icon` holds the EchoBar logo: `EchoBar.svg` (app icon) and `EchoBar-MenuBar.svg`
(menu bar). `render-icons.py` turns them into the PNGs and `AppIcon.iconset` checked in
beside them; the build turns the iconset into `AppIcon.icns`. The menu bar image is a
template image, so macOS draws it black or white to match light and dark menu bars.
