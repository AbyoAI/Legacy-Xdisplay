# XDisplay Lite

Use an old iPad (iOS 9.x, e.g. iPad 2 / 3) as a **third monitor** for Windows over USB.

* `host/`  - Windows program in Rust (small: ~430 KB, one dependency).
* `ios/`   - iPad app in plain Objective-C (no libraries).
* `prebuilt/` - ready-made `xdisplay-host.exe`, `XDisplayLite.ipa` (unsigned) and `XDisplayLite-jailbreak.ipa` (fake-signed).

```
Windows: virtual monitor -> capture -> JPEG --USB (usbmuxd)--> iPad: picture
Windows: mouse / keyboard / media keys  <----------------------- iPad: touch, trackpad, keys
```
No audio. It does not talk to the Splashtop app (own protocol, see `host/src/proto.rs`).

## Setup (Windows only, no Mac needed)

### 1. Apple USB driver
Install iTunes or the "Apple Devices" app (provides Apple Mobile Device Service). Plug the iPad in, unlock it, tap Trust.

### 2. Make the third monitor (extended mode)
Windows only extends onto real monitors, so add a *virtual* one with an Indirect Display Driver.
The open-source **"Virtual Display Driver"** (by MikeTheTech, with a "Virtual Driver Control" installer) is the usual choice:
download it only from its official GitHub releases page (there are many look-alike forks), install, then in
Settings > System > Display set the new monitor to **Extend** and drag it where you want it.
Set its resolution to **1024x768** or **1280x960** (same 4:3 shape as the iPad). Its docs warn to uninstall it
before big GPU-driver updates (a black screen can be fixed from Safe Mode). Third-party driver: your call.

### 3. Install the iPad app - it must be SIGNED first
iOS refuses unsigned apps. Installing `XDisplayLite.ipa` straight with `ideviceinstaller` fails with
`ApplicationVerificationFailed ... missing the application-identifier entitlement`. That is expected. Pick ONE:

* **Normal (not jailbroken) iPad:** use **Sideloadly** (Windows) with `prebuilt/XDisplayLite.ipa`. It signs the app with
  your Apple ID. Then on the iPad: Settings > General > Profiles / Device Management > trust your Apple ID.
  Free IDs expire after 7 days (reinstall). Check that your Sideloadly version supports iOS 9.
  (On Linux, AltServer-Linux can do the same job; support for iOS 9 is unverified.)
* **Jailbroken iPad with AppSync Unified installed:** use `prebuilt/XDisplayLite-jailbreak.ipa` (fake-signed, no Apple ID,
  does not expire), e.g. `ideviceinstaller -i XDisplayLite-jailbreak.ipa` or Filza on the iPad.

### 4. Run
1. Open **XDisplay Lite** on the iPad (keep it in the foreground).
2. Run `xdisplay-host.exe`. First time, check the picked monitor: `xdisplay-host.exe --list-monitors`.
   Default `--monitor auto` = the last non-primary monitor (your virtual one); use `--monitor N` to choose.
   `--monitor 0` mirrors your main screen instead. Other options: `--list` (iPads seen), `--fps`, `--quality`, `--port`.

## On the iPad
Bottom dock (**Hide** collapses it to a small **Menu** tab):
* **Mouse** - mode *Touch screen* (tap = click, drag = drag, two-finger tap = right click, two-finger drag = scroll)
  or *Trackpad* (moves the cursor over ALL your monitors; tap = click, tap-then-drag = drag); Left/Middle/Right buttons
  (hold to drag); scroll pad.
* **Keys** - full PC keyboard: F-keys, Esc, Tab, arrows, Home/End/PgUp/PgDn, Ins/Del, PrtSc. Ctrl/Alt/Shift/Win are
  sticky (tap = next key only, double-tap = lock) so Ctrl+C, Alt+Tab, Win+E work. **Lang** = Alt+Shift (switch Windows language).
  Held keys repeat.
* **Abc** - iOS system keyboard; types any language (including Arabic) directly, regardless of the PC layout.
* **Media** - Prev, Play/Pause, Next, Stop, Vol-/Vol+, Mute (act on the PC) plus a now-playing line.
* **Settings** - JPEG quality, FPS, resolution %, brightness, pointer speed, natural scrolling, **Power save**
  (brightness <= 25%, <= 15 fps, quality <= 50, resolution <= 75%) and **Blank when untouched** (Off/1/5/10 min).
* **Blank** - black screen at minimum brightness; the PC stops capturing and sending completely. Tap to wake.
Settings are remembered. The app restores your normal brightness when you leave it.

SHA-256 (see prebuilt/SHA256SUMS)

## Limits
* 32-bit iPad build only (iPad 2/3/4, mini 1 - everything that tops out at iOS 9/10). 64-bit iPads are not covered.
* JPEG over USB (not H.264); mouse cursor is not drawn in the picture; touch-to-mouse only (no multi-touch gestures to apps).
* The picture is the extended monitor only; Windows blocks injected input into admin windows unless the host runs as administrator.
* The iPad app accepts connections on port 7788 from any network, including Wi-Fi (anyone could receive what you type).
  Set `BIND_LOOPBACK_ONLY` to 1 at the top of `ios/XDisplay.m` and rebuild to restrict it to USB - untested whether USB still works.
* No system-tray UI on Windows; the host is a small console window.
