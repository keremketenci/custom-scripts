# NVIDIA Instant Replay Guard

Keeps NVIDIA Instant Replay (ShadowPlay) on.

NVIDIA App turns Instant Replay off on its own whenever a window that blocks screen capture opens: password managers like KeePassXC, Task Manager, protected (DRM) video and similar. It doesn't turn it back on when that window is gone, so the next time you want to save a clip there is nothing to save. This script turns Instant Replay back on as soon as NVIDIA App allows it again.

- One file, no extra tools, nothing to install besides the script itself
- Uses NVIDIA App's own local control interface (its MCP server), no clicking or key presses
- Respects your choice: Instant Replay you turned off yourself (Alt+Shift+F10 or the overlay) stays off
- Fixes NVIDIA App's screen capture when it gets stuck and keeps turning Instant Replay on and off
- Runs hidden in the background and starts automatically at logon
- Event driven: it waits for Windows and NVIDIA App to report a change instead of polling, so it uses no CPU while idle

## Requirements

- Windows 10 or Windows 11
- Windows PowerShell 5.1 (built into Windows)
- An NVIDIA graphics card with a recent [NVIDIA App](https://www.nvidia.com/en-us/software/nvidia-app/) that includes the local MCP server this script talks to (tested with NVIDIA App 11.0.9)
- The In-Game Overlay turned on: NVIDIA App > **Settings** > **Features** > **In-Game Overlay**

## Install

1. Download `InstantReplayGuard.zip` from the [InstantReplayGuard release](https://github.com/keremketenci/custom-scripts/releases?q=InstantReplayGuard&expanded=true) marked **(latest)**. Before extracting, unblock it as described in [If Windows blocks the scripts](https://github.com/keremketenci/custom-scripts#if-windows-blocks-the-scripts), then extract it and keep the files together.
2. Double-click `Setup.cmd`. It runs the script with `-ExecutionPolicy Bypass` for this one run only, so you don't have to change any PowerShell setting.
3. The setup shows what NVIDIA App reports right now:
   ```
   NVIDIA App (http://127.0.0.1:13508/mcp)
     Instant Replay: off
     desktopCapture: True
     ...

   Registry (what the background task watches)
     Instant Replay:   off
     In-Game Overlay:  on
   Install? (Y/n):
   ```
4. Confirm. The script copies itself to `%LOCALAPPDATA%\InstantReplayGuard`, creates a scheduled task named `InstantReplayGuard` and starts it. If Instant Replay is off, it is turned on right away.

Done. From now on Instant Replay is turned back on whenever NVIDIA App turns it off, including after rebooting your PC.

### After installing: you can delete the downloaded folder

The install folder `%LOCALAPPDATA%\InstantReplayGuard` has everything the background task needs:

- `InstantReplayGuard.ps1`: the copy the scheduled task runs
- `InstantReplayGuard.exe`: starts that copy, so Task Manager shows it as NVIDIA Instant Replay Guard
- `Uninstall.cmd`: removes it again
- `config.json`, `status.txt`: settings and what the task is doing right now
- `guard.log` (and `guard.old.log`): the log of earlier runs too, kept across restarts of the PC, up to about 512 KB in total
- `user-off`: only while Instant Replay is turned off by hand

Keep the downloaded folder only if you want to run the setup again later.

## When it turns Instant Replay back on

NVIDIA App writes the Instant Replay setting to the registry, also when it turns it off by itself. The script waits for that change, then:

1. **A window that blocks screen capture is open** (e.g. KeePassXC, Task Manager): NVIDIA App won't keep Instant Replay on while it is, so the script doesn't ask yet. It waits until that window is **closed or hidden** (e.g. KeePassXC sent to the tray with its close button), then turns Instant Replay on within about a second. A window minimized to the taskbar or left on another virtual desktop still counts as open, NVIDIA App still refuses then.
2. **Otherwise** it turns Instant Replay on right away (after half a second, so a burst of changes becomes one check).
3. If NVIDIA App doesn't keep it on anyway (it accepts the request but turns Instant Replay off again within a second, e.g. for protected (DRM) video in a browser), the script doesn't keep retrying. It reads which program NVIDIA App blames from NVIDIA App's own capture log and logs it. As soon as that program has closed or hidden all its windows, it turns Instant Replay on again within a few seconds. Otherwise it tries again when you **switch to another window**, **minimize** one, **unlock** your PC, **wake it from sleep**, **change the display setup** or **NVIDIA App starts**, at most once every 10 seconds. Each time NVIDIA App turns it off again (right away, or within 10 minutes), the pause doubles, up to 10 minutes. So if NVIDIA App keeps refusing for a long time (it can get stuck like that until the PC restarts), you don't get its "Instant Replay on / off" notifications every few seconds. Unlocking your PC, waking it from sleep and NVIDIA App starting again reset the pause.
4. As soon as Instant Replay is on again, it stops listening to window events and only waits for the registry again.

**NVIDIA App's screen capture got stuck.** Sometimes NVIDIA App's screen capture stops working (its log shows errors like `NVFBC_ERROR_DRIVER_FAILURE` or `NVFBC_ERROR_INVALIDATED_SESSION`, e.g. after hours of use, a display change, a game start or an anti-cheat like FACEIT starting). NVIDIA App then keeps starting Instant Replay, failing and stopping it again by itself, so its "Instant Replay on / off" notifications flash until the PC restarts. When NVIDIA App stops Instant Replay for this twice within two minutes, the script restarts NVIDIA App's capture process and its overlay, the same as turning the In-Game Overlay off and on. That takes a few seconds and needs no admin rights. As soon as the overlay is running again, the script turns Instant Replay back on, also while a game runs full screen. It does this at most once every 15 minutes; if the capture is still stuck after that, the log says so and a restart of the PC helps.

It also checks once when it starts (at logon), when you unlock your PC and when it wakes from sleep.

## Turning Instant Replay off on purpose

Just turn it off as usual, with **Alt+Shift+F10** or the switch in the overlay (Alt+Z). NVIDIA App's capture log tells the script whether Instant Replay was turned off by hand or by NVIDIA App itself. Turned off by hand, it stays off, also after a restart, until you turn it on again. Then the script watches it as before.

Turning the **In-Game Overlay** off in NVIDIA App > Settings > Features also makes the script leave Instant Replay alone until you turn the overlay on again.

If NVIDIA App's capture log can't be read (e.g. a future NVIDIA App version writes it elsewhere), the script can't tell the difference and turns Instant Replay back on in every case, as before. Then use the overlay setting, stop the task until the next logon (`Stop-ScheduledTask InstantReplayGuard`) or uninstall it.

## Uninstall

Double-click `Uninstall.cmd`. If you no longer have the downloaded folder, use the one in the install folder: press `Win + R`, paste `%LOCALAPPDATA%\InstantReplayGuard` and double-click `Uninstall.cmd` there.

This removes the scheduled task and the installed files. Instant Replay stays as it is now.

## Other options

| Command | What it does |
|---|---|
| `-Status` | Shows what NVIDIA App reports, the registry values the task watches, and what the task is doing (with its recent log) |
| `-Once` | Turns Instant Replay on once if it is off (also when it was turned off by hand), then exits |
| `-Run` | Background mode (what the scheduled task runs). Run it in a normal window to see the log |
| `-McpUrl <url>` | NVIDIA App's MCP server address, if it isn't the default `http://127.0.0.1:13508/mcp`. Given to the setup, it is saved for the task |

Run them from the install folder, e.g. press `Win + R`, paste `%LOCALAPPDATA%\InstantReplayGuard`, right-click an empty spot → **Open in Terminal**, then:

```
powershell -ExecutionPolicy Bypass -File .\InstantReplayGuard.ps1 -Status
```

## How it works

The script uses embedded C# compiled at runtime with `Add-Type`:

- **Controlling Instant Replay:** NVIDIA App runs a local [MCP](https://modelcontextprotocol.io) server at `http://127.0.0.1:13508/mcp` (only reachable from this PC). The script opens a session, reads `nvapp_overlay_get_status`, turns Instant Replay on with `nvapp_overlay_capture` (`toggle_instant_replay`, `enable: true`), reads the status again two seconds later to see if NVIDIA App kept it on, and closes the session. NVIDIA App allows only a few sessions at a time, so none is kept open. The script never turns Instant Replay off and never saves a clip.
- **Noticing it was turned off:** NVIDIA App stores its settings in `HKCU\Software\NVIDIA Corporation\Global\ShadowPlay\NVSPCAPS`. The value `{1B1D3DAA-601D-49E5-8508-81736CA28C6D}` is 1 while Instant Replay is on and 0 while it is off, `IsShadowPlayEnabledUser` is 0 when the In-Game Overlay is turned off. The script asks Windows to signal it when that key changes (`RegNotifyChangeKeyValue`), so it doesn't read it over and over.
- **Windows that block screen capture:** before asking NVIDIA App, it looks for a visible window with a display affinity set (`GetWindowDisplayAffinity`), the Windows feature these apps use to hide from screenshots and recordings. If there is one, it watches only that program's windows (`SetWinEventHook` for that process) to notice when they are closed or hidden.
- **Why it was turned off:** on each change it reads the new lines of NVIDIA App's capture log (`C:\ProgramData\NVIDIA Corporation\ShadowPlay\CaptureCore.log`). `cmd: (IR_STOP)` means turned off by hand. `IsDVRDisableRequired YES : err(121:0)` with `Protected Content is running by PID ...` means protected content; the script then watches that program's windows the same way. Another error code (e.g. `104:505`) means its capture failed; twice within two minutes, the capture is stuck.
- **Restarting a stuck capture:** it ends NVIDIA App's capture process (the `nvcontainer.exe` that runs the `SPUser` plugins) and the `NVIDIA Overlay.exe` processes of your session. NVIDIA App starts the capture process again within a second, then the script starts the overlay again. The overlay needs a few seconds to connect, so the script asks NVIDIA App again after 2, 4, 8 ... seconds (up to 10 minutes apart) until it answers, then turns Instant Replay on. These are only status requests, no "on / off" notifications. The same happens at logon when the overlay starts later than the script.
- **Trying again:** only while Instant Replay is off, window hooks (`SetWinEventHook`) report window switches and minimizing. A hidden window receives unlock, resume from sleep and display change messages, and a file watcher sees NVIDIA App writing `server.json` when its MCP server starts (e.g. at logon, when it wasn't reachable yet).
- The scheduled task starts `InstantReplayGuard.exe` at logon as your user. Setup compiles this small program into the install folder; it runs the installed script inside its own process, without a window, so Task Manager shows the script as **NVIDIA Instant Replay Guard** (Processes tab, under Background processes) with its own memory and CPU use. The task has no time limit and restarts if the script fails. Stopping the task (`Stop-ScheduledTask` or **End** in Task Scheduler) ends it.
- If Windows doesn't let that program run (Smart App Control blocks unsigned programs), setup notices and the task runs the script through `conhost.exe --headless powershell.exe` instead, so no window is shown either. Task Manager then shows it as Windows PowerShell. Stopping the task then ends `conhost.exe`, and the script exits together with it.

If a future NVIDIA App version renames the registry value, the script still works: it then asks NVIDIA App on every change of that registry key instead.

## Troubleshooting

- **Check that it is running:** run `-Status` (see above). `Task: Running` and a `State:` line mean it works. The recent log shows what it did, e.g. `Instant Replay was off, turned it back on`.
- **Watch it work:** stop the task with `Stop-ScheduledTask InstantReplayGuard`. Then run the installed script with `-Run` in a normal PowerShell window and press Alt+Shift+F10 to turn Instant Replay off. You should see `Instant Replay was turned off by hand ...`; press it again to turn it back on. Open KeePassXC (or another app that blocks screen capture) and you should see `... waiting for it to be closed or hidden`. Close the window and start the task again with `Start-ScheduledTask InstantReplayGuard`.
- **`NVIDIA App is not running (or its MCP server is off)`:** start NVIDIA App, or update it if it is older than version 11. The task notices when it starts.
- **`The In-Game Overlay is not running yet`:** NVIDIA App is running but the overlay isn't (yet). The script keeps asking with growing pauses. If the line stays the last one, check that it is on in NVIDIA App > Settings > Features > In-Game Overlay.
- **What happened earlier:** `status.txt` only has the current run. `guard.log` in the install folder has the log of earlier runs too, also from before the PC restarted.
- **It stays off and the log says a window of some program blocks screen capture:** that program has a window open, maybe minimized to the taskbar. Close it (or send it to the tray).
- **The log says `NVIDIA App didn't keep it on ... it reports protected content from <program>`:** that program shows something NVIDIA App isn't allowed to record (e.g. DRM video). Close it or hide its windows, then Instant Replay comes back within a few seconds.
- **The log says `NVIDIA App didn't keep it on (N times in a row)` without a program:** NVIDIA App itself won't keep Instant Replay running. If it lasts, turn the In-Game Overlay off and on, or restart the PC. The script tries again less and less often, at most every 10 minutes.
- **The log says `NVIDIA App's screen capture is still stuck`:** restarting NVIDIA App's processes didn't help this time. Restart the PC.
- **It stays off and the log says `turned off by hand`, but you didn't:** another program that controls NVIDIA App (e.g. an AI assistant through its MCP server) turned it off. Turn it on again with Alt+Shift+F10 or run `-Once`.
- **`Too many active sessions`:** other programs that use NVIDIA App's MCP server (e.g. an AI assistant) have used up its sessions. NVIDIA App frees them after a while; the script tries again at the next window switch.
