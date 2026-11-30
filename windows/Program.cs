// Game Sound Monitor for Windows: plays a USB capture card's audio in your headphones.
using System.Text.Json;
using Microsoft.Win32;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace GameSoundMonitor;

static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        ApplicationConfiguration.Initialize();

        // "--screenshot file.png" draws the window to a picture and exits (used by the build check).
        if (args.Length == 2 && args[0] == "--screenshot")
        {
            using var f = new MainForm(preview: true);
            f.Show();
            Application.DoEvents();
            using var bmp = new Bitmap(f.Width, f.Height);
            f.DrawToBitmap(bmp, new Rectangle(Point.Empty, f.Size));
            bmp.Save(args[1]);
            return;
        }

        using var once = new Mutex(true, "GameSoundMonitor.SingleInstance", out bool first);
        if (!first) return;
        Application.Run(new MainForm(preview: false));
    }
}

sealed class Settings
{
    public string? Input { get; set; }
    public string? Output { get; set; }
    public int Volume { get; set; } = 100;
    public bool AutoStart { get; set; } = true;

    static string FilePath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "GameSoundMonitor", "settings.json");

    public static Settings Load()
    {
        try { return JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath)) ?? new Settings(); }
        catch { return new Settings(); }
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
            File.WriteAllText(FilePath, JsonSerializer.Serialize(this));
        }
        catch { /* settings are a convenience; never stop the sound for them */ }
    }
}

/// Capture device -> small buffer -> headphones, using WASAPI shared mode.
sealed class Monitor : IDisposable
{
    WasapiCapture? capture;
    WasapiOut? output;
    BufferedWaveProvider? buffer;
    VolumeSampleProvider? gain;

    public float Peak;
    public DateTime LastSample = DateTime.MinValue;
    public bool Running => output?.PlaybackState == PlaybackState.Playing && capture != null;
    public string InputId { get; private set; } = "";
    public string OutputId { get; private set; } = "";

    public void Start(MMDevice input, MMDevice headphones, float volume)
    {
        Stop();
        capture = new WasapiCapture(input, true, 20);
        buffer = new BufferedWaveProvider(capture.WaveFormat)
        {
            BufferDuration = TimeSpan.FromMilliseconds(500),
            DiscardOnBufferOverflow = true,
        };

        // Match the headphones' sample rate and give mono sources both ears.
        ISampleProvider chain = buffer.ToSampleProvider();
        if (chain.WaveFormat.Channels == 1) chain = new MonoToStereoSampleProvider(chain);
        else if (chain.WaveFormat.Channels > 2)
            chain = new MultiplexingSampleProvider(new[] { chain }, 2);
        int rate = headphones.AudioClient.MixFormat.SampleRate;
        if (chain.WaveFormat.SampleRate != rate) chain = new WdlResamplingSampleProvider(chain, rate);
        gain = new VolumeSampleProvider(chain) { Volume = volume };

        var format = capture.WaveFormat;
        capture.DataAvailable += (_, e) =>
        {
            LastSample = DateTime.UtcNow;
            if (buffer == null) return;
            if (buffer.BufferedDuration.TotalMilliseconds > 140) buffer.ClearBuffer(); // clocks drifted
            buffer.AddSamples(e.Buffer, 0, e.BytesRecorded);
            Peak = Math.Max(MeasurePeak(e.Buffer, e.BytesRecorded, format), Peak * 0.85f);
        };

        output = new WasapiOut(headphones, AudioClientShareMode.Shared, true, 40);
        output.Init(gain);
        capture.StartRecording();
        output.Play();
        LastSample = DateTime.UtcNow;
        InputId = input.ID;
        OutputId = headphones.ID;
    }

    static float MeasurePeak(byte[] data, int length, WaveFormat f)
    {
        float peak = 0;
        // Shared-mode WASAPI delivers 32-bit float; 16-bit is handled for safety.
        if (f.BitsPerSample == 32)
            for (int i = 0; i + 4 <= length; i += 4) peak = Math.Max(peak, Math.Abs(BitConverter.ToSingle(data, i)));
        else if (f.BitsPerSample == 16)
            for (int i = 0; i + 2 <= length; i += 2) peak = Math.Max(peak, Math.Abs(BitConverter.ToInt16(data, i) / 32768f));
        return Math.Min(peak, 1f);
    }

    public void SetVolume(float v) { if (gain != null) gain.Volume = v; }

    public void Stop()
    {
        // Devices that were just unplugged can throw while closing; that is fine.
        try { capture?.StopRecording(); } catch { }
        try { capture?.Dispose(); } catch { }
        try { output?.Stop(); } catch { }
        try { output?.Dispose(); } catch { }
        capture = null; output = null; buffer = null; gain = null;
        Peak = 0;
    }

    public void Dispose() => Stop();
}

sealed record Device(string Id, string Name)
{
    public override string ToString() => Name;
}

