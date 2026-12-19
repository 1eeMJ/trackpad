// 트랙패드 PC 도우미
//
// 아이폰 트랙패드 앱과 블루투스로 붙어서 두 가지를 한다.
// 1. 커서가 PC 화면 끝에 닿았는지 아이폰에 알려 준다. 아이폰은 그걸 보고 아이패드로 넘긴다.
// 2. 클립보드 글자를 주고받는다. 아이폰과 아이패드 사이는 애플의 유니버설 클립보드가 잇는다.
//
// 통로(아이폰 앱의 자체 GATT 서비스)
//   cmd (PC → 아이폰): [0x01, edge]  edge 0 없음, 1 왼쪽 끝, 2 오른쪽 끝
//                      [0x02, flags, utf8...]  flags 1 = 처음 조각, 2 = 마지막 조각
//   evt (아이폰 → PC): [0x01, pcActive]
//                      [0x02, flags, utf8...]

using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Devices.Enumeration;
using Windows.Storage.Streams;

namespace TrackpadHelper;

static class Program
{
    [STAThread]
    static void Main()
    {
        using var mutex = new Mutex(true, "TrackpadHelper.SingleInstance", out bool created);
        if (!created) return;
        ApplicationConfiguration.Initialize();
        Application.Run(new HelperContext());
    }
}

sealed class HelperContext : ApplicationContext
{
    static readonly Guid ServiceId = Guid.Parse("7A1C0001-5A4E-4F3B-9C2D-6B8E1F2A3C4D");
    static readonly Guid CmdId = Guid.Parse("7A1C0002-5A4E-4F3B-9C2D-6B8E1F2A3C4D");
    static readonly Guid EvtId = Guid.Parse("7A1C0003-5A4E-4F3B-9C2D-6B8E1F2A3C4D");
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string RunName = "TrackpadHelper";
    const int ChunkSize = 180;

    readonly NotifyIcon tray;
    readonly ClipboardWatcher watcher;
    readonly System.Windows.Forms.Timer cursorTimer;
    readonly System.Windows.Forms.Timer connectTimer;
    readonly SynchronizationContext ui;
    readonly ToolStripMenuItem statusItem;

    GattDeviceService? service;
    GattCharacteristic? cmd;
    GattCharacteristic? evt;
    BluetoothLEDevice? device;
    bool connecting;
    byte lastEdge = 255;
    long lastEdgeSent;
    readonly List<byte> clipIn = new();
    string? lastFromPhone;
    bool suppressClipboard;
    bool sendingClip;

