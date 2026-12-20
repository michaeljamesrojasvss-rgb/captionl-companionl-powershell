#Requires -Version 5.1
<#
.SYNOPSIS
    Small Windows API helpers, compiled once with Add-Type. Optional.

.DESCRIPTION
    Used for: the Ctrl+Shift+Alt+H hotkey, telling whether 3CX is on another virtual
    desktop ("cloaked"), finding 3CX's window and Windows' notification windows, and
    bringing the Companion to the front.

    If Add-Type is blocked on a PC, the app still runs: [Native]::Ok is $false and each
    feature falls back (no hotkey; 3CX found through its main window; no toast reading).
    Nothing here references the compiled types by name at parse time, so a failed compile
    can never stop the app from loading.
#>

$script:NativeSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace CaptionCompanionNative
{
    public static class Win32
    {
        [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out int value, int size);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int max);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int max);
        delegate bool EnumProc(IntPtr h, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
        [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
        [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);

        // On another virtual desktop a window is "cloaked": it exists but isn't shown.
        public static bool IsCloaked(IntPtr hwnd)
        {
            int c = 0;
            try { DwmGetWindowAttribute(hwnd, 14, out c, 4); } catch { }   // DWMWA_CLOAKED
            return c != 0;
        }

        public static uint ProcessOf(IntPtr hwnd)
        {
            uint pid; GetWindowThreadProcessId(hwnd, out pid); return pid;
        }

        // Visible top-level windows of a class whose title contains titlePart (AutoHotkey's
        // default title matching). Cloaked windows (another virtual desktop) count as visible.
        public static IntPtr[] FindWindows(string className, string titlePart)
        {
            var found = new List<IntPtr>();
            EnumWindows(delegate (IntPtr h, IntPtr l) {
                if (!IsWindowVisible(h)) return true;
                var cls = new StringBuilder(256); GetClassName(h, cls, 256);
                if (cls.ToString() != className) return true;
                var title = new StringBuilder(512); GetWindowText(h, title, 512);
                if (title.ToString().IndexOf(titlePart, StringComparison.OrdinalIgnoreCase) >= 0) found.Add(h);
                return true;
            }, IntPtr.Zero);
            return found.ToArray();
        }

        // Every window of a class, visible or not (the notification host windows).
        public static IntPtr[] WindowsOfClass(string className)
        {
            var found = new List<IntPtr>();
            IntPtr h = IntPtr.Zero;
            while ((h = FindWindowEx(IntPtr.Zero, h, className, null)) != IntPtr.Zero) found.Add(h);
            return found.ToArray();
        }

        public static IntPtr Foreground() { return GetForegroundWindow(); }

        [StructLayout(LayoutKind.Sequential)] struct POINT { public int X; public int Y; }
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, ref POINT p);
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);

        // A rich edit box's scroll position (EM_GETSCROLLPOS / EM_SETSCROLLPOS), as {x, y}.
        public static int[] GetScroll(IntPtr h)
        {
            var p = new POINT(); SendMessage(h, 0x04DD, IntPtr.Zero, ref p); return new int[] { p.X, p.Y };
        }

        public static void SetScroll(IntPtr h, int x, int y)
        {
            var p = new POINT(); p.X = x; p.Y = y; SendMessage(h, 0x04DE, IntPtr.Zero, ref p);
        }

        // WM_SETREDRAW: stop / start painting a control while it is changed in several steps.
        public static void SetRedraw(IntPtr h, bool on)
        {
            SendMessage(h, 0x000B, new IntPtr(on ? 1 : 0), IntPtr.Zero);
        }

        // Brings a window forward; if it is on another virtual desktop, Windows switches there.
        public static bool BringToFront(IntPtr hwnd)
        {
            if (IsIconic(hwnd)) ShowWindow(hwnd, 9);   // SW_RESTORE
            SetForegroundWindow(hwnd);
            return GetForegroundWindow() == hwnd;
        }
    }

    // A message-only window that receives WM_HOTKEY.
    public class HotkeyWindow : NativeWindow, IDisposable
    {
        public event EventHandler Pressed;
        readonly int id;

        public HotkeyWindow(int id, uint mods, uint vk)
        {
            this.id = id;
            var cp = new CreateParams();
            cp.Parent = new IntPtr(-3);                 // HWND_MESSAGE
            CreateHandle(cp);
            if (!Win32.RegisterHotKey(Handle, id, mods | 0x4000, vk))   // MOD_NOREPEAT
            {
                DestroyHandle();
                throw new InvalidOperationException("That shortcut is already used by another program.");
            }
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x0312 && m.WParam.ToInt32() == id && Pressed != null) Pressed(this, EventArgs.Empty);
            base.WndProc(ref m);
        }

        public void Dispose()
        {
            if (Handle != IntPtr.Zero) { Win32.UnregisterHotKey(Handle, id); DestroyHandle(); }
        }
    }
}
'@

class Native {
    static [bool]   $Ok = $false
    static [string] $Error = ''
    static [type]   $Win32

    static [void] Load([string] $source) {
        if ([Native]::Ok) { return }
        try {
            if ($null -eq ('CaptionCompanionNative.Win32' -as [type])) {
                Add-Type -TypeDefinition $source -ReferencedAssemblies 'System.Windows.Forms' -ErrorAction Stop
            }
            [Native]::Win32 = 'CaptionCompanionNative.Win32' -as [type]
            [Native]::Ok = ($null -ne [Native]::Win32)
        }
        catch {
            [Native]::Ok = $false
            [Native]::Error = $_.Exception.Message
        }
    }

    static [bool] IsCloaked([IntPtr] $hwnd) {
        if (-not [Native]::Ok) { return $false }
        $t = [Native]::Win32
        return [bool]$t::IsCloaked($hwnd)
    }

    static [bool] BringToFront([IntPtr] $hwnd) {
        if (-not [Native]::Ok) { return $false }
        $t = [Native]::Win32
        return [bool]$t::BringToFront($hwnd)
    }

    static [int[]] GetScroll([IntPtr] $hwnd) {
        if (-not [Native]::Ok) { return $null }
        $t = [Native]::Win32
        return [int[]]$t::GetScroll($hwnd)
    }

    static [void] SetScroll([IntPtr] $hwnd, [int[]] $pos) {
        if (-not [Native]::Ok -or $null -eq $pos) { return }
        $t = [Native]::Win32
        $t::SetScroll($hwnd, $pos[0], $pos[1])
    }

    static [void] SetRedraw([IntPtr] $hwnd, [bool] $on) {
        if (-not [Native]::Ok) { return }
        $t = [Native]::Win32
        $t::SetRedraw($hwnd, $on)
    }

    static [IntPtr] Foreground() {
        if (-not [Native]::Ok) { return [IntPtr]::Zero }
        $t = [Native]::Win32
        return [IntPtr]$t::Foreground()
    }

    # Ctrl+Shift+Alt+<key>. Returns the hotkey object (Dispose it on exit) or $null.
    static [object] RegisterHotkey([int] $id, [int] $virtualKey, [scriptblock] $onPress) {
        if (-not [Native]::Ok) { return $null }
        $hk = New-Object CaptionCompanionNative.HotkeyWindow -ArgumentList $id, ([UInt32]7), ([UInt32]$virtualKey)   # MOD_ALT|CONTROL|SHIFT
        $hk.add_Pressed($onPress)
        return $hk
    }
}
