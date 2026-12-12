# InstantReplayGuard.ps1
# Keeps NVIDIA Instant Replay (ShadowPlay) on. NVIDIA App turns Instant Replay off on its own whenever
# a window that blocks screen capture opens (KeePassXC, Task Manager, protected video, ...), and doesn't
# turn it back on when that window is gone. This script turns it back on through NVIDIA App's local MCP
# server, as soon as NVIDIA App allows it again.
#
# Turning the In-Game Overlay off in NVIDIA App is respected: Instant Replay is then left alone.
#
# Event driven: it sleeps until Windows reports something relevant (NVIDIA's Instant Replay setting
# changing in the registry; while Instant Replay is off also the blocking window closing or hiding, a
# window switch, unlock, resume from sleep, a display change or NVIDIA App starting), so it uses no
# CPU while nothing is happening.
#
# Usage:
#   .\InstantReplayGuard.ps1              setup: install and start the background task
#   .\InstantReplayGuard.ps1 -Status      show what NVIDIA App reports and what the background task is doing
#   .\InstantReplayGuard.ps1 -Once        turn Instant Replay on once if it is off, then exit
#   .\InstantReplayGuard.ps1 -Uninstall   remove the background task and installed files
#   .\InstantReplayGuard.ps1 -Run         background mode (this is what the scheduled task runs)
#   -McpUrl <url>                         NVIDIA App's MCP server (default http://127.0.0.1:13508/mcp);
#                                         given to the setup, it is saved for the background task

param(
    [switch]$Run,
    [switch]$Status,
    [switch]$Once,
    [switch]$Uninstall,
    [string]$McpUrl = 'http://127.0.0.1:13508/mcp'
)

$McpUrlGiven = $PSBoundParameters.ContainsKey('McpUrl')

$TaskName   = 'InstantReplayGuard'
$InstallDir = Join-Path $env:LOCALAPPDATA 'InstantReplayGuard'
$Installed  = Join-Path $InstallDir 'InstantReplayGuard.ps1'
$Launcher   = Join-Path $InstallDir 'InstantReplayGuard.exe'
$ConfigPath = Join-Path $InstallDir 'config.json'
$StatusPath = Join-Path $InstallDir 'status.txt'

# NVIDIA App writes server.json here when its MCP server starts.
$McpServerDir = Join-Path $env:LOCALAPPDATA 'NVIDIA Corporation\NVIDIA App\McpServer'

$src = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using Microsoft.Win32;

namespace IRG
{
    // What NVIDIA App reports through its MCP server.
    public class Status
    {
        public bool Reachable;           // the MCP server answered
        public string Error;             // why the status could not be read; null = no error
        public bool OverlayNotReady;     // the server answered, but the In-Game Overlay is off or still starting
        public bool InstantReplay;       // instantReplayEnabled (only valid when Error is null)
        public Dictionary<string, object> Fields = new Dictionary<string, object>();
    }

    public class McpException : Exception
    {
        public readonly bool Unreachable;
        public McpException(string message, bool unreachable) : base(message) { Unreachable = unreachable; }
    }

    // One session with NVIDIA App's local MCP server (JSON-RPC 2.0 over Streamable HTTP).
    // NVIDIA App only allows a few sessions at a time and drops idle ones, so every check opens
    // its own session and closes it (DELETE) right after.
    public class McpSession : IDisposable
    {
        static readonly JavaScriptSerializer Json = new JavaScriptSerializer();
        readonly string url;
        string sessionId;
        bool initialized;
        int nextId = 1;

        public McpSession(string url) { this.url = url; }

        class Reply { public int Code; public string Body; public string SessionId; }

        Reply Send(string method, string body)
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method;
            req.Proxy = null;                 // the server is on this PC, never go through a proxy
            req.Timeout = 5000;
            req.ReadWriteTimeout = 5000;
            req.ServicePoint.Expect100Continue = false;
            req.Accept = "application/json, text/event-stream";
            if (sessionId != null) req.Headers["Mcp-Session-Id"] = sessionId;

            HttpWebResponse resp;
            try
            {
                if (body != null)
                {
                    byte[] data = Encoding.UTF8.GetBytes(body);
                    req.ContentType = "application/json";
                    req.ContentLength = data.Length;
                    using (Stream s = req.GetRequestStream()) s.Write(data, 0, data.Length);
                }
                resp = (HttpWebResponse)req.GetResponse();
            }
            catch (WebException e)
            {
                resp = e.Response as HttpWebResponse;
                if (resp == null) throw new McpException("NVIDIA App is not reachable at " + url + " (" + e.Message + ")", true);
            }

