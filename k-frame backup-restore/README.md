# k-frame backup-restore

Interactive tool to **back up** a frame's (and its image store's) files over FTP, and to **restore** a backup
onto a device. One file, `SwitcherOffload.bat`: double-click it on a Windows PC.

It exists because Windows Explorer is a bad FTP client for these devices. It opens several connections at once,
the embedded FTP server (Wind River FTP server 6.5) can't keep up, and Explorer fails with
"No more Internet handles can be allocated" (WinINet error 12001). This tool uses WinSCP over a single
connection, retries on failure, and can resume.

## Requirements

- Windows with PowerShell 5.1 (built in)
- WinSCP: `winget install WinSCP.WinSCP`

## Use

Double-click `SwitcherOffload.bat`. The first question is **(B)ack up FROM a device, or (R)estore TO a device**.

### Back up

1. Enter the frame IP (checked on port 21), then the folder on the device (default `/ahci00:2/user`).
   The folder is checked and, if it isn't there, the folders that do exist are listed.
2. Optional: **also back up the image store**. It is offered at the frame address + 1 (e.g. a frame at `10.0.0.5` offers `10.0.0.6`).
   You can change the address or skip it.
3. The device is scanned. You get a table of folders with file count, size and estimated time, and can copy
   **all** or **select** folders.
4. Pick where to save (Enter = the folder the script is in, `B` = browse, or type a path). Free space is checked first.
   Files go into `Frame_<ip>_<date>` and `ImageStore_<ip>_<date>` under that location.
5. Copy runs with a progress bar (files, bytes, elapsed, ETA, current file). Every file is then size-verified
   and a manifest CSV is written to `_offload_logs`.

### Restore

1. Enter the device IP and say whether it is the frame or the image store, and the folder to restore into.
2. Choose a backup from the list (or paste / browse to a backup folder) and which folders to restore.
3. The tool reads the device and shows what is already there (same size, skipped) and how many files have the
   same name but a different size and **will be overwritten**.
4. Type `RESTORE` to start. Anything else cancels and changes nothing.
5. The device is read back afterwards and every file's size is checked.

Restore **never deletes** anything on the device, and never uploads the `_offload_logs` folder.

### If a copy stops

Every backup and restore writes a status file. Run the tool again:

- Backup: it finds the unfinished copy and asks "Pick it up where it stopped?" Only missing files are fetched,
  even on a later day.
- Restore: choose the same backup and device; it reports that an earlier restore did not finish and sends
  only what is missing.

## Behaviour to know about

- Files are compared by **size only**. Same name and same size is treated as identical and skipped; a file
  whose contents changed but whose size did not will not be re-copied.
- Same name but different size: backup overwrites the local copy; restore warns and overwrites the device copy.
- Passive and active FTP are alternated across up to 6 attempts, with a 15 s pause between them.
- Close any Explorer windows browsing the device first.
- Defaults (`$DefaultIP`, `$DefaultRemote`, credentials `anonymous`/`guest`, speed estimates) are at the top of
  the script. Last-used IP, device folder and the image store choice are remembered in
  `%APPDATA%\SwitcherOffload\settings.json`.

## Status

Backup, image store backup, resume, restore and the progress display were exercised against real devices.
Not tested: restore to an image store, the pop-up folder picker for "select folders", and Ctrl+C mid-copy.
