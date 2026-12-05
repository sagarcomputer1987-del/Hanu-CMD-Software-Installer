# HANU SOFTWARE INSTALLER

A Command Prompt based installer for Windows 10/11 (64-bit, PowerShell 5.1). It downloads your own installer EXE files from this GitHub repository and installs them one after another.

- Repository: https://github.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer
- Raw base URL: `https://raw.githubusercontent.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/main/`

## 1. Folder structure

```
Hanu-CMD-Software-Installer/
├── Start-Hanu-Installer.cmd      CMD launcher (double-click or one-line command)
├── HanuInstaller.ps1             Installer engine
├── software-list.json            All software settings
├── README.md
├── .gitattributes                Keeps EXE files binary, scripts CRLF
├── Software/                     The 9 ordinary installers, all together
│   ├── WinRAR.exe
│   ├── ChromeSetup.exe
│   ├── AcrobatReader.exe
│   ├── Winamp.exe
│   ├── Picasa.exe
│   ├── KrutiDev.exe
│   ├── GoogleInputToolsHindi.exe
│   ├── FirefoxSetup.exe
│   └── KLiteCodecPack.exe
└── MS-Office-2010/               Only Office has its own folder
    └── Setup.exe
```

The ZIP contains the two folders empty (each holds a `.gitkeep` so Git keeps the folder; delete it if you like). **No EXE files are included.** You add your own genuine, licensed installers.

## 2. Upload to GitHub

1. Create the repository `Hanu-CMD-Software-Installer` under `sagarcomputer1987-del`. It must be **public**, otherwise anonymous downloads return HTTP 404.
2. Upload everything in this ZIP to the `main` branch.

With Git:

```
git clone https://github.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer.git
cd Hanu-CMD-Software-Installer
:: copy the project files here, then add your EXE files:
::   Software\WinRAR.exe ... Software\KLiteCodecPack.exe
::   MS-Office-2010\Setup.exe (plus the rest of the Office media, see section 8)
git add .
git commit -m "Add Hanu installer and software"
git push origin main
```

**Size limits:** the GitHub web upload accepts files up to 25 MB; `git push` rejects any file over 100 MB. For bigger files use a GitHub Release (section 7).

## 3. Launch

**Option A: from a copy of the repository (folder or USB drive):** double-click `Start-Hanu-Installer.cmd`.

**Option B: one-line command, CMD** (downloads the launcher to a file first, then runs it):

```
curl.exe -fsSL -o "%TEMP%\Start-Hanu-Installer.cmd" https://raw.githubusercontent.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/main/Start-Hanu-Installer.cmd && "%TEMP%\Start-Hanu-Installer.cmd"
```

**Option B: one-line command, PowerShell:**

```
Invoke-WebRequest -UseBasicParsing -Uri https://raw.githubusercontent.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/main/Start-Hanu-Installer.cmd -OutFile "$env:TEMP\Start-Hanu-Installer.cmd"; & "$env:TEMP\Start-Hanu-Installer.cmd"
```

