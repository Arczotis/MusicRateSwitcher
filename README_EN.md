<p align="center">
  <img src="docs/assets/hero.jpg" alt="MusicRateSwitcher — automatic sample-rate matching from the macOS menu bar" width="100%">
</p>

<h1 align="center">MusicRateSwitcher</h1>

<p align="center">
  <strong>Your player switches to 96 kHz — so does your DAC.</strong><br>
  A native macOS menu bar utility for Apple Music, NetEase Cloud Music, QQ Music, and Soda Music.
</p>

<p align="center">
  <a href="https://github.com/Arczotis/MusicRateSwitcher/releases/latest"><img src="https://img.shields.io/github/v/release/Arczotis/MusicRateSwitcher?display_name=tag&style=for-the-badge&color=3878ff&label=download" alt="Download the latest release"></a>
  <a href="https://github.com/Arczotis/MusicRateSwitcher/releases"><img src="https://img.shields.io/github/downloads/Arczotis/MusicRateSwitcher/total?style=for-the-badge&color=43d4ff" alt="Downloads"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-0b1638?style=for-the-badge&logo=apple" alt="macOS 13+">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Arczotis/MusicRateSwitcher?style=for-the-badge&color=1f2937" alt="MIT License"></a>
</p>

<p align="center">
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

---

## Why

macOS runs each output device at **one fixed sample rate** (set in Audio MIDI Setup). Play a 96 kHz Hi-Res track while your DAC sits at 48 kHz and the system quietly resamples it; skip to a 44.1 kHz CD-quality track and it resamples again.

MusicRateSwitcher lives in the menu bar, **reads the real source format of the track that is playing right now**, and switches the output device to the same rate whenever the track changes — so every song reaches your DAC at its native rate. No more trips to Audio MIDI Setup.

## Highlights

| | |
|---|---|
| 🎯 **Reads the real format** | Parses audio headers from the player's cache, or follows Apple Music's decoder logs — no guessing |
| 🎚️ **Follows the player that's actually audible** | Uses Core Audio process objects to see which player is producing output, so a paused app can't take over |
| 🔁 **Smart fallback** | If the device can't do the source rate, prefers the same rate family (176.4 → 88.2 kHz) |
| 🎧 **Follow or pin a device** | Follow the system default output or pin a specific DAC; handles hot-plugging and default-device changes |
| ⚡ **Event driven** | Playback and device changes arrive as system notifications; with no player running, nothing is polled |
| 🪶 **Lightweight and read-only** | Never captures, copies, stores, or exports audio; native Swift, under 2 MB |
| 🌈 **Rates have colours** | Each sample rate has its own hue along the spectrum, and the whole panel changes with the track, so one glance tells you the rate |

## Screenshots

<table>
  <tr>
    <td align="center" width="50%"><img src="docs/assets/panel-light.png" alt="Control panel (light)" width="340"></td>
    <td align="center" width="50%"><img src="docs/assets/panel-dark.png" alt="Control panel (dark)" width="340"></td>
  </tr>
</table>

<sub>The UI is in Simplified Chinese.</sub>

Click the menu bar icon to open the control panel:

- **Sample display** — the source rate in large type with bit depth and codec beside it. The waveform behind it is marked with its samples: the higher the rate, the denser the dots. One line below says what the output device is doing (matched / fallback / bit depth not applied / failed, and why), and the scale lists every rate the device supports with the current one lit.
- **Colour is the rate** — 44.1 coral, 48 orange, 88.2 gold, 96 green, 176.4 cyan, 192 blue, 352.8 indigo, 384 violet.
- **Players** — live status of all four sources. Click an icon to open the app, use the switch to enable or disable it; the audible one lights up.
- **Output** — click the device row to change the target; pick the output bit depth right in the segmented control, where depths the device lacks are dimmed.
- **The rest** — menu bar style and launch at login; the footer has re-detect (⌘R), Audio MIDI Setup, diagnostics, about, and quit (⌘Q). Right-click the menu bar icon for a quick menu; Esc closes the panel.

**Output bit-depth mode**: choose **Follow Music** or a **fixed depth** (16 / 24 / 32-bit, plus any other 8…64-bit depths reported by the selected device).
- **Follow Music** (default): sets the output stream's physical bit depth when the source reports one; leaves the device's current bit depth alone when the source depth is unknown (e.g. some lossy codecs).
- **Fixed**: keeps the chosen physical bit depth across track changes and only follows sample rate. Applied immediately on selection (even while idle) and re-applied at app launch.
- Writes only formats from `kAudioStreamPropertyAvailablePhysicalFormats`, preferring the stream's current format family, mixable/non-mixable flag, channel count, and LPCM flags. If the device can't do the requested bit depth, the panel's status line explains why and lists the available depths; the app leaves the device's physical bit depth untouched, and still matches sample rate. The Detailed menu bar style shows the source bit depth; check the panel's status line or the hover tooltip for the device's actual output bit depth.