    public HelperContext()
    {
        ui = SynchronizationContext.Current ?? new WindowsFormsSynchronizationContext();

        statusItem = new ToolStripMenuItem("연결 중…") { Enabled = false };
        var startup = new ToolStripMenuItem("Windows 시작할 때 같이 켜기") { Checked = IsStartupEnabled() };
        startup.Click += (_, _) =>
        {
            SetStartup(!startup.Checked);
            startup.Checked = IsStartupEnabled();
        };
        var quit = new ToolStripMenuItem("종료");
        quit.Click += (_, _) => ExitThread();
        var menu = new ContextMenuStrip();
        menu.Items.Add(statusItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(startup);
        menu.Items.Add(quit);

        tray = new NotifyIcon
        {
            Icon = SystemIcons.Application,
            Text = "트랙패드 도우미",
            ContextMenuStrip = menu,
            Visible = true
        };

        tray.ShowBalloonTip(3000, "트랙패드 도우미", "트레이에서 실행 중이에요. 아이콘을 우클릭하면 상태가 보여요.", ToolTipIcon.Info);

        watcher = new ClipboardWatcher(OnClipboardChanged);

        cursorTimer = new System.Windows.Forms.Timer { Interval = 15 };
        cursorTimer.Tick += (_, _) => CheckCursor();
        cursorTimer.Start();

        connectTimer = new System.Windows.Forms.Timer { Interval = 4000 };
        connectTimer.Tick += async (_, _) => await TryConnect();
        connectTimer.Start();
        _ = TryConnect();
    }

    protected override void ExitThreadCore()
    {
        tray.Visible = false;
        tray.Dispose();
        watcher.Dispose();
        Reset("종료");
        base.ExitThreadCore();
    }

    void SetStatus(string text)
    {
        statusItem.Text = text;
        var tip = "트랙패드 도우미: " + text;
        tray.Text = tip.Length > 63 ? tip[..63] : tip;
    }

    // MARK: 연결

    async Task TryConnect()
    {
        if (connecting || cmd != null) return;
        connecting = true;
        try
        {
            var selector = GattDeviceService.GetDeviceSelectorFromUuid(ServiceId);
            var found = await DeviceInformation.FindAllAsync(selector);
            if (found.Count == 0)
            {
                SetStatus("아이폰 앱을 찾는 중 (윈도우에 Trackpad가 연결돼 있어야 해요)");
                return;
            }
            foreach (var info in found)
            {
                var svc = await GattDeviceService.FromIdAsync(info.Id);
                if (svc == null) continue;
                var result = await svc.GetCharacteristicsAsync(BluetoothCacheMode.Uncached);
                if (result.Status != GattCommunicationStatus.Success)
                {
                    svc.Dispose();
                    continue;
                }
                var c = result.Characteristics.FirstOrDefault(x => x.Uuid == CmdId);
                var e = result.Characteristics.FirstOrDefault(x => x.Uuid == EvtId);
                if (c == null || e == null)
                {
                    svc.Dispose();
                    continue;
                }
                e.ValueChanged += OnEvt;
                var st = await e.WriteClientCharacteristicConfigurationDescriptorAsync(
                    GattClientCharacteristicConfigurationDescriptorValue.Notify);
                if (st != GattCommunicationStatus.Success)
                {
                    e.ValueChanged -= OnEvt;
                    svc.Dispose();
                    continue;
                }
                service = svc;
                cmd = c;
                evt = e;
                device = svc.Device;
                if (device != null) device.ConnectionStatusChanged += OnConnectionChanged;
                lastEdge = 255;
                SetStatus("연결됨");
                return;
            }
            SetStatus("아이폰 앱이 켜져 있는지 확인하세요");
        }
        catch (Exception ex)
        {
            SetStatus("연결 오류: " + ex.Message);
        }
        finally
        {
            connecting = false;
        }
    }

    void OnConnectionChanged(BluetoothLEDevice sender, object args)
    {
        if (sender.ConnectionStatus == BluetoothConnectionStatus.Disconnected)
            ui.Post(_ => Reset("끊김. 다시 찾는 중"), null);
    }

    void Reset(string why)
    {
        if (evt != null) evt.ValueChanged -= OnEvt;
        if (device != null) device.ConnectionStatusChanged -= OnConnectionChanged;
        service?.Dispose();
        service = null;
        cmd = null;
        evt = null;
        device = null;
        clipIn.Clear();
        SetStatus(why);
    }

    async Task<bool> Write(byte[] data, bool withResponse)
    {
        var c = cmd;
        if (c == null) return false;
        try
        {
            var w = new DataWriter();
            w.WriteBytes(data);
            var st = await c.WriteValueAsync(w.DetachBuffer(),
                withResponse ? GattWriteOption.WriteWithResponse : GattWriteOption.WriteWithoutResponse);
            if (st != GattCommunicationStatus.Success)
            {
                Reset("보내기 실패. 다시 찾는 중");
                return false;
            }
            return true;
        }
        catch
        {
            Reset("보내기 실패. 다시 찾는 중");
            return false;
        }
    }

    // MARK: 화면 끝

    [StructLayout(LayoutKind.Sequential)]
    struct POINT { public int X; public int Y; }

    [DllImport("user32.dll")]
    static extern bool GetCursorPos(out POINT p);

    void CheckCursor()
    {
        if (cmd == null) return;
        if (!GetCursorPos(out var p)) return;
        var vs = SystemInformation.VirtualScreen;
        byte edge = p.X <= vs.Left ? (byte)1 : p.X >= vs.Right - 1 ? (byte)2 : (byte)0;
        // 응답 없는 쓰기는 가끔 빠질 수 있어서, 끝에 머무는 동안은 0.3초마다 다시 알린다.
        var now = Environment.TickCount64;
        if (edge == lastEdge && (edge == 0 || now - lastEdgeSent < 300)) return;
        lastEdge = edge;
        lastEdgeSent = now;
        _ = Write(new byte[] { 0x01, edge }, false);
    }

    // MARK: 클립보드

    void OnEvt(GattCharacteristic sender, GattValueChangedEventArgs args)
    {
        var reader = DataReader.FromBuffer(args.CharacteristicValue);
        var bytes = new byte[reader.UnconsumedBufferLength];
        reader.ReadBytes(bytes);
        ui.Post(_ => HandleEvt(bytes), null);
    }

    void HandleEvt(byte[] data)
    {
        if (data.Length < 2) return;
        switch (data[0])
        {
            case 0x01:
                SetStatus(data[1] == 1 ? "연결됨 · 지금 PC 조작 중" : "연결됨 · 지금 아이패드 조작 중");
                break;
            case 0x02:
                byte flags = data[1];
                if ((flags & 0x01) != 0) clipIn.Clear();
                clipIn.AddRange(data.Skip(2));
                if ((flags & 0x02) != 0)
                {
                    var text = Encoding.UTF8.GetString(clipIn.ToArray());
                    clipIn.Clear();
                    lastFromPhone = text;
                    try
                    {
                        suppressClipboard = true;
                        Clipboard.SetText(text.Length == 0 ? " " : text);
                    }
                    catch { suppressClipboard = false; }
                }
                break;
        }
    }

    async void OnClipboardChanged()
    {
        if (suppressClipboard)
        {
            suppressClipboard = false;
            return;
        }
        if (cmd == null || sendingClip) return;
        string text;
        try
        {
            if (!Clipboard.ContainsText()) return;
            text = Clipboard.GetText();
        }
        catch
        {
            return;
        }
        if (text == lastFromPhone) return;
        lastFromPhone = text;

        var bytes = Encoding.UTF8.GetBytes(text);
        if (bytes.Length > 20000) bytes = bytes[..20000];
        sendingClip = true;
        try
        {
            int i = 0;
            do
            {
                int end = Math.Min(i + ChunkSize, bytes.Length);
                byte flags = 0;
                if (i == 0) flags |= 0x01;
                if (end >= bytes.Length) flags |= 0x02;
                var packet = new byte[2 + end - i];
                packet[0] = 0x02;
                packet[1] = flags;
                Array.Copy(bytes, i, packet, 2, end - i);
                if (!await Write(packet, true)) return;
                i = end;
            } while (i < bytes.Length);
        }
        finally
        {
            sendingClip = false;
        }
    }

    // MARK: 시작 프로그램

    static bool IsStartupEnabled()
    {
        using var key = Registry.CurrentUser.OpenSubKey(RunKey);
        return key?.GetValue(RunName) != null;
    }

    static void SetStartup(bool on)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (on) key.SetValue(RunName, "\"" + Environment.ProcessPath + "\"");
        else key.DeleteValue(RunName, false);
    }
}

/// 클립보드가 바뀔 때마다 알려 주는 보이지 않는 창
sealed class ClipboardWatcher : NativeWindow, IDisposable
{
    const int WM_CLIPBOARDUPDATE = 0x031D;
    readonly Action onChange;

    [DllImport("user32.dll", SetLastError = true)]
    static extern bool AddClipboardFormatListener(IntPtr hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

    public ClipboardWatcher(Action onChange)
    {
        this.onChange = onChange;
        CreateHandle(new CreateParams());
        AddClipboardFormatListener(Handle);
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_CLIPBOARDUPDATE) onChange();
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        RemoveClipboardFormatListener(Handle);
        DestroyHandle();
    }
}
