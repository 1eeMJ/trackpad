// PC 마우스를 아이패드로 넘기기
//
// 평소: Raw Input으로 진짜 마우스의 움직임만 지켜보다가, 커서가 화면 끝에 닿은 채로 더 밀면 알린다.
//       아이폰 트랙패드도 윈도우에는 포인터라서, 어느 기기가 움직였는지 Raw Input으로 가려낸다.
// 넘긴 동안: 저수준 마우스 훅으로 이동·버튼·휠을 삼켜 PC 커서를 세워 두고, 움직인 만큼을 모아 둔다.
//
// 훅이 늦게 답하면 PC 전체 마우스가 버벅이므로 화면(UI) 스레드와 떨어진 전용 스레드에서 돈다.

using System.Runtime.InteropServices;

namespace TrackpadHelper;

/// 아이폰으로 보낼 마우스 묶음. 버튼이 같은 움직임은 하나로 합쳐진다.
struct MousePacket
{
    public byte Buttons;   // 1 왼쪽, 2 오른쪽
    public int Dx, Dy, Wheel, Pan;

    public readonly byte[] ToBytes()
    {
        var b = new byte[10];
        b[0] = 0x08;
        b[1] = Buttons;
        int i = 2;
        foreach (int v in new[] { Dx, Dy, Wheel, Pan })
        {
            short s = (short)Math.Clamp(v, short.MinValue, short.MaxValue);
            b[i++] = (byte)(s & 0xFF);
            b[i++] = (byte)((s >> 8) & 0xFF);
        }
        return b;
    }
}

sealed class MouseGrab : IDisposable
{
    const int WM_INPUT = 0x00FF, WM_CLOSE = 0x0010, WM_BEGIN = 0x8001, WM_END = 0x8002;
    const int PushCounts = 150;      // 끝에서 이만큼 더 밀어야 넘어간다 (마우스 센서 단위)
    const int PushMinMs = 60;        // 휙 던진 커서가 끝에 부딪힌 것과 구별
    const int PushGapMs = 300;       // 이만큼 쉬면 처음부터 다시 센다
    const int AliveTimeoutMs = 3500; // 아이폰 소식이 끊기면 마우스를 돌려준다
    const int ParkMargin = 200;      // 세워 둔 커서와 화면 끝 사이. 끝에서는 바깥쪽 움직임이 잘릴 수 있다.

    readonly Action<byte> onPush;
    readonly Action onInput;
    readonly Thread thread;
    readonly ManualResetEventSlim ready = new(false);
    readonly object gate = new();
    readonly List<MousePacket> queue = new();
    readonly Dictionary<IntPtr, bool> realMouse = new();
    HookProc? hookProc;   // 가비지 수집으로 사라지지 않게 잡아 둔다
    IntPtr hook;
    IntPtr hwnd;
    POINT home;
    byte buttons;
    int push;
    byte pushEdge;
    long pushStart, pushLast;
    long lastAlive;
    volatile bool grabbing;

    public bool Enabled { get; set; } = true;
    public bool Grabbing => grabbing;

    /// onPush(1 왼쪽 끝, 2 오른쪽 끝)와 onInput은 전용 스레드에서 불린다.
    public MouseGrab(Action<byte> onPush, Action onInput)
    {
        this.onPush = onPush;
        this.onInput = onInput;
        thread = new Thread(Run) { IsBackground = true, Name = "MouseGrab", Priority = ThreadPriority.AboveNormal };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        ready.Wait();
    }

    public void Begin()
    {
        KeepAlive();
        PostMessage(hwnd, WM_BEGIN, IntPtr.Zero, IntPtr.Zero);
    }

    public void End() => PostMessage(hwnd, WM_END, IntPtr.Zero, IntPtr.Zero);

    public void KeepAlive() => Interlocked.Exchange(ref lastAlive, Environment.TickCount64);

