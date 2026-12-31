# AstroTidy

**Sorts and cleans up your astrophotography folders for PixInsight and Siril**

AstroTidy is a free Windows app for FITS and XISF images. It sorts new imaging sessions into neat folders, and tidies up older ones. You see every change before it happens, and you can undo it.

### [Download the latest version](https://github.com/Shady-Hill-AP/Astro-Tidy/releases/latest)

Under **Assets**, click `AstroTidy.exe`. There is nothing to install.

> **Windows shows a warning the first time.** This is because the app has no paid signing certificate. Click **More info**, then **Run anyway**.

---

## How it keeps your files safe

- **You decide.** Every planned change is listed first, with the reason. Nothing happens until you agree.
- **Nothing is overwritten.** If two different files have the same name, the second one gets a new name.
- **Nothing is deleted while sorting.** Extra files go to a folder called `_AstroTidy Removed`. You review them, and choose what goes to the Recycle Bin.
- **Undo still works after you close the app.** The last 30 jobs on each tab are remembered.
- **Dry run** shows what would happen without changing anything.

---

## What it does

**Sorts new sessions**
- Drop in a folder, and AstroTidy sorts the images by target, filter, night and exposure
- Matches darks and flats to your lights
- Drop folders of darks, flats and biases straight onto the window. Every folder inside is searched
- Skips images you already have

**Sorts a folder of flats**
- **Flat Sorter** sorts flats by date and filter
- Tells one autorun from the next, and gives each its own folder

**Tidies up older folders**
- Shows your total exposure time for each target and filter, such as "Ha 4.2 h, OIII 1.5 h"
- Finds duplicates, and damaged images that would spoil a stack
- Sets aside raw flats, darks and bias frames only if you ask, and only when a master really matches them
- Can keep one original set of flats for targets that share them
- Can copy matching masters to targets that have none

**Lets you check what was removed**
- **Review Removed Files** opens after a clean-up and shows each file with a preview, why it was moved and where it came from
- Send the files you check to the Recycle Bin, or put them back where they were
- Always asks if you are sure first

**Helps you pick your best frames**
- **Blink & Grade** plays through your light frames, stretched, and scores each one from 0 to 100
- Measures star size (FWHM), roundness, clouds and sky brightness, and finds satellite and airplane trails
- Tells you the reason for every score
- Moves the frames you discard to a `_Rejected` folder, or to a folder you choose

**Finds bad frames**
- **Scan for Obstructions** checks a target for clouds, or something blocking the view, such as a tree or roof
- **Review Bad Frames** shows them one at a time, so you can keep them or send them to the Recycle Bin

**And more**
- Folder layouts for PixInsight (WBPP) and Siril, including a ready-made Siril script
- AstroBin CSV export
- Reports for Excel, CSV, text and JSON
- Red night mode

---

## Getting started

1. Put `AstroTidy.exe` in its own folder, such as `C:\AstroTidy`. It keeps its settings next to it.
2. Open it and accept the license.

**To sort a new session**
1. On the **New Session Sorter** tab, drop your session folder on the window.
2. Choose a **Destination Folder**.
3. Click **Review & Sort Files**, check the list, and click **Make These Changes**.

**To sort a folder of flats**
1. On the **Flat Sorter** tab, drop your flats folder on the window.
2. Check the list. Each line is one filter of one run.
3. Click **Review & Sort Flats**, check the list, and click **Make These Changes**.

**To tidy up older folders**
1. On the **Legacy Archive Audit & Reorganizer** tab, choose the folder that holds your target folders.
2. Click **Scan & Audit**. This only reads your files.
3. Click **Review & Organize**, check the list, and click **Make These Changes**.
4. If files were set aside, look through them in the window that opens.

For your first try, use a copy of one target folder. Press **F1** any time for the user guide.

---

## How your folders will look

```
M 1
  Frames
    Lights
      H
        Night_1
          300s
    Flats
      H
        Night_1
    Darks
      300s
    Biases
    Master_Cal
  Stacked
  _Obstructed
  _Rejected
```

Flats get the same night number as the lights from that night. Flats taken before noon count as the night before. [AstroPull](https://github.com/Shady-Hill-AP/AstroPull) uses the same folders, so you can use both apps on one target.

The **Flat Sorter** tab makes its own folders, such as `2026-12-28\Run 1\H`.

With the Siril layout, `lights`, `flats`, `darks`, `biases` and the script are all inside `Frames`. In Siril, set the working folder to `Frames`.

---

## Good to know

- Files that are set aside still use disk space until you clear them with **Review Removed Files**.
- Undo can't bring back files after you send them to the Recycle Bin.
- The obstruction scan needs at least 5 frames of the same target, filter and exposure.
- For mono cameras in Siril, stack one filter at a time.

## What you need

- Windows 10 or 11
- .NET Framework 4.x, which is already part of Windows 10 and 11

## Also try AstroPull

[AstroPull](https://github.com/Shady-Hill-AP/AstroPull) is a free companion app that downloads and stacks your images live from an ASIAIR, a Seestar or a PC running N.I.N.A.

## Problems or ideas?

Tell me on the [Issues](https://github.com/Shady-Hill-AP/Astro-Tidy/issues) page, and add a screenshot if you can.

## Build it yourself

The `.bat` file in this repository contains the full source code. Download it and double-click it. It builds `AstroTidy.exe` with the compiler that comes with Windows, and adds a Desktop shortcut.

## License

[GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0). AstroTidy comes with no warranty. Use it at your own risk, and always keep a backup of your images.