sealed class MainForm : Form
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string RunName = "GameSoundMonitor";

    readonly Settings settings = Settings.Load();
    readonly Monitor monitor = new();
    readonly MMDeviceEnumerator enumerator = new();
    readonly ComboBox inBox = new() { DropDownStyle = ComboBoxStyle.DropDownList };
    readonly ComboBox outBox = new() { DropDownStyle = ComboBoxStyle.DropDownList };
    readonly TrackBar volume = new() { Minimum = 0, Maximum = 100, TickStyle = TickStyle.None };
    readonly ProgressBar level = new() { Maximum = 100 };
    readonly Button button = new() { Text = "Start", AutoSize = true };
    readonly Button refresh = new() { Text = "Refresh devices", AutoSize = true };
    readonly CheckBox autoStart = new() { Text = "Start automatically when opened", AutoSize = true };
    readonly CheckBox atLogin = new() { Text = "Open when I sign in to Windows", AutoSize = true };
    readonly Label status = new() { AutoSize = false };
    readonly System.Windows.Forms.Timer meter = new() { Interval = 50 };
    readonly System.Windows.Forms.Timer watchdog = new() { Interval = 2000 };
    DateTime startedAt = DateTime.MinValue;
    bool wantRunning;
    bool filling;

    public MainForm(bool preview)
    {
        Text = "Game Sound Monitor";
        Font = new Font("Segoe UI", 9f);
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(380, 420);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        using (var s = typeof(MainForm).Assembly.GetManifestResourceStream("app.ico"))
            if (s != null) Icon = new Icon(s);

        var y = 16;
        void Add(Control c, int height, int gap)
        {
            c.SetBounds(20, y, 340, height);
            Controls.Add(c);
            y += height + gap;
        }
        Label Caption(string t) => new() { Text = t, ForeColor = SystemColors.GrayText };

        Add(Caption("GAME SOUND (INPUT)"), 18, 2); Add(inBox, 26, 12);
        Add(Caption("HEADPHONES (OUTPUT)"), 18, 2); Add(outBox, 26, 12);
        Add(Caption("VOLUME"), 18, 2); Add(volume, 32, 8);
        Add(Caption("LEVEL"), 18, 2); Add(level, 14, 16);
        button.SetBounds(20, y, 90, 30); refresh.SetBounds(118, y, 130, 30);
        Controls.Add(button); Controls.Add(refresh); y += 40;
        Add(autoStart, 22, 2); Add(atLogin, 22, 8); Add(status, 40, 0);
        AcceptButton = button;

        var sponsor = new FlowLayoutPanel { WrapContents = false };
        sponsor.Controls.Add(new Label { Text = "Sponsored by", AutoSize = true, ForeColor = SystemColors.GrayText });
        sponsor.Controls.Add(Link("mubashirhussain.com", "https://mubashirhussain.com"));
        sponsor.Controls.Add(Link("Mubashir Gaming", "https://www.youtube.com/@mubashirgaming01"));
        y += 4; Add(sponsor, 22, 0);

        volume.Value = Math.Clamp(settings.Volume, 0, 100);
        autoStart.Checked = settings.AutoStart;
        atLogin.Checked = IsOpenAtLogin();
        if (preview) { status.Text = "Preview"; return; }

        ReloadDevices();
        button.Click += (_, _) => { if (wantRunning) StopSound(); else StartSound(); };
        refresh.Click += (_, _) => { ReloadDevices(); if (wantRunning) StartSound(); };
        volume.ValueChanged += (_, _) =>
        {
            settings.Volume = volume.Value; settings.Save();
            monitor.SetVolume(volume.Value / 100f);
        };
        autoStart.CheckedChanged += (_, _) => { settings.AutoStart = autoStart.Checked; settings.Save(); };
        atLogin.CheckedChanged += (_, _) => SetOpenAtLogin(atLogin.Checked);
        // SelectionChangeCommitted fires only when the user picks, so a fallback is never saved.
        inBox.SelectionChangeCommitted += (_, _) =>
        {
            settings.Input = (inBox.SelectedItem as Device)?.Name; settings.Save();
            if (wantRunning) StartSound();
        };
        outBox.SelectionChangeCommitted += (_, _) =>
        {
            settings.Output = (outBox.SelectedItem as Device)?.Name; settings.Save();
            if (wantRunning) StartSound();
        };

        meter.Tick += (_, _) => level.Value = (int)(Math.Sqrt(Math.Min(1f, monitor.Peak)) * 100);
        meter.Start();
        watchdog.Tick += (_, _) => Check();
        watchdog.Start();
        Shown += (_, _) => { if (autoStart.Checked) StartSound(); };
        FormClosed += (_, _) => monitor.Dispose();
    }

    static LinkLabel Link(string text, string url)
    {
        var link = new LinkLabel { Text = text, AutoSize = true };
        link.LinkClicked += (_, _) =>
        {
            try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(url) { UseShellExecute = true }); }
            catch { /* no browser available */ }
        };
        return link;
    }

    List<Device> List(DataFlow flow)
    {
        var list = new List<Device>();
        foreach (var d in enumerator.EnumerateAudioEndPoints(flow, DeviceState.Active))
        {
            list.Add(new Device(d.ID, d.FriendlyName));
            d.Dispose();
        }
        return list;
    }

    // A saved choice is never replaced by another device: if it is unplugged, nothing is
    // selected and we wait. Guessing happens only before the first choice.
    void ReloadDevices()
    {
        if (filling || inBox.DroppedDown || outBox.DroppedDown) return;
        filling = true;
        try
        {
            var inputs = List(DataFlow.Capture);
            var outputs = List(DataFlow.Render);

            Device? input;
            if (settings.Input != null) input = inputs.FirstOrDefault(d => d.Name == settings.Input);
            else input = new[] { "USB Digital Audio", "Capture", "USB Video", "HDMI" }
                    .Select(h => inputs.FirstOrDefault(d => d.Name.Contains(h, StringComparison.OrdinalIgnoreCase)))
                    .FirstOrDefault(d => d != null);

            Device? headphones;
            if (settings.Output != null) headphones = outputs.FirstOrDefault(d => d.Name == settings.Output);
            else
            {
                string id = "";
                if (enumerator.HasDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia))
                {
                    using var d = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
                    id = d.ID;
                }
                headphones = outputs.FirstOrDefault(d => d.Id == id);
            }

            Fill(inBox, inputs, input);
            Fill(outBox, outputs, headphones);
        }
        finally { filling = false; }
    }

    static void Fill(ComboBox box, List<Device> items, Device? selected)
    {
        if (!box.Items.Cast<Device>().SequenceEqual(items))
        {
            box.Items.Clear();
            box.Items.AddRange(items.ToArray<object>());
        }
        box.SelectedIndex = selected == null ? -1 : items.IndexOf(selected);
    }

    void Check()
    {
        ReloadDevices();
        if (!wantRunning) return;
        var i = inBox.SelectedItem as Device;
        var o = outBox.SelectedItem as Device;
        if (i == null || o == null) { monitor.Stop(); ShowWaiting(); return; }
        bool young = DateTime.UtcNow - startedAt < TimeSpan.FromSeconds(6);
        bool moved = i.Id != monitor.InputId || o.Id != monitor.OutputId;
        bool silent = DateTime.UtcNow - monitor.LastSample > TimeSpan.FromSeconds(3);
        if (!monitor.Running || moved || (!young && silent)) StartSound();
    }

    void ShowWaiting()
    {
        var missing = new List<string>();
        if (inBox.SelectedItem == null) missing.Add(settings.Input ?? "a game sound input");
        if (outBox.SelectedItem == null) missing.Add(settings.Output ?? "your headphones");
        SetStatus($"Waiting for {string.Join(" and ", missing)}. Plug it in, or choose another above.", true);
    }

    void StartSound()
    {
        wantRunning = true;
        button.Text = "Stop";
        var i = inBox.SelectedItem as Device;
        var o = outBox.SelectedItem as Device;
        if (i == null || o == null) { monitor.Stop(); ShowWaiting(); return; }
        try
        {
            using var input = enumerator.GetDevice(i.Id);
            var headphones = enumerator.GetDevice(o.Id); // kept alive by WasapiOut
            startedAt = DateTime.UtcNow;
            monitor.Start(input, headphones, volume.Value / 100f);
            settings.Input = i.Name; settings.Output = o.Name; settings.Save();
            SetStatus($"Playing {i.Name} in {o.Name}.");
        }
        catch (UnauthorizedAccessException)
        {
            monitor.Stop();
            SetStatus("Allow microphone access: Settings > Privacy & security > Microphone.", true);
        }
        catch (Exception e)
        {
            monitor.Stop();
            SetStatus($"Can't start: {e.Message} Retrying…", true); // the watchdog retries
        }
    }

    void StopSound()
    {
        wantRunning = false;
        monitor.Stop();
        button.Text = "Start";
        SetStatus("Stopped.");
    }

    void SetStatus(string text, bool error = false)
    {
        status.Text = text;
        status.ForeColor = error ? Color.Firebrick : SystemColors.GrayText;
    }

    static bool IsOpenAtLogin()
    {
        using var key = Registry.CurrentUser.OpenSubKey(RunKey);
        return key?.GetValue(RunName) != null;
    }

    void SetOpenAtLogin(bool on)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKey);
            if (on) key.SetValue(RunName, $"\"{Environment.ProcessPath}\"");
            else key.DeleteValue(RunName, false);
        }
        catch (Exception e) { SetStatus($"Could not change the sign-in setting: {e.Message}", true); }
    }
}
