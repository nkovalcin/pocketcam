# Changelog

## 1.0.0 (2026-11-26)

- iPhone app: camera as H.264 1080p and microphone as 48 kHz mono over Wi-Fi, one Start button
- Back, ultra wide and front lens, bitrate 6, 10 or 16 Mbps, both switchable while streaming
- Picture follows how the phone is held, sharper in motion (exposure capped at 1/125 s)
- Mac: `camera-bridge` into a CMIO camera extension with a sink stream (SinkCam), size read from the extension
- Mac: `mic-bridge` into a loopback device, `install-mic.sh` builds BlackHole as "Pocketcam Mic"
- Mac: `mirror` window with snapshots
- Audio restarts by itself after Bluetooth, call or Siri interruptions, on both sides
