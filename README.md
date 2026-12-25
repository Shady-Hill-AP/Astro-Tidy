AstroTidy

AstroTidy is a fast, native Windows FITS & XISF astrophotography project organizer designed to sort incoming imaging sessions and audit, deduplicate, calibrate, and standardize multi-year deep-sky archives for PixInsight (WBPP) and Siril.

Download & Quick Start

1. Download the latest AstroTidy.exe from the Releases page on the right.
2. Place AstroTidy.exe in its own dedicated folder (for example, C:\Tools\AstroTidy\AstroTidy.exe) so its settings.json configuration file stays neatly alongside it.
3. Double-click AstroTidy.exe to run—no installation, Python environment, or external dependencies required.
	• Note: Because AstroTidy is an independent open-source utility without a paid code-signing certificate, Windows SmartScreen may show a prompt on first launch. Click More info → Run anyway.
4. Built-in Auto-Updater: AstroTidy silently checks for new releases on startup and lets you download and install updates in place with one click.

Key Features


1. New Session Sorter (Post-Session Organization)

• Drag-and-Drop Queue: Drop entire session folders or individual .fit, .fits, .fts, and .xisf files directly into the queue.
• Live Header Summary: Scans headers in the background to preview detected Targets, Filters, Exposure Times, Sensor Temperature (°C), and Gain before moving a single file.
• PixInsight & Siril Ready Layouts:
	• PixInsight Mode: Creates Stacked\ and Frames\Lights\<Filter>\Night_X\<Exposure>\, Frames\Flats\<Filter>\, Frames\Darks\<Exposure>\, and Frames\Biases\.
	• Siril Mode: Creates lights\, flats\, darks\, biases\, masters\, process\, and automatically generates a custom Siril_Preprocess.ssf script tailored to the calibration folders present.
• Multi-Dark & Smart Calibration Matching: Queue multiple Dark exposure libraries at once and auto-match Darks by Exposure, Sensor Temp (±°C), and Gain, and Flats by Filter.
• Collision-Proof Duplicate Skip: Fingerprints frames using DATE-OBS (with 64 KB SHA-256 + byte-size fallback) so repeat nights of Light_001.fit are never falsely flagged as duplicates or overwritten.

2. Legacy Archive Audit & Reorganizer

• Parallel Multi-Target Audit: Point AstroTidy at your main subs archive to inspect every project folder, date range, camera rotation angle, calibration status, and reclaimable disk space.
• 180° Meridian-Flip-Aware Flat Grouping: Groups targets that can safely share Master Flats using modulo-180° camera angle math (Rotation + Date, Rotation Only, Date Window, or Individual Target), or double-click any Flat Group cell to edit it manually.
• AutoCal Master Harvester: Automatically copies matching Master Flats, Master Darks, and Master Biases from other projects or utility folders (Masters, Flats, Darks, Biases) into targets missing Masters—with customizable tolerances for rotation, date gap, sensor temperature, and dark exposure scaling.
• Zero-Data-Loss Recycle Bin Safeguard: Raw .fit calibration files are never deleted unless verified Master calibration files matching that exact filter or exposure exist in the target or its shared Flat Group. All cleaned files are grouped by Target Folder in the Windows Recycle Bin.
• Audit Reports & Snapshots: Export color-coded Excel spreadsheets (.xls), .csv, .txt, .md, or reloadable .json snapshots.

3. Additional Quality-of-Life Tools

• AstroBin CSV Exporter: Automatically saves a ready-to-import astrobin_acquisitions.csv inside each target folder with custom FITS-to-AstroBin numeric Filter ID mapping.
• Unlimited Session Undo / Redo: Undo or redo any sorting or archive reorganization batch (including restoring folders from the Windows Recycle Bin).
• Night Mode & Built-in User Guide: Red-tinted dark theme for observatory use plus a searchable built-in reference guide (? button or F1).

Building from Source

AstroTidy is written in C# (.NET Framework 4.x) and compiles natively on any Windows 10/11 PC using the built-in Windows C# compiler (csc.exe)—no Visual Studio installation needed:
1. Download the .bat build script from this repository.
2. Double-click the .bat file to compile AstroTidy\AstroTidy.exe and create a Desktop shortcut automatically.

License

Licensed under the GNU Affero General Public License v3.0 (AGPL-3.0). See the LICENSE file for details.
