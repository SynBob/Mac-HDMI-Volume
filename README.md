<img src="docs/icon.png" width="128" alt="HDMI Volume app icon">

# HDMI Volume for Mac

Control HDMI, DisplayPort and TV volume on a Mac with your keyboard's volume keys and a menu bar slider. It also has mute, left/right balance, a night mode that cuts bass, a compressor and limiter that even out loud and quiet parts, and a black screen for when you only want the sound.

When a Mac plays sound through a TV or monitor, macOS often greys out the volume slider and the volume keys stop working. This small menu bar app brings them back by adjusting the sound in software, as Windows and Linux do. It needs macOS 14.2 or later and installs no drivers.

<img src="docs/volume-bar.png" width="343" alt="On-screen HDMI volume bar on a Mac">

<img src="docs/even-out-volume.png" width="302" alt="HDMI Volume menu on a Mac, with volume and balance sliders, Night Mode cutting below 100 Hz, and Even Out Volume at 50% strength">

It helps if:

- the Mac volume slider is greyed out over HDMI or DisplayPort
- the volume keys don't work with a TV or external monitor
- the TV sends sound to a DAC, receiver or soundbar at a fixed level, for example over optical

## Install

In Terminal:

    git clone https://github.com/SynBob/Mac-HDMI-Volume.git
    cd Mac-HDMI-Volume
    bash install.sh

It needs Apple's Command Line Tools (`xcode-select --install`). The installer asks who the app is for:

- **Just me** puts it in `~/Applications` and needs no password.
- **All users** puts it in `/Applications` and asks for an admin password. Each person opens it and allows the permission in their own account.

To skip the question, use `bash install.sh --user` or `bash install.sh --all`.

macOS asks for one permission, **System Audio Recording**. It lets the app read the sound going to the display so it can turn it down. The prompt may wait until something plays.

The volume keys need no permission.

## Use

- **Click** the menu bar icon for the full menu, or **right-click** for just the volume, Night Mode and Even Out Volume. **Option-click** switches Night Mode on or off with the cutoff you last chose.
- Volume keys move in 16 steps. Hold Shift+Option for quarter steps.
- **Night Mode** cuts bass, the part that travels through walls. Turn it on to show a slider for the cutoff, from 40 to 300 Hz. It starts at 120 Hz. While it's on, a small moon joins the speaker in the menu bar icon. Well above the cutoff, the sound is unchanged.
- **Night Mode Schedule** switches Night Mode on and off at times you choose. If you switch it by hand, that lasts until the next scheduled time. **Even Out Volume Too** brings that on with it, and turns it off again in the morning unless you had it on already.

  <img src="docs/menu.png" width="537" alt="Night Mode Schedule open in the menu, turning on at 10:00 PM and off at 7:00 AM, with Even Out Volume too">

- **Even Out Volume** makes quiet parts louder and loud parts quieter, so you can hear speech without reaching for the volume when the action starts. Windows calls this Loudness Equalization. Turn it on to show a slider for the strength; 0% changes nothing. It is off to begin with.
- **Sound Delay** plays the sound up to 300 ms later, for when it comes before the picture. It can't help if the sound is already late. Each display remembers its own delay, and the volume keys still act at once.
- **Also Play On** adds a second output, such as a USB DAC or another display. The volume keys, mute, Night Mode and Even Out Volume then work on both.
  - It has its own level and delay. TVs tend to run a little late, so delay the other one until you hear a single sound.
  - Play the same sound on both, or left on one and right on the other, for two displays side by side.
  - It can join and drop out by itself at times you choose, such as playing by day and leaving only the TV at night. Add or drop it by hand and the schedule waits for its next time; click the schedule to go back to it at once.
  - It starts quiet, runs at the display's sample rate, and drops out by itself if you unplug it. Devices with a microphone and AirPlay speakers can't be added.
- **Black Screen** turns a display black while its sound keeps playing, for a TV that only has to be on to pass the audio along. On an OLED, black pixels are off, so it reduces the risk of burn-in. Choose the display from the list; the one playing the sound comes first. Your other displays keep working, so extend the desktop rather than mirroring it. Click the black display to bring it back. If every display is black, any key works too. Displays won't go to sleep by themselves while one is black. If you put the Mac to sleep, the picture returns when it wakes.
- **Hide macOS Volume Bar** stops macOS showing its own bar as well. It only applies while the app is controlling a display; other outputs work as usual.
- Choose where the on-screen bar appears under **Volume Bar Position** in the menu:

  <img src="docs/bar-position.png" width="485" alt="Volume Bar Position submenu with six places to choose from">

