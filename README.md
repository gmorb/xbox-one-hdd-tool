<p align="center">
  <img src="assets/banner.png" alt="Xbox One HDD Tool: upgrade, build and repair Xbox One internal drives on Windows" width="100%">
</p>

<p align="center">
  <a href="../../releases/latest"><b>Download the latest release</b></a>
  &nbsp;·&nbsp;
  <a href="docs/Xbox-One-HDD-Tool-Manual.pdf">User manual (PDF)</a>
  &nbsp;·&nbsp;
  Windows 10 and 11
</p>

<p align="center">
  <a href="https://www.buymeacoffee.com/Gmorb" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" height="45"></a>
</p>

---

## What it does

| Task | What happens |
|---|---|
| **Upgrade** | Builds a new, bigger drive and copies your games, apps and system files from the original. |
| **New drive** | Builds a factory-style 500 GB, 1 TB or 2 TB drive when the original is dead or missing. |
| **USB update** | Prepares a USB stick with the official Offline System Update (OSU1) for the console. |
| **Fix GUIDs** | Writes the real Xbox drive identity without touching files. The second half of an upgrade. |
| **Back up / Restore** | Copies Xbox partitions to a folder on your PC and back. |
| **Check** | Finds and repairs file system errors on every Xbox partition. |
| **Wipe** | Removes everything, leaving an empty disk. |
| **Series X\|S drive** | Backs up, clones or restores a Series X or Series S internal SSD sector by sector, including a failing one. Experimental. |

It produces exactly the same partition layout, sizes and GUIDs as XFiX's `create_xbox_drive.bat` and the scripts before it. Drives built with it have been booted in a retail console. The app also checks its own work at every step.

## Download

Pick one. They're the same app.

| File | Best for |
|---|---|
| `XboxHddTool-<version>-Setup.msi` | Most people. Installs to Program Files and adds a Start menu entry. |
| `XboxHddTool-<version>-Portable.exe` | A single file that runs from anywhere. Nothing is installed. |
| `XboxHddTool-<version>-Script.zip` | Reading or changing the PowerShell source. Run `Start Xbox HDD Tool.cmd`. |
| `XboxHddTool-<version>-Manual.pdf` | The full user manual. |

Windows asks for administrator rights when the app starts, because it partitions drives. The files aren't code-signed, so Microsoft Defender SmartScreen may show a warning: choose **More info**, then **Run anyway**. You can check a download against `SHA256SUMS.txt` with `Get-FileHash <file>` in PowerShell.

## Requirements

- Windows 10 or 11, 64-bit, with an administrator account. Windows PowerShell 5.1 and .NET Framework 4.x are built in.
- A SATA-to-USB adapter or dock, or a spare SATA port. 3.5-inch drives need a powered adapter.
- For an upgrade: the original and the new drive connected at the same time.
- A USB stick of 8 GB or more for the Offline System Update.

## Quick start: upgrade to a bigger drive

1. Connect the original Xbox drive and the new drive, then start the app.
2. Go to **upgrade**. Pick the original, pick the new drive, choose a layout, and start.
3. When it finishes, disconnect the **original** drive.
4. Go to **fix GUIDs**, pick the new drive, and write the GUIDs.
5. Install the new drive in the console.

If the original drive is dead, use **new drive**, then **USB update**. Run *Offline system update* from the console's Startup Troubleshooter. The [manual](docs/Xbox-One-HDD-Tool-Manual.pdf) walks through every task.

## Xbox Series X|S drives (experimental)

Series X and Series S consoles tie their internal SSD to the console and start up from a hidden area on it. A full sector-by-sector clone of a console's own drive has booted that console in public tests. A drive from another console doesn't boot, and a blank drive can't be set up from a PC. So the **series x|s** task makes complete copies:

- **Back up to an image:** reads every sector into an `.img` file, checks it with SHA-256, and saves `.json` and `.sha256` details next to it.
- **Clone to another drive:** copies every sector straight onto a replacement SSD and verifies it.
- **Restore an image:** writes a saved image onto a replacement SSD and verifies it.

**Salvage mode** is always on. Unreadable areas are retried one sector at a time, and only the sectors that still fail are zero-filled and listed.

Some things aren't known yet: whether the console accepts a *larger* drive, and whether it accepts SSDs other than the original WD SN530 variant. This feature hasn't been tried with a real Series SSD yet. Rehearse with the 8 GB test drive, and keep the original until a copy has booted.

> If Windows offers to initialise the Series drive when you connect it, choose **Cancel**. Initialising destroys data that can't be recreated.

## Practise first

Under **Test drives** on the home screen you can create virtual 500 GB, 2 TB and 4 TB drives, plus an 8 GB one for the Series X|S tasks. They're stored as small, expandable files on your PC. Windows treats them as real disks, so you can rehearse a whole upgrade without touching hardware. While test drives are connected, a lock lets tasks change only test drives.