            using (resp)
            {
                Reply r = new Reply();
                r.Code = (int)resp.StatusCode;
                r.SessionId = resp.Headers["Mcp-Session-Id"];
                using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) r.Body = sr.ReadToEnd();
                if ((resp.ContentType ?? "").StartsWith("text/event-stream", StringComparison.OrdinalIgnoreCase))
                    r.Body = LastSseData(r.Body);
                return r;
            }
        }

        // A server may answer as an event stream; the JSON-RPC reply is then the last "data:" event.
        static string LastSseData(string stream)
        {
            string last = "", cur = "";
            foreach (string raw in stream.Split('\n'))
            {
                string line = raw.TrimEnd('\r');
                if (line.StartsWith("data:")) cur += line.Substring(5).TrimStart();
                else if (line.Length == 0 && cur.Length > 0) { last = cur; cur = ""; }
            }
            return cur.Length > 0 ? cur : last;
        }

        static string Short(string s)
        {
            s = (s ?? "").Trim();
            return s.Length > 200 ? s.Substring(0, 200) + "..." : s;
        }

        static Dictionary<string, object> Parse(string body)
        {
            try { return Json.DeserializeObject(body) as Dictionary<string, object>; }
            catch { return null; }
        }

        static string ErrorText(Dictionary<string, object> msg)
        {
            Dictionary<string, object> err = msg["error"] as Dictionary<string, object>;
            object m;
            if (err != null && err.TryGetValue("message", out m) && m != null) return m.ToString();
            return "unknown error";
        }

        // Sends one request and returns its "result". A rejected session (NVIDIA App restarted or
        // dropped it) is opened again once.
        Dictionary<string, object> Request(string method, string paramsJson)
        {
            for (int attempt = 0; ; attempt++)
            {
                if (!initialized) Initialize();
                string body = "{\"jsonrpc\":\"2.0\",\"id\":" + (nextId++) + ",\"method\":\"" + method + "\",\"params\":" + paramsJson + "}";
                Reply r = Send("POST", body);
                Dictionary<string, object> msg = Parse(r.Body);
                string error = null;
                if (msg != null && msg.ContainsKey("error")) error = ErrorText(msg);
                else if (r.Code < 200 || r.Code >= 300 || msg == null) error = "HTTP " + r.Code + " " + Short(r.Body);

                if (error == null) return msg["result"] as Dictionary<string, object> ?? new Dictionary<string, object>();

                bool sessionRejected = r.Code == 404 || error.IndexOf("session", StringComparison.OrdinalIgnoreCase) >= 0;
                if (sessionRejected && attempt == 0) { initialized = false; sessionId = null; continue; }
                throw new McpException(error, false);
            }
        }

        void Initialize()
        {
            sessionId = null;
            Reply r = Send("POST",
                "{\"jsonrpc\":\"2.0\",\"id\":" + (nextId++) + ",\"method\":\"initialize\",\"params\":{" +
                "\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}," +
                "\"clientInfo\":{\"name\":\"InstantReplayGuard\",\"version\":\"1.0\"}}}");
            Dictionary<string, object> msg = Parse(r.Body);
            if (msg != null && msg.ContainsKey("error")) throw new McpException(ErrorText(msg), false);
            if (r.Code < 200 || r.Code >= 300 || msg == null) throw new McpException("HTTP " + r.Code + " " + Short(r.Body), false);
            sessionId = r.SessionId;
            initialized = true;
            Send("POST", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        }

        // Calls a tool; a tool that reports an error (isError) throws with its message.
        Dictionary<string, object> CallTool(string name, string argsJson)
        {
            Dictionary<string, object> res = Request("tools/call", "{\"name\":\"" + name + "\",\"arguments\":" + argsJson + "}");
            object isError;
            if (res.TryGetValue("isError", out isError) && isError is bool && (bool)isError)
            {
                string text = "";
                object content;
                if (res.TryGetValue("content", out content) && content is object[])
                    foreach (object c in (object[])content)
                    {
                        Dictionary<string, object> d = c as Dictionary<string, object>;
                        object t;
                        if (d != null && d.TryGetValue("text", out t) && t != null) text += t.ToString();
                    }
                throw new McpException(text.Length > 0 ? text : name + " failed", false);
            }
            return res;
        }

        public Status GetStatus()
        {
            Status s = new Status();
            try
            {
                Dictionary<string, object> res = CallTool("nvapp_overlay_get_status", "{}");
                s.Reachable = true;
                object sc, v;
                if (res.TryGetValue("structuredContent", out sc) && sc is Dictionary<string, object>)
                    s.Fields = (Dictionary<string, object>)sc;
                if (s.Fields.TryGetValue("instantReplayEnabled", out v) && v is bool) s.InstantReplay = (bool)v;
                else s.Error = "NVIDIA App did not report instantReplayEnabled";
            }
            catch (McpException e)
            {
                s.Reachable = !e.Unreachable;
                s.Error = e.Message;
                // "NVIDIA In-Game Overlay is not enabled or not running. Enable it from NVIDIA App Settings ..."
                s.OverlayNotReady = e.Message.IndexOf("Overlay is not", StringComparison.OrdinalIgnoreCase) >= 0;
            }
            catch (Exception e)
            {
                s.Error = e.Message;
            }
            return s;
        }

        // Only ever turns Instant Replay ON.
        public void EnableInstantReplay()
        {
            CallTool("nvapp_overlay_capture", "{\"action\":\"toggle_instant_replay\",\"enable\":true}");
        }

        public void Dispose()
        {
            if (sessionId == null) return;
            try { Send("DELETE", null); } catch { }
            sessionId = null;
        }
    }

    // NVIDIA App's settings in HKCU. Found by turning Instant Replay and the In-Game Overlay on and off.
    public static class NvRegistry
    {
        public const string KeyPath = @"Software\NVIDIA Corporation\Global\ShadowPlay\NVSPCAPS";

        // 1 = Instant Replay on, 0 = off. Also written when NVIDIA App turns it off by itself.
        // The name is obfuscated and may change in a future NVIDIA App version; without it the script
        // still works, it just asks NVIDIA App on every change of this key.
        public const string ReplayValue = "{1B1D3DAA-601D-49E5-8508-81736CA28C6D}";

        // 0 = the In-Game Overlay is turned off in NVIDIA App settings.
        public const string OverlayValue = "IsShadowPlayEnabledUser";

        public static RegistryKey Open()
        {
            try { return Registry.CurrentUser.OpenSubKey(KeyPath, false); }
            catch { return null; }
        }

        // 1 / 0, or -1 if the value (or the key) doesn't exist.
        public static int Read(RegistryKey key, string name)
        {
            if (key == null) return -1;
            try
            {
                object v = key.GetValue(name);
                byte[] b = v as byte[];
                if (b != null && b.Length > 0) return b[0] != 0 ? 1 : 0;
                if (v is int) return (int)v != 0 ? 1 : 0;
            }
            catch { }
            return -1;
        }

        public static int Read(string name)
        {
            using (RegistryKey key = Open()) return Read(key, name);
        }
    }

    // NVIDIA App turns Instant Replay off while a window that blocks screen capture is open
    // (SetWindowDisplayAffinity: KeePassXC, Task Manager, some video players, ...), and refuses to turn it
    // on until that window is closed or hidden. Minimized to the taskbar and cloaked (on another virtual
    // desktop) still count; hidden (e.g. sent to the tray) doesn't.
    public static class CaptureBlockers
    {
        delegate bool EnumProc(IntPtr hwnd, IntPtr lp);
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int l, t, r, b; }

        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc proc, IntPtr lp);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hwnd, out RECT r);
        [DllImport("user32.dll")] static extern bool GetWindowDisplayAffinity(IntPtr hwnd, out uint affinity);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);

        // The program name of the first such window, or null if there is none. pid: its process.
        public static string Find(out uint pid)
        {
            string found = null;
            uint foundPid = 0;
            uint self = (uint)System.Diagnostics.Process.GetCurrentProcess().Id;
            EnumWindows(delegate (IntPtr h, IntPtr lp)
            {
                uint affinity, owner;
                RECT r;
                if (!IsWindowVisible(h)) return true;
                if (!GetWindowDisplayAffinity(h, out affinity) || affinity == 0) return true;
                if (!IsIconic(h) && (!GetWindowRect(h, out r) || r.r <= r.l || r.b <= r.t)) return true;
                GetWindowThreadProcessId(h, out owner);
                if (owner == self) return true;
                foundPid = owner;
                try { using (System.Diagnostics.Process p = System.Diagnostics.Process.GetProcessById((int)owner)) found = p.ProcessName; }
                catch { found = "pid " + owner; }
                return false;
            }, IntPtr.Zero);
            pid = foundPid;
            return found;
        }

        public static string Find()
        {
            uint pid;
            return Find(out pid);
        }

        // Whether the process still shows a window (minimized and on other virtual desktops included).
        public static bool HasVisibleWindow(uint pid)
        {
            bool found = false;
            EnumWindows(delegate (IntPtr h, IntPtr lp)
            {
                uint owner;
                if (!IsWindowVisible(h)) return true;
                GetWindowThreadProcessId(h, out owner);
                found = owner == pid;
                return !found;
            }, IntPtr.Zero);
            return found;
        }

        public static string ProcessName(uint pid)
        {
            try { using (System.Diagnostics.Process p = System.Diagnostics.Process.GetProcessById((int)pid)) return p.ProcessName; }
            catch { return null; }
        }
    }

    // NVIDIA App's capture log says why Instant Replay stopped:
    //   cmd: (IR_STOP) controller: (OSCUI)            turned off by hand (Alt+Shift+F10, the overlay)
    //   IsDVRDisableRequired YES : err(121:0)         protected content, with "Protected Content is
    //                                                 running by PID: 1234" (also DRM video no window shows)
    //   IsDVRDisableRequired YES : err(104:505)       its screen capture failed (seen with
    //                                                 NVFBC_ERROR_DRIVER_FAILURE, NVFBC_ERROR_INVALIDATED_SESSION
    //                                                 and a video encoder that doesn't open). Stuck like that,
    //                                                 it keeps turning Instant Replay on and off by itself
    //                                                 until its processes restart
    // Only the part written since a known position is read.
    public static class CaptureLog
    {
        public const int ReasonUnknown = 0, ReasonUser = 1, ReasonProtected = 2, ReasonCaptureFailed = 3;

        static readonly string Path = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            @"NVIDIA Corporation\ShadowPlay\CaptureCore.log");
        static readonly System.Text.RegularExpressions.Regex Pid =
            new System.Text.RegularExpressions.Regex(@"Protected Content is running by PID: (\d+)");
        static readonly System.Text.RegularExpressions.Regex Stop =
            new System.Text.RegularExpressions.Regex(@"cmd: \(IR_STOP\)|IsDVRDisableRequired YES : err\((\d+):");

        public static long Length()
        {
            try { return new FileInfo(Path).Length; } catch { return -1; }
        }

        // What was written since the log had this length ("" if unknown).
        public static string TextSince(long from)
        {
            if (from < 0) return "";
            string text = Read(Path, from);
            // NVIDIA App started a new log meanwhile (CaptureCore.old is the previous one).
            if (text == null) text = (Read(System.IO.Path.ChangeExtension(Path, ".old"), from) ?? "") + (Read(Path, 0) ?? "");
            return text;
        }

        // The last process NVIDIA App blamed in this text, or 0.
        public static uint ProtectedPid(string text)
        {
            System.Text.RegularExpressions.MatchCollection m = Pid.Matches(text);
            uint pid;
            return m.Count > 0 && uint.TryParse(m[m.Count - 1].Groups[1].Value, out pid) ? pid : 0;
        }

        // Why Instant Replay stopped last in this text.
        public static int Reason(string text)
        {
            System.Text.RegularExpressions.MatchCollection m = Stop.Matches(text);
            if (m.Count == 0) return ReasonUnknown;
            System.Text.RegularExpressions.Match last = m[m.Count - 1];
            if (!last.Groups[1].Success) return ReasonUser;
            return last.Groups[1].Value == "121" ? ReasonProtected : ReasonCaptureFailed;
        }

        static readonly System.Text.RegularExpressions.Regex NvfbcError =
            new System.Text.RegularExpressions.Regex(@"NVFBC_ERROR_[A-Z_]+");

        // What failed, for the log: the last NVFBC error, or the video encoder.
        public static string FailureDetail(string text)
        {
            System.Text.RegularExpressions.MatchCollection m = NvfbcError.Matches(text);
            for (int i = m.Count - 1; i >= 0; i--)
                if (m[i].Value != "NVFBC_ERROR_NVAPI_FAILURE") return m[i].Value;
            if (m.Count > 0) return m[m.Count - 1].Value;
            if (text.Contains("nvEncOpenEncodeSession")) return "video encoder didn't open";
            return null;
        }

        // From the given position to the end (at most the last 1 MB), or null if the file is shorter.
        static string Read(string path, long from)
        {
            try
            {
                using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    if (f.Length < from) return null;
                    f.Position = Math.Max(from, f.Length - (1 << 20));
                    using (StreamReader r = new StreamReader(f)) return r.ReadToEnd();
                }
            }
            catch { return ""; }
        }
    }

    // Restarts NVIDIA App's capture process (the nvcontainer.exe that runs the SPUser plugins) and its
    // overlay, the same as turning the In-Game Overlay off and on. Fixes a stuck screen capture.
    // Both run as the user, so no admin rights are needed. NVIDIA App restarts the capture process
    // by itself within a second; the overlay has to be started again.
    public static class NvRestart
    {
        public static string Run()
        {
            int session = System.Diagnostics.Process.GetCurrentProcess().SessionId;
            string overlay = null;
            foreach (System.Diagnostics.Process p in System.Diagnostics.Process.GetProcessesByName("NVIDIA Overlay"))
            {
                using (p)
                {
                    if (p.SessionId != session) continue;
                    try { if (overlay == null) overlay = p.MainModule.FileName; } catch { }
                    try { p.Kill(); } catch { }
                }
            }
            if (overlay == null)
                overlay = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                    @"NVIDIA Corporation\NVIDIA App\CEF\NVIDIA Overlay.exe");

            uint old = CaptureProcess(session);
            if (old != 0)
            {
                try { using (System.Diagnostics.Process p = System.Diagnostics.Process.GetProcessById((int)old)) p.Kill(); } catch { }
                DateTime until = DateTime.UtcNow.AddSeconds(15);
                uint now;
                while (((now = CaptureProcess(session)) == 0 || now == old) && DateTime.UtcNow < until) Thread.Sleep(250);
                if (now == 0 || now == old) return "NVIDIA App didn't start its capture process again";
            }

            if (!File.Exists(overlay)) return "Restarted NVIDIA App's capture process, but its overlay wasn't found at " + overlay;
            System.Diagnostics.ProcessStartInfo si = new System.Diagnostics.ProcessStartInfo(overlay);
            si.WorkingDirectory = System.IO.Path.GetDirectoryName(overlay);
            si.UseShellExecute = true;
            try { System.Diagnostics.Process.Start(si).Dispose(); }
            catch (Exception e) { return "Restarted NVIDIA App's capture process, but its overlay didn't start: " + e.Message; }
            return null;
        }

        static uint CaptureProcess(int session)
        {
            try
            {
                using (System.Management.ManagementObjectSearcher s = new System.Management.ManagementObjectSearcher(
                    "SELECT ProcessId, SessionId, CommandLine FROM Win32_Process WHERE Name = 'nvcontainer.exe'"))
                {
                    foreach (System.Management.ManagementObject o in s.Get())
                    {
                        using (o)
                        {
                            string cmd = o["CommandLine"] as string;
                            if (cmd != null && cmd.IndexOf("SPUser", StringComparison.OrdinalIgnoreCase) >= 0 && Convert.ToInt32(o["SessionId"]) == session)
                                return Convert.ToUInt32(o["ProcessId"]);
                        }
                    }
                }
            }
            catch { }
            return 0;
        }
    }

    // A hidden window: receives session unlock, resume from sleep and display change, and owns the
    // foreground-window hook (an out-of-context WinEvent hook needs a message loop on its thread).
    static class EventWindow
    {
        delegate IntPtr WndProc(IntPtr hwnd, uint msg, IntPtr wp, IntPtr lp);
        delegate void WinEventProc(IntPtr hook, uint evt, IntPtr hwnd, int obj, int child, uint thread, uint time);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct WNDCLASS
        {
            public uint style;
            public WndProc lpfnWndProc;
            public int cbClsExtra, cbWndExtra;
            public IntPtr hInstance, hIcon, hCursor, hbrBackground;
            public string lpszMenuName, lpszClassName;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public int x, y; }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern ushort RegisterClassW(ref WNDCLASS wc);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateWindowExW(uint ex, string cls, string name, uint style,
            int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
        [DllImport("user32.dll")] static extern IntPtr DefWindowProcW(IntPtr hwnd, uint msg, IntPtr wp, IntPtr lp);
        [DllImport("user32.dll")] static extern bool DestroyWindow(IntPtr hwnd);
        [DllImport("user32.dll")] static extern int GetMessageW(out MSG m, IntPtr hwnd, uint min, uint max);
        [DllImport("user32.dll")] static extern bool TranslateMessage(ref MSG m);
        [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref MSG m);
        [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr hwnd, uint msg, IntPtr wp, IntPtr lp);
        [DllImport("user32.dll")] static extern void PostQuitMessage(int code);
        [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc proc, uint pid, uint tid, uint flags);
        [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string name);
        [DllImport("wtsapi32.dll")] static extern bool WTSRegisterSessionNotification(IntPtr hwnd, uint flags);
        [DllImport("wtsapi32.dll")] static extern bool WTSUnRegisterSessionNotification(IntPtr hwnd);

        const uint WM_DESTROY = 0x0002, WM_CLOSE = 0x0010, WM_DISPLAYCHANGE = 0x007E;
        const uint WM_POWERBROADCAST = 0x0218, WM_WTSSESSION_CHANGE = 0x02B1, WM_APP_HOOK = 0x8001, WM_APP_BLOCKER = 0x8002;
        const int WTS_SESSION_UNLOCK = 0x8, PBT_APMRESUMESUSPEND = 0x7, PBT_APMRESUMEAUTOMATIC = 0x12;
        const uint EVENT_SYSTEM_FOREGROUND = 0x0003, EVENT_SYSTEM_MINIMIZESTART = 0x0016;
        const uint EVENT_OBJECT_DESTROY = 0x8001, EVENT_OBJECT_HIDE = 0x8003;
        const uint WINEVENT_OUTOFCONTEXT = 0x0000, WINEVENT_SKIPOWNPROCESS = 0x0002;

        // Kept in fields so the garbage collector doesn't free the callbacks Windows calls.
        static readonly WndProc wndProc = OnMessage;
        static readonly WinEventProc winEventProc = OnForeground;
        static readonly WinEventProc blockerProc = OnBlockerWindow;
        static readonly ManualResetEvent ready = new ManualResetEvent(false);
        static IntPtr hwnd, hookForeground, hookMinimize, hookBlocker;
        static uint blockerPid;
        static Thread thread;

        public static void Start()
        {
            ready.Reset();
            thread = new Thread(Loop);
            thread.IsBackground = true;
            thread.Start();
            ready.WaitOne(5000);
        }

        public static void Stop()
        {
            if (thread == null) return;
            if (hwnd != IntPtr.Zero) PostMessageW(hwnd, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
            thread.Join(5000);
            thread = null;
        }

        // Turns the window hooks on (only while Instant Replay is off) or off. A window that blocks screen
        // capture being closed or minimized makes another window the foreground one, or minimizes it.
        public static void Foreground(bool on)
        {
            if (hwnd != IntPtr.Zero) PostMessageW(hwnd, WM_APP_HOOK, (IntPtr)(on ? 1 : 0), IntPtr.Zero);
        }

        // Watches the windows of one program that blocks screen capture, to notice when they are closed
        // or hidden (e.g. sent to the tray, which doesn't change the foreground window). Only that
        // program's window events are delivered, so this costs nothing while it is idle.
        public static void WatchBlocker(uint pid)
        {
            if (hwnd != IntPtr.Zero) PostMessageW(hwnd, WM_APP_BLOCKER, (IntPtr)(long)pid, IntPtr.Zero);
        }

        static void Loop()
        {
            try
            {
                WNDCLASS wc = new WNDCLASS();
                wc.lpfnWndProc = wndProc;
                wc.hInstance = GetModuleHandleW(null);
                wc.lpszClassName = "InstantReplayGuardEvents";
                RegisterClassW(ref wc);
                // A hidden top-level window (not message-only): only those get WM_DISPLAYCHANGE and WM_POWERBROADCAST.
                hwnd = CreateWindowExW(0, wc.lpszClassName, "InstantReplayGuard", 0, 0, 0, 0, 0,
                    IntPtr.Zero, IntPtr.Zero, wc.hInstance, IntPtr.Zero);
                if (hwnd == IntPtr.Zero) { Watcher.Log("Could not create the event window, unlock/resume/window switches are not watched"); return; }
                WTSRegisterSessionNotification(hwnd, 0); // this session only
            }
            finally { ready.Set(); }

            MSG m;
            while (GetMessageW(out m, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref m);
                DispatchMessageW(ref m);
            }
            hwnd = IntPtr.Zero;
        }

        static IntPtr OnMessage(IntPtr h, uint msg, IntPtr wp, IntPtr lp)
        {
            switch (msg)
            {
                case WM_WTSSESSION_CHANGE:
                    if ((int)wp == WTS_SESSION_UNLOCK) Watcher.Signal(Watcher.WakeRecheck);
                    break;
                case WM_POWERBROADCAST:
                    if ((int)wp == PBT_APMRESUMEAUTOMATIC || (int)wp == PBT_APMRESUMESUSPEND) Watcher.Signal(Watcher.WakeRecheck);
                    return (IntPtr)1;
                case WM_DISPLAYCHANGE:
                    Watcher.Signal(Watcher.WakeRetry);
                    break;
                case WM_APP_HOOK:
                    if (wp != IntPtr.Zero) Hook();
                    else Unhook();
                    return IntPtr.Zero;
                case WM_APP_BLOCKER:
                    HookBlocker((uint)(long)wp);
                    return IntPtr.Zero;
                case WM_CLOSE:
                    Unhook();
                    WTSUnRegisterSessionNotification(h);
                    DestroyWindow(h);
                    return IntPtr.Zero;
                case WM_DESTROY:
                    PostQuitMessage(0);
                    return IntPtr.Zero;
            }
            return DefWindowProcW(h, msg, wp, lp);
        }

        static void Hook()
        {
            const uint flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
            if (hookForeground == IntPtr.Zero)
                hookForeground = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, IntPtr.Zero, winEventProc, 0, 0, flags);
            if (hookMinimize == IntPtr.Zero)
                hookMinimize = SetWinEventHook(EVENT_SYSTEM_MINIMIZESTART, EVENT_SYSTEM_MINIMIZESTART, IntPtr.Zero, winEventProc, 0, 0, flags);
        }

        static void HookBlocker(uint pid)
        {
            if (pid == blockerPid && hookBlocker != IntPtr.Zero) return;
            UnhookBlocker();
            if (pid == 0) return;
            const uint flags = WINEVENT_OUTOFCONTEXT;
            hookBlocker = SetWinEventHook(EVENT_OBJECT_DESTROY, EVENT_OBJECT_HIDE, IntPtr.Zero, blockerProc, pid, 0, flags);
            blockerPid = pid;
        }

        static void UnhookBlocker()
        {
            if (hookBlocker != IntPtr.Zero) { UnhookWinEvent(hookBlocker); hookBlocker = IntPtr.Zero; }
            blockerPid = 0;
        }

        static void Unhook()
        {
            UnhookBlocker();
            if (hookForeground != IntPtr.Zero) { UnhookWinEvent(hookForeground); hookForeground = IntPtr.Zero; }
            if (hookMinimize != IntPtr.Zero) { UnhookWinEvent(hookMinimize); hookMinimize = IntPtr.Zero; }
        }

        static void OnBlockerWindow(IntPtr hk, uint evt, IntPtr h, int obj, int child, uint thread, uint time)
        {
            if (obj == 0 && child == 0) Watcher.Signal(Watcher.WakeRetry); // OBJID_WINDOW, the window itself
        }

        static void OnForeground(IntPtr hk, uint evt, IntPtr h, int obj, int child, uint thread, uint time)
        {
            Watcher.Signal(Watcher.WakeRetry);
        }
    }

    // Sleeps on an event until something relevant happens, then runs a single check.
    // Uses no CPU while nothing is happening.
    //
    //   Idle:       Instant Replay is on. Only the registry and unlock/resume wake it.
    //   Pending:    Instant Replay is off. Window switches, minimizing, display changes and NVIDIA App
    //               starting also wake it. While a window that blocks screen capture is open,
    //               nothing is sent to NVIDIA App; otherwise it tries to turn Instant Replay on
    //               (at most every 10 seconds, less often while NVIDIA App keeps turning it off again).
    //   OverlayOff: the In-Game Overlay is turned off in NVIDIA App. Instant Replay is left alone.
    //   UserOff:    Instant Replay was turned off by hand (NVIDIA App's capture log says so). It is
    //               left off, also after a restart, until it is turned on again.
    public static class Watcher
    {
        public const int WakeRecheck = 1;   // startup, unlock, resume, NVIDIA App started: check in any state
        public const int WakeRetry = 2;     // window switch, minimize, display change: only while Pending

        const int Idle = 0, Pending = 1, OverlayOff = 2, UserOff = 3;
        static readonly string[] StateText = {
            "Instant Replay is on, waiting for it to be turned off",
            "Instant Replay is off, turning it back on at the next window switch, unlock or resume",
            "The In-Game Overlay is turned off in NVIDIA App, Instant Replay is left alone",
            "Instant Replay was turned off by hand, leaving it off until it is turned on again"
        };

        static readonly TimeSpan MinInterval = TimeSpan.FromSeconds(10);
        // NVIDIA App can keep refusing for hours without a visible reason (e.g. its capture stopped
        // working until a restart). Each refusal in a row doubles the pause, up to this, so it doesn't
        // flash its "Instant Replay on / off" notifications every few seconds.
        static readonly TimeSpan MaxInterval = TimeSpan.FromMinutes(10);
        // NVIDIA App accepts the request even when it won't keep Instant Replay on, and turns it off
        // again within about half a second. The result is only checked after this delay.
        static readonly TimeSpan ConfirmDelay = TimeSpan.FromSeconds(2);
        // Turned off again this soon after it was turned back on: NVIDIA App still refuses.
        // Wait for the next event instead of trying again right away.
        static readonly TimeSpan RefusedWindow = TimeSpan.FromSeconds(60);
        // Turned off again within this time: counts as a refusal too. Staying on longer resets the count.
        static readonly TimeSpan StableTime = TimeSpan.FromMinutes(10);
        // NVIDIA App's screen capture is stuck when it stops Instant Replay for a capture error twice
        // within this time. Its processes are restarted at most once per RestartInterval.
        static readonly TimeSpan StuckWindow = TimeSpan.FromMinutes(2);
        static readonly TimeSpan RestartInterval = TimeSpan.FromMinutes(15);

        static readonly AutoResetEvent wake = new AutoResetEvent(false);
        static readonly AutoResetEvent regChanged = new AutoResetEvent(false);
        static readonly object sync = new object();
        static readonly Queue<string> recent = new Queue<string>();
        static string url, statusPath, mcpServerDir;
        static RegistryKey key;
        static FileSystemWatcher serverWatcher;
        static int reasons, state = -1, lastReplay = -1, lastOverlay = -1, refusals;
        static DateTime lastCheck = DateTime.MinValue, lastEnabled = DateTime.MinValue, stateSince;
        static long enableLogPos = -1;   // length of NVIDIA App's capture log before the last try
        static long logPos = -1;         // how much of the capture log was read
        static uint blamedPid;            // the process NVIDIA App blamed for the last refusal
        static readonly List<DateTime> captureErrors = new List<DateTime>();
        static string failureDetail;
        static DateTime lastRestart = DateTime.MinValue;
        // The overlay isn't running yet (e.g. right after a restart or at logon): ask again after 2 s,
        // doubling up to MaxInterval. Only a status request, so no notifications.
        static readonly TimeSpan NotReadyFirst = TimeSpan.FromSeconds(2);
        static int notReady;
        static DateTime notReadyRetry = DateTime.MaxValue;
        static string lastNote;
        static volatile bool stop;
        static Thread thread;

        // Earliest time NVIDIA App may be asked again: 10 s, doubled for each refusal in a row.
        static TimeSpan Pause()
        {
            double s = MinInterval.TotalSeconds * Math.Pow(2, Math.Min(refusals, 16));
            return TimeSpan.FromSeconds(Math.Min(s, MaxInterval.TotalSeconds));
        }

        static DateTime NextCheck { get { return lastCheck + Pause(); } }

        static void Refused(string what)
        {
            refusals++;
            if (refusals > 1) what += " (" + refusals + " times in a row)";
            // Which process made NVIDIA App refuse, if it says so: watch its windows like a blocking one.
            string text = CaptureLog.TextSince(enableLogPos);
            uint pid = CaptureLog.ProtectedPid(text);
            if (pid != 0)
            {
                blamedPid = pid;
                EventWindow.WatchBlocker(pid);
                what += ", it reports protected content from " + (CaptureBlockers.ProcessName(pid) ?? "a closed program") + " (PID " + pid + ")";
            }
            TimeSpan wait = NextCheck - DateTime.UtcNow;
            string when = wait.TotalSeconds < 1 ? "at the next window switch"
                : "at the next window switch, " + (wait.TotalSeconds < 90 ? Math.Ceiling(wait.TotalSeconds) + " seconds"
                    : Math.Ceiling(wait.TotalMinutes) + " minutes") + " from now at the earliest";
            Log(what + ", trying again " + when);
        }

        // NVIDIA App stopped Instant Replay because its screen capture failed (it gives up after about
        // ten failed starts). Twice within a short time means it is stuck: it then turns Instant Replay
        // on and off by itself until its processes restart, so restart them like turning the overlay
        // off and on does.
        static void CaptureError(string text)
        {
            DateTime now = DateTime.UtcNow;
            captureErrors.Add(now);
            captureErrors.RemoveAll(delegate (DateTime t) { return now - t > StuckWindow; });
            string detail = CaptureLog.FailureDetail(text);
            if (detail != null) failureDetail = detail;
            if (captureErrors.Count < 2) return;
            if (now - lastRestart < RestartInterval)
            {
                Note("NVIDIA App's screen capture is still stuck. If it lasts, restart the PC");
                return;
            }
            lastRestart = now;
            captureErrors.Clear();
            Log("NVIDIA App's screen capture is stuck" + (failureDetail != null ? " (" + failureDetail + ")" : "") + ", restarting its capture and overlay processes");
            failureDetail = null;
            string error = NvRestart.Run();
            if (error != null) Log(error);
            else Log("Restarted NVIDIA App's capture and overlay processes");
            refusals = 0;
            lastCheck = DateTime.MinValue;
            Signal(WakeRecheck);
        }

        // Turned off by hand: remembered in the install folder, so a restart doesn't turn it on again.
        static string UserOffPath { get { return statusPath == null ? null : Path.Combine(Path.GetDirectoryName(statusPath), "user-off"); } }
        static bool userOffMemory;

        static bool IsUserOff()
        {
            string f = UserOffPath;
            return f != null ? File.Exists(f) : userOffMemory;
        }

        static void SetUserOff(bool on)
        {
            userOffMemory = on;
            string f = UserOffPath;
            if (f == null) return;
            try { if (on) File.WriteAllText(f, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss")); else if (File.Exists(f)) File.Delete(f); }
            catch { }
        }

        public static void Signal(int reason)
        {
            lock (sync) reasons |= reason;
            wake.Set();
        }

        public static void Start(string mcpUrl, string statusFile, string serverDir)
        {
            if (thread != null) return;
            url = mcpUrl;
            statusPath = statusFile;
            mcpServerDir = serverDir;
            stop = false;
            thread = new Thread(Loop);
            thread.IsBackground = true;
            thread.Start();
        }

        public static void Stop()
        {
            if (thread == null) return;
            stop = true;
            wake.Set();
            thread.Join(15000);
            thread = null;
        }

        public static void Log(string s)
        {
            string line = "[" + DateTime.Now.ToString("HH:mm:ss") + "] " + s;
            Console.WriteLine(line);
            lock (recent)
            {
                recent.Enqueue(line);
                while (recent.Count > 30) recent.Dequeue();
                AppendLog(DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + s);
            }
            WriteStatus();
        }

        // guard.log in the install folder keeps the log across restarts of the task and the PC
        // (status.txt only has the current run). Over 256 KB it becomes guard.old.log.
        const long LogLimit = 256 * 1024;

        static void AppendLog(string line)
        {
            if (statusPath == null) return;
            try
            {
                string dir = Path.GetDirectoryName(statusPath);
                string file = Path.Combine(dir, "guard.log");
                FileInfo info = new FileInfo(file);
                if (info.Exists && info.Length > LogLimit)
                {
                    string old = Path.Combine(dir, "guard.old.log");
                    if (File.Exists(old)) File.Delete(old);
                    File.Move(file, old);
                }
                File.AppendAllText(file, line + Environment.NewLine);
            }
            catch { }
        }

        // Logs a message that may repeat on every retry only once, until something else happens.
        static void Note(string s)
        {
            if (s == lastNote) return;
            lastNote = s;
            Log(s);
        }

        // For -Status: what the background task is doing and its recent log, in the install folder.
        static void WriteStatus()
        {
            if (statusPath == null) return;
            try
            {
                StringBuilder sb = new StringBuilder();
                if (state >= 0) sb.AppendLine("State: " + StateText[state] + " (since " + stateSince.ToString("yyyy-MM-dd HH:mm:ss") + ")");
                sb.AppendLine("Recent log:");
                lock (recent) foreach (string l in recent) sb.AppendLine("  " + l);
                File.WriteAllText(statusPath, sb.ToString());
            }
            catch { }
        }

        static void SetState(int s)
        {
            if (s == state) return;
            state = s;
            stateSince = DateTime.Now;
            if (s != Pending) lastNote = null;
            EventWindow.Foreground(s == Pending);
            WriteStatus();
        }

        // Re-arms the registry notification. Windows only signals once per RegNotifyChangeKeyValue call.
        [DllImport("advapi32.dll")]
        static extern int RegNotifyChangeKeyValue(Microsoft.Win32.SafeHandles.SafeRegistryHandle key, bool subtree,
            uint filter, Microsoft.Win32.SafeHandles.SafeWaitHandle ev, bool async);
        const uint REG_NOTIFY_CHANGE_LAST_SET = 0x4, REG_NOTIFY_THREAD_AGNOSTIC = 0x10000000;

        static void ArmRegistry()
        {
            if (key == null) return;
            try { RegNotifyChangeKeyValue(key.Handle, false, REG_NOTIFY_CHANGE_LAST_SET | REG_NOTIFY_THREAD_AGNOSTIC, regChanged.SafeWaitHandle, true); }
            catch { }
        }

        // NVIDIA App writes server.json when its MCP server starts (e.g. after logon or an update).
        static void WatchServerFile()
        {
            try
            {
                string dir = mcpServerDir;
                bool sub = false;
                while (dir != null && !Directory.Exists(dir)) { dir = Path.GetDirectoryName(dir); sub = true; }
                // Don't watch all of %LOCALAPPDATA% when NVIDIA App was never started.
                if (dir == null || !dir.StartsWith(Path.GetDirectoryName(Path.GetDirectoryName(mcpServerDir)), StringComparison.OrdinalIgnoreCase)) return;
                serverWatcher = new FileSystemWatcher(dir, "server.json");
                serverWatcher.IncludeSubdirectories = sub;
                serverWatcher.NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName | NotifyFilters.CreationTime;
                FileSystemEventHandler h = delegate { Signal(WakeRecheck); };
                serverWatcher.Created += h;
                serverWatcher.Changed += h;
                serverWatcher.EnableRaisingEvents = true;
            }
            catch { serverWatcher = null; }
        }

        // Reads the registry and decides what the change means. Returns true if NVIDIA App should be asked.
        static bool OnRegistryChanged()
        {
            if (key == null) return false;
            int replay = NvRegistry.Read(key, NvRegistry.ReplayValue);
            int overlay = NvRegistry.Read(key, NvRegistry.OverlayValue);
            bool replayChanged = replay != lastReplay, overlayChanged = overlay != lastOverlay;
            lastReplay = replay;
            lastOverlay = overlay;

            if (overlayChanged && overlay == 0)
            {
                Log("The In-Game Overlay was turned off in NVIDIA App, leaving Instant Replay alone");
                SetState(OverlayOff);
                return false;
            }
            if (overlayChanged && overlay == 1)
            {
                Log("The In-Game Overlay was turned on again");
                return true;
            }
            // What NVIDIA App's capture log says since the last change.
            string text = CaptureLog.TextSince(logPos);
            logPos = CaptureLog.Length();

            if (state == OverlayOff || !replayChanged) return false;  // another NVIDIA setting changed
            if (replay == -1) return true;                            // value gone: ask NVIDIA App

            if (replay == 1)
            {
                if (state != Idle) Log("Instant Replay is on again");
                SetUserOff(false);
                SetState(Idle);
                return false;
            }

            int reason = CaptureLog.Reason(text);
            if (reason == CaptureLog.ReasonUser)
            {
                Log("Instant Replay was turned off by hand (Alt+Shift+F10 or the overlay), leaving it off until it is turned on again");
                SetUserOff(true);
                EventWindow.WatchBlocker(0);
                SetState(UserOff);
                return false;
            }
            if (reason == CaptureLog.ReasonCaptureFailed) CaptureError(text);
            if (state != Idle) return false; // NVIDIA App turning it off again after a try: wait for the next event
            SetState(Pending);
            // A window that blocks screen capture explains it: not a refusal, Check waits for that window.
            if (CaptureBlockers.Find() != null) return true;
            TimeSpan on = DateTime.UtcNow - lastEnabled;
            if (on < RefusedWindow)
            {
                Refused("NVIDIA App turned Instant Replay off again");
                return false;
            }
            if (on < StableTime) Refused("NVIDIA App turned Instant Replay off again within 10 minutes");
            else refusals = 0;
            return true;
        }

        // Turns Instant Replay on if it is off. report = also log when nothing had to be done.
        static void Check(bool report)
        {
            int overlay = NvRegistry.Read(key, NvRegistry.OverlayValue);
            if (overlay == 0)
            {
                if (report || state != OverlayOff) Log("The In-Game Overlay is turned off in NVIDIA App, leaving Instant Replay alone");
                SetState(OverlayOff);
                return;
            }

            int replay = NvRegistry.Read(key, NvRegistry.ReplayValue);
            if (replay != 1 && IsUserOff())
            {
                if (report || state != UserOff) Log("Instant Replay was turned off by hand, leaving it off until it is turned on again");
                SetState(UserOff);
                return;
            }
            if (replay == 1) SetUserOff(false);

            // NVIDIA App won't keep Instant Replay on while such a window is open. Asking anyway
            // only flashes its "Instant Replay on / off" notifications, so wait until it is gone.
            uint blockerPid = 0;
            string blocker = replay == 1 ? null : CaptureBlockers.Find(out blockerPid);
            if (blocker != null)
            {
                Note("Instant Replay is off while a window of " + blocker + " that blocks screen capture is open, waiting for it to be closed or hidden");
                SetState(Pending);
                EventWindow.WatchBlocker(blockerPid);
                return;
            }
            EventWindow.WatchBlocker(0);

            lastCheck = DateTime.UtcNow;
            using (McpSession mcp = new McpSession(url))
            {
                Status s = mcp.GetStatus();
                if (s.Error != null)
                {
                    if (!s.Reachable) Note("NVIDIA App is not running (or its MCP server is off), waiting for it to start");
                    else if (s.OverlayNotReady) Note("The In-Game Overlay is not running yet, waiting for it");
                    else Note("NVIDIA App: " + s.Error);
                    if (s.OverlayNotReady)
                    {
                        // It usually starts within seconds: ask again soon instead of waiting for a
                        // window switch (there is none while a game runs full screen).
                        double wait = NotReadyFirst.TotalSeconds * Math.Pow(2, Math.Min(notReady, 16));
                        notReadyRetry = DateTime.UtcNow + TimeSpan.FromSeconds(Math.Min(wait, MaxInterval.TotalSeconds));
                        notReady++;
                        lastCheck = DateTime.MinValue;   // nothing was turned on: no pause needed
                    }
                    // Without NVIDIA App, the registry still says whether Instant Replay is on.
                    SetState(!s.OverlayNotReady && replay == 1 ? Idle : Pending);
                    return;
                }
                notReady = 0;
                notReadyRetry = DateTime.MaxValue;

                if (s.InstantReplay)
                {
                    if (report || state == Pending) Log("Instant Replay is on");
                    SetState(Idle);
                    return;
                }

                enableLogPos = CaptureLog.Length();
                try { mcp.EnableInstantReplay(); }
                catch (McpException e)
                {
                    Note("Instant Replay is off, NVIDIA App refused to turn it on: " + e.Message);
                    SetState(Pending);
                    return;
                }
                lastEnabled = DateTime.UtcNow;

                Thread.Sleep(ConfirmDelay);
                Status after = mcp.GetStatus();
                // If NVIDIA App doesn't answer now (e.g. rate limited), its registry setting tells.
                bool on = after.Error == null ? after.InstantReplay : NvRegistry.Read(key, NvRegistry.ReplayValue) == 1;
                if (on)
                {
                    Log("Instant Replay was off, turned it back on");
                    SetState(Idle);
                }
                else
                {
                    Refused("Instant Replay is off and NVIDIA App didn't keep it on");
                    SetState(Pending);
                    string text = CaptureLog.TextSince(enableLogPos);
                    if (CaptureLog.Reason(text) == CaptureLog.ReasonCaptureFailed) CaptureError(text);
                }
            }
        }

        // -Once: a single check, logged to the console.
        public static void CheckOnce(string mcpUrl)
        {
            url = mcpUrl;
            key = NvRegistry.Open();
            try { state = Pending; SetUserOff(false); Check(true); }
            finally { if (key != null) key.Close(); key = null; }
        }

        static void Loop()
        {
            try
            {
                key = NvRegistry.Open();
                if (key == null) Log("NVIDIA's settings are not in the registry yet, watching window switches, unlock and resume only");
                lastReplay = NvRegistry.Read(key, NvRegistry.ReplayValue);
                lastOverlay = NvRegistry.Read(key, NvRegistry.OverlayValue);
                logPos = CaptureLog.Length();
                ArmRegistry();
                EventWindow.Start();
                WatchServerFile();
                Log("Watching NVIDIA App at " + url);
                Check(true);

                bool retryDue = false;
                WaitHandle[] handles = { wake, regChanged };
                while (true)
                {
                    DateTime due = retryDue ? NextCheck : DateTime.MaxValue;
                    if (state == Pending && notReadyRetry < due) due = notReadyRetry;
                    int timeout = due == DateTime.MaxValue ? Timeout.Infinite
                        : (int)Math.Max(0, Math.Min(int.MaxValue, (due - DateTime.UtcNow).TotalMilliseconds));
                    int which = WaitHandle.WaitAny(handles, timeout);
                    if (stop) break;

                    bool regEvent = which == 1, ask = false;
                    if (which == WaitHandle.WaitTimeout)
                    {
                        // A wake-up that came during the 10 second pause, or the overlay may be running now.
                        if (DateTime.UtcNow >= notReadyRetry) notReadyRetry = DateTime.MaxValue;
                        else retryDue = false;
                        ask = state == Pending;
                    }
                    else
                    {
                        // Let a burst of events (e.g. NVIDIA App writing several settings) settle into one check.
                        Thread.Sleep(500);
                        if (stop) break;
                    }
                    wake.Reset();
                    if (regChanged.WaitOne(0)) regEvent = true;
                    if (regEvent) ArmRegistry();

                    int r;
                    lock (sync) { r = reasons; reasons = 0; }
                    if (regEvent && OnRegistryChanged()) ask = true;
                    // Unlock, resume or NVIDIA App starting may have fixed what made it refuse: try soon again.
                    if ((r & WakeRecheck) != 0 && state != UserOff) { ask = true; refusals = 0; }
                    if ((r & WakeRetry) != 0 && state == Pending) ask = true;
                    if (!ask) continue;

                    // The program NVIDIA App blamed has closed or hidden all its windows (or exited):
                    // try again soon, not after the long pause.
                    if (blamedPid != 0 && !CaptureBlockers.HasVisibleWindow(blamedPid)) { blamedPid = 0; refusals = 0; }

                    if (DateTime.UtcNow < NextCheck) { retryDue = true; continue; }
                    retryDue = false;
                    try { Check(false); }
                    catch (Exception e) { Log("Error: " + e.Message); SetState(Pending); }

                    // Instant Replay flipping during the check was NVIDIA App reacting to it, not a new
                    // change: take the registry as it is now as the baseline and drop its notification.
                    if (regChanged.WaitOne(0)) ArmRegistry();
                    lastReplay = NvRegistry.Read(key, NvRegistry.ReplayValue);
                    lastOverlay = NvRegistry.Read(key, NvRegistry.OverlayValue);
                    logPos = CaptureLog.Length();
                }
            }
            catch (Exception e) { Log("Watcher stopped: " + e.Message); }
            finally
            {
                if (serverWatcher != null) { serverWatcher.Dispose(); serverWatcher = null; }
                EventWindow.Stop();
                if (key != null) { key.Close(); key = null; }
            }
        }
    }

    // Without the launcher exe, the scheduled task starts conhost.exe --headless, which starts PowerShell.
    // Stop-ScheduledTask (and End in Task Scheduler) only ends conhost.exe, so the script leaves with it.
    public static class ParentWatch
    {
        public static void ExitWith(int parentPid)
        {
            System.Diagnostics.Process parent;
            try
            {
                parent = System.Diagnostics.Process.GetProcessById(parentPid);
                if (parent.StartTime > System.Diagnostics.Process.GetCurrentProcess().StartTime) parent = null; // PID reused
            }
            catch { parent = null; }
            Thread t = new Thread(delegate ()
            {
                if (parent != null) parent.WaitForExit();
                try { Watcher.Stop(); } catch { }
                Environment.Exit(0);
            });
            t.IsBackground = true;
            t.Start();
        }
    }
}
'@

# Compile only once per PowerShell session. If you replace this file with a newer version,
# open a new PowerShell window so the updated C# code is compiled.
if (-not ('IRG.Watcher' -as [type])) {
    Add-Type -TypeDefinition $src -Language CSharp -ReferencedAssemblies 'System.Web.Extensions', 'System.Management'
}

# The MCP server address: -McpUrl if given, else the one saved by the setup.
function Get-McpUrl {
    if ($McpUrlGiven) { return $McpUrl }
    try {
        $saved = (Get-Content $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json).McpUrl
        if ($saved) { return $saved }
    }
    catch { }
    return $McpUrl
}

function Show-NvidiaStatus([string]$url) {
    $mcp = New-Object IRG.McpSession $url
    try { $s = $mcp.GetStatus() } finally { $mcp.Dispose() }

    Write-Host ''
    Write-Host "NVIDIA App ($url)" -ForegroundColor Cyan
    if ($s.Error) {
        Write-Host "  $($s.Error)" -ForegroundColor Yellow
    }
    else {
        $color = if ($s.InstantReplay) { 'Green' } else { 'Yellow' }
        Write-Host ('  Instant Replay: {0}' -f $(if ($s.InstantReplay) { 'on' } else { 'off' })) -ForegroundColor $color
        foreach ($k in $s.Fields.Keys) {
            if ($k -ne 'instantReplayEnabled') { Write-Host ('  {0}: {1}' -f $k, $s.Fields[$k]) }
        }
    }

    $names = @{ 1 = 'on'; 0 = 'off'; -1 = 'not found' }
    Write-Host ''
    Write-Host 'Registry (what the background task watches)' -ForegroundColor Cyan
    Write-Host ('  Instant Replay:   {0}' -f $names[[IRG.NvRegistry]::Read([IRG.NvRegistry]::ReplayValue)])
    Write-Host ('  In-Game Overlay:  {0}' -f $names[[IRG.NvRegistry]::Read([IRG.NvRegistry]::OverlayValue)])

    $blocker = [IRG.CaptureBlockers]::Find()
    if ($blocker) { Write-Host "  Open now: a window of $blocker that blocks screen capture (Instant Replay can't run until it is closed or hidden)" -ForegroundColor Yellow }
    return $s
}

# Kills the background copy started by the scheduled task (if any), so it can be replaced.
function Stop-Background {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*InstantReplayGuard.ps1*-Run*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    # Wait for the launcher to exit, so its file can be replaced or deleted.
    Get-Process -Name 'InstantReplayGuard' -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.Kill(); $_.WaitForExit(5000) | Out-Null } catch { }
    }
}

