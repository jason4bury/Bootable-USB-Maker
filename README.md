<p align="center">
  <img src="assets/Bootable-USB-Maker.png" alt="Bootable USB Maker icon" width="128">
</p>

# Bootable USB Maker

Make a bootable USB stick from a Windows or Linux disc image, safely.

![Version](https://img.shields.io/badge/version-v1.01-blue) ![Platform](https://img.shields.io/badge/platform-Windows-0078D6) ![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE) ![Licence](https://img.shields.io/badge/licence-MIT-green) ![Last commit](https://img.shields.io/github/last-commit/jason4bury/Bootable-USB-Maker)

## ✨ Features

Bootable USB Maker is a PowerShell/WPF tool that turns a disc image (an `.iso` file) into a USB stick a PC can start from: a Windows installer, a Linux live or install image, or a rescue disc. It's built to never wipe the wrong drive.

- **Your disc images in one list**: every `.iso` in the folder you choose (and the folders inside it), with its size and what it is. Laid out like ISO Library: a tab for each folder (plus **All**), and a heading for each folder inside a tab; the last tab is remembered. Search as you type (it looks in every tab), or **Browse** for an `.iso` anywhere else. Right-click one and choose **Remove from list** (or press Delete) to hide an image you don't want listed; the file isn't touched, and Settings puts it back.
- **Knows what each image is**: it opens the image read only for a moment and tells you whether it's a Windows installer, an image that starts UEFI PCs (like most Linux images), one for older BIOS PCs only, or a hybrid image that can be written byte for byte.
- **Only USB sticks are listed**: never a drive inside the PC, the drive Windows runs from or one with the page file on it, and USB drives over 256 GB only if you allow them in Settings. A grey line says how many drives were left out and why. The list updates by itself when you plug a stick in.
- **You type the stick's letter** before anything is wiped, and the stick is checked again at the moment of wiping, in the part that runs as admin too.
- **UEFI (GPT) or older BIOS PCs too (MBR)**, **FAT32 or NTFS**, and the name on the stick.
- **Big Windows images fit on FAT32**: an `install.wim` over 4 GB is split into `.swm` parts with Windows' own DISM, which Windows Setup reads by itself.
- **Windows 11 extras**: skip the TPM, Secure Boot and memory checks, and allow a local account, through an `autounattend.xml` on the stick. Setup still asks all its usual questions.
- **Raw disk image (dd mode)** for hybrid images: written byte for byte, then read back.
- **Check afterwards**: every file on the stick (or every byte, in dd mode) compared with the image.
- **Progress, Cancel and Eject**, with a log of every stick made.
- **Light or dark**: Light, Dark or the same as Windows.

## 🖼️ Screenshots

![Bootable USB Maker main window](docs/screenshots/main-window.png)

![Bootable USB Maker in the dark look](docs/screenshots/main-window-dark.png)

## 📋 Requirements

- Windows 10 or 11.
- Windows PowerShell 5.1 (built into Windows) with .NET Framework 4.7.2 or later.
- Admin rights to wipe the stick (Windows asks once each time you make one).
- A USB stick big enough for the disc image.

## 📦 Installation

1. Download `Bootable-USB-Maker-v1.01.zip` from the [latest release](../../releases/latest) and unzip it wherever you like to keep it.
2. Double-click **Bootable USB Maker.cmd** in the unzipped folder. It makes a **Bootable USB Maker** shortcut there and in the Start menu, and starts the tool. From then on, use the shortcut, the Start menu or a pinned taskbar button.

Nothing is installed and no Windows settings are changed. The shortcut runs the script with PowerShell's execution policy bypassed for that run only.

**From the repo:** clone it and double-click **Start Bootable USB Maker.cmd**.

### Why no exe

Home tools used to ship as PS2EXE exes, and antivirus programs (ESET among them) kept flagging those exes as generic trojans by mistake. A plain script and a shortcut give the same one-click start without the false alarms, and you can read exactly what runs.

### Build a release

Double-click **Build.cmd** in the repo folder. It reads `build.json`, checks every script for syntax errors and that `$script:AppVersion` matches the newest `CHANGELOG.md` entry, runs PSScriptAnalyzer if it's installed, copies the release files into `..\Builds\Bootable USB Maker v<version>\`, zips that folder for the GitHub release, refreshes `..\Builds\Bootable USB Maker.lnk` (what the Home Launcher starts) and scans the result with ESET's command-line scanner if it's installed.

## 🚀 Usage

1. Start Bootable USB Maker. The first time, press **Choose folder...** and pick the folder you keep your disc images in (you can change it in **Settings**).
2. **Disc image**: pick one from the list (type in the search box to find it), or press **Browse...**. The panel under the list says what it is. To take one off the list (only the entry, never the file), right-click it and choose **Remove from list**, press **Remove from list**, or press Delete; **Settings** lists them and puts them back.
3. **USB stick**: plug one in. It appears by itself; **Refresh** (F5) looks again.
4. **Options**: the usual choice is **UEFI PCs (GPT)** and **FAT32**. Tick the **Windows 11 extras** you want for a Windows image, **Write as a raw disk image** for a hybrid image that needs it, and **Check the stick afterwards** if you like.
5. Press **Make USB stick...** (Ctrl+M), type the stick's drive letter and say yes to Windows' admin question.
6. When it says the stick is ready, press **Eject the stick**. To start a PC from it, switch on pressing its boot menu key (often F12, F11, F9, F8 or Esc) and choose the stick.

### What the options do

| Option | What it does |
| --- | --- |
| Starts on: UEFI PCs (GPT) | One GPT partition. Starts nearly every PC from 2012 on, with Secure Boot on for Windows and most Linux images. |
| Starts on: Older PCs too (MBR) | One active MBR partition. For a Windows image, Windows' boot code is added with the image's own `bootsect.exe`, so it starts old BIOS PCs as well as UEFI ones. A Linux stick made by copying files still starts UEFI PCs only: write it as a raw disk image for BIOS PCs. |
| FAT32 | Starts every UEFI PC. Windows formats FAT32 up to 32 GB, so a bigger stick gets a 32 GB partition. A Windows `install.wim` over 4 GB is split into `install.swm` parts. |
| NTFS | Holds files of any size, but most UEFI PCs can't start from it. The app warns you when you pick it. |
| Windows 11 extras | An `autounattend.xml` at the top of the stick: `LabConfig` keys (`BypassTPMCheck`, `BypassSecureBootCheck`, `BypassRAMCheck`) in the `windowsPE` pass, and `BypassNRO` plus no online-account screens for a local account. Nothing else is answered. Microsoft can change Setup so these stop working. |
| Write as a raw disk image | Only for hybrid images. The image goes onto the stick byte for byte, and the other options don't apply. |
| Check the stick afterwards | Takes the stick offline and back so Windows reads the stick itself, then compares every file (or, in dd mode, every byte) with the image. |

### Safety

- The list only ever shows disks on the USB bus that Windows treats as removable or external, that aren't the disk Windows runs from or starts from, don't hold the page file and are 256 GB or smaller (unless Settings allows bigger ones).
- Before anything is wiped you type the stick's drive letter (or WIPE, if it has none).
- The part that runs as admin looks at the disk again and stops unless it's still the same stick and still passes every check above. Disk changes all go through that one part.
- The disc image is opened read only, and it can't be on the stick being wiped.

## ⚙️ Configuration

**Where settings live:** `%APPDATA%\Bootable USB Maker\settings.json` (your disc-image folder and choices) and `%APPDATA%\Bootable USB Maker\logs\` (a log for each day, saying what was wiped and written). Nothing is sent anywhere. **Settings** in the app sets the disc-image folder, whether USB drives over 256 GB are listed, and the look. Help explains every option.

## 📝 Changelog

See [CHANGELOG.md](CHANGELOG.md).

## 📄 Licence

[MIT](LICENSE). Copyright (c) 2026 Jason Rhodes.

Windows is a trademark of Microsoft. This tool isn't made or endorsed by Microsoft.

Created by Jason Rhodes, built with Claude (Anthropic).