## Safety

- Drives holding Windows or `C:` can't be selected.
- Erasing needs the disk number typed in. A real Xbox drive needs `ERASE MY XBOX DRIVE`, and the confirmation shows how much data is on it.
- Before every write, the app confirms it is still the same physical drive. It also refuses to write GUIDs that another connected drive already uses.
- After writing, the partition table is read back and compared field by field. Formats are verified, copies get a comparison pass, and USB update files are checked with SHA-256.
- A drive with data Windows can't read is never shown as empty, and erasing it needs `ERASE DISK n` typed in.
- Every run is logged to `%LOCALAPPDATA%\XboxHddTool\logs`.

## Platform support

| Platform | Status |
|---|---|
| Windows 10 / 11 (x64) | Supported |
| Windows 11 on ARM | Should work through x64 emulation; not yet tested |
| macOS (Intel and Apple silicon) | Use a Windows virtual machine (Parallels, VMware Fusion or UTM) with the drive passed through over USB. macOS can't create or write NTFS without third-party drivers. |
| Linux | Not yet. A native Linux version is planned. |
| Web browser | Not possible: browsers can't partition drives or write file systems. |

## How it works

- **App:** a WPF interface in PowerShell (`src/XboxHddTool.ps1`), styled after the Xbox One dashboard.
- **Partitioning:** the GPT is written through Windows' own partition manager (`IOCTL_DISK_CREATE_DISK` and `IOCTL_DISK_SET_DRIVE_LAYOUT_EX`), using a small C# helper compiled at first launch. One call writes the disk GUID and all five partitions with their exact offsets, sizes, types, GUIDs and names. The tool doesn't type answers into a command-line partitioning tool.
- **Other jobs:** formatting, mounting, copying and checking use Windows' Storage cmdlets, `robocopy` and `chkdsk`.
- **Launcher:** `launcher/Launcher.cs` is a small native app. It carries the script inside it, asks for administrator rights once through its manifest, and runs PowerShell without a console window.

### Partition layout

| # | Partition | Size | GUID |
|---|---|---|---|
| 1 | Temp Content | 41,984 MB | `B3727DA5-A3AC-4B3D-9FD6-2EA54441011B` |
| 2 | User Content | depends on layout | `869BB5E0-3356-4BE6-85F7-29323A675CC7` |
| 3 | System Support | 40,960 MB | `C90D7A47-CCB9-4CBA-8C66-0459F6B85724` |
| 4 | System Update | 12,288 MB | `9A056AD7-32ED-4141-AEB1-AFB9BD5565DC` |
| 5 | System Update 2 | 7,168 MB | `24B2197C-9D01-45F9-A8E1-DBBCFA161EB2` |

| Identity | User Content | Disk GUID |
|---|---|---|
| 500 GB | 373,760 MB | `A2344BDB-D6DE-4766-9EB5-4109A12228E5` |
| 1 TB | 799,744 MB | `25E8A1B2-0B2A-4474-93FA-35B847D97EE5` |
| 2 TB | 1,701,888 MB | `5B114955-4A1C-45C4-86DC-D95070008139` |

## Building from source

Everything builds on Linux, including the Windows EXE and MSI:

```sh
sudo apt-get install -y mono-devel wixl msitools zip python3-pil python3-reportlab
./build.sh 1.6.0
```

Assets are written to `dist/`. The version passed in must match `$AppVersion` in `src/XboxHddTool.ps1`. See [RELEASING.md](RELEASING.md) for the release checklist.

To run from source on Windows, double-click `src/Start Xbox HDD Tool.cmd`.

## Credits

- **Juvenal** (Team Xecuter): the original Xbox One drive script.
- **Ludvik Jerabek**: the bash version.
- **XFiX**: `create_xbox_drive.bat` and the guides on GBAtemp.
- **A1DR1K**: discovered the 500 GB, 1 TB and 2 TB disk GUIDs.
- The **Inter** typeface (SIL Open Font License) and **DejaVu Sans Mono** are used in the manual. Their licences are in `docs/fonts`.

## Support

Xbox One HDD Tool is free and built in my spare time. If it helped you upgrade or rescue a console, a coffee helps cover the costs of maintaining it, such as the **drives and adapters** I test with and the **time** I spend on fixes and new features.

<a href="https://www.buymeacoffee.com/Gmorb" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" height="45"></a>

Every donation is appreciated, and the tool will always stay free. Thank you!

## License

See [LICENSE](LICENSE).

## Disclaimer

This software is provided as is, without warranty of any kind. Partitioning erases data: you use it at your own risk. Back up anything you want to keep. Not affiliated with or endorsed by Microsoft. Xbox is a trademark of the Microsoft group of companies.