### Menu bar styles

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/menubar-dark.png">
  <img src="docs/assets/menubar-light.png" alt="Menu bar styles: idle, icon, compact, switching, detailed" width="520">
</picture>

Pick **Icon** (waveform only), **Compact** (rate knocked out of a filled capsule — the default), or **Detailed** (two lines: rate, bit depth, and codec). While a switch is in progress the capsule turns into an outline.

## Install

1. Download the latest `MusicRateSwitcher-v<version>-macOS.dmg` (or `.zip`) from [Releases](https://github.com/Arczotis/MusicRateSwitcher/releases/latest).
2. Open the DMG and drag **MusicRateSwitcher** into Applications.
3. If macOS blocks the first launch:
   - macOS 15 and later: try to open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**;
   - macOS 13 / 14: Control-click the app and choose **Open**;
   - or run:

     ```bash
     xattr -dr com.apple.quarantine /Applications/MusicRateSwitcher.app
     ```

4. Start playing in any supported player. The menu bar shows the current rate and the output device follows automatically.

> [!IMPORTANT]
> **NetEase Cloud Music needs a one-time grant.** Its cache lives inside its own app container (`~/Library/Containers/com.netease.163music/Data/Library/Caches/online_play_cache`), which macOS protects as *other app data*: the consent dialog only lasts for the current run and resets when the app quits, so the matching switch under **System Settings → Privacy & Security → Files & Folders** snaps back off — that route does not work.
>
> Do this instead: when the NetEase row says "needs authorization to read the cache", click **选择目录** (Choose folder). The system picker opens straight at `online_play_cache`; confirm it and the grant is stored as a security-scoped bookmark, surviving restarts and updates.
>
> If macOS still refuses after you confirm, the picker grant does not stick on that machine: click **完全磁盘访问** (Full Disk Access), tick MusicRateSwitcher under **System Settings → Privacy & Security → Full Disk Access**, then quit and reopen the app.
>
> 1.3.2 replaces the old file-and-folder grant with the picker; grants made on 1.3.1 or earlier have to be redone once. Releases keep using the fixed signing certificate, so grants survive later updates.

## Supported players

| Player | How it detects | Accuracy |
|---|---|---|
| **Apple Music** | Follows lossless decoder / playback pipeline events in unified logging | Exact ALAC rate and bit depth; lossy AAC never triggers a switch |
| **NetEase Cloud Music** | Finds the cache file the process is reading, decodes and parses its header | FLAC, MP3, AAC/ADTS, ALAC/AAC MP4, WAVE, AIFF |
| **QQ Music** | Prefers files open in the player process (falling back to cache index); parses standard headers, uses track metadata or cache tier prefix for encrypted files | Exact for standard files and API metadata; AIM Master tier maps to 192 kHz / 24-bit, other unknown encrypted tracks fall back to 44.1 kHz / 16-bit |
| **Soda Music** | Identifies the current cache batch and parses the CENC MP4 `enca` sample entry | Actual rate, bit depth, and channels |

## How it works

```mermaid
flowchart LR
    A["Apple Music"] --> E["Source format detection"]
    B["NetEase Cloud Music"] --> E
    C["QQ Music"] --> E
    D["Soda Music"] --> E
    E --> F["Active player arbitration<br/>(Core Audio process output)"]
    F --> G["Rate matching<br/>(exact / same-family fallback)"]
    G --> H["DAC / headphones / speakers"]
```

**Fallback policy**: match exactly when the device supports the source rate; otherwise use the highest rate in the same family that doesn't exceed the source. The app sets the nominal sample rate first, then updates each output stream's physical format (`kAudioStreamPropertyPhysicalFormat`) if a different bit depth is needed.

- 44.1 kHz family: 44.1 / 88.2 / 176.4 / 352.8 kHz
- 48 kHz family: 48 / 96 / 192 / 384 kHz

For a 176.4 kHz source on a device that tops out at 96 kHz, it picks 88.2 kHz rather than 96 kHz.

<details>
<summary><strong>Detection details</strong></summary>

### Apple Music

Subscribes read-only to the unified logging Apple Music writes and parses two kinds of events:

- `sdFormatID / sdBitDepth / asbdSampleRate` reported by the playback pipeline;
- channels, Hz, and source bit depth reported by the Apple Lossless decoder.

Pipeline events win; decoder events are a one-second-delayed fallback so preloading the next track never switches early. Plain AAC placeholder formats don't trigger lossless switching.

### NetEase Cloud Music

The online cache lives at:

```text
~/Library/Containers/com.netease.163music/Data/Library/Caches/online_play_cache/
```

The app finds the `.uc!` file the NetEase process has open, reads only its header, reverses the cache's `XOR 0xA3`, and parses the standard audio header. Songs are never copied or written back to disk.

### QQ Music

First enumerates audio files currently open by QQ Music processes via `proc_pidinfo` / `proc_pidfdinfo` (paths and offsets only), picking the active track by offset movement, current URL, and offset position. Falls back to the `type=2` `iRRCache` index when needed and skips `/accompRadio/` accompaniment/radio cache entries.

Standard formats are parsed from file headers. For encrypted caches such as `.mgg` and `.mflac`, the track ID is looked up in QQ Music's public API for `hires_sample` and `hires_bitdepth`. When metadata isn't available, the 4-character `duty` tier prefix is used: `AIM` Master maps to `192 kHz / 24-bit`; others fall back to `44.1 kHz / 16-bit`. Length and character constraints exclude 32-char md5 accompaniment files and numeric `iMusic` filenames.

### Soda Music

The online cache lives in `LunaCacheV2`. The player creates the current track's file first and then preloads the next ones in the same batch, so the app takes the first file of the newest batch and parses its MP4 `enca` sample entry. CENC content encryption doesn't touch container-level format fields, so nothing is decrypted.

### Multi-player arbitration

On macOS 14.2 and later the public Core Audio Process Object API reports which processes have active output streams; only an audible player can drive the sample rate. If several are audible, the most recently updated reliable format wins. macOS 13 falls back to the most recently updated source.

</details>

<details>
<summary><strong>Known limitations</strong></summary>

- The new format is only known after the track changes; reconfiguring the device causes a brief pause when the rate changes.
- Apple Music support targets lossless / Hi-Res lossless ALAC; lossy AAC doesn't trigger a switch.
- Player updates can change log or cache formats and require adapter updates.
- When QQ Music encrypted caches don't expose the real sample rate via the public API, everything except the `AIM` Master tier (mapped to `192 kHz / 24-bit`) falls back to `44.1 kHz / 16-bit`; Hi-Res tracks use the exact values from the API.
- NetEase's proprietary `.ncm` downloads aren't parsed; standard local audio is.
- Bluetooth and AirPlay may still encode or resample further down the chain.
- Physical bit-depth writes depend on what the driver exposes via `kAudioStreamPropertyPhysicalFormat`; some Bluetooth, virtual, or aggregate devices only expose one bit depth or refuse writes and will report a bit-depth mismatch.
- Rate and bit-depth matching isn't a bit-perfect guarantee; player effects, system volume, and other DSP can still process audio.

</details>

## Build from source

Requires macOS 13 or later and Xcode or the Apple Command Line Tools.

```bash
./scripts/run-tests.sh        # self-tests
./scripts/build-app.sh        # builds .build/app/MusicRateSwitcher.app
./scripts/package-release.sh  # builds the DMG / ZIP and SHA-256 files
./scripts/create-signing-cert.sh  # (once) creates the fixed self-signed signing identity

# Optional on-hardware bit-depth test: verifies unsupported depths fail cleanly, then toggles
# and restores the original bit depth and sample rate when the device isn't playing audio.
swift run RateSwitcherSelfTest --test-bit-depth <optional-device-UID>
```

`build-app.sh` signs with the `MusicRateSwitcher Self-Signed` identity from your keychain when it exists (create it with `./scripts/create-signing-cert.sh`), which keeps the code-signing identity stable across builds so macOS privacy grants survive updates; otherwise it falls back to ad-hoc signing. Back the certificate up — signing with a different one invalidates users' grants again. Developer ID signing plus notarization remains the best option for public distribution.

`dist/` holds only the release archives, never an `.app`: an app bundle in a Spotlight-indexed folder is registered with LaunchServices, and macOS then lists two copies of MusicRateSwitcher — the build and the installed one. Builds land in `.build/app/`; pass `OUT_DIR=<dir>` to `build-app.sh` to put them elsewhere.

Debug builds accept `--snapshot <dir>`, which renders the control panel, menu bar styles, and about window with demo data to PNG — the README screenshots come from this. `--exercise <dir>` opens the real panel window and clicks through its controls as a UI check, without touching settings or audio devices:

```bash
swift build && .build/debug/MusicRateSwitcher --snapshot ./snapshots
```

### Layout

```text
Sources/
├── RateSwitcherCore/      # player detection, header parsing, Core Audio control (UI-free)
├── MusicRateSwitcher/     # menu bar app: SwiftUI panel, menu bar renderer, windows
└── RateSwitcherSelfTest/  # parser and matcher self-tests
```

**Adding a player**: implement `SampleRateSource`, reporting `DetectedSourceFormat`, running state, and, if needed, the PIDs of the player's audio helper processes. The panel, toggles, output arbitration, device matching, and diagnostics all come for free.

## Diagnostics and logs

The **Diagnostics** button in the panel footer shows a summary and opens or copies the log. The log file lives at:

```text
~/Library/Logs/MusicRateSwitcher/MusicRateSwitcher.log
```

Please attach the diagnostics summary when reporting a problem.

## Support

If MusicRateSwitcher makes your headphones sound a little better, a ⭐️ star or a share goes a long way.

Open an [issue](https://github.com/Arczotis/MusicRateSwitcher/issues) or email [841530503@qq.com](mailto:841530503@qq.com).

This is an independent implementation and contains no LosslessSwitcher code. Released under the [MIT License](LICENSE).
