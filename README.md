# LiteLayer

Gets DVDStyler projects ready for single layer (DVD5) or dual layer (DVD9) discs, and checks a finished ISO for a usable layer break before you burn it.

## Prepare project

1. Open a `.dvds` project and pick the title.
2. Detect the runtime (uses ffprobe) or type it in.
3. Choose DVD5 or DVD9 and a video bitrate. LiteLayer shows what fits.
4. Click **Apply to project**.

For DVD9 it adds extra cells (not chapters) through the middle of the movie, so the built ISO has a place for the layer break. A timestamped backup of the project is made first. If DVDStyler has the project open, reopen it before building.

## Check ISO

Pick a DVD video ISO and click **Check layer break**. It reads only the disc tables, so it is quick even over a network, and lists every cell that meets the DVD+R DL layer break rules along with the best one.

## Requirements

Windows with PowerShell, plus:

```
winget install -e --id Gyan.FFmpeg
winget install -e --id AlexThuering.DVDStyler
```

FFmpeg is only needed to detect runtimes.

## Running it

Run `LiteLayer.exe` from the release, or `LiteLayer.bat` from the source. `LiteLayer-Setup-Check.exe` shows what is missing and has a button to get each item.

## License

MIT, see `LICENSE`.

## Code signing policy

Free code signing provided by SignPath.io, certificate by SignPath Foundation.

Signing is pending approval, so current downloads are unsigned.

* Author, reviewer and approver: [NeckromancerCreations](https://github.com/NeckromancerCreations)
* Privacy: this program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it.

## Uninstalling

Delete the exe and the `%LOCALAPPDATA%\LiteLayer` folder.
