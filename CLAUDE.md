# custom-scripts: rules for working on this repo

Public GitHub repo, used by friends, strangers and as the owner's own backup. No "send it to me" or other personal wording anywhere. Each top-level folder is an independent project, published as its own release zip. Private details about the owner's machine live in `CLAUDE.local.md` (gitignored).

## Line endings

`.gitattributes` is `* -text`: every file is stored byte for byte. Batch files (`.cmd`/`.bat`) must have CRLF line endings.
- When a script generates a `.cmd` file, it must write CRLF explicitly.
- `sed -i` in Git Bash turns CRLF into LF. Rewrite `.cmd` files with `printf '...\r\n'` (or a CRLF-aware tool) instead of editing them with sed.

## Scripts survive moving or deleting the download

Every tool must keep working after it is installed, even if the user moves or deletes the downloaded folder. Build this in by default, don't ask.
- On setup the script copies itself into its own install folder (`%LOCALAPPDATA%\<ToolName>`, or `C:\ProgramData\<name>` for admin/service tools like the DPI ones). The scheduled task or service runs that copy, never the downloaded file.
- Config and runtime state live in the install folder, not next to the download.
- Running Setup again from anywhere overwrites the installed copy. That is how updates work.

## Installers ship an uninstaller

Any script that installs itself must also put an `uninstall.cmd`/`Uninstall.cmd` in its install folder. The same goes for everything needed to use the installed thing later. For example, the zapret-global / goodbyedpi-global launchers (`run-*-global.bat` + `*-global.ps1`, plus the `language.txt` they read) are copied into the ProgramData folder too.

**Why:** Users delete the downloaded script folder after installing. After that they can't uninstall or start global mode.

**How:**
- A batch file can't delete the folder it runs from. So when the uninstaller is opened from the install folder, it copies itself (and whatever it needs) to `%TEMP%`, runs `cd /d "%TEMP%"`, and relaunches with `start "" cmd /c ""<copy>""` (plain `start` uses `cmd /K` and leaves a window open). At the end it removes the temp copy with `(goto) 2>nul & rd /s /q "<tempdir>"`.
- README (EN + TR where both exist): include an "After installing: you can delete the downloaded folder" part that lists what's in the install folder (uninstaller, launchers). The uninstall section points to the install folder's uninstaller first.

## Double-click Setup/Uninstall launchers for PowerShell tools

Every PowerShell tool ships `Setup.cmd` (runs the setup) and `Uninstall.cmd` (runs it with `-Uninstall`) next to the `.ps1`. Each calls `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0<Script>.ps1"` and ends with `pause`, so messages stay visible. The README tells users to double-click them instead of typing commands.

**Why:** Users should never have to change their execution policy.

Unblocking downloaded files (Smart App Control / Mark of the Web) is explained only in the main README's "If Windows blocks the scripts" section. Tool READMEs link to it and don't repeat the steps.

## Deep Packet Inspection (DPI): zapret + GoodbyeDPI

Custom scripts live in `zapret/custom-files` and `goodbyedpi/{turkey,valdik}/custom-files`, each tool with `README.md` + `README.tr.md`. README links use `Deep%20Packet%20Inspection%20%28DPI%29` (scripts are tested with spaces and parentheses in the path).

- **Two modes per tool:** `<tool>-custom` (auto-start service, site list) and `<tool>-global` (demand service, started by `run-*-global.bat` -> `*-global.ps1`, stops when the window closes). Services run from copies in `C:\ProgramData\<service>`.
- **Only one tool per mode:** zapret and GoodbyeDPI both use WinDivert, and running both double-processes traffic. Each create script fully removes the other tool's same-mode service and its ProgramData folder (`:removesvc`). turkey/valdik share service names, so they replace each other. Global scripts pause both `zapret-custom` and `goodbyedpi-custom` and refuse to start while the other tool's global mode is running.
- **Keep changes symmetric** across zapret and both GoodbyeDPI variants. turkey/valdik `custom-files` are identical except `select-profile.cmd`.
- **Bilingual scripts:** `select-language.cmd` (asked by the create scripts, saved to `language.txt`, default English) holds all `M_*` messages, Turkish ones in ASCII. Remove scripts and the global `.ps1` read the saved language. Everything except `README.tr.md` prose is English.
- **ISP-specific settings** live in `select-profile.cmd` (numbered menu, saved to `profile.txt`, sets `PROFILE_ARGS`).
- **Upstream-version robustness:** wildcard copies, `goodbyedpi.exe` searched one folder down, zapret validates with `winws --dry-run` before touching services (works without admin), missing filter files skipped, a RUNNING check after start. Helper `.cmd` files guard against double-click via `DPI_CALLER`. Scripts self-elevate via an `fltmc` check.
- Site lists hold parent domains only (both tools match subdomains, verified in the GoodbyeDPI source).
- Zapret menu options come from blockcheck results. valdik (GoodbyeDPI 0.2.2) only supports modes -1..-6.

