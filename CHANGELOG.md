# Changelog

## 1.6.0 (2026-11-28)

### New
- **Xbox Series X|S drive** task (experimental):
  - back up the internal SSD to a sector-by-sector image;
  - clone it to a replacement drive;
  - restore an image to a replacement drive.
- Every copy is verified with SHA-256. Images get `.json` and `.sha256` details files.
- Salvage mode for failing drives: unreadable areas are retried sector by sector, and only the sectors that still fail are zero-filled and listed.
- During a Series task, the source drive is taken offline in Windows so nothing can write to it. The replacement is left offline afterwards.
- Drives with data Windows can't read are shown as "Has data Windows can't read" instead of "Empty drive". Erasing one needs `ERASE DISK n` typed in, and building over one shows a warning.
- An 8 GB test drive for rehearsing the Series tasks.

## 1.5.0 (2026-11-28)

First public release.

### Tasks
- **Upgrade:** builds a new drive with temporary GUIDs and copies all five partitions from the original, with a comparison pass after every copy.
- **New drive:** standard 500 GB, 1 TB and 2 TB layouts, plus "use the whole drive" for bigger disks.
- **USB update:** formats a USB stick as NTFS and puts the official OSU1 `$SystemUpdate` on it, checked with SHA-256.
- **Fix GUIDs:** writes the real disk and partition GUIDs without formatting. It supports User Content as partition 2 or 5.
- **Back up, Restore, Check and Wipe**, compatible with the folder layout of `create_xbox_drive.bat`.

### Reliability and safety
- The GPT is written through Windows' partition manager in one operation, then read back and verified field by field.
- Before every write, the app confirms it is still the same physical drive.
- Disk and partition GUID conflict checks.
- An upgrade checks the data fits the new layout before anything is erased.
- Data-aware confirmation: a real Xbox drive needs `ERASE MY XBOX DRIVE` typed in.
- Test drives (virtual 500 GB, 2 TB and 4 TB disks) with a lock that protects real drives during rehearsal.
- Native launcher: asks for administrator rights once, has no console window, and reports startup errors instead of failing silently.
- Single instance: a second launch brings the open window forward.
- Startup trace in `%LOCALAPPDATA%\XboxHddTool\logs\startup.log`.

### Fixes since the preview builds
- The background task never received its instructions and reported success without doing anything.
- Drives were never recognised as 500 GB, 1 TB or 2 TB: a variable clash in PowerShell, where `$g` and `$G` are the same name.
- Crash when extracting files larger than 2 GB.
- Copying a file to the root of a partition failed.
- Hover borders on the home tiles were clipped.
