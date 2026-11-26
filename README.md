<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="assets/banner-dark-still.svg">
    <source media="(prefers-reduced-motion: reduce)" srcset="assets/banner-light-still.svg">
    <source media="(prefers-color-scheme: dark)" srcset="assets/banner-dark.svg">
    <img src="assets/banner-light.svg" width="100%" alt="pocketcam: an iPhone sends its camera and microphone over Wi-Fi to a Mac, where a call shows the picture">
  </picture>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/runs_on-iOS_16+_%7C_macOS_14+-3FD3B0?style=flat-square&labelColor=0A1130" alt="runs on iOS 16 and macOS 14 or newer">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-8F98BD?style=flat-square&labelColor=0A1130" alt="MIT license"></a>
</p>

<p align="center">Your iPhone as the camera and the microphone of your Mac, over your own Wi-Fi. Meet, Zoom, FaceTime and every other app see a normal camera and a normal microphone. No account, no cloud, no subscription.</p>

<br>

## Do you need this?

Probably not. If your iPhone and your Mac are signed in to **the same Apple Account**, macOS already does this better: [Continuity Camera](https://support.apple.com/102546) turns the iPhone into a webcam and a microphone with no setup at all. Use that.

pocketcam is for when Continuity Camera is not an option:

| Situation | Continuity Camera | pocketcam |
|---|:---:|:---:|
| iPhone and Mac on the same Apple Account | ✓ | ✓ |
| iPhone on your private account, Mac on a work account | ✗ | ✓ |
| iPhone 8, 8 Plus or X (Continuity Camera needs an XR or newer) | ✗ | ✓ |
| You want to read and change every line that touches your camera | ✗ | ✓ |

It was written for the second row: a personal iPhone and a Mac that lives on another Apple Account. It ran in daily calls in that setup, on a Mac mini with macOS 26, SinkCam and BlackHole 2ch. This repository is that code, cleaned up and renamed.

## What you get

| Part | Where | What it does |
|---|---|---|
| **Pocketcam** app | iPhone | camera (back, ultra wide or front) as H.264 at 1920×1080, microphone as 48 kHz mono, one Start button |
| `camera-bridge` | Mac | decodes the video and feeds it into a virtual camera |
| `mic-bridge` | Mac | plays the audio into a virtual microphone |
| `mirror` | Mac | a floating mirror window of the iPhone camera, Space saves a snapshot |

The iPhone finds the Mac through Bonjour. Nothing to type, no IP addresses.

## Install

Three things must be in place before the first call. pocketcam ships the code for the first one and installs the third; the second is a separate open source project you build once.

| | What | Where | How to get it |
|---|---|---|---|
| 1 | **Pocketcam** app | iPhone | step 1 below, from this repository |
| 2 | **SinkCam** camera extension, installed and allowed | Mac | step 2 below ([Halle/SinkCam](https://github.com/Halle/SinkCam), MIT) |
| 3 | a **virtual microphone**: Pocketcam Mic or BlackHole 2ch | Mac | step 3 below, `./install-mic.sh` |

Then check the Mac:

```bash
./check.sh
```

It marks each part ✓ or ✗ and says how to fix what is missing. `./start.sh` runs the same check first and stops with that message instead of starting into nothing.

You need Xcode on the Mac and the iPhone on the same Wi-Fi as the Mac.

**1. The iPhone app**

```bash
git clone https://github.com/nkovalcin/pocketcam.git
cd pocketcam/ios && brew install xcodegen && xcodegen
open Pocketcam.xcodeproj
```

In Xcode pick your team under *Signing & Capabilities*, change the bundle identifier to something of your own (for example `com.yourname.pocketcam`) and run it on your iPhone. A free Apple Account is enough to put it on your own phone.

**2. The virtual camera**

macOS lets only a camera extension appear as a camera in other apps. pocketcam does not ship its own: it feeds [SinkCam](https://github.com/Halle/SinkCam) by Halle Winkler (MIT), a small CMIO camera extension with exactly the sink stream this needs.

```bash
git clone https://github.com/Halle/SinkCam.git
open SinkCam/SinkCam.xcodeproj
```

Follow its README: set your own team and identifiers, build, copy `SinkCam.app` to `/Applications`, open it, click *Install* and allow it in *System Settings → General → Login Items & Extensions → Camera Extensions*.

A camera extension has to be signed. With a paid Apple Developer membership that is all. Without one, macOS loads it only after you turn off System Integrity Protection and run `systemextensionsctl developer on`, which is your call to make on your own machine.

SinkCam is 1280×720 out of the box. For 1080p set `outputWidth = 1920` and `outputHeight = 1080` in `Extension/Shared.swift` before you build it. `camera-bridge` reads the size from the extension, so both work.

**3. The virtual microphone**

```bash
./install-mic.sh
```

It downloads [BlackHole](https://github.com/ExistentialAudio/BlackHole) (GPL-3.0) from its own repository, builds it under the name **Pocketcam Mic** with the build flags BlackHole documents for this, and installs it into `/Library/Audio/Plug-Ins/HAL`. It asks for your password once. Nothing from BlackHole is stored here. A stock BlackHole 2ch works too: `bin/mic-bridge --device "BlackHole"`.

**4. The Mac tools**

```bash
./build.sh
```

Three small binaries in `bin/`, built with `swiftc`, no Xcode project needed.

## Use

```bash
./start.sh
```

Tap **Start** on the iPhone. The two dots turn green when the Mac answers. In your call app pick **SinkCam** as the camera and **Pocketcam Mic** as the microphone.

| Command | What it does |
|---|---|
| `./check.sh` | is the camera extension and the virtual microphone in place |
| `./start.sh` | camera and microphone together, Ctrl-C stops both |
| `./start.sh camera` or `./start.sh mic` | only one of them |
| `bin/camera-bridge --camera "My Cam"` | a camera extension under another name |
| `bin/mic-bridge --device "BlackHole"` | another loopback device |
| `bin/mirror` | look at yourself without opening a call |

The first time, macOS asks whether Terminal may find devices on the local network. Allow it, or the iPhone never finds the Mac.

**On the iPhone.** The picture follows how you hold the phone and stays upright, held upright it gets black bars at the sides. Pick the lens and the bitrate (6, 10 or 16 Mbps) while streaming. The phone stays awake while it streams.

## How it works

1. **Discovery.** The Mac announces `_pocketcam._udp` and `_pocketmic._udp` over Bonjour, the iPhone browses for them and opens a UDP flow to the first Mac it sees.
2. **Video.** AVFoundation captures 1080p, the frame is letterboxed to 1920×1080 landscape and encoded by VideoToolbox as low latency H.264 baseline, a key frame every second. Each frame goes out in packets of at most 1208 bytes: 4 bytes frame number, 2 bytes fragment index, 2 bytes fragment count, then the data. SPS and PPS travel with every key frame, so the Mac can join at any time.
3. **Into the camera.** `camera-bridge` puts the fragments back together, drops frames that lost a packet, decodes straight into BGRA at the size of the extension and enqueues the frames into SinkCam's sink stream. SinkCam passes them on to its normal camera stream.
4. **Audio.** The iPhone uses its built-in bottom microphone in video recording mode (not the phone call mode, whose noise gate cuts your voice at a distance), adds 4× gain for a phone standing half a metre away and sends 16 bit mono at 48 kHz. `mic-bridge` keeps one second in a ring buffer and plays it into the loopback device.
5. **Staying alive.** Bluetooth headphones, a phone call or Siri can stop audio silently on both sides. The iPhone app and `mic-bridge` watch for that every second and restart the audio engine, the iPhone shows a red bar meanwhile.

<details>
<summary><b>Limits</b></summary>
<br>

- **Not encrypted.** Video and audio cross your Wi-Fi as plain UDP. Use it on a network you trust.
- **Anyone on the network can send to the bridges**, and any app that knows about SinkCam's sink stream can write into it. SinkCam's README explains how to lock the sink to one client.
- **Wi-Fi only**, no USB. A busy network shows as dropped frames, not as growing delay: frames that lose a packet are skipped and the audio buffer never grows beyond one second.
- The iPhone app must stay in the foreground for the camera. The microphone keeps running in the background.
- The Mac tools are command line programs. There is no menu bar app.

</details>

<details>
<summary><b>Similar projects</b></summary>
<br>

| Project | What it is |
|---|---|
| [Continuity Camera](https://support.apple.com/102546) | built into macOS and iOS, needs the same Apple Account |
| [SinkCam](https://github.com/Halle/SinkCam) | open source CMIO camera extension with a sink stream, the camera half of this repository runs on it |
| [LemurCam](https://github.com/steelbrain/LemurCam) | open source, IP cameras as macOS webcams |
| [AndroidMic](https://github.com/teamclouday/AndroidMic) | open source, an Android phone as a desktop microphone (no iPhone version) |
| Camo, Iriun, Webcam Plus | closed source iPhone webcam apps for the Mac, more polished, some paid |

At the time of writing I did not find an open source project that does both the camera and the microphone of an iPhone for a Mac over Wi-Fi. If you know one, open an issue and it goes into this table.

</details>

<details>
<summary><b>Uninstall, development</b></summary>
<br>

```bash
./install-mic.sh --uninstall
```

Remove SinkCam by deleting `/Applications/SinkCam.app`, macOS asks to remove its extension. Delete the app from the iPhone as any other app.

Build everything the way the CI does:

```bash
./build.sh
cd ios && xcodegen && xcodebuild -scheme Pocketcam -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

The banner is drawn by [`assets/make-banner.py`](assets/make-banner.py), the app icon is [`assets/icon.svg`](assets/icon.svg).

</details>

<br>

```
      ┌───────┐          ·  ·  ·  ·  ·          ┌──────────────┐
      │   ◉   │   ))) ·  ·  ·  ·  ·  ·  · )))   │      ◯       │
      │       │          ·  ·  ·  ·  ·          │     ███      │
      └───────┘                                 └──────────────┘
  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  Norbert Kovalčín
  nkovalcin.com
```

If it got you into a call today, a star helps other people find it. Ideas and bugs go to [issues](https://github.com/nkovalcin/pocketcam/issues).

I build small, exact tools like this one for people and companies. To have one built, write to [mail@nkovalcin.com](mailto:mail@nkovalcin.com).