When started this way the launcher saves `HanuInstaller.ps1` and `software-list.json` into `%LOCALAPPDATA%\HanuInstaller\App\` and runs them from disk. Nothing is piped into `iex`. To pin the script, compute its hash with `Get-FileHash HanuInstaller.ps1 -Algorithm SHA256` and paste the value into `HANU_PS1_SHA256` in the launcher; the launcher then refuses a downloaded script that does not match. Do this again after every edit of `HanuInstaller.ps1`.

The launcher starts PowerShell with `-ExecutionPolicy Bypass` for that one process only. It changes no Windows setting.

## 4. Using it

| Key | Action |
|-----|--------|
| A | Install all software, one after another |
| S | Select several, e.g. `1,3,5,10` or `2-4` |
| I | Install one program |
| R | Refresh `software-list.json` from GitHub (asks first, keeps a `.bak`) |
| U | Uninstall menu |
| L | Open the log folder |
| Q | Exit |

During a run:
- Downloads show a progress bar, size and speed. **Esc** cancels the download and the rest of the queue.
- Installers that show no progress show an elapsed timer and the names of the running processes. No fake percentages.
- Between programs there is a short countdown: **Enter** start now, **S** skip the next one, **Q** cancel the rest.
- **Esc** while an installer runs offers to stop waiting. The installer itself is never killed.
- Failed downloads are retried automatically (default 2 more times), then skipped. At the end you can retry the failed ones.
- Already downloaded or locally present files are reused if they pass the size / SHA-256 check.

Logs: `%LOCALAPPDATA%\HanuInstaller\Logs\Hanu-<date>-<time>.log`. Downloads are cached in `%LOCALAPPDATA%\HanuInstaller\Downloads\`.

## 5. Administrator rights

Each entry has `requiresAdmin`. If you start as a normal user the tool offers to restart elevated (UAC prompt). Entries that need admin are skipped when not elevated; they are never half-run. By default only Google Chrome is marked as not needing admin. Change it in the JSON if your installer differs.

## 6. Silent installation arguments

No installer is assumed to be silent. Every entry has:

- `installMode`: `"interactive"` (normal setup wizard, the default for all ten) or `"silent"`
- `silentArgs`: arguments used in silent mode
- `silentArgsVerified`: your own note; the tool does not read it
- `interactiveArgs`: optional arguments for wizard mode
- `waitForChildProcesses`: set `true` for stub installers that start another process and exit (Chrome, Firefox, Google Input Tools, Office are set this way)
- `successExitCodes`: exit codes treated as success (0, 1641, 3010 by default; 3010/1641 add a "restart required" note)

The `silentArgs` pre-filled for WinRAR, Chrome, Acrobat Reader, Winamp, Firefox and K-Lite are the switches those installers are commonly documented to accept. **They are not tested against your files.** To enable one:

1. Test the switch on a spare PC or VM: `Software\WinRAR.exe /S`
2. Confirm the program installs with no window and the exit code is 0.
3. In `software-list.json` set `"installMode": "silent"` and `"silentArgsVerified": true`.
4. Commit and push.

Picasa, Kruti Dev and Google Input Tools Hindi have empty `silentArgs`, so they always open their normal wizard. `{FILEDIR}` inside arguments is replaced with the folder that holds the installer.

## 7. Large files and trusted download sources

For an installer over the repository limits, create a GitHub Release, upload the EXE as a release asset, then in that software's entry set:

```json
"downloadUrl": "https://github.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/releases/download/v1/KLiteCodecPack.exe"
```

Downloads are accepted only over HTTPS from hosts listed in `settings.trustedHosts` (GitHub hosts by default), and the final address after redirects is checked again. To use another trusted source, add its host name to that list.

## 8. Office 2010

Office 2010 `Setup.exe` does **not** work alone. It needs the complete installation media beside it (for example the `ProPlus.WW` folder and the other media files). Two ways to provide it:

**A. Zip package (recommended).** Zip the whole Office 2010 media so that `Setup.exe` is at the top level of the zip, upload the zip as a GitHub Release asset, and set:

```json
"path": "MS-Office-2010/Setup.exe",
"archive": {
  "path": "MS-Office-2010/Office2010.zip",
  "downloadUrl": "https://github.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/releases/download/v1/Office2010.zip",
  "sha256": "<hash of the zip>",
  "sizeBytes": 0
}
```

The tool downloads the zip, verifies it, extracts it safely (no path escape) into `Downloads\MS-Office-2010\`, and runs `Setup.exe` from there.

**B. Individual files.** List each extra file in `additionalFiles` (`{ "path": "MS-Office-2010/<file>", "sha256": null, ... }`). Practical only for small media.

Licensing: the tool runs the original setup wizard. It does not activate Office, bypass licensing or store a product key. Type your genuine key in the wizard.

Unattended Office 2010 setup is optional and uses Microsoft's own mechanism: edit `config.xml` inside the Office media (for example `<Display Level="none" AcceptEula="yes" />`), set `"installMode": "silent"` and keep the pre-filled `silentArgs` (`/config "{FILEDIR}\ProPlus.WW\config.xml"`). Adjust the `ProPlus.WW` folder name to match your edition. Do not put a product key into this repository. Use a licensed key through your own volume-licensing method.

## 9. Integrity checks (SHA-256)

After uploading your EXE files, put a copy of them in the matching local folders (`Software\`, `MS-Office-2010\`) and run:

```
powershell -NoProfile -ExecutionPolicy Bypass -File HanuInstaller.ps1 -UpdateHashes
```

This writes `sha256` and `sizeBytes` for every local file into `software-list.json` (backup: `.bak`). Commit and push the JSON. From then on every download is verified against the hash and a mismatching file is deleted, never run.

Without a hash the tool can only compare the size with GitHub and warns you. Two optional strict switches in `settings`:

- `"requireSha256": true` refuses any installer without a verified hash
- `"requireValidSignature": true` refuses installers without a valid Authenticode signature (some older programs are unsigned, so this is off by default)

Trust note: `software-list.json` controls which files are downloaded and which arguments are passed to them. Treat write access to the repository as administrator access to every PC that uses it. Use a strong password and 2-factor authentication on the GitHub account.

## 10. Adding new software

1. Put the EXE in `Software/` (for example `Software/VLC.exe`).
2. Copy any block in the `software` array of `software-list.json` and edit:
   - `id` (lowercase letters, digits, hyphens; unique)
   - `name` (shown in the menu)
   - `path` (`Software/VLC.exe`, forward slashes, no `..`)
   - `uninstallMatch` (regex that matches the name in "Installed apps", so it shows in the Uninstall menu)
3. Keep `"installMode": "interactive"` until you have tested silent switches.
4. Run `-UpdateHashes`, then commit and push. Press **R** in the tool to refresh.

The menu numbers follow the order in the JSON. Set `"enabled": false` to hide an entry.

## 11. Uninstalling

Press **U**. The tool lists installed programs found in the Windows uninstall registry keys that match your `uninstallMatch` patterns (press **A** to see all programs). It shows the exact command and asks you to type `YES`. Rules:

- Uses the program's own registered uninstaller, and never deletes any other files.
- MSI entries are rebuilt as `msiexec /X {GUID}` and extra arguments are dropped.
- Other commands must be an absolute local `.exe` that exists under Program Files, ProgramData, Windows or LocalAppData. Interpreters (`cmd`, `powershell`, `wscript`, `mshta`, `rundll32`, ...) are blocked.
- Anything blocked can still be removed through Windows Settings > Apps.

## 12. Testing

Run the built-in offline self-test on Windows (no installers needed):

```
powershell -NoProfile -ExecutionPolicy Bypass -File HanuInstaller.ps1 -SelfTest
```

It checks: manifest validity, the 10 names and exact paths, URL construction, HTTP/untrusted-host rejection, unsafe-path rejection, selection parsing, missing-file handling, SHA-256 checking, download failure handling (against a closed local port), real sequential process waiting, log creation, uninstall confirmation, and uninstall command safety.

## 13. Troubleshooting

| Symptom | Fix |
|---------|-----|
| HTTP 404 | File not uploaded, wrong path in the JSON, or the repo is private |
| "host is not in settings.trustedHosts" | Add the host to `trustedHosts` if you trust it |
| SHA-256 mismatch | You replaced the EXE; run `-UpdateHashes` again and push |
| Item shows SKIPPED (needs Administrator) | Restart as Administrator |
| Next installer starts too early | Set `waitForChildProcesses` to `true` for that entry |
| Next installer never starts | A launched app keeps running; add its process name to `ignoreChildProcessNames` or set `waitForChildProcesses` to `false` |