- Each display remembers its own level. A new display starts at 50%.
- The Balance slider shifts sound left or right by turning the other side down. It snaps to the centre and is saved for each display. In surround it moves the front, side and back pairs, and leaves the centre and subwoofer alone.
- The app only acts when the current output is HDMI or DisplayPort and has no volume control of its own. Other outputs, such as a USB DAC, are left alone.
- Quitting returns the display to full volume, so turn the TV or monitor down first.

## Questions

**Why can't my Mac control the volume over HDMI?**
HDMI and DisplayPort outputs usually don't report a volume control to macOS, so it disables the slider instead of scaling the sound itself.

**Does it change the TV's own volume?**
No. It lowers the sound before it leaves the Mac, so it works even if the TV ignores volume commands. The TV remote still works separately.

**Does it lower the sound quality?**
Not audibly. It doesn't resample. At 100%, with the balance centred and Night Mode and Even Out Volume off, the samples aren't changed. Turning down in software uses up some bit depth, so choose a 24-bit format for the display in Audio MIDI Setup if there is one.

**Can it cut the bass at night?**
Yes. Option-click the menu bar icon to switch Night Mode on, and again to switch it off. It lowers bass only.

**Can it make speech easier to hear in films?**
Yes. Turn on **Even Out Volume**. At the middle strength, quiet speech comes up by as much as 10 dB and loud scenes come down. It leaves near-silence alone, so it doesn't lift hiss. Music loses some of its punch, so you may want it off for that. It adds 1.5 ms of delay, too little to notice.

**Can I use a TV for sound only, with the picture off?**
Yes. Open **Black Screen** in the menu and choose the TV. It stays on and keeps playing, and you can carry on working on another display. An OLED or mini-LED TV goes fully or almost fully dark; an ordinary LCD may still glow a little.

<img src="docs/black-screen.png" width="549" alt="Black Screen submenu listing the TV that is playing audio">

**Does it affect other devices on the same TV?**
No. It only changes sound from the Mac, so volume, balance and Night Mode don't apply to a game console, streaming box or anything else plugged into the TV. Other devices may sound louder, so turn your speakers down before you switch over.

**Why is there a purple dot in my menu bar?**
macOS shows it whenever an app reads the system's sound, which HDMI Volume has to do to turn it down. Nothing is recorded, saved or sent. To see which app the dot is for, open Control Center.

**Does it work with a USB DAC?**
It leaves USB audio devices alone. A DAC connected through the TV is controlled, because the Mac sees the TV as the output.

## How it works

macOS offers no volume control for these outputs. The app uses a Core Audio process tap to capture and mute the sound going to the display, scales it, and plays it to the same display through a private aggregate device. There is no driver or kernel extension, and nothing is recorded.

## Limits

- Only one app can have the volume keys. If another app, such as BetterDisplay, is using them, the menu says so, and this app takes them back once they are free. In BetterDisplay, turn off **Listen to native audio keys** and remove **Software Audio** for the same display.
- Encoded surround (Dolby/DTS passthrough) can't be scaled.
- Run only one app of this type at a time; two taps on one display can block each other.
- Rebuilding changes the app's signature, so macOS asks for the permission again.
- Some copy-protected audio can't be captured and may play at full volume.
- Sound is delayed slightly by the audio buffer. See Tuning.

## Tuning

A larger buffer lets the processor rest more, and a smaller one reduces audio delay. The default is 2048 frames at 48 kHz, about 43 ms, and it scales up with higher sample rates. After changing a setting, choose **Restart Audio** in the menu.

    defaults write local.hdmivolume bufferFrames -int 1024
    defaults write local.hdmivolume driftCorrection -bool true    # only if you hear regular clicks
    defaults delete local.hdmivolume bufferFrames                 # back to the default

## Troubleshooting

If sound stops, choose **Restart Audio** in the menu. If that doesn't help, quit the app with your speakers turned down. To see what the app did in the last hour:

    log show --last 1h --predicate 'process == "HDMIVolume" AND eventMessage BEGINSWITH "HDMI Volume:"'

To hide the macOS volume bar, the app temporarily remaps the volume keys to F18, F19 and F20, and undoes it when you quit or switch output. If the app crashes and the keys stop working, reopen it, or restart the Mac.

## Remove

    bash install.sh uninstall

## Files

`main.m` is the app, `hv_dsp.h` is the audio math, `AppIcon.icns` is the icon, and `install.sh` builds and installs.

## Licence

MIT, see `LICENSE`. The Core Audio setup draws on [MonitorKeys](https://github.com/mevlut-geredeli/MonitorKeys), also MIT; its notice is in `THIRD_PARTY_NOTICES.md`.