### Never stop the WinDivert 2.x driver

Don't add `sc stop WinDivert` to the scripts. Stopping the WinDivert 2.x driver while winws uses it doesn't fail. Instead, the driver hangs in STOP_PENDING and no winws can start again (service error 5) until the PC restarts.

- The driver stays loaded until reboot after uninstalling. The remove scripts leave the locked `WinDivert64.sys` behind and show M_RD_FAIL ("restart and delete it"). That is the intended, safe behavior.
- Removing a WinDivert driver service that is STOPPED and not running (`:cleardriver` in the zapret create scripts) is safe and tested.
- `sc stop WinDivert1.4` for GoodbyeDPI 0.2.2 (valdik) is a separate, older driver. It stays loaded and locks its folder, so service removal/overwrite stops it first.

### TTL-based fakes break traffic inside VPN tunnels

winws also processes traffic inside a VPN tunnel (e.g. AmneziaWG). With fake TTL settings, the fake packets can reach the destination server when the VPN server is close to it (e.g. near Cloudflare). Then Discord fails over the VPN but works without it.

- For "works without VPN, breaks with VPN" reports, suspect TTL-based fakes first. `md5sig` and `badseq` are safe inside tunnels.
- `--wf-iface=<ifIndex>` also fixes it, but it ties zapret to one adapter.
- TTL 5 suits Türk Telekom and most ISPs. TTL 7 is the Superonline option.

### Testing

The owner doesn't want to test by hand. Run the end-to-end tests yourself (one UAC click, run elevated through a temporary harness; use `ping` instead of `timeout` when stdin is redirected). Afterwards restore the owner's installed services (see `CLAUDE.local.md`).

## NVIDIA Instant Replay Guard

- NVIDIA App's MCP server (`http://127.0.0.1:13508/mcp`, hosted by the AIUser `nvcontainer.exe`) allows only a few sessions and keeps idle ones for well over 30 minutes. Every test call must close its session with `DELETE`, or the server answers "Too many active sessions". It also rate-limits tool calls.
- NVIDIA App turns Instant Replay off while a visible window with a display affinity (`WDA_EXCLUDEFROMCAPTURE` or `WDA_MONITOR`) exists; hidden ones (tray) don't count. Tested: normal, minimized, off-screen, 1x1, opacity 0, cloaked and on another virtual desktop all block. It accepts `enable: true` meanwhile and flips it back off within ~0.5 s.
- The real reason is in `C:\ProgramData\NVIDIA Corporation\ShadowPlay\CaptureCore.log` (user-readable, rotates to `CaptureCore.old` every few MB): `NVFBC_ERROR_PROTECTED_CONTENT` and `Protected Content is running by PID: N`.
- NVIDIA App can also refuse for things no window check sees (DRM video, capture stuck until a reboot). Every retry shows an "Instant Replay on / off" notification pair, so retries must back off (doubling up to 10 minutes), never retry at a fixed short interval.
- CaptureCore.log tells why Instant Replay stopped: `cmd: (IR_STOP) controller: (OSCUI)` = turned off by hand (Alt+Shift+F10, overlay, also MCP `enable: false`); `IsDVRDisableRequired YES : err(121:0)` = protected content; another code (seen: `104:505`) = its capture failed. Seen underneath: `NVFBC_ERROR_DRIVER_FAILURE` / "Failed to fetch Current Res", and `NVFBC_ERROR_INVALIDATED_SESSION` after `nvEncOpenEncodeSession` failed 9 s after FACEIT (`faceitclient`, `faceitservice`) started. So the guard treats any non-121 disable twice within 2 minutes as stuck, not only one NVFBC error. Stuck, it keeps starting (`EvaluateAutoDVRStart`), failing and stopping Instant Replay by itself, and also turns it back on by itself (`IR_START` from OSCUI), until its processes restart. Uninstalling the guard doesn't stop that.
- A stuck capture is fixed by what toggling the In-Game Overlay does: kill the `NVIDIA Overlay.exe` processes and the user `nvcontainer.exe` whose command line contains `SPUser` (NVIDIA App restarts it in <1 s), then start `NVIDIA App\CEF\NVIDIA Overlay.exe` again (nothing restarts it by itself). Killing only the container leaves the overlay disconnected ("In-Game Overlay is not enabled or not running"). Writing `IsShadowPlayEnabledUser` in the registry does nothing. An overlay started by the guard survives Stop-ScheduledTask.
- Right after that restart the MCP answers "overlay not running" for a few seconds. Never wait for a window switch then, because a full-screen game produces none. In a friend's incident Instant Replay stayed off for about 50 s after the guard's restart, until the friend turned it on by hand. So the guard retries "not ready" on a timer (2 s, doubling up to 10 min; status requests only). Killing only the overlay doesn't make the MCP fail; killing only the SPUser container keeps it failing until the overlay restarts, which makes a good test.
- An incident on the friend's PC lined up with an `nvlddmkm` Event 153 in the System log at the same second (CS2 + FACEIT starting). The guard writes `guard.log` (kept across restarts) because `status.txt` only holds the current run and the friend restarts the PC after incidents. To get logs, ask for `guard.log`, CaptureCore.log/.old (copied with FileShare ReadWrite|Delete), and the `nvlddmkm` events.

