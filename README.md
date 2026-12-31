# SideGlass

Uses a Windows laptop as a second screen for a Mac, over Wi-Fi.

**Status:** early version, not yet tried on many Macs or laptops.

## Set up (once)

**Mac** (macOS 13 or newer). Open Terminal and paste this:

```bash
git clone https://github.com/SaiHiraanS-design/SideGlass.git
cd SideGlass
bash mac/build.command
```

If your Mac offers to install Apple's Command Line Tools, accept, wait for it to finish, then run the commands again (skip the first one if the SideGlass folder is already there).

The app is built on your own Mac, so macOS normally has no downloaded app to warn about. When asked, allow Screen Recording and Local Network, then quit SideGlass and open it again from the Applications folder inside your home folder.

**Windows laptop** (needs Microsoft Edge or Chrome)
1. Download `windows/SideGlass.exe` from this page and open it. It is not signed, so Windows may show a warning: choose More info, then Run anyway. Or build it yourself, as shown at the end.
2. Type the 12-character code from the Mac. Next time it connects by itself.

**Update:** run `git pull` and `bash mac/build.command` in the SideGlass folder, then allow Screen Recording again. Download the new `SideGlass.exe` too.

Drag Mac windows onto the laptop. Set which side it sits on in System Settings > Displays.
Move the mouse on the laptop to see the delay, or to exit.

- **Everything too small or too big?** Change Text size in the SideGlass window on the Mac. Large is the sharpest on a 2560-pixel-wide or bigger laptop screen.
- **Lock the laptop:** press **L** on its keyboard. The Windows key, Alt+Tab, Alt+F4 and touchpad swipes then can't take you away from the Mac's screen. Hold **L** for a second to unlock. Holding Esc also unlocks.

## Getting the lowest delay

- Use 5 GHz or 6 GHz Wi-Fi, with both computers near the router. 2.4 GHz will stutter.
- Best on Wi-Fi: turn on Mobile hotspot (5 GHz) on the Windows laptop and join it from the Mac, so there is no router in between.
- If the picture hitches every second or so, turn off AirDrop and AirPlay Receiver on the Mac.
- 120 frames per second cuts delay a little more, but a fanless Mac will run warmer.

## If it doesn't connect

- **The Mac isn't listed:** choose "Type an address instead" and enter the address shown on the Mac. College and office Wi-Fi often blocks computers from seeing each other; use the hotspot instead.
- **Connects but no picture:** check Screen Recording permission on the Mac. After rebuilding the app, macOS asks for it again.
- **Build failed:** the reason is in `mac/build.log`.

## How it works

    Extra screen -> capture -> H.264 chip -> encrypted Wi-Fi -> H.264 chip -> laptop screen
         Mac          Mac         Mac                            laptop

The cursor does not travel in the video. The Mac sends its position 120 times a second and the laptop draws it.

The laptop confirms every frame it shows. The Mac allows only 3 unconfirmed frames (5 at 120 fps) and skips
the rest, so delay cannot pile up. When Wi-Fi slows it sends less, but never below a quality limit that keeps text readable: it skips frames instead. It also sharpens the picture when the screen is still.

While locked, SideGlass looks at key presses on the laptop only to block the shortcuts above. It doesn't store or send them.

The connection uses X25519 keys combined with your code, and AES-256-GCM. Nothing goes through the internet.
macOS has no public way to add a screen, so SideGlass uses the private `CGVirtualDisplay` classes; a macOS update could break that.

Rebuild the Windows program (Go 1.24+), from `windows/source`:

    go build -ldflags "-s -w -H windowsgui" -o ../SideGlass.exe .