function Remove-Task {
    Stop-Background
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
}

# An Uninstall.cmd in the install folder, so it can be removed after the downloaded folder is deleted.
# It runs from a temp copy, because uninstalling deletes the folder it is in.
function Write-Uninstaller {
    $lines = @(
        '@echo off'
        'set "T=%TEMP%\InstantReplayGuard-uninstall"'
        'if /i "%~dp0"=="%T%\" goto run'
        'rd /s /q "%T%" >nul 2>&1'
        'md "%T%"'
        'copy /y "%~f0" "%T%\" >nul'
        'copy /y "%~dp0InstantReplayGuard.ps1" "%T%\" >nul'
        'cd /d "%TEMP%"'
        'start "" cmd /c ""%T%\%~nx0""'
        'exit /b'
        ':run'
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0InstantReplayGuard.ps1" -Uninstall'
        'pause'
        '(goto) 2>nul & rd /s /q "%T%"'
    )
    # Batch files need CRLF line endings
    [IO.File]::WriteAllText((Join-Path $InstallDir 'Uninstall.cmd'), (($lines -join "`r`n") + "`r`n"))
}

# InstantReplayGuard.exe in the install folder runs the installed script inside its own process, so Task
# Manager shows "NVIDIA Instant Replay Guard" instead of Windows PowerShell. It is compiled here instead of
# shipped, so there is no downloaded program to unblock. Returns $false when it can't be built or
# Windows doesn't let it run (Smart App Control blocks unsigned programs): the task then starts
# PowerShell directly.
function New-Launcher {
    $source = @'
using System;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Threading;

[assembly: System.Reflection.AssemblyTitle("NVIDIA Instant Replay Guard")]
[assembly: System.Reflection.AssemblyProduct("NVIDIA Instant Replay Guard")]

public static class Launcher
{
    [STAThread]
    public static int Main(string[] args)
    {
        // Setup checks that Windows lets this program run.
        if (args.Length > 0 && args[0] == "--check") return 0;
        try
        {
            // Like powershell.exe -ExecutionPolicy Bypass -File <script> -Run
            string script = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "InstantReplayGuard.ps1");
            InitialSessionState state = InitialSessionState.CreateDefault();
            state.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
            using (Runspace runspace = RunspaceFactory.CreateRunspace(state))
            {
                runspace.ApartmentState = ApartmentState.STA;
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = runspace;
                    ps.AddCommand(script).AddParameter("Run");
                    ps.Invoke();
                    return ps.HadErrors ? 1 : 0;
                }
            }
        }
        catch
        {
            return 1;
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $source -OutputAssembly $Launcher -OutputType WindowsApplication `
            -ReferencedAssemblies ([psobject].Assembly.Location) -ErrorAction Stop
        $check = Start-Process -FilePath $Launcher -ArgumentList '--check' -PassThru -Wait -ErrorAction Stop
        if ($check.ExitCode -eq 0) { return $true }
    }
    catch { }
    Remove-Item $Launcher -Force -ErrorAction SilentlyContinue
    return $false
}

function Install-Watcher([string]$url) {
    Remove-Task

    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    if ($PSCommandPath -ne $Installed) { Copy-Item $PSCommandPath $Installed -Force }
    Unblock-File $Installed -ErrorAction SilentlyContinue
    ConvertTo-Json @{ McpUrl = $url } | Set-Content $ConfigPath -Encoding UTF8
    Remove-Item $StatusPath -ErrorAction SilentlyContinue
    Write-Uninstaller

    # The full COMPUTER\user name: a bare $env:USERNAME is rejected when it is the same as the
    # computer name, or after the account was renamed.
    $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    if (New-Launcher) {
        $action = New-ScheduledTaskAction -Execute $Launcher
    }
    else {
        # conhost --headless keeps the window hidden even when Windows Terminal is the default terminal.
        $psArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Installed`" -Run"
        $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless powershell.exe $psArgs"
    }
    $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
    $settings  = New-ScheduledTaskSettingsSet `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

    # Stop here on failure, so setup doesn't report "Done" without a task.
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
}

# ---------------------------------------------------------------- modes

$url = Get-McpUrl

if ($Uninstall) {
    Remove-Task
    Remove-Item $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'InstantReplayGuard removed. Instant Replay stays as it is now.' -ForegroundColor Green
    return
}

if ($Status) {
    Show-NvidiaStatus $url | Out-Null

    Write-Host ''
    Write-Host 'Background task' -ForegroundColor Cyan
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Host '  Not installed. Run Setup.cmd to install it.'
    }
    else {
        Write-Host "  Task: $($task.State)"
        if ($task.State -eq 'Running' -and (Test-Path $StatusPath)) {
            Get-Content $StatusPath | ForEach-Object { Write-Host "  $_" }
        }
    }
    return
}

if ($Once) {
    # Asking to turn it on overrides "turned off by hand" (the background task sees it turning on).
    Remove-Item (Join-Path $InstallDir 'user-off') -ErrorAction SilentlyContinue
    [IRG.Watcher]::CheckOnce($url)
    return
}

if ($Run) {
    # Allow only one running copy at a time
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, 'Local\InstantReplayGuard', [ref]$created)
    if (-not $created) {
        Write-Host 'Another copy of this script is already running.'
        return
    }

    # Stop-ScheduledTask only ends the conhost.exe the task started: leave together with it.
    $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction SilentlyContinue).ParentProcessId
    if ($parentId -and (Get-Process -Id $parentId -ErrorAction SilentlyContinue).ProcessName -eq 'conhost') {
        [IRG.ParentWatch]::ExitWith($parentId)
    }

    try {
        $statusFile = if (Test-Path $InstallDir) { $StatusPath } else { $null }
        [IRG.Watcher]::Start($url, $statusFile, $McpServerDir)
        # All the work happens on the watcher thread when Windows sends an event.
        # This loop only keeps the script alive (and lets Ctrl+C stop it).
        while ($true) { Start-Sleep -Seconds 3600 }
    }
    finally {
        [IRG.Watcher]::Stop()
        $mutex.ReleaseMutex()
    }
    return
}

# ---------------------------------------------------------------- setup (no parameters)

Write-Host ''
Write-Host 'InstantReplayGuard setup' -ForegroundColor Cyan
Write-Host 'Turns NVIDIA Instant Replay back on whenever NVIDIA App turns it off on its own'
Write-Host '(e.g. after KeePassXC or Task Manager was open). Turning the In-Game Overlay off is respected.'

$s = Show-NvidiaStatus $url
Write-Host ''
if (-not $s.Reachable) {
    Write-Host 'NVIDIA App is not reachable right now. Make sure NVIDIA App is installed, up to date and running.' -ForegroundColor Yellow
    Write-Host 'You can install anyway: the background task waits for NVIDIA App to start.'
}
elseif ($s.OverlayNotReady) {
    Write-Host 'The In-Game Overlay is off or not running. Instant Replay needs it: turn it on in' -ForegroundColor Yellow
    Write-Host 'NVIDIA App > Settings > Features > In-Game Overlay. Until then the script leaves Instant Replay alone.'
}

if ((Read-Host 'Install? (Y/n)').Trim() -match '^[Nn]') { return }

Install-Watcher $url

Write-Host ''
Write-Host 'Done. InstantReplayGuard is running in the background and starts automatically at logon.' -ForegroundColor Green
Write-Host 'Run InstantReplayGuard.ps1 -Status to see what it is doing, or Uninstall.cmd to remove it.'
