# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

## [1.03] - 2026-12-27

### Changed
- **Help** has a new look, like Download Queue Board's: buttons along the top for each topic (Getting started, Disc images, Options, Making the stick and More), a big title for the page, headings in the app's colour, and lists with bullets and numbers so the steps are easier to follow. The wording is the same, just grouped into pages.

## [1.02] - 2026-12-26
### Changed
- Tidier code behind the scenes: each place where the app quietly steps past a small problem (such as a picture or setting it can't read) now says why. Nothing changes in how the app works.
- Easier-to-see scrollbars in the light look: the scrollbar handle is now a darker shade, so it stands out from the window behind it. The dark look is unchanged.

## [1.01] - 2026-12-25

### Changed
- **Help** now names every button: Eject the stick, Open the logs folder, Put back on the list, Put them all back and Show the file in its folder.

## [1.00] - 2026-12-20
First release.

### Added
- Disc-image list laid out like ISO Library: every `.iso` in the chosen folder and the folders inside it, with a tab for each folder (plus All), a heading for each folder inside a tab, size and what it is on each row, the last tab remembered, a search box with Clear that looks in every tab, and Browse for any `.iso`.
- Remove from list (right-click, the button under the list, or Delete): takes a disc image off the list without touching the file. Remembered in settings; Settings shows them and puts them back, and Browse to one puts it back too.
- Opens each picked image read only and without a drive letter (so no new-drive pop-ups), to tell a Windows installer, a UEFI-bootable image, a BIOS-only image and a hybrid image apart.
- USB stick list: only removable or external USB drives that aren't the Windows, boot or page-file disk, 256 GB or smaller unless Settings allows bigger. A grey line says how many drives were left out and why. Updates by itself when a stick goes in or out.
- Type the stick's drive letter to confirm; the elevated part checks the stick again before wiping.
- GPT (UEFI) or MBR (BIOS and UEFI), FAT32 or NTFS, name on the stick.
- FAT32: a Windows `install.wim` over 4 GB is split into `.swm` parts with DISM.
- Windows 11 extras: skip the TPM, Secure Boot and memory checks, and allow a local account (`autounattend.xml`).
- Raw disk image (dd mode) for hybrid images.
- Check the stick afterwards against the image.
- Fast copy: 16 MB pieces, the next one read from the image while the stick writes the last, and 32 KB FAT32 blocks on sticks of 8 GB or more; the log notes the speed.
- Progress updates never stop the job: if the window is reading the progress file at that moment, the update tries again or waits for the next one.
- Progress with the current file, Cancel, Eject, and a daily log in `%APPDATA%\Bootable USB Maker\logs`.
- Settings (disc-image folder, disc images taken off the list, bigger USB drives, look), Help, About, Light/Dark/Windows look, keys (Ctrl+M, F5, Ctrl+F, Delete, F1).
