<p align="center">
  <img src="docs/icon.png" width="160" alt="NKScan icon">
</p>

<h1 align="center">NKScan</h1>

<p align="center">
  A small macOS wrapper for scanning 35 mm film on a Nikon Coolscan.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13%2B-black?logo=apple" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20silicon-arm64-black" alt="Apple silicon">
  <img src="https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white" alt="SwiftUI">
  <a href="https://github.com/activexray/nkscan"><img src="https://img.shields.io/badge/powered%20by-nkscan-3fb950" alt="Powered by nkscan"></a>
</p>

NKScan is a **graphical front end** for [**nkscan**](https://github.com/activexray/nkscan), an open-source driver for Nikon Coolscan film scanners. NKScan contains no scanner code of its own. It builds an `nkscan` command from the options you pick, runs it, and shows progress, previews and the log as frames come in. All the scanning work is done by nkscan.

<!-- Add a screenshot at docs/screenshot.png, then uncomment:
![NKScan window](docs/screenshot.png)
-->

## Requirements

- A Mac with Apple silicon (M1 or later) running macOS 13 Ventura or newer
- The **nkscan** command-line tool installed at `/usr/local/bin/nkscan`
- A Nikon Coolscan with a 35 mm strip holder (written and tested on a Coolscan IV)

## Installing

### 1. Install nkscan

Download `nkscan-aarch64-apple-darwin` from the [nkscan releases page](https://github.com/activexray/nkscan/releases/latest), then run:

```sh
chmod +x ~/Downloads/nkscan-aarch64-apple-darwin
xattr -d com.apple.quarantine ~/Downloads/nkscan-aarch64-apple-darwin
sudo mkdir -p /usr/local/bin
sudo mv ~/Downloads/nkscan-aarch64-apple-darwin /usr/local/bin/nkscan
nkscan --version
```

Or, if you have a Rust toolchain:

```sh
cargo install nkscan --features cli --locked
sudo cp ~/.cargo/bin/nkscan /usr/local/bin/nkscan
```

### 2. Install NKScan

Download `NKScan-gui-x.y.zip` from this repo's [**Releases**](https://github.com/EspenFredrick/nkscan-gui/releases/latest) page, unzip it, and move `NKScan.app` to your Applications folder.

The app isn't notarized by Apple, so macOS blocks it the first time you open it. To allow it, open **System Settings → Privacy & Security** and click **Open Anyway**. You can also run:

```sh
xattr -dr com.apple.quarantine /Applications/NKScan.app
```

### Or build it yourself

You need the Xcode Command Line Tools (`xcode-select --install`). Then run:

```sh
git clone https://github.com/<you>/nkscan-gui.git
cd nkscan-gui
./build.sh
```

This builds `NKScan.app` into `~/Applications`.

## Using it

1. Load a strip into the holder and connect the scanner.
2. Type a **Roll** name and choose a **Save to** folder.
3. Pick the film type and frames, then click **Scan**.

The scans are saved as TIFFs in `<Save to>/<Roll>/` and named `img_001.tif`, `img_002.tif` and so on.

## Buttons and features

### Update notice (top bar)

Each time the app opens, it checks whether a newer nkscan with an Apple-silicon build has been released.

| Message | Buttons |
|---|---|
| *"nkscan X is available. You have Y."* | **Download** opens the new `nkscan-aarch64-apple-darwin` in your browser. **Release notes** opens the release page. |
| *"nkscan isn't installed at /usr/local/bin/nkscan."* | **Get nkscan** opens the nkscan releases page. |

**×** hides the notice until the next launch. If you're offline or GitHub can't be reached, no notice appears. The app doesn't install anything itself. See [Installing nkscan](#1-install-nkscan) for how to replace the binary.

### Detect Scanner

This button runs `nkscan list` and briefly shows the scanners it finds, or *"No scanner found"*. It also runs automatically when the app opens.

### Roll

This is the name of the roll you're scanning, for example `2026-11 Portra 400`. NKScan creates a folder with this name inside **Save to**. Any `/` or `:` in the name is changed to `-`.

### Save to › Choose…

This is the folder where your roll folders go. The app remembers it between launches. If the folder is on a drive that isn't connected, the app warns you instead of scanning.

### Mode

| Option | What it does |
|---|---|
| **Single strip** | Scans only the frames you select, then stops. |
| **Batch** | Scans every frame on the strip, then keeps going with each new strip you load. The frame buttons are turned off in this mode. A **Strip N** counter shows how many strips have been scanned. |

### Frames

The **1–6** buttons choose which frames on the strip to scan. **All** and **None** select or clear all six. These only apply in **Single strip** mode.

### Film

This tells nkscan how to process the film:

| Button | Film type | nkscan option |
|---|---|---|
| **Color neg** | Colour negative (e.g. Portra, Gold) | `--film negative` |
| **Slide** | Colour slide or reversal film (E-6) | `--film positive` |
| **Kodachrome** | Kodachrome slides | `--film kodachrome` |
| **B&W neg** | Black-and-white negative | `--film mono` |

### Options

| Toggle | What it does | nkscan option |
|---|---|---|
| **Save IR pass** | Also saves the infrared channel as `img_NNN_IR.tif` next to each frame. | `--ir` |
| **IR dust removal** | Uses the infrared pass to remove dust and scratches (similar to Digital ICE). This doesn't work on traditional silver black-and-white film or Kodachrome. | `--clean` |
| **Eject when done** | Ejects the holder when the scan finishes. Turn it off to leave the strip in the scanner. | (`--no-eject` when off) |
| **Lock exposure** | Sets the exposure automatically on the first frame and uses it for the whole strip, so all frames match. | `--lock-ae` |
| **Keep orange mask** | Exposes all colour channels together, which keeps the film's orange cast for you to correct later. Colour negative only. The other film types always do this. | `--lock-wb` |

### Scan / Stop

- **Scan** starts scanning. You can also press **Return**. The button is greyed out until you have a roll name, a folder, and at least one frame selected (or Batch mode on).
- While a scan runs, a progress bar shows the current frame and percentage.
- **Stop** cancels the scan. Frames that already finished are kept. A frame that was only partly scanned is deleted.

### Eject

This runs `nkscan eject` on its own to unload the holder. If the eject hasn't finished after 60 seconds, the app stops waiting and suggests power-cycling the scanner.

### Invert preview

This flips the preview thumbnails so negatives look like positives on screen. It only changes the previews. Your saved files aren't touched.

### Preview grid

This shows a thumbnail of each frame as it finishes, with its file name underneath. Frames you didn't select show **skip**.

### Status line and Log

The line under the previews shows what nkscan is doing right now. Expand **Log** to see the exact `nkscan` command that was run and its recent output (the last 300 lines). You can select and copy the text, which is handy for bug reports.

## File naming

- Frames are saved as `img_001.tif`, `img_002.tif`, … inside the roll folder. The infrared pass, if saved, goes in `img_001_IR.tif` and so on.
- Numbering picks up after the highest number already in the folder, so you can scan a roll in several sessions. Existing files are never overwritten.
- While a frame is being scanned it uses a hidden temporary name (`.nkscan-…`), and it's renamed once it's complete.

## Privacy

The only network request NKScan makes is the update check at launch, which goes to `api.github.com`. Nothing else leaves your Mac.

## Credits

- Scanning is done by [nkscan](https://github.com/activexray/nkscan). Report problems with the scanner itself or with scan quality there.
- Problems with the app itself (buttons, layout, file naming) belong in this repo's Issues.

## License

See [LICENSE](LICENSE).