    public void Dispose()
    {
        PostMessage(hwnd, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
        thread.Join(1000);
    }

    public bool TryTake(out MousePacket p)
    {
        lock (gate)
        {
            p = default;
            if (queue.Count == 0) return false;
            p = queue[0];
            queue.RemoveAt(0);
            return true;
        }
    }

    public static bool AnyButtonDown()
    {
        foreach (int vk in new[] { 1, 2, 4, 5, 6 })
            if ((GetAsyncKeyState(vk) & 0x8000) != 0) return true;
        return false;
    }

    // MARK: 전용 스레드

    void Run()
    {
        var window = new Window(this);
        hwnd = window.Handle;
        hookProc = OnHook;
        var dev = new RAWINPUTDEVICE { UsagePage = 1, Usage = 2, Flags = 0x100 /* RIDEV_INPUTSINK */, Target = hwnd };
        RegisterRawInputDevices(new[] { dev }, 1, (uint)Marshal.SizeOf<RAWINPUTDEVICE>());
        using var watchdog = new System.Windows.Forms.Timer { Interval = 500 };
        watchdog.Tick += (_, _) =>
        {
            if (grabbing && Environment.TickCount64 - Interlocked.Read(ref lastAlive) > AliveTimeoutMs) Release();
        };
        watchdog.Start();
        ready.Set();
        Application.Run();
        Release();
        window.DestroyHandle();
    }

    void Hold()
    {
        if (grabbing) return;
        GetCursorPos(out home);
        var screen = Screen.FromPoint(new Point(home.X, home.Y)).Bounds;
        SetCursorPos(Math.Clamp(home.X, screen.Left + ParkMargin, screen.Right - ParkMargin),
                     Math.Clamp(home.Y, screen.Top + ParkMargin, screen.Bottom - ParkMargin));
        lock (gate) queue.Clear();
        buttons = 0;
        push = 0;
        hook = SetWindowsHookEx(14 /* WH_MOUSE_LL */, hookProc!, GetModuleHandle(null), 0);
        grabbing = hook != IntPtr.Zero;
        if (!grabbing) SetCursorPos(home.X, home.Y);
    }

    void Release()
    {
        if (!grabbing) return;
        UnhookWindowsHookEx(hook);
        hook = IntPtr.Zero;
        grabbing = false;
        push = 0;
        lock (gate) queue.Clear();
        // 넘어갔던 끝에서 살짝 안쪽으로 돌려놓는다.
        var (left, right) = DesktopSides();
        SetCursorPos(Math.Clamp(home.X, left + 2, right - 3), home.Y);
    }

    static (int left, int right) DesktopSides()
    {
        int left = GetSystemMetrics(76);          // SM_XVIRTUALSCREEN
        return (left, left + GetSystemMetrics(78)); // SM_CXVIRTUALSCREEN
    }

    // MARK: 화면 끝 밀기

    void OnRawInput(IntPtr handle)
    {
        if (grabbing || !Enabled) return;
        uint header = (uint)Marshal.SizeOf<RAWINPUTHEADER>();
        uint size = (uint)Marshal.SizeOf<RAWMOUSEINPUT>();
        if (GetRawInputData(handle, 0x10000003 /* RID_INPUT */, out RAWMOUSEINPUT input, ref size, header) == uint.MaxValue) return;
        if (input.Header.Type != 0 || (input.Flags & 1) != 0) return;   // 마우스의 상대 이동만
        if (!IsRealMouse(input.Header.Device)) return;
        int dx = input.LastX;
        if (dx == 0) return;

        GetCursorPos(out var p);
        var (left, right) = DesktopSides();
        byte edge = p.X <= left && dx < 0 ? (byte)1 : p.X >= right - 1 && dx > 0 ? (byte)2 : (byte)0;
        long now = Environment.TickCount64;
        if (edge == 0 || AnyButtonDown()) { push = 0; return; }
        if (push == 0 || edge != pushEdge || now - pushLast > PushGapMs)
        {
            push = 0;
            pushEdge = edge;
            pushStart = now;
        }
        pushLast = now;
        push += Math.Abs(dx);
        if (push < PushCounts || now - pushStart < PushMinMs) return;
        push = 0;
        onPush(edge);
    }

    /// 아이폰(이 앱이 쓰는 VID 1234, PID 0001)과, 기기 표시가 없는 합성 입력은 뺀다.
    bool IsRealMouse(IntPtr device)
    {
        if (device == IntPtr.Zero) return false;
        if (realMouse.TryGetValue(device, out bool known)) return known;
        uint len = 0;
        GetRawInputDeviceInfo(device, 0x20000007 /* RIDI_DEVICENAME */, null, ref len);
        if (len == 0) return false;
        var chars = new char[len];
        GetRawInputDeviceInfo(device, 0x20000007, chars, ref len);
        bool real = IsRealMouseName(new string(chars));
        if (realMouse.Count > 64) realMouse.Clear();
        return realMouse[device] = real;
    }

    internal static bool IsRealMouseName(string name) =>
        !(name.Contains("VID&021234", StringComparison.OrdinalIgnoreCase)
          && name.Contains("PID&0001", StringComparison.OrdinalIgnoreCase));

    // MARK: 훅 (넘긴 동안만 걸려 있다)

    IntPtr OnHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0) return CallNextHookEx(hook, code, wParam, lParam);
        var m = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);
        if ((m.Flags & 1) != 0) return CallNextHookEx(hook, code, wParam, lParam);   // 프로그램이 만든 입력
        int dx = 0, dy = 0, wheel = 0, pan = 0;
        switch ((int)wParam)
        {
            case 0x0200:
                // 삼키면 커서가 안 움직이므로 "가려던 곳 - 지금 곳"이 이번에 움직인 양이다.
                GetCursorPos(out var at);
                dx = m.Point.X - at.X;
                dy = m.Point.Y - at.Y;
                break;
            case 0x0201: buttons |= 1; break;
            case 0x0202: buttons &= 0xFE; break;
            case 0x0204: buttons |= 2; break;
            case 0x0205: buttons &= 0xFD; break;
            case 0x020A: wheel = (short)(m.MouseData >> 16); break;
            case 0x020E: pan = (short)(m.MouseData >> 16); break;
        }
        lock (gate) Append(queue, buttons, dx, dy, wheel, pan);
        onInput();
        return (IntPtr)1;
    }

    internal static void Append(List<MousePacket> queue, byte buttons, int dx, int dy, int wheel, int pan)
    {
        int last = queue.Count - 1;
        if (last >= 0 && queue[last].Buttons == buttons)
        {
            var p = queue[last];
            p.Dx += dx; p.Dy += dy; p.Wheel += wheel; p.Pan += pan;
            queue[last] = p;
        }
        else queue.Add(new MousePacket { Buttons = buttons, Dx = dx, Dy = dy, Wheel = wheel, Pan = pan });
    }

    sealed class Window : NativeWindow
    {
        readonly MouseGrab owner;

        public Window(MouseGrab owner)
        {
            this.owner = owner;
            CreateHandle(new CreateParams { Parent = new IntPtr(-3) /* HWND_MESSAGE */ });
        }

        protected override void WndProc(ref Message m)
        {
            switch (m.Msg)
            {
                case WM_INPUT: owner.OnRawInput(m.LParam); break;
                case WM_BEGIN: owner.Hold(); return;
                case WM_END: owner.Release(); return;
                case WM_CLOSE: Application.ExitThread(); return;
            }
            base.WndProc(ref m);
        }
    }

    // MARK: Win32

    delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    struct MSLLHOOKSTRUCT { public POINT Point; public uint MouseData, Flags, Time; public IntPtr ExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct RAWINPUTDEVICE { public ushort UsagePage, Usage; public uint Flags; public IntPtr Target; }

    [StructLayout(LayoutKind.Sequential)]
    struct RAWINPUTHEADER { public uint Type, Size; public IntPtr Device, WParam; }

    [StructLayout(LayoutKind.Sequential)]
    struct RAWMOUSEINPUT
    {
        public RAWINPUTHEADER Header;
        public ushort Flags, Padding;
        public uint Buttons, RawButtons;
        public int LastX, LastY;
        public uint ExtraInformation;
    }

    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookEx(int id, HookProc proc, IntPtr module, uint threadId);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string? name);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RAWINPUTDEVICE[] devices, uint count, uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr handle, uint command, out RAWMOUSEINPUT data, ref uint size, uint headerSize);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetRawInputDeviceInfoW")]
    static extern uint GetRawInputDeviceInfo(IntPtr device, uint command, [Out] char[]? data, ref uint size);
}
