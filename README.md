<p align="center"><img src="Resources/icon.png" width="96" alt="LumaLink"></p>

<h1 align="center">LumaLink</h1>

<p align="center">Use your iMac as a second monitor for your Mac.</p>

<p align="center"><a href="https://github.com/uknijay/LumaLink/releases/download/v0.1.0/LumaLink-universal.zip"><strong>Download for macOS</strong></a> · <a href="https://github.com/uknijay/LumaLink/releases/tag/v0.1.0">Release notes</a> · <a href="#build-from-source">Build from source</a></p>

Move a window from your MacBook onto an iMac, or mirror a desktop across two Macs. LumaLink streams the picture over your local network. Both computers run the same app.

**Public preview · macOS 13 or later · Intel and Apple silicon**

## Connect two Macs

1. **On both Macs**, unzip LumaLink and open it. Connect to the same private network or use a direct Ethernet cable. Allow Local Network access if prompted.
2. **On the iMac**, choose **Use as display**. Click **Show** to reveal the private pairing code.
3. **On the sender**, choose **Extend desktop** or a screen to mirror. Enter the code and click **Connect** next to the iMac. Grant Screen Recording access if prompted, then reopen LumaLink if macOS requests it.
4. Click **Arrange displays** to position the new desktop. Press **Esc** on the iMac to disconnect.

Choose **Remember this display** to save the pairing in Keychain. The receiver remembers its role. For the next session, open both apps and click **Connect**.

> The preview is ad hoc signed. macOS may block the downloaded app because it lacks Apple notarization. You can build a local copy from source.

## Picture and sound

| Link | Starting settings |
| --- | --- |
| Gigabit Ethernet | HEVC, 4K, 60 Hz target, 180 Mb/s |
| Thunderbolt cable | Enable Thunderbolt Bridge in Network settings. Start with HEVC. |
| Wi-Fi | HEVC, 1920 pixels, 40 Mb/s |

For a Retina iMac, choose **5K · finest detail** in connection settings before connecting. The 60 Hz setting is a target. In a short motion test from an M1 Mac to an Intel iMac, the last three samples reached 56–57 fps at 4K and 40–42 fps at 5K. These were headless receiver measurements over tunneled Ethernet. [Test setup and results](docs/verification.md)

**Send audio** lets you choose a running app or all Mac audio. Enable **Play sender audio** on the receiver. Sound continues playing locally on the sender. Keyboard and mouse forwarding requires opt-in on both Macs and Accessibility on the sender.

## Troubleshooting

- **Display missing** — Check that the receiver is in **Use as display**. Enter its IP address and displayed port in the sender’s manual address field if discovery fails.
- **Motion feels uneven** — Try 4K. The dashboard shows receiver frame rate, skipped frames, ping and video delay. Video delay includes the return confirmation. A still desktop can report zero new frames.
- **Lost connection** — LumaLink can hold the desktop for up to 60 seconds while reconnecting.
- **Code shared accidentally** — Disconnect and generate a new code on the receiver. Use trusted networks only. [Security and reporting](SECURITY.md)

## Build from source

Use a Mac with Xcode and a recent macOS SDK. The Swift package uses system frameworks and has no external dependencies.

```sh
git clone https://github.com/uknijay/LumaLink.git
cd LumaLink
swift test
scripts/package.sh
open dist/LumaLink.app
```

Extended mode uses a private macOS virtual display API. OS updates may affect compatibility. [Architecture](docs/architecture.md) · [Virtual displays](docs/virtual.md) · [Capture](docs/capture.md) · [Rendering](docs/render.md) · [Audio](docs/audio.md) · [Input](docs/input.md)
