using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace AndroidScreenShare {
    public sealed class CapturedProcess : IDisposable {
        public Process Process { get; private set; }
        private readonly ConcurrentQueue<string> lines = new ConcurrentQueue<string>();
        private int completedStreams;
        public bool OutputComplete { get { return Volatile.Read(ref completedStreams) == 2; } }
        public CapturedProcess(string file, string[] arguments, string directory) {
            var command = new List<string>();
            foreach (string argument in arguments) command.Add(Quote(argument));
            Process = new Process { StartInfo = new ProcessStartInfo {
                FileName = file, Arguments = string.Join(" ", command.ToArray()),
                WorkingDirectory = directory, UseShellExecute = false,
                CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            }};
            Process.OutputDataReceived += OnLine;
            Process.ErrorDataReceived += OnLine;
            try { Process.Start(); Process.BeginOutputReadLine(); Process.BeginErrorReadLine(); }
            catch { Dispose(); throw; }
        }
        private void OnLine(object sender, DataReceivedEventArgs args) {
            if (args.Data == null) Interlocked.Increment(ref completedStreams);
            else if (lines.Count < 2000) lines.Enqueue(args.Data);
        }
        public bool TryReadLine(out string line) { return lines.TryDequeue(out line); }
        public static string Quote(string value) {
            var output = new StringBuilder("\"");
            int slashes = 0;
            foreach (char character in value ?? "") {
                if (character == '\\') { slashes++; continue; }
                if (character == '"') { output.Append('\\', slashes * 2 + 1); output.Append('"'); }
                else { output.Append('\\', slashes); output.Append(character); }
                slashes = 0;
            }
            output.Append('\\', slashes * 2); output.Append('"');
            return output.ToString();
        }
        public void Dispose() {
            if (Process == null) return;
            try { if (!Process.HasExited) Process.Kill(); } catch {}
            Process.Dispose();
        }
    }

    public sealed class WindowSnapshot {
        public int X, Y, Width, Height;
        public bool Minimized, Maximized, Fullscreen;
    }
    public static class DesktopWindows {
        [StructLayout(LayoutKind.Sequential)] private struct Rect { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)] private struct Point { public int X, Y; }
        private delegate bool EnumProc(IntPtr handle, IntPtr data);
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc callback, IntPtr data);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint process);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr handle);
        [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr handle);
        [DllImport("user32.dll")] private static extern bool IsZoomed(IntPtr handle);
        [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr handle, out Rect rectangle);
        [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr handle, out Rect rectangle);
        [DllImport("user32.dll")] private static extern bool ClientToScreen(IntPtr handle, ref Point point);
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point point);
        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr window, int message, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] private static extern int GetWindowLong(IntPtr handle, int index);
        [DllImport("user32.dll")] private static extern bool AdjustWindowRectEx(ref Rect rectangle, uint style, bool menu, uint extendedStyle);
        [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr handle, IntPtr insertAfter, int x, int y, int width, int height, uint flags);
        public static IntPtr Find(int process) {
            IntPtr result = IntPtr.Zero;
            EnumWindows(delegate(IntPtr handle, IntPtr data) {
                uint owner; GetWindowThreadProcessId(handle, out owner);
                if (owner == process && IsWindowVisible(handle)) { result = handle; return false; }
                return true;
            }, IntPtr.Zero);
            return result;
        }
        public static WindowSnapshot Snapshot(IntPtr handle) {
            Rect outer, client;
            if (handle == IntPtr.Zero || !GetWindowRect(handle, out outer) || !GetClientRect(handle, out client)) return null;
            var screen = Screen.FromHandle(handle).Bounds;
            return new WindowSnapshot { X = outer.Left, Y = outer.Top,
                Width = client.Right - client.Left, Height = client.Bottom - client.Top,
                Minimized = IsIconic(handle), Maximized = IsZoomed(handle),
                Fullscreen = outer.Left <= screen.Left && outer.Top <= screen.Top && outer.Right >= screen.Right && outer.Bottom >= screen.Bottom
            };
        }
        public static bool Place(IntPtr handle, int x, int y, int width, int height, bool topmost) {
            var rectangle = new Rect { Right = width, Bottom = height };
            AdjustWindowRectEx(ref rectangle, (uint)GetWindowLong(handle, -16), false, (uint)GetWindowLong(handle, -20));
            return SetWindowPos(handle, new IntPtr(topmost ? -1 : -2), x, y,
                rectangle.Right - rectangle.Left, rectangle.Bottom - rectangle.Top, 0x0010);
        }
        public static void SetTopmost(IntPtr handle, bool topmost) {
            SetWindowPos(handle, new IntPtr(topmost ? -1 : -2), 0, 0, 0, 0, 0x0010 | 0x0001 | 0x0002);
        }
        public static bool WheelDown(int process) {
            var window = GetForegroundWindow();
            uint owner;
            Rect client;
            if (GetWindowThreadProcessId(window, out owner) == 0 || owner != (uint)process ||
                !GetClientRect(window, out client) || client.Right < 100 || client.Bottom < 100) return false;
            var center = new Point { X = client.Right / 2, Y = client.Bottom / 2 };
            var screenPoint = center;
            if (!ClientToScreen(window, ref screenPoint)) return false;
            return PostMessage(window, 0x0200, IntPtr.Zero, PackPoint(center)) &&
                   PostMessage(window, 0x020A, new IntPtr(-120 << 16), PackPoint(screenPoint));
        }
        private static IntPtr PackPoint(Point point) {
            return new IntPtr(unchecked((point.Y << 16) | (point.X & 0xffff)));
        }
        public static System.Drawing.Bitmap CapturePlayerTop(int process, int videoWidth, int videoHeight) {
            var window = GetForegroundWindow();
            uint owner;
            Rect client;
            var origin = new Point();
            if (GetWindowThreadProcessId(window, out owner) == 0 || owner != (uint)process ||
                !GetClientRect(window, out client) || client.Right < 160 || client.Bottom < 160 ||
                videoWidth <= 0 || videoHeight <= 0 ||
                !ClientToScreen(window, ref origin)) return null;
            double scale = Math.Min((double)client.Right / videoWidth, (double)client.Bottom / videoHeight);
            int width = (int)(videoWidth * scale);
            int height = (int)(videoHeight * scale);
            var bounds = new System.Drawing.Rectangle(origin.X + (client.Right - width) / 2,
                origin.Y + (client.Bottom - height) / 2, width, height / 3);
            if (bounds.Width < 100 || bounds.Height < 60) return null;
            if (!SystemInformation.VirtualScreen.Contains(bounds)) return null;
            for (int y = 1; y <= 9; y += 4) {
                for (int x = 1; x <= 9; x += 4) {
                    if (WindowFromPoint(new Point { X = bounds.X + bounds.Width * x / 10,
                        Y = bounds.Y + bounds.Height * y / 10 }) != window) return null;
                }
            }
            var bitmap = new System.Drawing.Bitmap(bounds.Width, bounds.Height, System.Drawing.Imaging.PixelFormat.Format24bppRgb);
            try {
                using (var graphics = System.Drawing.Graphics.FromImage(bitmap)) {
                    graphics.CopyFromScreen(bounds.Location, System.Drawing.Point.Empty, bounds.Size);
                }
                if (GetForegroundWindow() == window) return bitmap;
                bitmap.Dispose();
                return null;
            } catch {
                bitmap.Dispose();
                throw;
            }
        }
    }

    public sealed class ShareHotkeys : NativeWindow, IDisposable {
        internal const int PlayerKeyMessage = 0x8035;
        public event EventHandler PlayerKeyPressed;
        [DllImport("user32.dll", SetLastError = true)] private static extern bool RegisterHotKey(IntPtr handle, int id, uint modifiers, uint key);
        [DllImport("user32.dll")] private static extern bool UnregisterHotKey(IntPtr handle, int id);
        private readonly ConcurrentQueue<string> commands = new ConcurrentQueue<string>();
        private readonly List<int> registered = new List<int>();
        private readonly string[] actions = { "previous", "next", "left", "right" };
        public ShareHotkeys() { CreateHandle(new CreateParams { Caption = "AndroidScreenShareHotkeys", Parent = new IntPtr(-3) }); }
        public string[] Configure(string profile) {
            Clear();
            var failed = new List<string>();
            if (profile == "Off") return failed.ToArray();
            uint modifiers = profile == "CtrlShift" ? 0x0006u : 0x0003u;
            uint[] keys = { 0x26, 0x28, 0x25, 0x27 };
            for (int i = 0; i < actions.Length; i++) {
                if (RegisterHotKey(Handle, 7600 + i, modifiers | 0x4000, keys[i])) registered.Add(7600 + i);
                else failed.Add(actions[i]);
            }
            return failed.ToArray();
        }
        public bool TryRead(out string command) { return commands.TryDequeue(out command); }
        protected override void WndProc(ref Message message) {
            if (message.Msg == PlayerKeyMessage) {
                var handler = PlayerKeyPressed;
                if (handler != null) handler(this, EventArgs.Empty);
                return;
            }
            int index = message.WParam.ToInt32() - 7600;
            if (message.Msg == 0x0312 && index >= 0 && index < actions.Length) commands.Enqueue(actions[index]);
            base.WndProc(ref message);
        }
        private void Clear() {
            foreach (int id in registered) UnregisterHotKey(Handle, id);
            registered.Clear();
            string ignored; while (commands.TryDequeue(out ignored)) {}
        }
        public void Dispose() { Clear(); DestroyHandle(); }
    }

    // Keep the keyboard hook off the GUI thread: an ADB call must never delay typing.
    // Unmodified playback keys belong only to the selected player window.
    public sealed class FocusedPlayerHotkeys : IDisposable {
        [StructLayout(LayoutKind.Sequential)] private struct NativeMessage {
            public IntPtr Window;
            public uint Message;
            public IntPtr WParam, LParam;
            public uint Time;
            public int X, Y;
            public uint Private;
        }
        private delegate IntPtr HookCallback(int code, IntPtr message, IntPtr data);
        [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr SetWindowsHookEx(int kind, HookCallback callback, IntPtr module, uint thread);
        [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(IntPtr handle);
        [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr handle, int code, IntPtr message, IntPtr data);
        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
        [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
        [DllImport("user32.dll")] private static extern bool PeekMessage(out NativeMessage message, IntPtr window, uint first, uint last, uint remove);
        [DllImport("user32.dll")] private static extern int GetMessage(out NativeMessage message, IntPtr window, uint first, uint last);
        [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint thread, uint message, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr window, int message, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr GetModuleHandle(string name);

        private readonly HookCallback callback;
        private readonly Thread thread;
        private readonly ManualResetEventSlim ready = new ManualResetEventSlim(false);
        private readonly int targetPid;
        private readonly IntPtr dispatchWindow;
        private volatile bool closed;
        private uint threadId;
        private IntPtr hook;
        private int pending;
        private readonly bool enableSpace;
        private readonly bool enableArrows;
        private readonly HashSet<int> held = new HashSet<int>();
        public int TargetProcessId { get { return targetPid; } }
        public bool SpaceEnabled { get { return enableSpace; } }
        public bool ArrowsEnabled { get { return enableArrows; } }

        public FocusedPlayerHotkeys(int processId, IntPtr window, bool space, bool arrows) {
            if (processId <= 0) throw new ArgumentOutOfRangeException("processId");
            targetPid = processId;
            dispatchWindow = window;
            enableSpace = space;
            enableArrows = arrows;
            callback = OnKey;
            thread = new Thread(Run) { IsBackground = true };
            thread.Start();
            if (!ready.Wait(1500) || hook == IntPtr.Zero) {
                Dispose();
                throw new InvalidOperationException("Could not register the focused playback shortcuts");
            }
        }
        public static bool HasFocus(int processId) {
            uint owner;
            return GetWindowThreadProcessId(GetForegroundWindow(), out owner) != 0 && owner == (uint)processId;
        }
        public string TakePress() {
            int key = Interlocked.Exchange(ref pending, 0);
            if (key == 0 || !HasFocus(targetPid)) return "";
            if (key == 0x26) return "previous";
            if (key == 0x28) return "next";
            return "toggle";
        }
        private void Run() {
            NativeMessage message;
            threadId = GetCurrentThreadId();
            PeekMessage(out message, IntPtr.Zero, 0, 0, 0);
            hook = SetWindowsHookEx(13, callback, GetModuleHandle(null), 0);
            ready.Set();
            try { if (hook != IntPtr.Zero && !closed) while (GetMessage(out message, IntPtr.Zero, 0, 0) > 0) {} }
            finally { if (hook != IntPtr.Zero) UnhookWindowsHookEx(hook); }
        }
        private IntPtr OnKey(int code, IntPtr message, IntPtr data) {
            if (!closed && code >= 0) {
                int key = Marshal.ReadInt32(data);
                int type = message.ToInt32();
                if (type == 0x101 || type == 0x105) {
                    if (held.Remove(key) && HasFocus(targetPid)) return new IntPtr(1);
                } else if (type == 0x100 &&
                    ((key == 0x20 && enableSpace) || ((key == 0x26 || key == 0x28) && enableArrows)) &&
                    HasFocus(targetPid) &&
                    !IsPressed(0x10) && !IsPressed(0x11) && !IsPressed(0x12) &&
                    !IsPressed(0x5B) && !IsPressed(0x5C)) {
                    if (held.Add(key)) {
                        Interlocked.Exchange(ref pending, key);
                        PostMessage(dispatchWindow, ShareHotkeys.PlayerKeyMessage, IntPtr.Zero, IntPtr.Zero);
                    }
                    return new IntPtr(1);
                }
            }
            return CallNextHookEx(hook, code, message, data);
        }
        private static bool IsPressed(int key) { return GetAsyncKeyState(key) < 0; }
        public void Dispose() {
            closed = true;
            if (threadId != 0) PostThreadMessage(threadId, 0x12, IntPtr.Zero, IntPtr.Zero);
            if (thread.Join(500)) ready.Dispose();
        }
    }

    // Minimal ISO/IEC 18004 Version 3-M Byte-mode QR encoder (up to 42 UTF-8 bytes)
    // for Android 11+ wireless ADB pairing payloads: WIFI:T:ADB;S:...;P:...;;
    public static class QrCode {
        private const int Size = 29;
        private const int DataCodewords = 44;
        private const int EcCodewords = 26;

        public static bool[,] Encode(string text) {
            byte[] utf8 = Encoding.UTF8.GetBytes(text ?? "");
            if (utf8.Length > 42) throw new ArgumentException("QR payload exceeds Version 3-M capacity (42 bytes).");

            byte[] data = BuildDataCodewords(utf8);
            byte[] ec = ComputeReedSolomon(data, EcCodewords);
            byte[] all = new byte[DataCodewords + EcCodewords];
            Buffer.BlockCopy(data, 0, all, 0, DataCodewords);
            Buffer.BlockCopy(ec, 0, all, DataCodewords, EcCodewords);

            bool[,] isFunc = new bool[Size, Size];
            bool[,] baseGrid = new bool[Size, Size];
            DrawFunctionPatterns(baseGrid, isFunc);
            PlaceDataBits(baseGrid, isFunc, all);

            int bestMask = 0;
            int bestPenalty = int.MaxValue;
            bool[,] bestGrid = null;
            for (int mask = 0; mask < 8; mask++) {
                bool[,] candidate = (bool[,])baseGrid.Clone();
                ApplyMask(candidate, isFunc, mask);
                DrawFormatBits(candidate, mask);
                int penalty = ComputePenalty(candidate);
                if (penalty < bestPenalty) {
                    bestPenalty = penalty;
                    bestMask = mask;
                    bestGrid = candidate;
                }
            }
            return bestGrid;
        }

        public static System.Drawing.Bitmap RenderBitmap(string text, int scale, int quietModules) {
            bool[,] modules = Encode(text);
            int total = (Size + quietModules * 2) * scale;
            var bitmap = new System.Drawing.Bitmap(total, total, System.Drawing.Imaging.PixelFormat.Format24bppRgb);
            using (var g = System.Drawing.Graphics.FromImage(bitmap)) {
                g.Clear(System.Drawing.Color.White);
                for (int r = 0; r < Size; r++) {
                    for (int c = 0; c < Size; c++) {
                        if (modules[r, c]) {
                            g.FillRectangle(System.Drawing.Brushes.Black,
                                (c + quietModules) * scale, (r + quietModules) * scale, scale, scale);
                        }
                    }
                }
            }
            return bitmap;
        }

        private static byte[] BuildDataCodewords(byte[] utf8) {
            var bits = new List<bool>(DataCodewords * 8);
            AppendBits(bits, 0x4, 4); // Byte mode
            AppendBits(bits, utf8.Length, 8);
            foreach (byte b in utf8) AppendBits(bits, b, 8);
            int remaining = DataCodewords * 8 - bits.Count;
            AppendBits(bits, 0, Math.Min(4, remaining));
            while (bits.Count % 8 != 0) bits.Add(false);
            byte[] result = new byte[DataCodewords];
            int idx = 0;
            for (int i = 0; i < bits.Count; i += 8) {
                int v = 0;
                for (int b = 0; b < 8; b++) v = (v << 1) | (bits[i + b] ? 1 : 0);
                result[idx++] = (byte)v;
            }
            byte[] pad = { 0xEC, 0x11 };
            int p = 0;
            while (idx < DataCodewords) result[idx++] = pad[p++ & 1];
            return result;
        }

        private static void AppendBits(List<bool> bits, int value, int count) {
            for (int i = count - 1; i >= 0; i--) bits.Add(((value >> i) & 1) != 0);
        }

        private static byte GfMul(int a, int b) {
            int res = 0;
            for (int i = 0; i < 8; i++) {
                if ((b & 1) != 0) res ^= a;
                bool hi = (a & 0x80) != 0;
                a = (a << 1) & 0xFF;
                if (hi) a ^= 0x1D;
                b >>= 1;
            }
            return (byte)res;
        }

        private static byte[] ComputeReedSolomon(byte[] data, int ecCount) {
            byte[] gen = new byte[ecCount];
            gen[ecCount - 1] = 1;
            int root = 1;
            for (int i = 0; i < ecCount; i++) {
                for (int j = 0; j < ecCount; j++) {
                    gen[j] = GfMul(gen[j], root);
                    if (j + 1 < ecCount) gen[j] ^= gen[j + 1];
                }
                root = GfMul(root, 2);
            }
            byte[] rem = new byte[ecCount];
            foreach (byte b in data) {
                byte factor = (byte)(b ^ rem[0]);
                Buffer.BlockCopy(rem, 1, rem, 0, ecCount - 1);
                rem[ecCount - 1] = 0;
                for (int j = 0; j < ecCount; j++) rem[j] ^= GfMul(gen[j], factor);
            }
            return rem;
        }

        private static void SetFunc(bool[,] grid, bool[,] isFunc, int r, int c, bool dark) {
            grid[r, c] = dark;
            isFunc[r, c] = true;
        }

        private static void DrawFinder(bool[,] grid, bool[,] isFunc, int top, int left) {
            for (int dr = -1; dr <= 7; dr++) {
                for (int dc = -1; dc <= 7; dc++) {
                    int r = top + dr, c = left + dc;
                    if (r < 0 || r >= Size || c < 0 || c >= Size) continue;
                    int dist = Math.Max(Math.Abs(dr - 3), Math.Abs(dc - 3));
                    SetFunc(grid, isFunc, r, c, dist != 2 && dist != 4);
                }
            }
        }

        private static void DrawFunctionPatterns(bool[,] grid, bool[,] isFunc) {
            DrawFinder(grid, isFunc, 0, 0);
            DrawFinder(grid, isFunc, 0, Size - 7);
            DrawFinder(grid, isFunc, Size - 7, 0);
            for (int i = 8; i < Size - 8; i++) {
                SetFunc(grid, isFunc, 6, i, (i & 1) == 0);
                SetFunc(grid, isFunc, i, 6, (i & 1) == 0);
            }
            // Version 3 alignment pattern centered at (22, 22)
            for (int dr = -2; dr <= 2; dr++) {
                for (int dc = -2; dc <= 2; dc++) {
                    int dist = Math.Max(Math.Abs(dr), Math.Abs(dc));
                    SetFunc(grid, isFunc, 22 + dr, 22 + dc, dist != 1);
                }
            }
            // Reserve format info + dark module
            for (int i = 0; i <= 8; i++) {
                if (!isFunc[8, i]) SetFunc(grid, isFunc, 8, i, false);
                if (!isFunc[i, 8]) SetFunc(grid, isFunc, i, 8, false);
            }
            for (int i = Size - 8; i < Size; i++) SetFunc(grid, isFunc, 8, i, false);
            for (int i = Size - 7; i < Size; i++) SetFunc(grid, isFunc, i, 8, false);
            SetFunc(grid, isFunc, Size - 8, 8, true); // Dark module at (21, 8)
        }

        private static void PlaceDataBits(bool[,] grid, bool[,] isFunc, byte[] codewords) {
            int bitIndex = 0;
            int totalBits = codewords.Length * 8;
            bool upward = true;
            for (int right = Size - 1; right >= 1; right -= 2) {
                if (right == 6) right = 5;
                for (int step = 0; step < Size; step++) {
                    int r = upward ? (Size - 1 - step) : step;
                    for (int dx = 0; dx < 2; dx++) {
                        int c = right - dx;
                        if (isFunc[r, c]) continue;
                        bool dark = false;
                        if (bitIndex < totalBits) {
                            dark = ((codewords[bitIndex >> 3] >> (7 - (bitIndex & 7))) & 1) != 0;
                            bitIndex++;
                        }
                        grid[r, c] = dark;
                    }
                }
                upward = !upward;
            }
        }

        private static void ApplyMask(bool[,] grid, bool[,] isFunc, int mask) {
            for (int r = 0; r < Size; r++) {
                for (int c = 0; c < Size; c++) {
                    if (isFunc[r, c]) continue;
                    bool invert = false;
                    switch (mask) {
                        case 0: invert = (r + c) % 2 == 0; break;
                        case 1: invert = r % 2 == 0; break;
                        case 2: invert = c % 3 == 0; break;
                        case 3: invert = (r + c) % 3 == 0; break;
                        case 4: invert = ((r / 2) + (c / 3)) % 2 == 0; break;
                        case 5: invert = ((r * c) % 2 + (r * c) % 3) == 0; break;
                        case 6: invert = ((r * c) % 2 + (r * c) % 3) % 2 == 0; break;
                        case 7: invert = ((r + c) % 2 + (r * c) % 3) % 2 == 0; break;
                    }
                    if (invert) grid[r, c] = !grid[r, c];
                }
            }
        }

        private static void DrawFormatBits(bool[,] grid, int mask) {
            // ECC Level M = 00
            int data = (0 << 3) | mask;
            int rem = data;
            for (int i = 0; i < 10; i++) rem = (rem << 1) ^ (((rem >> 9) & 1) * 0x537);
            int bits = ((data << 10) | rem) ^ 0x5412;

            // Bit 14 (MSB) to 0 (LSB) per ISO/IEC 18004 Fig. 25
            int[] tlRow = { 8, 8, 8, 8, 8, 8, 8, 8, 7, 5, 4, 3, 2, 1, 0 };
            int[] tlCol = { 0, 1, 2, 3, 4, 5, 7, 8, 8, 8, 8, 8, 8, 8, 8 };
            for (int i = 0; i < 15; i++) {
                bool dark = ((bits >> (14 - i)) & 1) != 0;
                grid[tlRow[i], tlCol[i]] = dark;
                if (i < 7) grid[Size - 1 - i, 8] = dark;
                else grid[8, Size - 15 + i] = dark;
            }
        }

        private static int ComputePenalty(bool[,] grid) {
            int score = 0;
            for (int r = 0; r < Size; r++) {
                int runR = 1, runC = 1;
                for (int i = 1; i < Size; i++) {
                    if (grid[r, i] == grid[r, i - 1]) { runR++; if (runR == 5) score += 3; else if (runR > 5) score++; }
                    else runR = 1;
                    if (grid[i, r] == grid[i - 1, r]) { runC++; if (runC == 5) score += 3; else if (runC > 5) score++; }
                    else runC = 1;
                }
            }
            int darkCount = 0;
            for (int r = 0; r < Size; r++) {
                for (int c = 0; c < Size; c++) {
                    if (grid[r, c]) darkCount++;
                    if (r + 1 < Size && c + 1 < Size) {
                        bool v = grid[r, c];
                        if (v == grid[r, c + 1] && v == grid[r + 1, c] && v == grid[r + 1, c + 1]) score += 3;
                    }
                }
            }
            int k = Math.Abs(darkCount * 20 - Size * Size * 10) / (Size * Size);
            score += k * 10;
            return score;
        }
    }
}