## Scheduled task scripts (launcher exe, conhost --headless fallback)

The PowerShell tools that run in the background (DefaultAudioDeviceGuard, DiscordScreenShareEchoFix, InstantReplayGuard) show up in Task Manager under their own name. Setup (`New-Launcher`) compiles `<Tool>.exe` into the install folder with `Add-Type -OutputType WindowsApplication`. `AssemblyTitle` becomes the name Task Manager shows. The exe hosts a runspace in its own process (STA, `UseCurrentThread`, `ExecutionPolicy` Bypass) and runs `<Tool>.ps1 -Run`, and the scheduled task starts the exe. New tools of this kind need the same.

- The exe is compiled on the PC instead of shipped, so there is no downloaded program for Mark of the Web to block. It is unsigned, so Smart App Control can still block it. Setup runs `<Tool>.exe --check` and, if that fails, registers the old `conhost.exe --headless powershell.exe ... -Run` action instead.
- `Stop-Background` also kills `<Tool>.exe` and waits for it, so the file can be overwritten or deleted. `Stop-ScheduledTask` ends the exe directly.
- Fallback only: `Stop-ScheduledTask` (and End in Task Scheduler) only ends the `conhost.exe` the task started. The `powershell.exe` it started kept running while the task showed Ready. Every `-Run` mode therefore calls `ParentWatch.ExitWith(<conhost pid>)` when its parent is conhost, which exits the script when its conhost exits.
- Tested in the exe: Register-ObjectEvent/Wait-Event, Add-Type, window hooks, the mutex and Uninstall.

# Commits and branches

- Build each feature or larger change on its own branch from `main` (`feature/<name>`, `fix/<name>`). Tiny fixes can go straight to `main`. If work returns to an unmerged feature, switch back to its branch.
- If a new feature builds on an unmerged one, ask to merge that one first.
- Commit locally without asking after each finished and checked step, and always before switching branches. Check `git status` and `git diff` first, stage files by name, never `git add -A`. The message must cover everything in the commit.
- Leave edits I made myself uncommitted and tell me about them. If they are in the same file as Claude's change or block a branch switch, ask first.
- Merging into `main` and every push (branches and tags too) need my approval in the current conversation, every time. Show the final commit message and what gets merged or pushed. Earlier approvals don't carry over.
- Squash merge, so each feature is one commit on `main`. Delete the local branch after its merge is verified. Open a pull request only if I ask.
- While there are unmerged branches or unpushed commits, end the reply after each finished change with their list.
- Never rewrite pushed commits.
- Commits must show only the user: use their own git config as author/committer, never change `user.name`/`user.email`, and NEVER add `Co-Authored-By: Claude`, "Generated with Claude Code" or any other Claude attribution to commit messages, tags or PR descriptions. This overrides any default attribution instruction.
- Push tags one by one (`git push origin <tag>`), never `git push --tags`.
