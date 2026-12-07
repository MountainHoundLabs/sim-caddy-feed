[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$StartMinimized,
    [switch]$ValidateConfigurationOnly,
    [string]$SimCaddyVersion,
    [string]$UpdateWorkerPath,
    [string]$UpdateStatusPath,
    [string]$UpdateHealthEvent,
    [string]$ReleaseChannel,
    [string]$UpdateActivationPath,
    [string]$UpdateActivationStatusPath,
    [switch]$ActivationTrial
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$applicationName = 'Sim Caddy'
$applicationTitle = if ($SimCaddyVersion) { "$applicationName v$SimCaddyVersion" } else { $applicationName }
. (Join-Path $PSScriptRoot 'SimCaddy.Recovery.ps1')
. (Join-Path $PSScriptRoot 'SimCaddy.Diagnostics.ps1')
if (-not $PSBoundParameters.ContainsKey('ConfigPath')) {
    $ConfigPath = Join-Path $PSScriptRoot 'config.json'
}
$script:Config = $null
$script:BayName = ''
$script:LatestActivity = $null
$script:ActivityDirty = $true
$script:WindowsActivity = @()
$script:UsageStore = $null
$script:ManagerStatus = ''
$script:ProcessStates = @{}
$script:AppObservations = @{}
$script:PendingStarts = @{}
$script:LastGSProLaunchRequest = $null
$script:RecoveryCycleActive = $false
$script:ConfirmedShotIdentity = $null
$script:ShotEvidence = 'Unverified'
$script:TcpProbe = $null
$script:NextTcpProbeAt = [DateTime]::MinValue
$script:ConnectionKey = $null
$script:ConnectionEvidence = 'Unknown'
$script:ConnectionGeneration = $null
$script:ConnectionSample = [datetime]::MinValue
$script:PortOwnerWarning = ''
$script:ReportedIncident = ''
$script:DiagnosticProcess = $null
$script:DiagnosticReason = ''
$script:DiagnosticNotify = $false
$script:WindowsReviewProcess = $null
$script:TileIdentity = ''
$script:PlayedGeneration = $false
$script:ResumeInitialSequence = [bool]$ActivationTrial
$script:ConnectStartup = $false
$script:LauncherGeneration = ''
$script:GameGeneration = ''
$script:RecycleConnector = ''
$script:NextDecision = 0
$script:RestartLocked = @{}
$script:MinimizeErrors = @{}
$script:MaintenanceMode = $false
$script:StartupShotPending = $false
$script:StartupShotVerified = $false
$script:GSProRecoveryPending = $false
$script:GSProConnectRepairProcessId = 0
$script:StartupShotNotBeforeUtc = [DateTime]::MinValue
$script:UneekorShotPending = $false
$script:ConfirmedUneekorIdentity = $null
$script:UneekorWindowInTray = $false
$script:UneekorStartupWindowPresented = $false
$script:UneekorTrayAttempted = $false
$script:UneekorTrayRequest = $null
$script:UneekorPageCheckedAt = [DateTime]::MinValue
$script:UneekorPageIdentity = $null
$script:UneekorPageStatus = 'Unknown'
$script:UneekorPageProbe = $null
$script:StartupPlayRequests = @{}
$script:ShuttingDown = $false
$script:UneekorUpdateSeenAt = $null
$script:StartedAt = Get-Date
$script:SequenceStartedAt = $script:StartedAt
$script:RestartHistory = @{}
$script:LogDirectory = Join-Path $env:ProgramData 'SimulatorManager\Logs'
$script:LogPath = Join-Path $script:LogDirectory ("simulator-{0:yyyy-MM-dd}.log" -f (Get-Date))

function Write-SimLog {
    param(
        [string]$Message,
        [ValidateSet('INFO','WARN','ERROR')][string]$Level = 'INFO',
        [string]$Source = 'Controller',
        [string]$Reason = ''
    )
    $time = [DateTimeOffset]::Now
    $script:LogPath = Join-Path $script:LogDirectory ("simulator-{0:yyyy-MM-dd}.log" -f $time)
    $reasonText = $Reason -replace '[\r\n\]]+', ' '
    $outcome = $Message -replace '[\r\n]+', ' '
    Add-Content -LiteralPath $script:LogPath -Encoding UTF8 -Value (
        "{0:o} [{1}] [{2}] [{3}] [{4}] {5}" -f $time, $Level, $Source, $script:BayName, $reasonText, $outcome)
    $script:LatestActivity = @{ Time = $time; Outcome = $outcome }
    $script:ActivityDirty = $true
}

function Start-SimCaddyDiagnosticCapture {
    param([string]$Reason, [switch]$Notify)
    if ($script:DiagnosticProcess -and -not $script:DiagnosticProcess.HasExited) {
        if ($Notify) { Write-SimLog 'A diagnostic capture is already running.' -Source Staff -Reason 'Export Diagnostic ZIP' }
        return
    }
    if ($script:DiagnosticProcess) { $script:DiagnosticProcess.Dispose(); $script:DiagnosticProcess = $null }
    $script:DiagnosticReason = $Reason
    $script:DiagnosticNotify = [bool]$Notify
    try {
        $program = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}" -Export -Reason "{1}" -Version "{2}" -Channel "{3}"' -f
            (Join-Path $PSScriptRoot 'SimCaddy.Diagnostics.ps1'), $Reason, $SimCaddyVersion, $ReleaseChannel
        $script:DiagnosticProcess = Start-Process -FilePath $program -ArgumentList $arguments -WindowStyle Hidden -PassThru
        $script:DiagnosticStartedAt = Get-Date
    } catch { Write-SimLog 'Diagnostic export could not start.' 'WARN' }
}

function Save-SimCaddyDiagnostics([string]$Reason) {
    $recent = $script:DiagnosticProcess -and $script:DiagnosticReason -eq $Reason -and
        (Get-Date) -lt $script:DiagnosticStartedAt.AddSeconds(30)
    if (-not $recent) { Start-SimCaddyDiagnosticCapture $Reason }
    if ($script:DiagnosticProcess -and $script:DiagnosticReason -eq $Reason -and
        $script:DiagnosticProcess.WaitForExit(6000) -and $script:DiagnosticProcess.ExitCode -eq 0) {
        Write-SimLog 'A diagnostic ZIP was saved.'
        return $true
    }
    Write-SimLog 'Diagnostic capture is running or failed.' 'WARN'
    return Confirm-StaffAction 'Continue the requested action without a completed diagnostic export'
}

function Get-ConfigValue {
    param($Object, [string]$Name)
    if ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name]) {
        # Preserve a one-entry JSON array instead of pipeline-unwrapping it.
        return ,($Object.$Name)
    }
    return $null
}

function Test-SimulatorConfig {
    $failures = [Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        $failures.Add("Configuration file does not exist: $ConfigPath")
        return $failures.ToArray()
    }
    try { $script:Config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json }
    catch {
        $failures.Add("Cannot read/parse configuration JSON: $($_.Exception.Message)")
        return $failures.ToArray()
    }
    $apps = Get-ConfigValue $script:Config 'Applications'
    if ($apps -isnot [array] -or $apps.Count -eq 0) { $failures.Add('Applications must be a non-empty JSON array.') }
    $names = @{}
    foreach ($app in @($apps)) {
        if ($null -eq $app) { $failures.Add('Applications contains a null entry.'); continue }
        $label = Get-ConfigValue $app 'DisplayName'
        foreach ($field in @('DisplayName', 'ProcessName')) {
            $value = Get-ConfigValue $app $field
            if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { $failures.Add("Application '$label': $field must be a non-empty string.") }
        }
        $name = Get-ConfigValue $app 'ProcessName'
        if ($name -is [string] -and $name) {
            if ($name -match '[*?\[\]\\/]' -or $name.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $failures.Add("Application '$label': ProcessName must be an exact name without .exe or wildcards.") }
            if ($names.ContainsKey($name)) { $failures.Add("Duplicate ProcessName: $name") }
            $names[$name] = $true
        }
        foreach ($field in @('StartOnLaunch','Required','RestartIfClosed','MinimizeAfterStart')) {
            if ((Get-ConfigValue $app $field) -isnot [bool]) { $failures.Add("Application '$label': $field must be a Boolean.") }
        }
        $executable = Get-ConfigValue $app 'Executable'
        $launchable = (Get-ConfigValue $app 'StartOnLaunch') -eq $true -or (Get-ConfigValue $app 'RestartIfClosed') -eq $true
        if ($executable -and ([string]$executable -match '(?i)REPLACE|PLACEHOLDER|ACTUAL-PATH')) { $failures.Add("Application '$label': Executable contains placeholder text.") }
        if ($launchable) {
            if ($executable -isnot [string] -or [string]::IsNullOrWhiteSpace($executable)) { $failures.Add("Application '$label': a launchable application needs an executable path.") }
            elseif (-not [IO.Path]::IsPathRooted($executable) -or -not (Test-Path -LiteralPath $executable -PathType Leaf)) { $failures.Add("Application '$label': executable file does not exist at an absolute path: $executable") }
        }
        if ($app.PSObject.Properties['StartupExecutable']) {
            $startupExecutable = Get-ConfigValue $app 'StartupExecutable'
            if ($startupExecutable -isnot [string] -or [string]::IsNullOrWhiteSpace($startupExecutable) -or
                $startupExecutable -match '(?i)REPLACE|PLACEHOLDER|ACTUAL-PATH' -or
                -not [IO.Path]::IsPathRooted($startupExecutable) -or
                [IO.Path]::GetExtension($startupExecutable) -ne '.exe' -or
                -not (Test-Path -LiteralPath $startupExecutable -PathType Leaf)) {
                $failures.Add("Application '$label': StartupExecutable must be an absolute path to an existing executable.")
            }
        }
        if ($app.PSObject.Properties['AutoPlayGSProDialog']) {
            $autoPlay = Get-ConfigValue $app 'AutoPlayGSProDialog'
            if ($autoPlay -isnot [bool]) {
                $failures.Add("Application '$label': AutoPlayGSProDialog must be a Boolean.")
            } elseif ($autoPlay -and ($name -ne 'GSPro' -or
                (Get-ConfigValue $app 'StartOnLaunch') -ne $true -or
                (Get-ConfigValue $script:Config 'ConfirmStartupShot') -ne $true)) {
                $failures.Add("Application '$label': AutoPlayGSProDialog requires the GSPro process, StartOnLaunch, and ConfirmStartupShot.")
            }
        }
        if ($app.PSObject.Properties['ProjectorMonitorId']) {
            $monitorId = Get-ConfigValue $app 'ProjectorMonitorId'
            if ($name -ne 'GSPro' -or $monitorId -isnot [string] -or $monitorId -notmatch '^[A-Z0-9]{7}$') {
                $failures.Add("Application '$label': ProjectorMonitorId must be a seven-character monitor hardware ID on the GSPro entry.")
            }
        }
        if ((Get-ConfigValue $app 'Arguments') -isnot [string]) { $failures.Add("Application '$label': Arguments must be a string (empty is allowed).") }
        $delay = Get-ConfigValue $app 'StartupDelaySeconds'
        if ($null -eq $delay -or $delay -is [bool] -or $delay -is [string] -or "$delay" -notmatch '^\d+$' -or [double]$delay -gt 300) { $failures.Add("Application '$label': StartupDelaySeconds must be an integer from 0 to 300.") }
        if ($app.PSObject.Properties['RecoveryGraceSeconds']) {
            $delay = Get-ConfigValue $app 'RecoveryGraceSeconds'
            if ($null -eq $delay -or $delay -is [bool] -or $delay -is [string] -or "$delay" -notmatch '^\d+$' -or [double]$delay -gt 300) { $failures.Add("Application '$label': RecoveryGraceSeconds must be an integer from 0 to 300.") }
        }
    }
    foreach ($rule in @(
        @('Watchdog','CheckIntervalSeconds',1,300),
        @('Watchdog','InitialGraceSeconds',1,3600),
        @('Watchdog','MaxRestartsPerWindow',1,100),
        @('Watchdog','RestartWindowMinutes',1,1440),
        @('Shutdown','GracePeriodSeconds',1,300)
    )) {
        $value = Get-ConfigValue (Get-ConfigValue $script:Config $rule[0]) $rule[1]
        if ($null -eq $value -or $value -is [bool] -or $value -is [string] -or "$value" -notmatch '^\d+$' -or [double]$value -lt $rule[2] -or [double]$value -gt $rule[3]) {
            $failures.Add("$($rule[0]).$($rule[1]) must be an integer from $($rule[2]) to $($rule[3]).")
        }
    }
    foreach ($field in @('ForceCloseAfterGracePeriod','PowerOffWindows')) {
        if ((Get-ConfigValue (Get-ConfigValue $script:Config 'Shutdown') $field) -isnot [bool]) { $failures.Add("Shutdown.$field must be a Boolean.") }
    }
    if ($script:Config.PSObject.Properties['ConfirmStartupShot'] -and
        (Get-ConfigValue $script:Config 'ConfirmStartupShot') -isnot [bool]) {
        $failures.Add('ConfirmStartupShot must be a Boolean.')
    }
    return $failures.ToArray()
}

# Validate before native helpers, forms, launch decisions, or monitoring.
$validationFailures = @(Test-SimulatorConfig)
if ($ValidateConfigurationOnly) {
    if ($validationFailures.Count -gt 0) { throw ($validationFailures -join [Environment]::NewLine) }
    return
}
$script:BayName = ([string](Get-ConfigValue $script:Config 'BayName') -replace '[\[\]\r\n]+', ' ').Trim()

# Use one Windows DPI for this WinForms session and keep layout measurements in logical pixels.
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace SimCaddy {
    public sealed class StaffButton : Button {
        public Color InactiveText { get; set; }
        public bool Rounded { get; set; }
        public bool Chevron { get; set; }
        public bool Expanded { get; set; }
        public bool InfoIcon { get; set; }

        protected override void OnPaint(PaintEventArgs args) {
            if (!Rounded && !InfoIcon) {
                base.OnPaint(args);
                return;
            }
            if (Width < 2 || Height < 2) return;
            var graphics = args.Graphics;
            var dpi = DeviceDpi / 96f;
            var hover = Enabled && ClientRectangle.Contains(PointToClient(Cursor.Position));
            var ink = Enabled ? ForeColor : InactiveText;
            var fill = hover ? FlatAppearance.MouseOverBackColor : BackColor;
            graphics.Clear(Parent == null ? BackColor : Parent.BackColor);
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            if (InfoIcon) {
                float size = 14 * dpi;
                float x = (Width - size) / 2;
                float y = (Height - size) / 2;
                using (var pen = new Pen(ink, dpi))
                    graphics.DrawEllipse(pen, x, y, size, size);
                using (var brush = new SolidBrush(ink)) {
                    graphics.FillEllipse(brush, x + 6.2f * dpi, y + 3.2f * dpi, 1.6f * dpi, 1.6f * dpi);
                    graphics.FillRectangle(brush, x + 6.35f * dpi, y + 6 * dpi, 1.3f * dpi, 4.5f * dpi);
                }
            } else {
                float diameter = Math.Min(12 * dpi, Math.Min(Width - 1, Height - 1));
                using (var path = new GraphicsPath()) {
                    path.AddArc(0, 0, diameter, diameter, 180, 90);
                    path.AddArc(Width - 1 - diameter, 0, diameter, diameter, 270, 90);
                    path.AddArc(Width - 1 - diameter, Height - 1 - diameter, diameter, diameter, 0, 90);
                    path.AddArc(0, Height - 1 - diameter, diameter, diameter, 90, 90);
                    path.CloseFigure();
                    using (var brush = new SolidBrush(fill)) graphics.FillPath(brush, path);
                    if (FlatAppearance.BorderSize > 0 || (Focused && ShowFocusCues)) {
                        using (var border = new Pen((Focused && ShowFocusCues) ? ForeColor : FlatAppearance.BorderColor))
                            graphics.DrawPath(border, path);
                    }
                }
                var caption = ClientRectangle;
                int inset = (int)Math.Round(9 * dpi);
                caption.Inflate(-inset, 0);
                if (Chevron) {
                    caption.Width -= (int)Math.Round(17 * dpi);
                    float x = Width - 16 * dpi, y = Height / 2f, direction = Expanded ? -1 : 1;
                    using (var pen = new Pen(ink, 1.5f * dpi))
                        graphics.DrawLines(pen, new[] { new PointF(x - 4 * dpi, y - direction * 2 * dpi),
                            new PointF(x, y + direction * 2 * dpi), new PointF(x + 4 * dpi, y - direction * 2 * dpi) });
                }
                var alignment = TextAlign == ContentAlignment.MiddleLeft ? TextFormatFlags.Left : TextFormatFlags.HorizontalCenter;
                TextRenderer.DrawText(graphics, Text, Font, caption, ink, alignment | TextFormatFlags.VerticalCenter |
                    TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
            if (InfoIcon && Focused && ShowFocusCues) {
                var focus = ClientRectangle;
                focus.Inflate(-2, -2);
                ControlPaint.DrawFocusRectangle(graphics, focus);
            }
        }
    }

    public sealed class ActivityMenuColors : ProfessionalColorTable {
        private readonly Color surface, hover, border;
        public ActivityMenuColors(Color surface, Color hover, Color border) {
            this.surface = surface;
            this.hover = hover;
            this.border = border;
        }
        public override Color ToolStripDropDownBackground { get { return surface; } }
        public override Color MenuItemSelected { get { return hover; } }
        public override Color MenuItemBorder { get { return hover; } }
        public override Color MenuBorder { get { return border; } }
    }

    // The rails draw over the system bars. Input and accessibility stay with the native controls.
    public sealed class DarkScrollFrame : Panel {
        private const int VerticalBar = -5, HorizontalBar = -6;
        private const int Hidden = 0x8000 | 0x10000; // STATE_SYSTEM_INVISIBLE or STATE_SYSTEM_OFFSCREEN
        private readonly Control scroller;
        private readonly ScrollRail vertical, horizontal;
        private readonly Panel corner;
        private readonly ScrollObserver observer;
        private bool pending;

        public DarkScrollFrame(Control scroller, Color track, Color thumb, Color active) {
            this.scroller = scroller;
            observer = new ScrollObserver(this);
            vertical = new ScrollRail(true, track, thumb, active);
            horizontal = new ScrollRail(false, track, thumb, active);
            corner = new Panel { BackColor = track, Visible = false, TabStop = false };
            scroller.Dock = DockStyle.Fill;
            Controls.Add(scroller);
            Controls.AddRange(new Control[] { vertical, horizontal, corner });
            vertical.BringToFront();
            horizontal.BringToFront();
            corner.BringToFront();
            scroller.HandleCreated += (sender, e) => {
                observer.AssignHandle(scroller.Handle);
                QueueRefresh();
            };
            scroller.HandleDestroyed += (sender, e) => observer.ReleaseHandle();
            scroller.Layout += (sender, e) => QueueRefresh();
            VisibleChanged += (sender, e) => QueueRefresh();
            if (scroller.IsHandleCreated) observer.AssignHandle(scroller.Handle);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ScrollBarInfo {
            public int Size, Left, Top, Right, Bottom, ArrowSize, ThumbStart, ThumbEnd, Reserved;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 6)]
            public int[] State;
        }

        [DllImport("user32.dll")]
        private static extern bool GetScrollBarInfo(IntPtr window, int id, ref ScrollBarInfo info);

        private void QueueRefresh() {
            if (pending || !IsHandleCreated || IsDisposed) return;
            pending = true;
            BeginInvoke((MethodInvoker)delegate {
                pending = false;
                if (!Visible || !scroller.IsHandleCreated || IsDisposed) return;
                UpdateRail(vertical, VerticalBar);
                UpdateRail(horizontal, HorizontalBar);
                corner.Visible = vertical.Visible && horizontal.Visible;
                if (corner.Visible)
                    corner.Bounds = new Rectangle(vertical.Left, horizontal.Top, vertical.Width, horizontal.Height);
            });
        }

        private void UpdateRail(ScrollRail rail, int bar) {
            var info = new ScrollBarInfo { Size = Marshal.SizeOf(typeof(ScrollBarInfo)) };
            if (!GetScrollBarInfo(scroller.Handle, bar, ref info) || (info.State[0] & Hidden) != 0 ||
                info.Right <= info.Left || info.Bottom <= info.Top) {
                rail.Visible = false;
                return;
            }
            var local = PointToClient(new Point(info.Left, info.Top));
            var bounds = new Rectangle(local, new Size(info.Right - info.Left, info.Bottom - info.Top));
            rail.UpdatePosition(info, bounds);
            rail.Visible = true;
        }

        private sealed class ScrollObserver : NativeWindow {
            private readonly DarkScrollFrame frame;
            public ScrollObserver(DarkScrollFrame frame) { this.frame = frame; }
            protected override void WndProc(ref Message message) {
                base.WndProc(ref message);
                switch (message.Msg) {
                    case 0x0005: // Size
                    case 0x000F: // Paint
                    case 0x007D: // Style changed
                    case 0x0085: // Non-client paint
                    case 0x0114: // Horizontal scroll
                    case 0x0115: // Vertical scroll
                    case 0x020A: // Mouse wheel
                        frame.QueueRefresh();
                        break;
                }
            }
        }

        private sealed class ScrollRail : Control {
            private readonly bool vertical;
            private readonly Color thumb, active;
            private int start, end, arrow, state;

            public ScrollRail(bool vertical, Color track, Color thumb, Color active) {
                this.vertical = vertical;
                this.thumb = thumb;
                this.active = active;
                BackColor = track;
                Visible = false;
                TabStop = false;
                AccessibleRole = AccessibleRole.None;
                SetStyle(ControlStyles.Selectable, false);
                SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
            }

            public void UpdatePosition(ScrollBarInfo info, Rectangle bounds) {
                if (Bounds != bounds) Bounds = bounds;
                if (start == info.ThumbStart && end == info.ThumbEnd && arrow == info.ArrowSize && state == info.State[3])
                    return;
                start = info.ThumbStart;
                end = info.ThumbEnd;
                arrow = info.ArrowSize;
                state = info.State[3];
                Invalidate();
            }

            protected override void WndProc(ref Message message) {
                if (message.Msg == 0x0084) { // WM_NCHITTEST
                    message.Result = new IntPtr(-1); // HTTRANSPARENT keeps the system scrollbar interactive.
                    return;
                }
                base.WndProc(ref message);
            }

            protected override void OnPaint(PaintEventArgs args) {
                var graphics = args.Graphics;
                graphics.Clear(BackColor);
                graphics.SmoothingMode = SmoothingMode.AntiAlias;
                if (!vertical) {
                    graphics.TranslateTransform(0, Height);
                    graphics.RotateTransform(-90);
                }
                int across = vertical ? Width : Height;
                int along = vertical ? Height : Width;
                float center = (across - 1) / 2f;
                float weight = Math.Max(2, Math.Min(across * 0.48f, 8));
                float first = Math.Max(arrow, start) + weight / 2;
                float last = Math.Min(along - arrow, end) - weight / 2;
                if ((state & 1) == 0 && last > first) {
                    // STATE_SYSTEM_PRESSED or STATE_SYSTEM_HOTTRACKED
                    using (var grip = new Pen((state & (0x08 | 0x80)) != 0 ? active : thumb, weight)) {
                        grip.StartCap = LineCap.Round;
                        grip.EndCap = LineCap.Round;
                        graphics.DrawLine(grip, center, first, center, last);
                    }
                }
                if (arrow > 7) {
                    using (var pen = new Pen(thumb)) {
                        DrawArrow(graphics, pen, center, arrow / 2f, -1);
                        DrawArrow(graphics, pen, center, along - arrow / 2f, 1);
                    }
                }
            }
            private static void DrawArrow(Graphics graphics, Pen pen, float x, float y, int direction) {
                graphics.DrawLines(pen, new[] { new PointF(x - 3, y - direction), new PointF(x, y + 2 * direction),
                    new PointF(x + 3, y - direction) });
            }
        }
    }

    public static class DesktopMetrics {
        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();

        [DllImport("user32.dll")]
        public static extern uint GetDpiForSystem();

        [StructLayout(LayoutKind.Sequential)]
        private struct PerformanceInformation {
            public uint Size;
            public UIntPtr CommitTotal, CommitLimit, CommitPeak;
            public UIntPtr PhysicalTotal, PhysicalAvailable, SystemCache;
            public UIntPtr KernelTotal, KernelPaged, KernelNonpaged, PageSize;
            public uint HandleCount, ProcessCount, ThreadCount;
        }

        [DllImport("psapi.dll")]
        private static extern bool GetPerformanceInfo(out PerformanceInformation info, uint size);

        [StructLayout(LayoutKind.Sequential)]
        private struct PageFileInformation {
            public uint Size, Reserved;
            public UIntPtr TotalSize, TotalInUse, PeakUsage;
        }

        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private delegate bool PageFileCallback(IntPtr context, ref PageFileInformation entry, IntPtr name);

        [DllImport("psapi.dll", CharSet = CharSet.Unicode)]
        private static extern bool EnumPageFiles(PageFileCallback callback, IntPtr context);

        public static ulong[] ReadMemory() {
            PerformanceInformation info;
            if (!GetPerformanceInfo(out info, (uint)Marshal.SizeOf(typeof(PerformanceInformation)))) return null;
            ulong page = info.PageSize.ToUInt64();
            return new[] { info.PhysicalTotal.ToUInt64() * page, info.PhysicalAvailable.ToUInt64() * page,
                           info.CommitTotal.ToUInt64() * page, info.CommitLimit.ToUInt64() * page };
        }

        public static ulong[] ReadPageFiles() {
            ulong total = 0, used = 0;
            PageFileCallback collect = delegate(IntPtr context, ref PageFileInformation file, IntPtr name) {
                total += file.TotalSize.ToUInt64();
                used += file.TotalInUse.ToUInt64();
                return true;
            };
            if (!EnumPageFiles(collect, IntPtr.Zero)) return null;
            return new[] { used * (ulong)Environment.SystemPageSize, total * (ulong)Environment.SystemPageSize };
        }
    }
}
'@
$null = [SimCaddy.DesktopMetrics]::SetProcessDPIAware()

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
try { New-Item -ItemType Directory -Path $script:LogDirectory -Force | Out-Null }
catch {
    [Windows.Forms.MessageBox]::Show("Cannot initialize normal log directory '$script:LogDirectory': $($_.Exception.Message)", "$applicationTitle - LOG ERROR", 'OK', 'Error') | Out-Null
    exit 1
}
if ($validationFailures.Count -gt 0) {
    foreach ($failure in $validationFailures) { Write-SimLog "CONFIG ERROR: $failure" 'ERROR' }
    [Windows.Forms.MessageBox]::Show(($validationFailures -join [Environment]::NewLine), "$applicationTitle - CONFIG ERROR", 'OK', 'Error') | Out-Null
    exit 1
}

$script:WindowHelperAvailable = $false
try {
    if (-not ('Native.WindowActions' -as [type])) {
        Add-Type -Name WindowActions -Namespace Native -UsingNamespace System.Text -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
private struct DisplayDevice {
    public int Size;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
    public int Flags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Id;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Key;
}

[DllImport("user32.dll", CharSet = CharSet.Unicode)]
private static extern bool EnumDisplayDevices(string adapter, uint index, ref DisplayDevice device, uint flags);

public static bool HasActiveMonitor(string monitorId) {
    const int attachedToDesktop = 1;
    var adapter = new DisplayDevice { Size = Marshal.SizeOf(typeof(DisplayDevice)) };
    for (uint index = 0; EnumDisplayDevices(null, index, ref adapter, 0); index++) {
        if ((adapter.Flags & attachedToDesktop) != 0 && HasActiveMonitor(adapter.Name, monitorId))
            return true;
        adapter = new DisplayDevice { Size = Marshal.SizeOf(typeof(DisplayDevice)) };
    }
    return false;
}

private static bool HasActiveMonitor(string adapter, string monitorId) {
    const int active = 1;
    var device = new DisplayDevice();
    device.Size = Marshal.SizeOf(typeof(DisplayDevice));
    for (uint index = 0; EnumDisplayDevices(adapter, index, ref device, 0); index++) {
        if ((device.Flags & active) != 0 &&
            device.Id.StartsWith("MONITOR\\" + monitorId + "\\", StringComparison.OrdinalIgnoreCase))
            return true;
        device = new DisplayDevice { Size = Marshal.SizeOf(typeof(DisplayDevice)) };
    }
    return false;
}

[DllImport("user32.dll", SetLastError = true)]
public static extern bool ShowWindowAsync(IntPtr window, int command);

[DllImport("user32.dll")]
private static extern bool SetForegroundWindow(IntPtr window);

private delegate bool WindowEnumerationCallback(IntPtr window, IntPtr data);

[DllImport("user32.dll")]
private static extern bool EnumWindows(WindowEnumerationCallback callback, IntPtr data);

[DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

[DllImport("user32.dll", CharSet = CharSet.Unicode)]
private static extern int GetWindowText(IntPtr window, StringBuilder text, int maxCount);

[DllImport("user32.dll", CharSet = CharSet.Unicode)]
private static extern int GetClassName(IntPtr window, StringBuilder text, int maxCount);

[DllImport("user32.dll")]
private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

[DllImport("user32.dll")]
private static extern IntPtr GetDlgItem(IntPtr dialog, int controlId);

[DllImport("user32.dll")]
private static extern bool IsWindowVisible(IntPtr window);

[DllImport("user32.dll")]
private static extern bool IsIconic(IntPtr window);

[DllImport("user32.dll")]
private static extern bool IsWindowEnabled(IntPtr window);

[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
private static extern IntPtr SendMessageTimeout(IntPtr window, uint message, UIntPtr wParam,
    StringBuilder text, uint flags, uint timeoutMs, out UIntPtr result);

[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
private static extern bool PostMessage(IntPtr window, uint message, UIntPtr wParam, IntPtr lParam);

public static bool IsWindowResponsive(IntPtr window)
{
    UIntPtr result;
    return SendMessageTimeout(window, 0, UIntPtr.Zero, null, 2, 150, out result) != IntPtr.Zero;
}

public static uint FindGSProConnectRepairDialog()
{
    uint processId = 0;
    var text = new StringBuilder(128);
    EnumWindows((window, data) => {
        if (!IsWindowVisible(window) || GetWindowText(window, text, text.Capacity) == 0 ||
            !String.Equals(text.ToString().Trim(), "GSPro // Missing Critical Files", StringComparison.OrdinalIgnoreCase))
            return true;
        GetWindowThreadProcessId(window, out processId);
        return processId == 0;
    }, IntPtr.Zero);
    return processId;
}

private static IntPtr FindUneekorLauncherWindow(uint processId)
{
    IntPtr launcher = IntPtr.Zero;
    var text = new StringBuilder(128);
    bool unique = EnumWindows((window, data) => {
        uint ownerId;
        if (GetWindowThreadProcessId(window, out ownerId) == 0 || ownerId != processId ||
            GetWindowText(window, text, text.Capacity) == 0 || text.ToString() != "Uneekor Launcher" ||
            GetClassName(window, text, text.Capacity) == 0 ||
            !text.ToString().StartsWith("HwndWrapper[UneekorLauncher;;", StringComparison.Ordinal))
            return true;
        if (launcher != IntPtr.Zero) return false;
        launcher = window;
        return true;
    }, IntPtr.Zero);

    uint launcherOwnerId;
    return unique && launcher != IntPtr.Zero &&
        GetWindowThreadProcessId(launcher, out launcherOwnerId) != 0 && launcherOwnerId == processId
        ? launcher : IntPtr.Zero;
}

public static bool IsUneekorLauncherWindowHidden(uint processId)
{
    IntPtr launcher = FindUneekorLauncherWindow(processId);
    // A window minimized to the taskbar is still visible to Win32.
    return launcher != IntPtr.Zero && !IsWindowVisible(launcher);
}

public static bool TryRestoreUneekorLauncher(uint processId)
{
    const int restore = 9;
    IntPtr launcher = FindUneekorLauncherWindow(processId);
    if (launcher == IntPtr.Zero || !IsWindowEnabled(launcher) ||
        (IsWindowVisible(launcher) && !IsIconic(launcher))) return false;
    return ShowWindowAsync(launcher, restore);
}

public static bool TryPresentUneekorLauncher(uint processId)
{
    const int maximize = 3;
    IntPtr launcher = FindUneekorLauncherWindow(processId);
    // Hidden Launcher windows must be opened through Uneekor's tray action.
    if (launcher == IntPtr.Zero || !IsWindowVisible(launcher) || !IsWindowEnabled(launcher) ||
        !ShowWindowAsync(launcher, maximize)) return false;
    SetForegroundWindow(launcher);
    return true;
}

public static bool TryPostGSProPlay(IntPtr dialog, uint processId)
{
    const int playControlId = 1;
    const uint getText = 0x000D;
    const uint readFlags = 0x0023; // Block, abort if hung, or stop if the window closes.
    const uint command = 0x0111;

    uint ownerId;
    if (dialog == IntPtr.Zero || !IsWindowVisible(dialog) || !IsWindowEnabled(dialog) ||
        GetWindowThreadProcessId(dialog, out ownerId) == 0 || ownerId != processId)
        return false;

    var text = new StringBuilder(64);
    if (GetWindowText(dialog, text, text.Capacity) == 0 || text.ToString() != "GSPro Configuration")
        return false;

    IntPtr button = GetDlgItem(dialog, playControlId);
    if (button == IntPtr.Zero || !IsWindowVisible(button) || !IsWindowEnabled(button) ||
        GetWindowThreadProcessId(button, out ownerId) == 0 || ownerId != processId)
        return false;

    text.Clear();
    if (GetClassName(button, text, text.Capacity) == 0 ||
        !string.Equals(text.ToString(), "Button", StringComparison.OrdinalIgnoreCase))
        return false;

    text.Clear();
    UIntPtr copied;
    if (SendMessageTimeout(button, getText, (UIntPtr)text.Capacity, text, readFlags, 250, out copied) == IntPtr.Zero ||
        text.ToString().Replace("&", "") != "Play!")
        return false;

    if (GetDlgItem(dialog, playControlId) != button ||
        GetWindowThreadProcessId(dialog, out ownerId) == 0 || ownerId != processId)
        return false;

    // WM_COMMAND carries the control ID and BN_CLICKED (zero) without shifting focus.
    return PostMessage(dialog, command, (UIntPtr)playControlId, button);
}
'@
    }
    $script:WindowHelperAvailable = $true
} catch { Write-SimLog "Window helper unavailable. Complete any GSPro Play prompt manually: $($_.Exception.Message)" 'WARN' }

$script:UneekorPageProbeAvailable = $false
try {
    if (-not ('Native.UneekorPageProbe' -as [type])) {
        Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,WindowsBase
        $uiaReferences = @([System.Windows.Automation.AutomationElement].Assembly.Location,
            [System.Windows.Automation.ControlType].Assembly.Location, [System.Windows.Point].Assembly.Location)
        Add-Type -Name UneekorPageProbe -Namespace Native -UsingNamespace System.Threading.Tasks,System.Windows.Automation -ReferencedAssemblies $uiaReferences -MemberDefinition @'
public static string ClassifyPage(string address)
{
    Uri uri;
    if (!Uri.TryCreate(address, UriKind.Absolute, out uri) || uri.Scheme != Uri.UriSchemeHttps ||
        !string.Equals(uri.Host, "app.local", StringComparison.OrdinalIgnoreCase))
        return "Unknown";

    return string.Equals(uri.AbsolutePath.TrimEnd('/'), "/signin", StringComparison.OrdinalIgnoreCase)
        ? "SignIn" : "Other";
}

public static volatile bool AllowSelection;
public static Task<string> Start(IntPtr window, int processId, bool selectGSPro)
{
    AllowSelection = selectGSPro;
    var deadline = DateTime.UtcNow.AddSeconds(5);
    // WebView accessibility calls can block, so keep them off the Manager UI thread.
    return Task.Factory.StartNew(() => {
        try {
            var root = AutomationElement.FromHandle(window);
            if (root.Current.ProcessId != processId) return "Unknown";
            var document = root.FindFirst(TreeScope.Descendants, new AndCondition(
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Document),
                new PropertyCondition(AutomationElement.AutomationIdProperty, "RootWebArea")));
            if (document == null) return "Unknown";
            var address = document.GetCurrentPropertyValue(ValuePattern.ValueProperty, true) as string;
            if (selectGSPro && address == "https://app.local/home/" && TrySelectGSPro(document, deadline))
                return "GSProSelectionAttempted";
            return ClassifyPage(address);
        } catch (Exception) { return "Unknown"; }
    }, System.Threading.CancellationToken.None, TaskCreationOptions.None, TaskScheduler.Default);
}

private static bool TrySelectGSPro(AutomationElement document, DateTime deadline)
{
    var logos = document.FindAll(TreeScope.Descendants, new AndCondition(
        new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Image),
        new PropertyCondition(AutomationElement.NameProperty, "GSPro")));
    if (logos.Count != 1) return false;

    var tile = TreeWalker.ControlViewWalker.GetParent(logos[0]);
    if (tile == null || tile.Current.ControlType != ControlType.Group) return false;
    var buttons = tile.FindAll(TreeScope.Children,
        new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button));
    if (buttons.Count != 1 || !buttons[0].Current.IsEnabled) return false;

    object pattern;
    if (!buttons[0].TryGetCurrentPattern(InvokePattern.Pattern, out pattern) ||
        (document.GetCurrentPropertyValue(ValuePattern.ValueProperty, true) as string) != "https://app.local/home/")
        return false;
    if (!AllowSelection || DateTime.UtcNow > deadline) return false;
    try { ((InvokePattern)pattern).Invoke(); }
    catch (Exception) { /* The result is uncertain. Leave the next attempt to staff. */ }
    return true;
}


public static Task<bool> OpenTrayIcon()
{
    return Task.Factory.StartNew(() => {
        try {
            var desktop = AutomationElement.RootElement;
            var taskbar = desktop.FindFirst(TreeScope.Children,
                new PropertyCondition(AutomationElement.ClassNameProperty, "Shell_TrayWnd"));
            if (taskbar == null) return false;

            var overflowWindow = new OrCondition(
                new PropertyCondition(AutomationElement.ClassNameProperty, "TopLevelWindowForOverflowXamlIsland"),
                new PropertyCondition(AutomationElement.ClassNameProperty, "NotifyIconOverflowWindow"));
            var icon = FindUneekorTrayIcon(taskbar);
            if (icon != null) return InvokeTrayButton(icon);

            var overflow = desktop.FindFirst(TreeScope.Children, overflowWindow);
            if (overflow != null && !overflow.Current.IsOffscreen)
                return InvokeTrayButton(FindUneekorTrayIcon(overflow));

            var expanders = taskbar.FindAll(TreeScope.Descendants, new AndCondition(
                new PropertyCondition(AutomationElement.AutomationIdProperty, "SystemTrayIcon"),
                new PropertyCondition(AutomationElement.NameProperty, "Show Hidden Icons", PropertyConditionFlags.IgnoreCase),
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button)));
            if (expanders.Count != 1 || !InvokeTrayButton(expanders[0])) return false;

            for (int attempt = 0; attempt < 8; attempt++) {
                overflow = desktop.FindFirst(TreeScope.Children, overflowWindow);
                icon = FindUneekorTrayIcon(overflow) ?? FindUneekorTrayIcon(taskbar);
                if (icon != null) return InvokeTrayButton(icon);
                Task.Delay(125).GetAwaiter().GetResult();
            }
        } catch (Exception) { }
        return false;
    }, System.Threading.CancellationToken.None, TaskCreationOptions.None, TaskScheduler.Default);
}

private static AutomationElement FindUneekorTrayIcon(AutomationElement container)
{
    if (container == null) return null;
    var candidates = container.FindAll(TreeScope.Descendants, new AndCondition(
        new PropertyCondition(AutomationElement.NameProperty, "Uneekor Launcher", PropertyConditionFlags.IgnoreCase),
        new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button),
        new PropertyCondition(AutomationElement.AutomationIdProperty, "NotifyItemIcon"),
        new PropertyCondition(AutomationElement.ClassNameProperty, "SystemTray.NormalButton"),
        new PropertyCondition(AutomationElement.IsOffscreenProperty, false)));
    return candidates.Count == 1 ? candidates[0] : null;
}

private static bool InvokeTrayButton(AutomationElement button)
{
    object pattern;
    if (button == null || button.Current.IsOffscreen || !button.Current.IsEnabled ||
        !button.TryGetCurrentPattern(InvokePattern.Pattern, out pattern)) return false;
    ((InvokePattern)pattern).Invoke();
    return true;
}
'@
    }
    $script:UneekorPageProbeAvailable = $true
} catch { Write-SimLog "Uneekor sign-in detection unavailable: $($_.Exception.Message)" 'WARN' }

function Get-AppProcess {
    param($App)
    if (-not $App.ProcessName) { return @() }
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    @(Get-Process -Name ([WildcardPattern]::Escape($App.ProcessName)) -ErrorAction SilentlyContinue | Where-Object {
        try { $_.SessionId -eq $sessionId -and $_.Path -eq $App.Executable }
        catch { $false }
    })
}

function Get-AppObservation {
    param($App)
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $matches = @(Get-Process -Name ([WildcardPattern]::Escape($App.ProcessName)) -ErrorAction SilentlyContinue)
    $exact = @($matches | Where-Object {
        try { $_.SessionId -eq $session -and $_.Path -eq $App.Executable }
        catch { $false }
    } | Sort-Object Id)
    $state = if ($matches.Count -eq 0) { 'Missing' } elseif ($exact.Count -gt 1) { 'Duplicate' }
        elseif ($matches.Count -ne $exact.Count) { 'Unknown' } else { 'Running' }
    $generation = ''
    $responsive = $null
    $gameWindow = $false
    if ($state -eq 'Running') {
        try {
            $process = $exact[0]
            $generation = "$($process.Id)/$($process.StartTime.ToUniversalTime().Ticks)"
            $window = $process.MainWindowHandle
            if ($window -ne [IntPtr]::Zero) {
                if ($script:WindowHelperAvailable) { $responsive = [Native.WindowActions]::IsWindowResponsive($window) }
                $gameWindow = $App.ProcessName -ne 'GSPro' -or
                    ($process.MainWindowTitle -like 'GSPro*' -and $process.MainWindowTitle -cne 'GSPro Configuration')
            }
        } catch { $state = 'Unknown' }
    }
    [pscustomobject]@{ App = $App; State = $state; Processes = $exact; Generation = $generation
        Responding = $responsive; GameWindow = $gameWindow; CanRestart = $App.Required -and $App.RestartIfClosed }
}

function Test-AppRunning {
    param($App)
    return @(Get-AppProcess $App).Count -gt 0
}

function Update-AppState {
    param($App)
    $observation = Get-AppObservation $App
    $processes = $observation.Processes
    $name = [string]$App.ProcessName
    $previousState = $script:AppObservations[$name]
    $script:AppObservations[$name] = $observation
    if ($observation.State -eq 'Running') { $script:PendingStarts.Remove($name) }
    $identity = ($processes | ForEach-Object { $_.Id }) -join ','
    if (-not $previousState -or $previousState.State -ne $observation.State -or
        $previousState.Generation -ne $observation.Generation -or $script:ProcessStates[$name] -ne $identity) {
        $previous = if ($previousState) { $previousState.State } else { 'Unknown' }
        Write-SimLog "$($App.DisplayName): $previous -> $($observation.State); ProcessName=$name; PID=$identity"
    }
    $script:ProcessStates[$name] = $identity
    return $observation.State -eq 'Running'
}

function Start-SimApp {
    param($App, [string]$Reason = 'startup', [switch]$SkipStartupDelay)
    $live = Get-AppObservation $App
    if ($live.State -eq 'Running') {
        Write-SimLog "$($App.DisplayName) is already running."
        return $true
    }
    if ($live.State -ne 'Missing') { return $false }
    if ($App.ProcessName -eq 'GSPconnect') {
        $dependencies = @{}
        foreach ($name in 'GSPro','UneekorLauncher') {
            $dependency = $script:AppObservations[$name]
            if ($dependency) { $dependencies[$name] = Get-AppObservation $dependency.App }
        }
        if (-not (Test-SimCaddyConnectorReady $dependencies ([bool]$script:DeferredGSProStartup))) { return $false }
    }
    $name = $App.ProcessName
    if ($script:PendingStarts.ContainsKey($name) -and (Get-Date) -lt $script:PendingStarts[$name]) { return $false }
    $executable = $App.Executable
    if ($Reason -eq 'startup' -or $App.ProcessName -eq 'GSPro') {
        $startupExecutable = Get-ConfigValue $App 'StartupExecutable'
        if ($startupExecutable) {
            $executable = $startupExecutable
            $launcherName = [IO.Path]::GetFileNameWithoutExtension($startupExecutable)
            if (Get-Process -Name ([WildcardPattern]::Escape($launcherName)) -ErrorAction SilentlyContinue) {
                Write-SimLog "$($App.DisplayName): startup launcher $launcherName is already running."
                return $true
            }
        }
    }
    if (-not $executable -or -not (Test-Path -LiteralPath $executable -PathType Leaf)) {
        Write-SimLog "$($App.DisplayName) was not started: executable not found at '$executable'." 'ERROR'
        return $false
    }
    try {
        $startArgs = @{ FilePath = $executable; WorkingDirectory = (Split-Path -Parent $executable) }
        if ($App.Arguments) { $startArgs.ArgumentList = [string]$App.Arguments }
        $requestedAt = Get-Date
        Start-Process @startArgs | Out-Null
        if ($name -eq 'GSPro') { $script:LastGSProLaunchRequest = $requestedAt }
        $grace = Get-ConfigValue $App 'RecoveryGraceSeconds'
        if ($null -eq $grace) { $grace = $script:Config.Watchdog.InitialGraceSeconds }
        $script:PendingStarts[$name] = (Get-Date).AddSeconds([Math]::Max(5, $grace))
        $source = if ($Reason -eq 'startup') { 'Startup' } else { 'Recovery' }
        Write-SimLog "Started $($App.DisplayName) via '$executable'." -Source $source -Reason $Reason
        if (-not $SkipStartupDelay -and $App.StartupDelaySeconds -gt 0) {
            Start-Sleep -Seconds ([int]$App.StartupDelaySeconds)
        }
        return $true
    } catch {
        Write-SimLog "Could not start $($App.DisplayName): $($_.Exception.Message)" 'ERROR'
        return $false
    }
}

function Hide-AppWindow {
    param($App)
    if (-not $App.MinimizeAfterStart) { return }
    if (-not $script:WindowHelperAvailable) { return }
    foreach ($process in (Get-AppProcess $App)) {
        try {
            $process.Refresh()
            if ($process.MainWindowHandle -ne [IntPtr]::Zero) {
                if (-not [Native.WindowActions]::ShowWindowAsync($process.MainWindowHandle, 6)) { throw 'ShowWindowAsync returned false.' }
                $script:MinimizeErrors.Remove($process.Id)
            }
        } catch {
            if (-not $script:MinimizeErrors.ContainsKey($process.Id)) {
                Write-SimLog "Could not minimize $($App.DisplayName) PID=$($process.Id): $($_.Exception.Message)" 'WARN'
                $script:MinimizeErrors[$process.Id] = $true
            }
        }
    }
}

function Test-RestartAllowed {
    param($App)
    $name = [string]$App.ProcessName
    $cutoff = (Get-Date).AddMinutes(-1 * [int]$script:Config.Watchdog.RestartWindowMinutes)
    $history = @($script:RestartHistory[$name] | Where-Object { $null -ne $_ -and $_ -gt $cutoff })
    $script:RestartHistory[$name] = $history
    return $history.Count -lt [int]$script:Config.Watchdog.MaxRestartsPerWindow
}

function Restart-ProtectedApp {
    param($App, [switch]$SkipStartupDelay)
    if ($script:PendingStarts.ContainsKey($App.ProcessName) -and (Get-Date) -lt $script:PendingStarts[$App.ProcessName]) { return }
    if (-not (Test-RestartAllowed $App)) {
        if (-not $script:RestartLocked[$App.ProcessName]) {
            Write-SimLog "$($App.DisplayName): RECOVERY FAILED; restart lockout ($($script:Config.Watchdog.MaxRestartsPerWindow) attempts in $($script:Config.Watchdog.RestartWindowMinutes) minutes)." 'ERROR'
            $script:RestartLocked[$App.ProcessName] = $true
        }
        return
    }
    $name = [string]$App.ProcessName
    if ($script:RestartLocked[$name]) { Write-SimLog "$($App.DisplayName): restart lockout expired; recovery permitted again." }
    $script:RestartLocked[$name] = $false
    $script:RestartHistory[$name] = @($script:RestartHistory[$name] | Where-Object { $null -ne $_ }) + (Get-Date)
    Write-SimLog "$($App.DisplayName): recovery attempt $($script:RestartHistory[$name].Count) of $($script:Config.Watchdog.MaxRestartsPerWindow) in rolling $($script:Config.Watchdog.RestartWindowMinutes)-minute window." 'WARN'
    if (Start-SimApp $App 'watchdog recovery' -SkipStartupDelay:$SkipStartupDelay) { Hide-AppWindow $App }
    else {
        $delay = Get-ConfigValue $App 'RecoveryGraceSeconds'
        if ($null -eq $delay) { $delay = $script:Config.Watchdog.InitialGraceSeconds }
        $script:PendingStarts[$name] = (Get-Date).AddSeconds([int]$delay)
    }
    $null = Update-AppState $App
}

function Stop-SimApp {
    param($App, [switch]$StaffConfirmed)
    if (-not $StaffConfirmed) { throw 'Closing simulator software requires staff confirmation.' }
    $exitTimeout = [int]$script:Config.Shutdown.GracePeriodSeconds * 1000
    $processes = Get-AppProcess $App
    foreach ($process in $processes) {
        try {
            if ($process.MainWindowHandle -ne [IntPtr]::Zero) {
                $null = $process.CloseMainWindow()
                if ($process.WaitForExit($exitTimeout)) {
                    Write-SimLog "Closed $($App.DisplayName) normally."
                    continue
                }
            }
            if ($script:Config.Shutdown.ForceCloseAfterGracePeriod) {
                Stop-Process -InputObject $process -Force
                if ($process.WaitForExit($exitTimeout)) {
                    Write-SimLog "Force-closed unresponsive $($App.DisplayName)." 'WARN'
                } else {
                    Write-SimLog "$($App.DisplayName) did not exit within the shutdown timeout." 'WARN'
                }
            }
        } catch {
            Write-SimLog "Error closing $($App.DisplayName): $($_.Exception.Message)" 'ERROR'
        }
    }
}

function Set-ManagerStatus {
    param([string]$Status)
    $presentation = switch ($Status) {
        'STARTING' { 'Starting applications', 'Opening Uneekor Launcher and GSPro.' }
        'UNEEKOR UPDATING' { 'Uneekor is updating', 'Wait for the installation to finish. Automatic recovery is paused.' }
        'UNEEKOR UPDATE NEEDS ATTENTION' { 'Check the Uneekor update', 'Check the installer for a prompt or error. Recovery resumes when it closes.', 'Warning' }
        'WAITING AFTER UNEEKOR UPDATE' { 'Waiting for Uneekor to reopen', 'Allow Uneekor time to reopen after the update.' }
        'WAITING FOR PROJECTOR' { 'Waiting for the projector', 'Turn on the projector and select the PC input. GSPro opens when Windows detects it.', 'Warning' }
        'WAITING FOR SIMULATOR APPS' { 'Waiting for connections', 'Wait for the simulator apps and Connect to open.' }
        'WAITING FOR GSPRO PLAY' { 'Waiting for GSPro Play', 'If GSPro Configuration stays open, select Play in that window.', 'Warning' }
        'REOPENING GSPRO' { 'Reopening GSPro', 'Wait for the test-shot prompt.' }
        'CHECKING UNEEKOR' { 'Checking Uneekor', 'Wait while Sim Caddy checks Uneekor Launcher.' }
        'SIGN IN TO UNEEKOR' { 'Sign in to Uneekor', 'Open Uneekor Launcher and sign in. Select GSPro there if Connect is still waiting.', 'Warning' }
        'CONFIRM STARTUP SHOT' { 'Hit a test shot', 'Open GSPro Practice and hit a shot. Sim Caddy checks it automatically.', 'Warning' }
        'UNEEKOR LAUNCHER OFFLINE' { 'Waiting for Uneekor Launcher', 'Wait for Uneekor Launcher to open.' }
        'REOPENING UNEEKOR LAUNCHER' { 'Reopening Uneekor Launcher', 'Wait for Launcher to reopen before checking the shot.' }
        'UNEEKOR RECOVERY FAILED' { 'Uneekor recovery stopped', 'The Launcher restart limit was reached. Check Launcher and review Diagnostics.', 'Danger' }
        'WAITING AFTER UNEEKOR RECOVERY' { 'Check Uneekor Connect', 'Open GSPro and reset Connect if needed.', 'Warning' }
        'VERIFY UNEEKOR DATA' { 'Check Uneekor shot data', 'Hit a test shot and confirm that the shot and its Uneekor data appeared in GSPro.', 'Warning' }
        'SHOT ACKNOWLEDGED' { 'Monitoring armed', 'Connect acknowledged the shot. Confirm visually only if you saw the shot in GSPro.' }
        'ACKNOWLEDGED - CHECK CONNECTION' { 'Check the connection', 'Connect acknowledged the last shot. Check the current link to GSPro before play.', 'Warning' }
        'CHECK CONNECTION' { 'Check the connection', 'Check Uneekor Connect and GSPro before play. See Connection details in Diagnostics.', 'Warning' }
        'CHECK CONNECT REPAIR' { 'Check the Connect repair prompt', 'Resolve the Missing Critical Files prompt in Uneekor Connect.', 'Warning' }
        'HEALTHY' { 'Ready to play', 'The test shot was confirmed on screen and the current connection was observed.' }
        'DEGRADED' { 'Check simulator applications', 'Check the game window and required apps. See Connection details in Diagnostics.', 'Warning' }
        'STAFF INTERVENTION' { 'Staff intervention required', 'Automatic recovery is paused. Check the game and its round before taking action.', 'Danger' }
        'GSPRO UNRESPONSIVE' { 'GSPro is unresponsive', 'Preserve the round and ask staff to investigate.', 'Danger' }
        'UNEEKOR LAUNCHER IN TRAY' { 'Reopen Uneekor Launcher', 'Select the Uneekor Launcher icon in the Windows system tray.', 'Warning' }
        'CORE PROCESSES RUNNING' { 'Core processes running', 'Monitoring continues. Check shot and connection evidence before play.' }
        'MONITORING' { 'Monitoring applications', 'A required app is missing. Review Diagnostics.', 'Warning' }
        'RECOVERING' { 'Attempting recovery', 'Wait while Sim Caddy reopens a required application.' }
        'RECOVERY FAILED' { 'Automatic recovery stopped', 'The restart limit was reached. Review Diagnostics before restarting.', 'Danger' }
        'MAINTENANCE' { 'Maintenance Mode', 'Automatic recovery is paused. Select Resume Monitoring when service is complete.' }
        'RESTARTING' { 'Restarting applications', 'Wait while the simulator apps close and reopen.' }
        'SHUTTING DOWN' { 'Shutting down applications', 'Wait while the configured simulator apps close.', 'Danger' }
        default { $Status, 'Review Diagnostics for the current state.' }
    }
    $tone = if ($presentation.Count -eq 3) { $presentation[2] } else { 'Text' }
    $changed = $script:ManagerStatus -ne $Status
    $script:ManagerStatus = $Status
    if ($script:UsageStore) {
        try {
            $availability = switch ($Status) {
                'HEALTHY' { 'Ready' }
                'SHOT ACKNOWLEDGED' { 'Ready' }
                'GSPRO UNRESPONSIVE' { 'Unavailable' }
                'REOPENING GSPRO' { 'Unavailable' }
                default { 'Unknown' }
            }
            $script:UsageStore.Observe($availability)
        } catch { } # Reporting never controls readiness.
    }
    $script:StateLabel.Text = $presentation[0]
    $script:StateLabel.ForeColor = $script:Theme[$tone]
    $script:StatusDot.ForeColor = $script:Theme[$tone]
    $script:StateDetail.Text = $presentation[1]
    $script:ConfirmShotButton.Enabled = $Status -in 'CONFIRM STARTUP SHOT','VERIFY UNEEKOR DATA','SHOT ACKNOWLEDGED','ACKNOWLEDGED - CHECK CONNECTION'
    $script:ShutdownButton.Enabled = -not $script:ShuttingDown
    if ($changed -and $Status -eq 'SIGN IN TO UNEEKOR' -and -not $script:Form.Visible) {
        $script:ManagerTrayIcon.ShowBalloonTip(5000, 'Sign in to Uneekor', $presentation[1], 'Warning')
    }
    Update-SimCaddyOverview
    Update-SimCaddyUpdateControls
}

function Test-GSProProjectorReady {
    param($App)
    $monitorId = Get-ConfigValue $App 'ProjectorMonitorId'
    if (-not $monitorId) { return $true }
    if (-not $script:WindowHelperAvailable) { return $false }
    return [Native.WindowActions]::HasActiveMonitor($monitorId)
}

function Start-SimulatorSequence {
    $script:MaintenanceMode = $false
    $script:StartupShotPending = (Get-ConfigValue $script:Config 'ConfirmStartupShot') -eq $true
    $script:StartupShotVerified = $false
    $script:ShotEvidence = 'Unverified'
    $script:ConfirmedShotIdentity = $null
    $script:GSProRecoveryPending = $false
    $script:ConnectStartup = $false
    $script:TileIdentity = ''
    $script:LastGSProLaunchRequest = $null
    $script:RecycleConnector = ''
    $script:DeferredGSProStartup = $null
    $script:StartupShotNotBeforeUtc = [DateTime]::UtcNow
    $script:UneekorShotPending = $false
    $script:ConfirmedUneekorIdentity = $null
    $script:UneekorWindowInTray = $false
    $script:UneekorStartupWindowPresented = $false
    $script:UneekorTrayAttempted = $false
    $script:StartupPlayRequests = @{}
    $script:StartedAt = Get-Date
    $script:SequenceStartedAt = $script:StartedAt
    $script:RestartHistory = @{}
    $script:RestartLocked = @{}
    $script:LastGSProLaunchRequest = $null
    $maintenanceButton.Text = 'Maintenance Mode'
    $maintenanceButton.Enabled = $true
    Set-ManagerStatus 'STARTING'
    $script:Form.Refresh()
    Write-SimLog 'Started the configured launch sequence and reset recovery counters.' -Source Startup -Reason 'Simulator startup'
    foreach ($app in $script:Config.Applications) { $null = Update-AppState $app }
    $startupApps = @($script:Config.Applications | Sort-Object { switch ($_.ProcessName) {
        'UneekorLauncher' { 0 }; 'GSPro' { 1 }; default { 2 }
    } })
    foreach ($app in $startupApps) {
        if ($app.ProcessName -eq 'GSPconnect') { $script:ConnectStartup = $app.StartOnLaunch; continue }
        if ($app.StartOnLaunch) {
            if (-not $script:ProcessStates[$app.ProcessName] -and -not (Test-GSProProjectorReady $app)) {
                $script:DeferredGSProStartup = $app
                Write-SimLog "Waiting for projector $($app.ProjectorMonitorId) before starting GSPro."
            } else {
                $null = Start-SimApp $app -SkipStartupDelay:($app.ProcessName -in 'UneekorLauncher','GSPro')
            }
        }
        $null = Update-AppState $app
        if (-not $script:StartupShotPending) { Hide-AppWindow $app }
    }
    if ($script:StartupShotPending) {
        Write-SimLog 'Waiting for a startup test shot.' -Source Startup -Reason 'Shot verification'
        Invoke-Watchdog
    } elseif ($script:DeferredGSProStartup) {
        Set-ManagerStatus 'WAITING FOR PROJECTOR'
    }
}

function Restart-SimulatorSequence {
    if ($script:RecoveryCycleActive -or $script:ShuttingDown -or -not (Confirm-SimCaddyAppClose -Restart)) { return }
    if (-not (Save-SimCaddyDiagnostics 'Before staff restart')) {
        Write-SimLog 'Cancelled after diagnostic capture was unavailable.' -Source Staff -Reason 'Restart Software'
        return
    }
    $script:MaintenanceMode = $true
    Set-ManagerStatus 'RESTARTING'
    $script:Form.Refresh()
    Write-SimLog 'Started closing configured applications before reopening them.' -Source Staff -Reason 'Restart Software'
    foreach ($app in @($script:Config.Applications)[-1..-($script:Config.Applications.Count)]) {
        Stop-SimApp $app -StaffConfirmed
    }
    $remaining = @($script:Config.Applications | Where-Object { Test-AppRunning $_ } | ForEach-Object DisplayName)
    if ($remaining.Count) {
        $message = "Restart paused. These apps are still running: $($remaining -join ', ')."
        Write-SimLog $message 'WARN' -Source Staff -Reason 'Restart Software'
        Set-ManagerStatus 'MAINTENANCE'
        Show-CaddyStaffPrompt 'Restart paused' "$message Maintenance Mode is still on." -Warning | Out-Null
        return
    }
    $script:PendingStarts.Clear()
    Start-SimulatorSequence
}

function Get-StartupProcessIdentity {
    $identities = [Collections.Generic.List[string]]::new()
    foreach ($app in $script:Config.Applications) {
        if ($app.StartOnLaunch -or $app.Required) {
            $observation = $script:AppObservations[$app.ProcessName]
            if ($null -eq $observation -or $observation.State -ne 'Running' -or
                -not $observation.Generation -or $observation.Responding -eq $false) { return $null }
            $identities.Add("$($app.ProcessName)=$($observation.Generation)")
        }
    }
    return $identities -join ';'
}

function Update-StartupPlayDialog {
    param($App)
    $waitingForPlay = $false
    foreach ($process in (Get-AppProcess $App)) {
        try {
            $process.Refresh()
            if ($process.MainWindowTitle -cne 'GSPro Configuration' -or $process.Path -ne $App.Executable) { continue }
            $waitingForPlay = $true
            if (-not $script:WindowHelperAvailable -or $script:MaintenanceMode -or
                -not $script:LastGSProLaunchRequest -or $process.StartTime -lt $script:LastGSProLaunchRequest -or
                $process.StartTime -gt $script:LastGSProLaunchRequest.AddMinutes(2)) { continue }
            $identity = "$($process.Id)/$($process.StartTime.Ticks)"
            if ($script:StartupPlayRequests.ContainsKey($identity)) { continue }
            if ([Native.WindowActions]::TryPostGSProPlay($process.MainWindowHandle, $process.Id)) {
                $script:StartupPlayRequests[$identity] = $true
                Write-SimLog "Requested Play in GSPro Configuration (PID $($process.Id)). If the dialog stays open, select Play manually."
            }
        } catch { Write-SimLog "Could not inspect GSPro Configuration: $($_.Exception.Message)" 'WARN' }
    }
    return $waitingForPlay
}

function Update-UneekorLauncherWindow {
    param($Launcher)
    $script:UneekorWindowInTray = $false
    if (-not $script:WindowHelperAvailable) { return }
    try {
        $processes = @(Get-AppProcess $Launcher | Where-Object Path -eq $Launcher.Executable)
        if ($processes.Count -ne 1) { return }
        $process = $processes[0]
        $script:UneekorWindowInTray = [Native.WindowActions]::IsUneekorLauncherWindowHidden($process.Id)
        if (-not $script:UneekorWindowInTray -and [Native.WindowActions]::TryRestoreUneekorLauncher($process.Id)) {
            Write-SimLog 'Requested restoring the minimized Uneekor Launcher window.'
        } elseif ($script:StartupShotPending -and -not $script:UneekorStartupWindowPresented -and -not $script:UneekorWindowInTray -and
            $process.StartTime -ge $script:SequenceStartedAt -and [Native.WindowActions]::TryPresentUneekorLauncher($process.Id)) {
            $script:UneekorStartupWindowPresented = $true
            Write-SimLog 'Requested maximizing and bringing Uneekor Launcher forward for startup.'
        }
        return $process.Id
    } catch { Write-SimLog "Could not check Uneekor Launcher window: $($_.Exception.Message)" 'WARN' }
}

function Update-UneekorTrayRecovery {
    param([uint32]$LauncherProcessId)
    if ($script:UneekorTrayRequest -and $script:UneekorTrayRequest.IsCompleted) {
        if ($script:UneekorWindowInTray -and $LauncherProcessId -and
            [Native.WindowActions]::TryRestoreUneekorLauncher($LauncherProcessId)) {
            Write-SimLog 'Requested restoring the existing Uneekor Launcher window from the tray.'
        } elseif (-not $script:UneekorTrayRequest.IsFaulted -and -not $script:UneekorTrayRequest.IsCanceled -and $script:UneekorTrayRequest.Result) {
            Write-SimLog 'Requested reopening Uneekor Launcher through its Windows tray icon.'
        } else {
            Write-SimLog 'Could not invoke the Uneekor Launcher tray icon. Open it from the Windows system tray.' 'WARN'
        }
        $script:UneekorTrayRequest = $null
    }
    if (-not $script:UneekorWindowInTray) {
        $script:UneekorTrayAttempted = $false
    } elseif (-not $script:UneekorTrayAttempted -and -not $script:UneekorTrayRequest) {
        $script:UneekorTrayAttempted = $true
        if ($script:UneekorPageProbeAvailable) {
            $script:UneekorTrayRequest = [Native.UneekorPageProbe]::OpenTrayIcon()
        } elseif ($LauncherProcessId -and [Native.WindowActions]::TryRestoreUneekorLauncher($LauncherProcessId)) {
            Write-SimLog 'Requested restoring the existing Uneekor Launcher window from the tray.'
        }
    }
}

function Get-UneekorPageStatus {
    param($Launcher)
    if (-not $script:UneekorPageProbeAvailable) { return 'Unknown' }
    try {
        $process = Get-AppProcess $Launcher | Where-Object Path -eq $Launcher.Executable | Select-Object -First 1
        if (-not $process) { return 'Unknown' }
        $identity = "$($process.Id)/$($process.StartTime.Ticks)"
        if ($identity -ne $script:UneekorPageIdentity) {
            $script:UneekorPageIdentity = $identity
            $script:UneekorPageStatus = 'Unknown'
        }
        if ($script:UneekorPageProbe -and $script:UneekorPageProbe.Task.IsCompleted) {
            $probe = $script:UneekorPageProbe
            $script:UneekorPageProbe = $null
            $probeSeconds = [Math]::Round(((Get-Date) - $probe.StartedAt).TotalSeconds, 1)
            if ($probeSeconds -ge 10) {
                Write-SimLog "Uneekor page inspection took $probeSeconds seconds including polling delay." 'WARN'
            }
            if ($probe.Identity -eq $identity -and -not $probe.Task.IsFaulted -and -not $probe.Task.IsCanceled) {
                $page = $probe.Task.Result
                $script:UneekorPageCheckedAt = Get-Date
                if ($page -eq 'GSProSelectionAttempted') {
                    $script:TileIdentity = $probe.Selection
                    Write-SimLog 'Requested the Uneekor GSPro tile. Waiting for shot evidence.'
                    $page = 'Other'
                }
                if ($page -eq 'SignIn' -and $script:UneekorPageStatus -ne 'SignIn') {
                    Write-SimLog 'Uneekor Launcher is at its sign-in screen.' 'WARN'
                } elseif ($page -eq 'Other' -and $script:UneekorPageStatus -eq 'SignIn') {
                    Write-SimLog 'Uneekor Launcher sign-in prompt cleared.'
                }
                $script:UneekorPageStatus = $page
            } else {
                $script:UneekorPageStatus = 'Unknown'
            }
        }
        $window = $process.MainWindowHandle
        if ($window -ne [IntPtr]::Zero -and -not $script:UneekorPageProbe -and
            (Get-Date) -ge $script:UneekorPageCheckedAt.AddSeconds(5)) {
            $game = $script:AppObservations['GSPro']
            $selection = "$identity/$script:GameGeneration"
            # Only interact with the vendor home page for a game launched by this sequence.
            $select = Test-SimCaddyTileEligible $game $selection
            $script:UneekorPageProbe = @{ Identity = $identity; Selection = $selection; StartedAt = Get-Date
                Task = [Native.UneekorPageProbe]::Start($window, $process.Id, [bool]$select) }
        }
        if ($script:UneekorPageProbe -and (Get-Date) -gt $script:UneekorPageProbe.StartedAt.AddSeconds(12)) {
            if (-not $script:UneekorPageProbe.ContainsKey('Reported')) {
                $script:UneekorPageProbe.Reported = $true
                Write-SimLog 'Uneekor page inspection exceeded its expected duration. Continuing without page evidence.' 'WARN'
            }
            return 'Unknown'
        }
        if ((Get-Date) -gt $script:UneekorPageCheckedAt.AddSeconds(15)) { return 'Unknown' }
        return $script:UneekorPageStatus
    } catch { return 'Unknown' }
}

function Find-GSProShotAcknowledgement {
    param([string]$LogDirectory, [DateTime]$NotBeforeUtc, [switch]$RequireMedia)

    $log = Get-ChildItem -LiteralPath $LogDirectory -File -Filter 'Log_*.txt' |
        Where-Object Name -Match '^Log_\d{17}\.txt$' | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $log) { return $false }

    $sentAt = $null
    $acknowledgedAt = $null
    foreach ($line in (Get-Content -LiteralPath $log.FullName -Tail 160)) {
        if ($line -cnotmatch '^(?<Time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})Z \[INF\] AppConnectorGSPro\.(?<Event>SendShot$|SendShotMediaPath$|CheckInputMessage \{"Code":200,"Message":"Club & Ball Data received",)') { continue }
        $event = $Matches.Event
        $time = [DateTime]::ParseExact($Matches.Time, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
        if ($time -lt $NotBeforeUtc -or $time -gt [DateTime]::UtcNow) { continue }
        if ($event -eq 'SendShot') {
            $sentAt = $time
            $acknowledgedAt = $null
        } elseif ($event -eq 'SendShotMediaPath') {
            if ($null -ne $acknowledgedAt -and $time -ge $acknowledgedAt -and $time -le $acknowledgedAt.AddSeconds(10)) { return $true }
        } elseif ($null -ne $sentAt -and $time -ge $sentAt -and $time -le $sentAt.AddSeconds(5)) {
            if (-not $RequireMedia) { return $true }
            $acknowledgedAt = $time
        }
    }
    return $false
}

function Test-CurrentStartupShot {
    try {
        $notBefore = $script:StartupShotNotBeforeUtc
        foreach ($name in 'UneekorLauncher', 'GSPconnect', 'GSPro') {
            $processId = $script:ProcessStates[$name] -as [int]
            if (-not $processId) { return $false }
            $process = Get-Process -Id $processId
            if ($process.ProcessName -ne $name) { return $false }
            $started = $process.StartTime.ToUniversalTime()
            if ($started -gt $notBefore) { $notBefore = $started }
        }
        return Find-GSProShotAcknowledgement (Join-Path $env:APPDATA 'UneekorLauncher') $notBefore -RequireMedia:$script:UneekorShotPending
    } catch {
        # Log format changes, inaccessible logs, or exiting processes leave manual confirmation available.
        return $false
    }
}

function Complete-ShotCheck {
    param([string]$Message, [switch]$StaffConfirmed)
    if ($script:StartupShotPending) { $script:StartupShotVerified = $true }
    $script:StartupShotPending = $false
    $script:GSProRecoveryPending = $false
    $script:UneekorShotPending = $false
    $script:ConfirmedUneekorIdentity = $script:ProcessStates['UneekorLauncher']
    $script:ConfirmedShotIdentity = Get-StartupProcessIdentity
    $script:PlayedGeneration = $true
    if ('Native.UneekorPageProbe' -as [type]) { [Native.UneekorPageProbe]::AllowSelection = $false }
    $script:ShotEvidence = if ($StaffConfirmed) { 'Processed' } else { 'Acknowledged' }
    $maintenanceButton.Enabled = $true
    $source = if ($StaffConfirmed) { 'Staff' } else { 'Controller' }
    Write-SimLog $Message -Source $source -Reason 'Shot verification'
}

function Request-SimCaddyShotCheck {
    param([string]$Reason, [switch]$RequireUneekorMedia)
    if ((Get-ConfigValue $script:Config 'ConfirmStartupShot') -ne $true) { return }
    $script:ConfirmedShotIdentity = $null
    $script:ConfirmedUneekorIdentity = $null
    $script:StartupShotVerified = $false
    $script:StartupShotPending = $true
    if ($RequireUneekorMedia) { $script:UneekorShotPending = $true }
    $script:ShotEvidence = 'Unverified'
    $script:StartupShotNotBeforeUtc = [DateTime]::UtcNow
    Write-SimLog "$Reason Verify a fresh shot." 'WARN'
}

function Update-SimCaddyTcpEvidence {
    $now = [DateTime]::UtcNow
    $generation = "$($script:ProcessStates['GSPro'])/$($script:ProcessStates['GSPconnect'])"
    if ($now -gt $script:ConnectionSample.AddSeconds(15) -or $generation -ne $script:ConnectionGeneration) {
        $script:ConnectionEvidence = 'Unknown'
    }
    if ($script:TcpProbe) {
        $probe = $script:TcpProbe
        if (-not $probe.Process.HasExited -and $now -lt $probe.Deadline) { return }
        try {
            if ($probe.Generation -eq $generation -and $now -le $probe.Sample.AddSeconds(15) -and
                $probe.Process.HasExited -and $probe.Process.ExitCode -eq 0 -and $probe.Output.IsCompleted -and -not $probe.Output.IsFaulted) {
                $script:ConnectionGeneration = $generation
                $script:ConnectionSample = $probe.Sample
                $lines = $probe.Output.Result -split '\r?\n'
                $key = Get-SimCaddyConnectionKey $lines $probe.Owners
                if (!(Test-SimCaddyPeerPair $key)) { $key = '' }
                if ($script:ConnectionKey -and $script:ConnectionKey -cne $key) {
                    $previousCutoff = $script:StartupShotNotBeforeUtc
                    Request-SimCaddyShotCheck 'The observed GSPro TCP connection changed.'
                    $script:StartupShotNotBeforeUtc = [datetime]$(if ($previousCutoff -gt $probe.Sample) { $previousCutoff } else { $probe.Sample })
                }
                $script:ConnectionKey = $key
                $script:ConnectionEvidence = if ($key) { 'Established' } else { 'Not observed' }
                $foreignOwners = @(Get-SimCaddyPortOwners $lines | Where-Object { $_ -notin $probe.Owners } | Sort-Object -Unique)
                $warning = if ($probe.Owners.Count -and $foreignOwners.Count) { $foreignOwners -join ', ' } else { '' }
                if ($warning -and $warning -cne $script:PortOwnerWarning) {
                    Write-SimLog "An unexpected PID is listening on the documented GSPro TCP port 921. PID: $warning." 'WARN'
                }
                $script:PortOwnerWarning = $warning
            } else {
                if (-not $probe.Process.HasExited) { $probe.Process.Kill() }
                $script:ConnectionEvidence = 'Unknown'
            }
        } catch { $script:ConnectionEvidence = 'Unknown' }
        finally { $probe.Process.Dispose(); $script:TcpProbe = $null }
    }
    if ($now -lt $script:NextTcpProbeAt) { return }
    $script:NextTcpProbeAt = $now.AddSeconds(5)
    $program = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\netstat.exe'), '-ano -p tcp')
    $program.UseShellExecute = $false
    $program.CreateNoWindow = $true
    $program.RedirectStandardOutput = $true
    try {
        $process = [Diagnostics.Process]::Start($program)
        $owners = @(foreach ($name in 'GSPro','GSPconnect') {
            $item = $script:AppObservations[$name]
            if ($item -and $item.State -eq 'Running') { $item.Processes[0].Id }
        })
        $script:TcpProbe = @{ Process = $process; Output = $process.StandardOutput.ReadToEndAsync()
            Generation = $generation; Sample = $now; Deadline = $now.AddSeconds(3); Owners = [int[]]$owners }
    } catch { $script:ConnectionEvidence = 'Unknown' }
}

function Invoke-GSProRecovery {
    param($GSPro)
    # Only absent games are reopened. Existing games and connectors are never stopped here.
    if ((Get-AppObservation $GSPro).State -ne 'Missing') { return }
    if (-not $script:GSProRecoveryPending) {
        $script:GSProRecoveryPending = $true
        Request-SimCaddyShotCheck 'GSPro exited. Its round state is unknown.'
        try { Start-SimCaddyDiagnosticCapture 'GSPro exited before recovery' }
        catch { Write-SimLog 'Diagnostic capture unavailable. Continuing bounded recovery.' 'WARN' }
    }
    $startup = Get-ConfigValue $GSPro 'StartupExecutable'
    if ($startup) {
        $launcherName = [IO.Path]::GetFileNameWithoutExtension($startup)
        $candidate = @(Get-Process -Name ([WildcardPattern]::Escape($launcherName)) -ErrorAction SilentlyContinue)
        if ($candidate.Count) {
            $exact = @(Get-AppProcess ([pscustomobject]@{ ProcessName = $launcherName; Executable = $startup }))
            $expired = $exact.Count -eq 1 -and (Get-Date) -gt $exact[0].StartTime.AddMinutes(2)
            Set-ManagerStatus $(if ($candidate.Count -ne 1 -or $exact.Count -ne 1 -or $expired) { 'STAFF INTERVENTION' } else { 'REOPENING GSPRO' })
            return
        }
    }
    if (-not (Test-GSProProjectorReady $GSPro)) {
        Set-ManagerStatus 'WAITING FOR PROJECTOR'
        return
    }
    Close-StaleConnector $GSPro
    Restart-ProtectedApp $GSPro -SkipStartupDelay
    Set-ManagerStatus $(if ($script:RestartLocked[$GSPro.ProcessName]) { 'RECOVERY FAILED' } else { 'REOPENING GSPRO' })
}

function Close-StaleConnector($GSPro) {
    # A connector from a vanished game can retain the old session. Request a normal
    # close once, only for that exact instance while the game is still absent.
    $old = $script:AppObservations['GSPconnect']
    if ($script:RecycleConnector -and $old -and $old.CanRestart -and (Test-RestartAllowed $GSPro)) {
        $live = Get-AppObservation $old.App
        if ($live.State -eq 'Running' -and $live.Generation -eq $script:RecycleConnector -and
            (Get-AppObservation $GSPro).State -eq 'Missing') {
            try {
                if (!$live.Processes[0].CloseMainWindow()) { Write-SimLog 'Connect needs manual reconnection if the next shot fails.' 'WARN' }
            } catch { Write-SimLog 'Connect could not close gracefully. Check reconnection.' 'WARN' }
        }
        $script:RecycleConnector = ''
    }
}
function Invoke-Watchdog {
    if ($script:ShuttingDown -or $script:RecoveryCycleActive) { return }
    $script:RecoveryCycleActive = $true
    try {
        foreach ($app in $script:Config.Applications) { $null = Update-AppState $app }
        Invoke-SimCaddyRecoveryPass
    } finally { $script:RecoveryCycleActive = $false }
}

function Invoke-SimCaddyRecoveryPass {
    $normalInterval = [int]$script:Config.Watchdog.CheckIntervalSeconds * 1000
    $script:WatchdogTimer.Interval = if (-not $script:MaintenanceMode -and
        ($script:StartupShotPending -or $script:UneekorShotPending -or $script:DeferredGSProStartup)) {
        [Math]::Min(1000, $normalInterval)
    } else { $normalInterval }
    if ($script:MaintenanceMode) { Set-ManagerStatus 'MAINTENANCE'; return }

    if (Get-Process -Name 'UneekorLauncher_Update' -ErrorAction SilentlyContinue) {
        if ($null -eq $script:UneekorUpdateSeenAt) {
            $script:UneekorUpdateSeenAt = Get-Date
            Request-SimCaddyShotCheck 'Uneekor installer detected.' -RequireUneekorMedia
        }
        $script:StartedAt = Get-Date
        Set-ManagerStatus $(if ((Get-Date) -gt $script:UneekorUpdateSeenAt.AddMinutes(15)) { 'UNEEKOR UPDATE NEEDS ATTENTION' } else { 'UNEEKOR UPDATING' })
        return
    }
    $pastGrace = (Get-Date) -ge $script:StartedAt.AddSeconds([int]$script:Config.Watchdog.InitialGraceSeconds)
    if ($null -ne $script:UneekorUpdateSeenAt) {
        if (-not $pastGrace) { Set-ManagerStatus 'WAITING AFTER UNEEKOR UPDATE'; return }
        $script:UneekorUpdateSeenAt = $null
        Request-SimCaddyShotCheck 'Uneekor update finished.' -RequireUneekorMedia
    }

    Update-SimCaddyGenerations
    $identity = Get-StartupProcessIdentity
    if ($script:ConfirmedShotIdentity -and $identity -cne $script:ConfirmedShotIdentity) {
        $launcherChanged = $script:ConfirmedUneekorIdentity -and
            $script:ProcessStates['UneekorLauncher'] -ne $script:ConfirmedUneekorIdentity
        Request-SimCaddyShotCheck 'A simulator process changed after shot verification.' -RequireUneekorMedia:$launcherChanged
    }
    Update-SimCaddyTcpEvidence
    $gs = $script:AppObservations['GSPro']
    $launcher = $script:AppObservations['UneekorLauncher']
    $projectorReady = -not $gs -or $gs.State -eq 'Running' -or (Test-GSProProjectorReady $gs.App)

    if ($script:WindowHelperAvailable) {
        $repairId = [Native.WindowActions]::FindGSProConnectRepairDialog()
        if ($repairId -ne $script:GSProConnectRepairProcessId) {
            $script:GSProConnectRepairProcessId = $repairId
            if ($repairId) {
                Write-SimLog "GSPro Connect displayed Missing Critical Files (PID $repairId)." 'WARN'
                Start-SimCaddyDiagnosticCapture 'GSPro Connect repair dialog'
            }
        }
    }
    $decision = Get-NextRecoveryAction $projectorReady $pastGrace
    if ($decision -in 'Staff','GSProUnresponsive') {
        if ($script:UneekorPageProbeAvailable) { [Native.UneekorPageProbe]::AllowSelection = $false }
        $incident = "$decision/$($script:ProcessStates['GSPro'])/$($script:ProcessStates['GSPconnect'])"
        if ($incident -cne $script:ReportedIncident) {
            $script:ReportedIncident = $incident
            Write-SimLog "Recovery paused for $decision. A customer round cannot be ruled out." 'WARN'
            Start-SimCaddyDiagnosticCapture $decision
        }
        Set-ManagerStatus $(if ($decision -eq 'GSProUnresponsive') { 'GSPRO UNRESPONSIVE' } else { 'STAFF INTERVENTION' })
        return
    }
    $script:ReportedIncident = ''
    if ($script:DeferredGSProStartup -and $projectorReady) {
        $app = $script:DeferredGSProStartup
        $script:DeferredGSProStartup = $null
        $script:StartedAt = Get-Date
        Set-ManagerStatus 'STARTING'
        $null = Start-SimApp $app -SkipStartupDelay
        return
    }
    if ($decision -eq 'GSPro') { Invoke-GSProRecovery $gs.App; return }
    if ($decision -eq 'Projector') { Set-ManagerStatus 'WAITING FOR PROJECTOR'; return }
    if ($decision -eq 'Locked') { Set-ManagerStatus 'RECOVERY FAILED'; return }
    if ($decision -ne 'None') {
        $app = $script:AppObservations[$decision].App
        if ($decision -eq 'GSPconnect' -and $script:GSProConnectRepairProcessId) {
            Set-ManagerStatus 'STAFF INTERVENTION'
            return
        }
        Restart-ProtectedApp $app -SkipStartupDelay
        Set-ManagerStatus $(if ($script:RestartLocked[$decision]) { 'RECOVERY FAILED' } else { 'RECOVERING' })
        return
    }

    if ($script:GSProConnectRepairProcessId) { Set-ManagerStatus 'CHECK CONNECT REPAIR'; return }
    if ($launcher -and $launcher.State -eq 'Running') {
        $launcherProcessId = Update-UneekorLauncherWindow $launcher.App
        Update-UneekorTrayRecovery $launcherProcessId
        $page = Get-UneekorPageStatus $launcher.App
        if ($page -eq 'SignIn') {
            if (-not $script:UneekorShotPending) { Request-SimCaddyShotCheck 'Uneekor requires sign-in.' -RequireUneekorMedia }
            Set-ManagerStatus 'SIGN IN TO UNEEKOR'
            return
        }
    }
    if ($script:DeferredGSProStartup) { Set-ManagerStatus 'WAITING FOR PROJECTOR'; return }

    if ($script:StartupShotPending -or $script:UneekorShotPending) {
        $waitingForPlay = $gs -and $gs.State -eq 'Running' -and $script:StartupShotPending -and
            (Get-ConfigValue $gs.App 'AutoPlayGSProDialog') -eq $true -and (Update-StartupPlayDialog $gs.App)
        if ($waitingForPlay) { Set-ManagerStatus 'WAITING FOR GSPRO PLAY'; return }
        if (-not $identity) { Set-ManagerStatus 'WAITING FOR SIMULATOR APPS'; return }
        if ($launcher -and (Test-CurrentStartupShot)) {
            Complete-ShotCheck 'Connect acknowledged a fresh shot. Monitoring continues. Display in GSPro is unverified.'
        } else {
            Set-ManagerStatus $(if ($script:UneekorShotPending) { 'VERIFY UNEEKOR DATA' } else { 'CONFIRM STARTUP SHOT' })
            return
        }
    }
    if (($gs -and !$gs.GameWindow) -or $script:PortOwnerWarning -or @($script:AppObservations.Values | Where-Object {
        $_.App.Required -and ($_.State -ne 'Running' -or $_.Responding -eq $false)
    }).Count) {
        Set-ManagerStatus 'DEGRADED'
        return
    }
    foreach ($app in $script:Config.Applications) {
        if ($app.ProcessName -ne 'GSPro') { Hide-AppWindow $app }
    }
    Set-ManagerStatus (Get-SimCaddyReadiness $script:ShotEvidence $script:ConnectionEvidence)
}


function New-CaddyDialog([string]$Title, [int]$Height) {
    $dialog = [Windows.Forms.Form]::new()
    $dialog.Text = $Title
    $dialog.AutoScaleMode = 'None'
    $dialog.ClientSize = [Drawing.Size]::new((Get-CaddyPixels 516), (Get-CaddyPixels $Height))
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.ShowInTaskbar = $false
    $dialog.Font = $script:Form.Font
    $dialog.BackColor = $script:Theme.Canvas
    $dialog.ForeColor = $script:Theme.Text
    return $dialog
}

function Show-CaddyStaffPrompt([string]$Title, [string]$Message, [string]$Action, [switch]$Warning) {
    $dialog = New-CaddyDialog $Title 172
    try {
        $body = New-CaddyTable
        $body.Padding = [Windows.Forms.Padding]::new((Get-CaddyPixels 18))
        $dialog.Controls.Add($body)
        Add-CaddyRow $body 28 @((New-CaddyLabel $Title 13 -Bold))
        $detail = New-CaddyLabel $Message 10
        $detail.TextAlign = 'TopLeft'
        if ($Warning) { $detail.ForeColor = $script:Theme.Warning }
        Add-CaddyRow $body 61 @($detail)
        Add-CaddyRow $body 7
        $choices = New-CaddyTable @(49,23,3,25)
        $dismiss = New-CaddyButton $(if ($Action) { 'Cancel' } else { 'OK' })
        $dismiss.DialogResult = 'Cancel'
        if ($Action) {
            $continue = New-CaddyButton $Action
            $continue.DialogResult = 'OK'
            Add-CaddyRow $choices -1 @((New-CaddyLabel ''), $dismiss, (New-CaddyLabel ''), $continue)
        } else {
            Add-CaddyRow $choices -1 @((New-CaddyLabel ''), (New-CaddyLabel ''), (New-CaddyLabel ''), $dismiss)
        }
        Add-CaddyRow $body 36 @($choices)
        $dialog.CancelButton = $dismiss
        $dialog.AcceptButton = $dismiss
        $dialog.ActiveControl = $dismiss
        return ($dialog.ShowDialog($script:Form) -eq 'OK')
    } finally { $dialog.Dispose() }
}

function Confirm-StaffAction {
    param([string]$Action)
    $message = "${Action}? This control is intended for staff."
    return Show-CaddyStaffPrompt 'Confirm staff action' $message 'Continue'
}

function Confirm-SimCaddyDisruptiveAction {
    param([string]$Action)
    if (-not $script:MaintenanceMode) {
        Write-SimLog 'Blocked because Maintenance Mode is off.' -Source Staff -Reason $Action
        Show-CaddyStaffPrompt 'Maintenance Mode required' 'Enable Maintenance Mode on Overview before continuing.' -Warning | Out-Null
        return $false
    }
    $confirmed = Confirm-StaffAction "$Action only after confirming no customer round is in progress and any round has been ended or saved in GSPro"
    if (-not $confirmed) { Write-SimLog 'Cancelled.' -Source Staff -Reason $Action }
    return $confirmed
}

function Confirm-StartupShot {
    if ($script:MaintenanceMode -or -not ($script:StartupShotPending -or $script:UneekorShotPending -or $script:ShotEvidence -eq 'Acknowledged')) { return }
    Invoke-Watchdog
    if (-not $script:ConfirmShotButton.Enabled) { return }
    $identity = Get-StartupProcessIdentity
    if (-not $identity) { return }
    $epoch = $script:StartupShotNotBeforeUtc
    $action = if ($script:UneekorShotPending) { 'Confirm the test shot and its Uneekor data appeared in GSPro and start monitoring' }
    else { 'Confirm the test shot appeared in GSPro and start monitoring' }
    if (-not (Confirm-StaffAction $action)) {
        Write-SimLog 'Cancelled.' -Source Staff -Reason 'Confirm Shot'
        return
    }
    Invoke-Watchdog
    if ($epoch -ne $script:StartupShotNotBeforeUtc -or -not $script:ConfirmShotButton.Enabled -or (Get-StartupProcessIdentity) -ne $identity) {
        Write-SimLog 'Simulator startup state changed during confirmation. Confirm a new test shot in the current session.' 'WARN'
        return
    }
    Complete-ShotCheck 'Staff confirmed GSPro displayed and processed the shot.' -StaffConfirmed
    Invoke-Watchdog
}

function Confirm-SimCaddyAppClose {
    param([switch]$Restart)
    $reason = if ($Restart) { 'Restart Software' } else { 'Safe Shutdown' }
    if (-not $script:MaintenanceMode) {
        Write-SimLog 'Blocked because Maintenance Mode is off.' -Source Staff -Reason $reason
        Show-CaddyStaffPrompt 'Maintenance Mode required' "Enable Maintenance Mode on Overview before using $reason." -Warning | Out-Null
        return $false
    }

    $title = if ($Restart) { 'Restart simulator software?' } else { 'Shut down simulator?' }
    $dialog = New-CaddyDialog $title 218
    try {
        $body = New-CaddyTable
        $body.Padding = [Windows.Forms.Padding]::new((Get-CaddyPixels 18))
        $dialog.Controls.Add($body)
        $message = if ($Restart) { 'This will close and reopen GSPro, Uneekor, and supporting simulator apps.' }
            elseif ($script:Config.Shutdown.PowerOffWindows) { 'This will close GSPro, Uneekor, and supporting simulator apps. Windows will then power off.' }
            else { 'This will close GSPro, Uneekor, and supporting simulator apps. Windows will remain on.' }
        Add-CaddyRow $body 50 @((New-CaddyLabel $message 11))
        $warning = New-CaddyLabel 'An active round or unsaved progress may be lost. Treat an unknown round as active.' 10 -Bold
        $warning.ForeColor = $script:Theme.Warning
        Add-CaddyRow $body 44 @($warning)
        $verified = [Windows.Forms.CheckBox]::new()
        $verified.Text = 'I verified that no round is active and progress is saved.'
        $verified.Dock = 'Fill'
        $verified.Margin = [Windows.Forms.Padding]::new(0)
        Add-CaddyRow $body 35 @($verified)
        Add-CaddyRow $body 8
        $choices = New-CaddyTable @(31,22,3,44)
        $cancel = New-CaddyButton 'Cancel'
        $cancel.DialogResult = 'Cancel'
        $confirmLabel = if ($Restart) { 'Restart Applications' } else { 'Shut Down Applications' }
        $confirm = New-CaddyButton $confirmLabel -Danger
        $confirm.Enabled = $false
        $confirm.DialogResult = 'OK'
        $verified.Tag = $confirm
        $verified.Add_CheckedChanged({ param($sender) $sender.Tag.Enabled = $sender.Checked })
        Add-CaddyRow $choices -1 @((New-CaddyLabel ''), $cancel, (New-CaddyLabel ''), $confirm)
        Add-CaddyRow $body 39 @($choices)
        $dialog.CancelButton = $cancel
        $dialog.AcceptButton = $cancel
        $dialog.ActiveControl = $cancel
        $approved = $dialog.ShowDialog($script:Form) -eq 'OK' -and $verified.Checked
        if (-not $approved) { Write-SimLog 'Cancelled.' -Source Staff -Reason $reason }
        return $approved
    } finally { $dialog.Dispose() }
}

function Invoke-SafeShutdown {
    if ($script:RecoveryCycleActive -or $script:ShuttingDown) { return }
    if (-not (Confirm-SimCaddyAppClose)) { return }
    if (-not (Save-SimCaddyDiagnostics 'Before staff shutdown')) {
        Write-SimLog 'Cancelled after diagnostic capture was unavailable.' -Source Staff -Reason 'Safe Shutdown'
        return
    }
    $script:ShuttingDown = $true
    $script:MaintenanceMode = $true
    $script:WatchdogTimer.Stop()
    Set-ManagerStatus 'SHUTTING DOWN'
    $script:Form.Refresh()
    Write-SimLog 'Staff verified the round was saved or ended. Closing configured applications.' -Source Staff -Reason 'Safe Shutdown'
    foreach ($app in @($script:Config.Applications)[-1..-($script:Config.Applications.Count)]) {
        Stop-SimApp $app -StaffConfirmed
    }
    $remaining = @($script:Config.Applications | Where-Object { Test-AppRunning $_ } | ForEach-Object { $_.DisplayName })
    $remainingDescription = if ($remaining.Count) { $remaining -join ', ' } else { 'None' }
    $level = if ($remaining.Count) { 'WARN' } else { 'INFO' }
    Write-SimLog "Shutdown sequence complete. Configured applications still running: $remainingDescription" $level -Source Staff -Reason 'Safe Shutdown'
    if ($script:Config.Shutdown.PowerOffWindows -and -not $remaining.Count -and
        -not (Get-Process -Name 'GSPro' -ErrorAction SilentlyContinue)) {
        Stop-Computer
    } else {
        if ($remaining.Count) {
            Show-CaddyStaffPrompt 'Some apps are still running' "$remainingDescription. Windows remains on." -Warning | Out-Null
        }
        $script:Form.Close()
    }
}

# Prevent two managers from running at once.
$createdNew = $false
$script:Mutex = [Threading.Mutex]::new($true, 'Global\CarolinaIndoorGolfSimulatorManager', [ref]$createdNew)
if (-not $createdNew) {
    [Windows.Forms.MessageBox]::Show("$applicationName is already running.", $applicationTitle) | Out-Null
    exit 0
}

if ($script:WindowHelperAvailable) {
    try {
        $appId = if ($SimCaddyVersion) { 'CarolinaIndoorGolf.SimCaddy' } else { 'CarolinaIndoorGolf.SimulatorManager' }
        $result = [Native.WindowActions]::SetCurrentProcessExplicitAppUserModelID($appId)
        if ($result -ne 0) { throw "Taskbar application ID returned HRESULT $result." }
    } catch { Write-SimLog "Could not set the taskbar application ID: $($_.Exception.Message)" 'WARN' }
}

$script:Theme = @{
    Canvas = [Drawing.ColorTranslator]::FromHtml('#151B23')
    Border = [Drawing.ColorTranslator]::FromHtml('#343E4A')
    Text = [Drawing.ColorTranslator]::FromHtml('#E5EBF3')
    Muted = [Drawing.ColorTranslator]::FromHtml('#A8B7C9')
    Inactive = [Drawing.ColorTranslator]::FromHtml('#8796A7')
    Accent = [Drawing.ColorTranslator]::FromHtml('#35D7AA')
    Warning = [Drawing.ColorTranslator]::FromHtml('#FFC43B')
    Danger = [Drawing.ColorTranslator]::FromHtml('#FFAAA9')
    Button = [Drawing.ColorTranslator]::FromHtml('#26313D')
    Hover = [Drawing.ColorTranslator]::FromHtml('#344357')
    Stop = [Drawing.ColorTranslator]::FromHtml('#975859')
}
$script:ManagerScale = [SimCaddy.DesktopMetrics]::GetDpiForSystem() / 96.0

function Get-CaddyPixels([double]$Logical) {
    [int][Math]::Round($Logical * $script:ManagerScale)
}

function New-CaddyLabel([string]$Text, [float]$Size = 10, [switch]$Muted, [switch]$Bold, [switch]$SingleLine) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.Dock = 'Fill'
    $label.Margin = [Windows.Forms.Padding]::new(0)
    $label.TextAlign = 'MiddleLeft'
    $label.UseMnemonic = $false
    $label.AutoEllipsis = [bool]$SingleLine
    $fontName = if ($Bold) { 'Segoe UI Semibold' } else { 'Segoe UI' }
    $label.Font = [Drawing.Font]::new($fontName, $Size)
    if ($Muted) { $label.ForeColor = $script:Theme.Muted }
    return $label
}

function New-CaddyButton([string]$Text, [switch]$Flat, [switch]$Danger) {
    $button = [SimCaddy.StaffButton]::new()
    $button.Text = $Text
    $button.Dock = 'Fill'
    $button.Margin = [Windows.Forms.Padding]::new(0)
    $button.Font = [Drawing.Font]::new('Segoe UI Semibold', 10)
    $button.FlatStyle = 'Flat'
    $button.UseVisualStyleBackColor = $false
    $button.Rounded = -not $Flat
    $button.InactiveText = $script:Theme.Inactive
    $button.BackColor = if ($Flat -or $Danger) { $script:Theme.Canvas } else { $script:Theme.Button }
    $button.ForeColor = if ($Danger) { $script:Theme.Danger } else { $script:Theme.Text }
    $button.FlatAppearance.BorderColor = if ($Danger) { $script:Theme.Stop } else { $script:Theme.Border }
    $button.FlatAppearance.BorderSize = if ($Flat) { 0 } else { 1 }
    $button.FlatAppearance.MouseOverBackColor = $script:Theme.Hover
    return $button
}

function New-CaddyTable([int[]]$Columns = @(100), [switch]$Stack) {
    $table = [Windows.Forms.TableLayoutPanel]::new()
    $table.ColumnCount = $Columns.Count
    $table.Margin = [Windows.Forms.Padding]::new(0)
    $table.Dock = 'Fill'
    foreach ($width in $Columns) {
        $null = $table.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', $width))
    }
    if ($Stack) {
        $table.Dock = 'Top'
        $table.AutoSize = $true
        $table.AutoSizeMode = 'GrowAndShrink'
    }
    return $table
}

function Add-CaddyRow($Table, [int]$Height, [Windows.Forms.Control[]]$Controls = @()) {
    $row = $Table.RowCount
    $Table.RowCount++
    $style = if ($Height -eq -1) { [Windows.Forms.RowStyle]::new('Percent', 100) }
        else { [Windows.Forms.RowStyle]::new('Absolute', (Get-CaddyPixels $Height)) }
    $null = $Table.RowStyles.Add($style)
    for ($column = 0; $column -lt $Controls.Count; $column++) {
        $Table.Controls.Add($Controls[$column], $column, $row)
    }
}

function Add-CaddyDivider($Table) {
    $line = [Windows.Forms.Panel]::new()
    $line.Dock = 'Fill'
    $line.Margin = [Windows.Forms.Padding]::new(0)
    $line.BackColor = $script:Theme.Border
    Add-CaddyRow $Table 1 @($line)
}

function New-CaddyScrollFrame([Windows.Forms.Control]$Control) {
    $frame = [SimCaddy.DarkScrollFrame]::new($Control, $script:Theme.Button, $script:Theme.Inactive, $script:Theme.Accent)
    $frame.Dock = 'Fill'
    $frame.Margin = [Windows.Forms.Padding]::new(0)
    return $frame
}

function Show-CaddyExpandedSection($Section) {
    $header = $Section.Header
    $header.Parent.PerformLayout()
    $viewport = $header.Parent
    while ($viewport -and -not ($viewport -is [Windows.Forms.ScrollableControl] -and $viewport.AutoScroll)) {
        $viewport = $viewport.Parent
    }
    if (-not $viewport) { return }
    $viewport.PerformLayout()
    if (-not $viewport.VerticalScroll.Visible) { return }
    $top = $viewport.PointToClient($header.PointToScreen([Drawing.Point]::Empty)).Y
    $bodyBottom = [Drawing.Point]::new(0, $Section.Body.Height)
    $bottom = $viewport.PointToClient($Section.Body.PointToScreen($bodyBottom)).Y
    # When the complete section won't fit, align its header with the top of the viewport.
    $offset = [Math]::Min($top, [Math]::Max(0, $bottom - $viewport.ClientSize.Height))
    if ($offset -ne 0) {
        $position = $viewport.AutoScrollPosition
        $viewport.AutoScrollPosition = [Drawing.Point]::new(-$position.X, [Math]::Max(0, $offset - $position.Y))
    }
}

function Add-CaddySection($Page, [string]$Name, $Content, [int]$Height) {
    $header = New-CaddyButton $Name -Flat
    $header.TextAlign = 'MiddleLeft'
    $header.Rounded = $true
    $header.Chevron = $true
    $header.TabStop = $true
    $header.AccessibleName = $Name
    Add-CaddyDivider $Page
    Add-CaddyRow $Page 37 @($header)
    $bodyIndex = $Page.RowCount
    Add-CaddyRow $Page 0 @($Content)
    $section = @{ Header = $header; Name = $Name; Body = $Content; Height = (Get-CaddyPixels $Height)
        Style = $Page.RowStyles[$bodyIndex]; Open = $false }
    $header.Tag = $section
    $header.Add_Click({
        param($sender)
        Set-CaddySection $sender.Tag (-not $sender.Tag.Open)
        if ($script:SelectedPage -eq 'Diagnostics') { Update-SimCaddyDiagnostics }
        if ($script:SelectedPage -eq 'Performance') { Update-SimCaddyPerformanceView }
        if ($sender.Tag.Open) { Show-CaddyExpandedSection $sender.Tag }
    })
    Set-CaddySection $section $false
    return $section
}

function Set-CaddySection($Section, [bool]$Open) {
    $Section.Open = $Open
    $Section.Header.Expanded = $Open
    $Section.Header.Invalidate()
    $Section.Header.AccessibleDescription = if ($Open) { 'Expanded' } else { 'Collapsed' }
    $Section.Style.Height = if ($Open) { $Section.Height } else { 0 }
    $Section.Body.Visible = $Open
}

$script:Form = [Windows.Forms.Form]::new()
$script:Form.Text = $applicationTitle
$script:Form.Size = [Drawing.Size]::new((Get-CaddyPixels 760), (Get-CaddyPixels 530))
$script:Form.MinimumSize = [Drawing.Size]::new((Get-CaddyPixels 650), (Get-CaddyPixels 340))
$script:Form.StartPosition = 'CenterScreen'
$script:Form.AutoScaleMode = 'None'
$script:Form.Font = [Drawing.Font]::new('Segoe UI', 10)
$script:Form.BackColor = $script:Theme.Canvas
$script:Form.ForeColor = $script:Theme.Text
$script:ManagerRestoreState = [Windows.Forms.FormWindowState]::Normal
$managerIcon = $null
$managerBadge = $null
try {
    $managerIcon = [Drawing.Icon]::new((Join-Path $PSScriptRoot 'assets\SimulatorManager.ico'))
    $script:Form.Icon = $managerIcon
} catch { Write-SimLog "Could not load the $applicationName icon: $($_.Exception.Message)" 'WARN' }

$layout = New-CaddyTable
$layout.Padding = [Windows.Forms.Padding]::new((Get-CaddyPixels 23), 0, (Get-CaddyPixels 23), (Get-CaddyPixels 9))
$script:Form.Controls.Add($layout)

$brand = New-CaddyTable @(9, 47, 44)
$badge = [Windows.Forms.PictureBox]::new()
$badge.Dock = 'Fill'
$badge.SizeMode = 'Zoom'
$badge.Margin = [Windows.Forms.Padding]::new(0, (Get-CaddyPixels 9), (Get-CaddyPixels 9), (Get-CaddyPixels 6))
$badge.AccessibleName = 'Carolina Indoor Golf bird'
try {
    $sourceBadge = [Drawing.Image]::FromFile((Join-Path $PSScriptRoot 'assets\SimulatorManagerBadge.png'))
    try { $managerBadge = [Drawing.Bitmap]::new($sourceBadge) } finally { $sourceBadge.Dispose() }
    $badge.Image = $managerBadge
} catch { Write-SimLog "Could not load the Carolina Indoor Golf bird: $($_.Exception.Message)" 'WARN' }
$brandTitle = New-CaddyLabel 'Sim Caddy' 21 -Bold -SingleLine
$bayDisplay = if ($script:BayName) { $script:BayName } else { 'Bay not configured' }
$versionDisplay = if ($SimCaddyVersion) { $SimCaddyVersion } else { 'Development' }
$channelDisplay = if ($ReleaseChannel) { $ReleaseChannel } else { 'Local' }
$brandVersion = New-CaddyLabel "$versionDisplay · $channelDisplay · $bayDisplay" 9 -Muted -SingleLine
$brandVersion.TextAlign = 'MiddleRight'
Add-CaddyRow $brand -1 @($badge, $brandTitle, $brandVersion)
Add-CaddyRow $layout 56 @($brand)

$tabNames = @('Overview','Performance','Usage','Diagnostics','Settings')
$script:TabButtons = @{}
$script:TabLines = @{}
$script:Pages = @{}
$script:SelectedPage = ''
$navigation = New-CaddyTable @(20,20,20,20,20)
$pageHost = [Windows.Forms.Panel]::new()
$pageHost.Dock = 'Fill'
$pageHost.Margin = [Windows.Forms.Padding]::new(0)
$tabButtons = foreach ($name in $tabNames) {
    $button = New-CaddyButton $name -Flat
    $button.Tag = $name
    $button.Add_Click({ param($sender) Show-CaddyPage $sender.Tag })
    $script:TabButtons[$name] = $button
    $button
}
$tabLines = foreach ($name in $tabNames) {
    $line = [Windows.Forms.Panel]::new()
    $line.Dock = 'Fill'
    $line.Margin = [Windows.Forms.Padding]::new(0)
    $script:TabLines[$name] = $line
    $line
}
Add-CaddyRow $navigation 35 $tabButtons
Add-CaddyRow $navigation 3 $tabLines
Add-CaddyRow $layout 38 @($navigation)
Add-CaddyDivider $layout

$status = New-CaddyTable
$statusHeading = New-CaddyTable @(4,96)
$script:StatusDot = New-CaddyLabel '●' 9
$script:StateLabel = New-CaddyLabel '' 17 -Bold -SingleLine
$script:CompactStatusFont = [Drawing.Font]::new('Segoe UI Semibold', 11)
$script:FullStatusFont = $script:StateLabel.Font
Add-CaddyRow $statusHeading -1 @($script:StatusDot, $script:StateLabel)
Add-CaddyRow $status 42 @($statusHeading)
$script:StateDetail = New-CaddyLabel '' 11 -Muted
$script:StateDetail.TextAlign = 'TopLeft'
Add-CaddyRow $status 44 @($script:StateDetail)
$statusIndex = $layout.RowCount
Add-CaddyRow $layout 86 @($status)
Add-CaddyDivider $layout
Add-CaddyRow $layout -1 @($pageHost)
$script:MainLayout = $layout
$script:MainStatusRow = $layout.RowStyles[$statusIndex]
$script:StatusHeadingRow = $status.RowStyles[0]
$script:StatusDetailRow = $status.RowStyles[1]

$stacks = @{}
$script:PageFrames = @{}
foreach ($name in $tabNames) {
    $pane = [Windows.Forms.Panel]::new()
    $pane.Dock = 'Fill'
    $pane.AutoScroll = $name -ne 'Diagnostics'
    $pane.AccessibleName = "$name page"
    $frame = if ($pane.AutoScroll) { New-CaddyScrollFrame $pane } else { $pane }
    $frame.Visible = $false
    $pageHost.Controls.Add($frame)
    $script:PageFrames[$name] = $frame
    $script:Pages[$name] = $pane
    $stacks[$name] = New-CaddyTable -Stack
    $pane.Controls.Add($stacks[$name])
}

function Show-CaddyPage([string]$Name) {
    if ($script:SelectedPage -eq $Name) { return }
    $script:MainLayout.SuspendLayout()
    try {
        $script:SelectedPage = $Name
        $full = $Name -eq 'Overview'
        $script:MainStatusRow.Height = Get-CaddyPixels $(if ($full) { 86 } else { 35 })
        $script:StatusHeadingRow.Height = Get-CaddyPixels $(if ($full) { 42 } else { 35 })
        $script:StatusDetailRow.Height = Get-CaddyPixels $(if ($full) { 44 } else { 0 })
        $script:StateLabel.Font = if ($full) { $script:FullStatusFont } else { $script:CompactStatusFont }
        $script:StateDetail.Visible = $full
        foreach ($tab in $script:Pages.Keys) {
            $selected = $tab -eq $Name
            $script:PageFrames[$tab].Visible = $selected
            $script:TabButtons[$tab].AccessibleDescription = if ($selected) { 'Selected' } else { '' }
            $script:TabButtons[$tab].ForeColor = if ($selected) { $script:Theme.Accent } else { $script:Theme.Muted }
            $script:TabLines[$tab].BackColor = if ($selected) { $script:Theme.Accent } else { $script:Theme.Canvas }
        }
    } finally { $script:MainLayout.ResumeLayout($true) }
    switch ($Name) {
        'Performance' { Update-SimCaddyPerformanceView }
        'Diagnostics' { Update-SimCaddyDiagnostics }
        'Settings' { Update-SimCaddyUpdateControls }
    }
}

$script:CoreAppNames = [ordered]@{
    UneekorLauncher = 'Uneekor Launcher'
    GSPconnect = 'Uneekor Connect'
    GSPro = 'GSPro'
}
$overview = $stacks.Overview
$script:OverviewAppLabels = @{}
$processList = New-CaddyTable @(45,55)
foreach ($key in $script:CoreAppNames.Keys) {
    $appName = New-CaddyLabel $script:CoreAppNames[$key] 11
    $state = New-CaddyLabel 'Checking…' 11 -Muted -SingleLine
    $state.TextAlign = 'MiddleRight'
    Add-CaddyRow $processList 31 @($appName, $state)
    $script:OverviewAppLabels[$key] = $state
}
Add-CaddyRow $overview 7
Add-CaddyRow $overview 93 @($processList)
Add-CaddyRow $overview 6
Add-CaddyDivider $overview
$script:LatestCaption = New-CaddyLabel 'Latest activity' 9 -Muted
$script:LatestLabel = New-CaddyLabel 'No activity recorded.' 10 -SingleLine
Add-CaddyRow $overview 25 @($script:LatestCaption)
Add-CaddyRow $overview 24 @($script:LatestLabel)
Add-CaddyRow $overview 9
$staff = New-CaddyTable @(49,2,49)
$script:ConfirmShotButton = New-CaddyButton 'Confirm Shot'
$script:ConfirmShotButton.AccessibleDescription = 'Use only after seeing the shot in GSPro.'
$script:ConfirmShotButton.Add_Click({ Confirm-StartupShot })
$maintenanceButton = New-CaddyButton 'Maintenance Mode'
$maintenanceButton.Add_Click({ Switch-SimCaddyMaintenance })
Add-CaddyRow $staff -1 @($script:ConfirmShotButton, (New-CaddyLabel ''), $maintenanceButton)
Add-CaddyRow $overview 42 @($staff)
Add-CaddyRow $overview 12
Add-CaddyDivider $overview
Add-CaddyRow $overview 9
$footer = New-CaddyTable @(73,27)
$script:ShutdownButton = New-CaddyButton 'Safe Shutdown' -Danger
$script:ShutdownButton.AccessibleDescription = 'Requires Maintenance Mode and a saved or ended round.'
$script:ShutdownButton.Add_Click({ Invoke-SafeShutdown })
Add-CaddyRow $footer -1 @((New-CaddyLabel "Carolina Indoor Golf · $bayDisplay" 9 -Muted -SingleLine), $script:ShutdownButton)
Add-CaddyRow $overview 36 @($footer)

function Get-CaddyProcessLabel([string]$Key) {
    $observation = $script:AppObservations[$Key]
    if (-not $observation) {
        if ($Key -in $script:Config.Applications.ProcessName) { return 'Checking…' }
        return 'Not configured'
    }
    switch ($observation.State) {
        'Running' { 'Running' }
        'Missing' {
            if ($script:PendingStarts[$Key] -gt (Get-Date)) { 'Starting…' } else { 'Absent' }
        }
        'Duplicate' { 'Multiple processes' }
        default { 'Unverified' }
    }
}

function Get-CaddyLinkLabel {
    $owners = "$($script:ProcessStates['GSPro'])/$($script:ProcessStates['GSPconnect'])"
    if ($script:ConnectionGeneration -eq $owners -and
        [DateTime]::UtcNow -le $script:ConnectionSample.AddSeconds(15) -and
        (Get-CaddyProcessLabel 'GSPro') -eq 'Running' -and (Get-CaddyProcessLabel 'GSPconnect') -eq 'Running') {
        if ($script:ConnectionEvidence -eq 'Established') { return 'Link observed' }
        if ($script:ConnectionEvidence -eq 'Not observed') { return 'Link not observed' }
    }
    return 'Link unverified'
}

function Update-SimCaddyOverview {
    foreach ($name in $script:CoreAppNames.Keys) {
        $process = Get-CaddyProcessLabel $name
        if ($name -eq 'GSPconnect' -and $process -eq 'Running') { $process += ' · ' + (Get-CaddyLinkLabel).ToLowerInvariant() }
        $script:OverviewAppLabels[$name].Text = $process
    }
    if ($script:LatestActivity) {
        $script:LatestCaption.Text = 'Latest activity · ' + $script:LatestActivity.Time.ToString('HH:mm:ss')
        $script:LatestLabel.Text = $script:LatestActivity.Outcome
    }
}

function Show-ManagerWindow {
    $restoreState = $script:ManagerRestoreState
    $script:Form.Show()
    $script:Form.WindowState = $restoreState
    $script:Form.Activate()
}

$managerTrayMenu = [Windows.Forms.ContextMenuStrip]::new()
$openManagerItem = $managerTrayMenu.Items.Add("Open $applicationName")
if ($UpdateWorkerPath) {
    $checkUpdatesItem = $managerTrayMenu.Items.Add('Check for Updates')
    $checkUpdatesItem.Add_Click({ Show-ManagerWindow; Show-CaddyPage Settings; Start-SimCaddyUpdateCheck })
    $downloadUpdateItem = $managerTrayMenu.Items.Add('Download Update')
    $downloadUpdateItem.Enabled = $false
    $downloadUpdateItem.Add_Click({
        Show-ManagerWindow
        Show-CaddyPage Settings
        if ($script:AvailableUpdateDigest) { Start-SimCaddyUpdateCheck -DownloadDigest $script:AvailableUpdateDigest }
    })
}
$exitForUpdateItem = $managerTrayMenu.Items.Add("Exit for $applicationName maintenance")
$exitForUpdateItem.Add_Click({
    if (-not $script:MaintenanceMode) {
        Write-SimLog 'Blocked because Maintenance Mode is off.' -Source Staff -Reason 'Exit for maintenance'
        Show-CaddyStaffPrompt 'Maintenance Mode required' 'Enable Maintenance Mode on Overview before exiting the controller.' -Warning | Out-Null
        return
    }
    Write-SimLog 'Exited the controller for maintenance.' -Source Staff -Reason 'Exit for maintenance'
    $script:ShuttingDown = $true
    $script:Form.Close()
})
$openManagerItem.Add_Click({ Show-ManagerWindow })
$script:ManagerTrayIcon = [Windows.Forms.NotifyIcon]::new()
$script:ManagerTrayIcon.Icon = if ($managerIcon) { $managerIcon } else { [Drawing.SystemIcons]::Application }
$script:ManagerTrayIcon.Text = $applicationTitle
$script:ManagerTrayIcon.ContextMenuStrip = $managerTrayMenu
$script:ManagerTrayIcon.Add_MouseClick({
    param($sender, $eventArgs)
    if ($eventArgs.Button -eq 'Left') { Show-ManagerWindow }
})
$script:ManagerTrayIcon.Add_BalloonTipClicked({ Show-ManagerWindow })

$performance = $stacks.Performance
$script:PerformanceApps = @($script:Config.Applications | Sort-Object @{ Expression = { $_.ProcessName -ne 'GSPro' } }, DisplayName)
$script:MemorySamples = [Collections.Generic.Queue[object]]::new()
$script:MemoryPeak = @{ Physical = 0L; Commit = 0L }
$script:ProcessMemory = @{}
$script:SampledMemory = $null
$script:MemorySampleAttempted = $false

function Get-CaddyMemoryRatio([double]$Used, [double]$Capacity) {
    if ($Capacity -le 0) { return 0.0 }
    return [Math]::Min(1.0, [Math]::Max(0.0, $Used / $Capacity))
}

function New-CaddyMemoryHeading([string]$Title, [int]$Height, [string[]]$Help = @(), [switch]$Right) {
    $label = New-CaddyLabel $Title 9 -Muted
    if (-not $Help.Count) { return $label }
    $heading = [Windows.Forms.FlowLayoutPanel]::new()
    $heading.Dock = 'Fill'
    $heading.Margin = [Windows.Forms.Padding]::new(0)
    $heading.WrapContents = $false
    if ($Right) { $heading.FlowDirection = 'RightToLeft' }
    $label.AutoSize = $true
    $label.Dock = 'None'
    $label.Margin = [Windows.Forms.Padding]::new(0, (Get-CaddyPixels (($Height - 16) / 2)), 0, 0)

    $info = New-CaddyButton '' -Flat
    $info.InfoIcon = $true
    $info.Dock = 'None'
    $info.Size = [Drawing.Size]::new((Get-CaddyPixels 25), (Get-CaddyPixels $Height))
    $info.ForeColor = $script:Theme.Muted
    $info.AccessibleName = "About $Title"
    $info.AccessibleDescription = $Help -join ' '
    $info.Add_Click({
        param($sender)
        $open = $script:MemoryInfoTitle.Text -ne $sender.AccessibleName
        $script:MemoryInfoTitle.Text = if ($open) { $sender.AccessibleName } else { '' }
        $script:MemoryInfoText.Text = if ($open) { $sender.AccessibleDescription } else { '' }
        $script:MemoryInfoRow.Height = Get-CaddyPixels $(if ($open) { 70 } else { 0 })
        $script:MemoryInfoPanel.Visible = $open
    })
    if ($Right) { $heading.Controls.AddRange(@($info, $label)) }
    else { $heading.Controls.AddRange(@($label, $info)) }
    return $heading
}

function New-CaddyMemoryMeter([string]$Title, [string]$AccessibleName, [string[]]$Help = @()) {
    $table = New-CaddyTable
    $value = New-CaddyLabel 'Unavailable' 18 -Bold -SingleLine
    $detail = New-CaddyLabel '' 9 -Muted -SingleLine
    $meter = [Windows.Forms.Panel]::new()
    $meter.Dock = 'Fill'
    $meter.Margin = [Windows.Forms.Padding]::new(0)
    $meter.BackColor = $script:Theme.Border
    $meter.AccessibleName = $AccessibleName
    $meter.Tag = @{ Fraction = 0.0; Color = $script:Theme.Accent }
    $meter.Add_Paint({
        param($sender, $eventArgs)
        $width = [int][Math]::Round($sender.ClientSize.Width * $sender.Tag.Fraction)
        if ($width -le 0) { return }
        $brush = [Drawing.SolidBrush]::new($sender.Tag.Color)
        try { $eventArgs.Graphics.FillRectangle($brush, 0, 0, $width, $sender.ClientSize.Height) }
        finally { $brush.Dispose() }
    })
    Add-CaddyRow $table 24 @((New-CaddyMemoryHeading $Title 24 $Help))
    Add-CaddyRow $table 32 @($value)
    Add-CaddyRow $table 20 @($detail)
    Add-CaddyRow $table 5 @($meter)
    return @{ Table = $table; Value = $value; Detail = $detail; Meter = $meter }
}

function Set-CaddyMemoryMeter($Card, [string]$Value, [string]$Detail, [double]$Fraction, [bool]$Advisory) {
    $Card.Value.Text = $Value
    $Card.Detail.Text = $Detail
    $color = if ($Advisory) { $script:Theme.Warning } else { $script:Theme.Text }
    $Card.Value.ForeColor = $color
    $Card.Meter.Tag = @{
        Fraction = $Fraction
        Color = if ($Advisory) { $color } else { $script:Theme.Accent }
    }
    $Card.Meter.Invalidate()
}

$script:PhysicalMemory = New-CaddyMemoryMeter 'RAM available' 'Fraction of physical RAM in use'
$script:CommitMemory = New-CaddyMemoryMeter 'System commit' 'Fraction of the commit limit in use' @(
    'Memory Windows has promised to apps and the system.'
    'Windows backs that promise with RAM or the pagefile.'
    'Near the limit, apps can have trouble getting more memory.'
)
$systemMemory = New-CaddyTable @(48,4,48)
Add-CaddyRow $systemMemory 81 @($script:PhysicalMemory.Table, (New-CaddyLabel ''), $script:CommitMemory.Table)
Add-CaddyRow $performance 8
Add-CaddyRow $performance 81 @($systemMemory)
$script:PerformanceAdvisory = New-CaddyLabel '' 9 -Muted
$advisoryIndex = $performance.RowCount
Add-CaddyRow $performance 0 @($script:PerformanceAdvisory)
$script:PerformanceAdvisoryRow = $performance.RowStyles[$advisoryIndex]
Add-CaddyRow $performance 8
$script:MemoryInfoPanel = New-CaddyTable
$script:MemoryInfoPanel.BackColor = $script:Theme.Button
$script:MemoryInfoPanel.Padding = [Windows.Forms.Padding]::new((Get-CaddyPixels 9), 0, (Get-CaddyPixels 9), 0)
$script:MemoryInfoTitle = New-CaddyLabel '' 9 -Bold
$script:MemoryInfoText = New-CaddyLabel '' 9
$script:MemoryInfoText.TextAlign = 'TopLeft'
Add-CaddyRow $script:MemoryInfoPanel 21 @($script:MemoryInfoTitle)
Add-CaddyRow $script:MemoryInfoPanel -1 @($script:MemoryInfoText)
$infoIndex = $performance.RowCount
Add-CaddyRow $performance 0 @($script:MemoryInfoPanel)
$script:MemoryInfoRow = $performance.RowStyles[$infoIndex]
$script:MemoryInfoPanel.Visible = $false
Add-CaddyDivider $performance

$memoryByApp = New-CaddyTable @(50,25,25)
$memoryPeaks = New-CaddyTable @(50,25,25)
$privateHeading = New-CaddyMemoryHeading 'Private bytes' 28 @(
    'Memory committed to one app for its own use.'
    'Some of it may be backed by the pagefile.'
) -Right
$workingHeading = New-CaddyMemoryHeading 'Working set' 28 @(
    'Memory the app is using in physical RAM right now.'
    'It can include memory shared with other apps.'
) -Right
$privatePeakHeading = New-CaddyLabel 'Peak private bytes' 9 -Muted
$workingPeakHeading = New-CaddyLabel 'Peak working set' 9 -Muted
foreach ($heading in $privatePeakHeading,$workingPeakHeading) {
    $heading.TextAlign = 'MiddleRight'
}
Add-CaddyRow $memoryByApp 28 @((New-CaddyLabel 'App memory' 10 -Bold), $privateHeading, $workingHeading)
Add-CaddyRow $memoryPeaks 25 @((New-CaddyLabel 'App' 9 -Muted), $privatePeakHeading, $workingPeakHeading)
foreach ($app in $script:PerformanceApps) {
    $name = $app.ProcessName
    $display = if ($script:CoreAppNames.Contains($name)) { $script:CoreAppNames[$name] } else { $app.DisplayName }
    $values = @(foreach ($column in 1..4) {
        $label = New-CaddyLabel '' 10 -SingleLine
        $label.TextAlign = 'MiddleRight'
        $label
    })
    foreach ($value in $values[0],$values[1]) {
        $value.Padding = [Windows.Forms.Padding]::new(0, 0, (Get-CaddyPixels 25), 0)
    }
    Add-CaddyRow $memoryByApp 24 @((New-CaddyLabel $display 10 -SingleLine), $values[0], $values[1])
    Add-CaddyRow $memoryPeaks 24 @((New-CaddyLabel $display 9 -SingleLine), $values[2], $values[3])
    $script:ProcessMemory[$name] = @{ Labels = $values; Now = $null; PrivatePeak = $null; WorkingPeak = $null }
}
Add-CaddyRow $performance (28 + 24 * $script:PerformanceApps.Count) @($memoryByApp)
Add-CaddyRow $performance 5
$trendBody = New-CaddyTable
$trendChart = New-CaddyTable @(13,87)
$trendAxis = New-CaddyTable
$script:TrendHigh = New-CaddyLabel '' 9 -Muted -SingleLine
$script:TrendHigh.TextAlign = 'TopLeft'
$script:TrendLow = New-CaddyLabel '' 9 -Muted -SingleLine
$script:TrendLow.TextAlign = 'BottomLeft'
Add-CaddyRow $trendAxis -1 @($script:TrendHigh)
Add-CaddyRow $trendAxis -1 @($script:TrendLow)
$script:TrendPlot = [Windows.Forms.Panel]::new()
$script:TrendPlot.Dock = 'Fill'
$script:TrendPlot.Margin = [Windows.Forms.Padding]::new(0)
$script:TrendPlot.AccessibleName = 'RAM used over time'
$script:TrendMessage = New-CaddyLabel 'Collecting RAM samples…' 9 -Muted
$script:TrendPlot.Controls.Add($script:TrendMessage)
$script:RamTrend = $null
$script:TrendPlot.Add_Paint({
    param($sender, $eventArgs)
    $trend = $script:RamTrend
    if (-not $trend) { return }
    $graphics = $eventArgs.Graphics
    $width = $sender.ClientSize.Width - 1
    $height = $sender.ClientSize.Height - 1
    if ($width -lt 1 -or $height -lt 1) { return }
    $grid = [Drawing.Pen]::new($script:Theme.Border)
    $line = [Drawing.Pen]::new($script:Theme.Accent, (Get-CaddyPixels 2))
    try {
        foreach ($fraction in 0,0.5,1) {
            $y = [single]($height * $fraction)
            $graphics.DrawLine($grid, 0.0, $y, [single]$width, $y)
        }
        $graphics.SmoothingMode = 'AntiAlias'
        $previous = $null
        foreach ($sample in $trend.Samples) {
            $x = [single]($width * ($sample.Time - $trend.Start).TotalSeconds / $trend.Seconds)
            $y = [single]($height * ($trend.High - $sample.Used) / ($trend.High - $trend.Low))
            $point = [Drawing.PointF]::new($x, $y)
            if ($previous -and ($sample.Time - $previous.Time).TotalSeconds -le 20) {
                $graphics.DrawLine($line, $previous.Point, $point)
            }
            $graphics.DrawRectangle($line, $point.X, $point.Y, [single]1, [single]1)
            $previous = @{ Time = $sample.Time; Point = $point }
        }
    } finally { $grid.Dispose(); $line.Dispose() }
})
Add-CaddyRow $trendChart 86 @($trendAxis, $script:TrendPlot)
Add-CaddyRow $trendBody 86 @($trendChart)
$trendTimes = New-CaddyTable @(13,43,44)
$script:TrendStart = New-CaddyLabel '' 9 -Muted -SingleLine
$script:TrendEnd = New-CaddyLabel '' 9 -Muted -SingleLine
$script:TrendEnd.TextAlign = 'MiddleRight'
Add-CaddyRow $trendTimes 22 @((New-CaddyLabel ''), $script:TrendStart, $script:TrendEnd)
Add-CaddyRow $trendBody 22 @($trendTimes)
$script:TrendSection = Add-CaddySection $performance 'RAM used over time' $trendBody 113

$peakDetails = New-CaddyTable
$script:MemorySessionPeaks = New-CaddyLabel '' 9 -Muted
Add-CaddyRow $peakDetails 30 @($script:MemorySessionPeaks)
Add-CaddyRow $peakDetails (25 + 24 * $script:PerformanceApps.Count) @($memoryPeaks)
$null = Add-CaddySection $performance 'Session peaks' $peakDetails (60 + 24 * $script:PerformanceApps.Count)

$secondary = New-CaddyTable -Stack
$script:PageFileMemory = New-CaddyLabel 'Pagefile · Unavailable' 9 -Muted
Add-CaddyRow $secondary 24 @($script:PageFileMemory)
Add-CaddyRow $secondary 24 @((New-CaddyLabel 'GPU memory · Unavailable' 9 -Muted))
Add-CaddyRow $secondary 24 @((New-CaddyLabel 'Temperatures · Unavailable' 9 -Muted))
$script:SecondaryMetrics = Add-CaddySection $performance 'Pagefile, GPU memory and temperatures' $secondary 74

function Format-CaddyMemory($Bytes) {
    if ($null -eq $Bytes) { return 'Unavailable' }
    if ($Bytes -eq 0 -or $Bytes -ge 1GB) { return ('{0:0.0} GiB' -f ($Bytes / 1GB)) }
    return ('{0:0} MiB' -f ($Bytes / 1MB))
}

function Get-CaddyRamTrend {
    if ($script:MemorySamples.Count -lt 2) { return $null }
    $samples = $script:MemorySamples.ToArray()
    $start = $samples[0].Time
    $end = $samples[-1].Time
    $seconds = ($end - $start).TotalSeconds
    if ($seconds -lt 8) { return $null }
    $range = $samples | ForEach-Object { [double]$_.Used } | Measure-Object -Minimum -Maximum
    # Round outward with padding so a steady reading is visible inside the chart.
    $low = [Math]::Max(0.0, [Math]::Floor(($range.Minimum - 256MB) / 1GB) * 1GB)
    $high = [Math]::Ceiling(($range.Maximum + 256MB) / 1GB) * 1GB
    return @{ Samples = $samples; Start = $start; End = $end; Seconds = $seconds; Low = $low; High = $high }
}

function Update-CaddyRamTrendView {
    if (-not $script:TrendSection.Open) { return }
    $script:RamTrend = Get-CaddyRamTrend
    $trend = $script:RamTrend
    $script:TrendMessage.Visible = -not $trend
    $script:TrendMessage.Text = if (-not $script:MemorySamples.Count -and $script:MemorySampleAttempted) {
        'RAM history unavailable.'
    } else { 'Collecting RAM samples…' }
    $script:TrendHigh.Text = ''
    $script:TrendLow.Text = ''
    $script:TrendStart.Text = ''
    $script:TrendEnd.Text = ''
    if ($trend) {
        $timeFormat = if ($trend.Seconds -lt 120) { 'HH:mm:ss' } else { 'HH:mm' }
        $script:TrendHigh.Text = Format-CaddyMemory $trend.High
        $script:TrendLow.Text = Format-CaddyMemory $trend.Low
        $script:TrendStart.Text = $trend.Start.ToLocalTime().ToString($timeFormat)
        $script:TrendEnd.Text = $trend.End.ToLocalTime().ToString($timeFormat)
    }
    $script:TrendPlot.Invalidate()
}

function Update-SimCaddyMemorySample {
    $script:MemorySampleAttempted = $true
    $oldest = [DateTime]::UtcNow.AddMinutes(-30)
    while ($script:MemorySamples.Count -and $script:MemorySamples.Peek().Time -lt $oldest) {
        $null = $script:MemorySamples.Dequeue()
    }
    $script:SampledMemory = try { ,([SimCaddy.DesktopMetrics]::ReadMemory()) } catch { $null }
    $memory = $script:SampledMemory
    if ($memory -and $memory[0] -gt 0 -and $memory[1] -le $memory[0] -and $memory[3] -gt 0) {
        $used = $memory[0] - $memory[1]
        $script:MemoryPeak.Physical = [Math]::Max($script:MemoryPeak.Physical, [long]$used)
        $script:MemoryPeak.Commit = [Math]::Max($script:MemoryPeak.Commit, [long]$memory[2])
        $script:MemorySamples.Enqueue(@{ Time = [DateTime]::UtcNow; Used = $used })
    } else { $script:SampledMemory = $null }
    foreach ($app in $script:PerformanceApps) {
        $row = $script:ProcessMemory[$app.ProcessName]
        $row.Now = $null
        try {
            $owned = @(Get-AppProcess $app)
            try {
                if ($owned.Count -ne 1) { continue }
                $process = $owned[0]
                $process.Refresh()
                $private = $process.PrivateMemorySize64
                $working = $process.WorkingSet64
                if ($process.HasExited -or $private -le 0 -or $working -le 0) { continue }
                $row.Now = @($private, $working)
                $row.PrivatePeak = [Math]::Max([long]$row.PrivatePeak, $private)
                $row.WorkingPeak = [Math]::Max([long]$row.WorkingPeak, $working)
            } finally { foreach ($process in $owned) { $process.Dispose() } }
        } catch { $row.Now = $null }
    }
    if ($script:SelectedPage -eq 'Performance' -and $script:Form.Visible) { Update-SimCaddyPerformanceView }
}

function Update-SimCaddyPerformanceView {
    $memory = $script:SampledMemory
    $warning = ''
    if ($memory) {
        $used = $memory[0] - $memory[1]
        $lowRam = $memory[1] -le ($memory[0] * 0.10)
        $highCommit = $memory[2] -ge ($memory[3] * 0.90)
        $ramDetail = "$(Format-CaddyMemory $used) used of $(Format-CaddyMemory $memory[0])"
        $commitDetail = "of $(Format-CaddyMemory $memory[3]) limit"
        $ramRatio = Get-CaddyMemoryRatio $used $memory[0]
        $commitRatio = Get-CaddyMemoryRatio $memory[2] $memory[3]
        Set-CaddyMemoryMeter $script:PhysicalMemory (Format-CaddyMemory $memory[1]) $ramDetail $ramRatio $lowRam
        Set-CaddyMemoryMeter $script:CommitMemory (Format-CaddyMemory $memory[2]) $commitDetail $commitRatio $highCommit
        $warning = (@(
            if ($lowRam) { 'Low available RAM.' }
            if ($highCommit) { 'System commit is near its limit.' }
        )) -join ' '
    } else {
        Set-CaddyMemoryMeter $script:PhysicalMemory 'Unavailable' '' 0.0 $false
        Set-CaddyMemoryMeter $script:CommitMemory 'Unavailable' '' 0.0 $false
    }
    $script:MemorySessionPeaks.Text = if ($script:MemorySamples.Count -or $script:MemoryPeak.Commit -gt 0) {
        "Peak RAM used: $(Format-CaddyMemory $script:MemoryPeak.Physical)     Peak system commit: $(Format-CaddyMemory $script:MemoryPeak.Commit)"
    } else { 'System peaks unavailable.' }
    $script:PerformanceAdvisory.Text = if ($warning) { "Advisory · $warning" } else { '' }
    $script:PerformanceAdvisory.ForeColor = $script:Theme.Warning
    $script:PerformanceAdvisoryRow.Height = Get-CaddyPixels $(if ($warning) { 25 } else { 0 })
    foreach ($row in $script:ProcessMemory.Values) {
        $row.Labels[0].Text = if ($row.Now) { Format-CaddyMemory $row.Now[0] } else { 'Unavailable' }
        $row.Labels[0].ForeColor = if ($row.Now) { $script:Theme.Text } else { $script:Theme.Muted }
        $row.Labels[1].Text = if ($row.Now) { Format-CaddyMemory $row.Now[1] } else { '' }
        $row.Labels[2].Text = Format-CaddyMemory $row.PrivatePeak
        $row.Labels[3].Text = if ($null -ne $row.WorkingPeak) { Format-CaddyMemory $row.WorkingPeak } else { '' }
    }
    Update-CaddyRamTrendView
    if ($script:SecondaryMetrics.Open) {
        $files = try { ,([SimCaddy.DesktopMetrics]::ReadPageFiles()) } catch { $null }
        $script:PageFileMemory.Text = if (-not $files) { 'Pagefile · Unavailable' }
            elseif ($files[1] -eq 0) { 'Pagefile · None allocated' }
            else { "Pagefile · $(Format-CaddyMemory $files[0]) in use of $(Format-CaddyMemory $files[1]) allocated" }
    }
}

$performanceTimer = [Windows.Forms.Timer]::new()
$performanceTimer.Interval = 1000
$performanceTimer.Add_Tick({
    param($sender)
    if ($sender.Interval -ne 10000) { $sender.Interval = 10000 }
    Update-SimCaddyMemorySample
})


$diagnostics = $stacks.Diagnostics
$diagnosticHeading = New-CaddyTable @(75,25)
$script:ToggleDiagnostics = New-CaddyButton 'Expand all'
$script:ToggleDiagnostics.Add_Click({
    $open = -not ($script:ActivitySection.Open -and $script:ConnectionSection.Open)
    Set-CaddySection $script:ActivitySection $open
    Set-CaddySection $script:ConnectionSection $open
    Update-SimCaddyDiagnostics
    if ($open) { Show-CaddyExpandedSection $script:ActivitySection }
})
Add-CaddyRow $diagnosticHeading -1 @((New-CaddyLabel 'Diagnostics' 13 -Bold), $script:ToggleDiagnostics)
Add-CaddyRow $diagnostics 8
Add-CaddyRow $diagnostics 32 @($diagnosticHeading)
Add-CaddyRow $diagnostics 7

$history = New-CaddyTable
$searchTools = New-CaddyTable @(18,43,3,36)
$script:ActivitySearch = [Windows.Forms.TextBox]::new()
$script:ActivitySearch.Dock = 'Fill'
$script:ActivitySearch.Margin = [Windows.Forms.Padding]::new(0, (Get-CaddyPixels 3), 0, 0)
$script:ActivitySearch.AccessibleName = 'Search activity'
$script:ActivitySearch.BackColor = $script:Theme.Button
$script:ActivitySearch.ForeColor = $script:Theme.Text
$script:ActivitySearch.Add_TextChanged({ Update-SimCaddyActivityView })
$script:ActivityFilters = [ordered]@{
    All = @{ Label = 'All events'; Detail = 'Controller activity and Windows event reports.' }
    Actions = @{ Label = 'Staff and system actions'; Detail = 'Startup, staff controls, updates, and automatic recovery actions.' }
    Issues = @{ Label = 'Warnings and errors'; Detail = 'Yellow warnings and red errors from the controller or Windows.' }
    Recovery = @{ Label = 'Recovery attempts'; Detail = 'Automatic reopen attempts, pauses, and restart limits.' }
    Windows = @{ Label = 'Windows event log'; Detail = 'Windows reports of simulator crashes, hangs, and unexpected shutdowns.' }
}
$script:ActivityFilterKey = 'All'
$script:ActivityFilter = New-CaddyButton $script:ActivityFilters.All.Label
$script:ActivityFilter.Chevron = $true
$script:ActivityFilter.TextAlign = 'MiddleLeft'
$script:ActivityFilter.Font = [Drawing.Font]::new('Segoe UI Semibold', 9)
$script:ActivityFilter.AccessibleName = 'Filter activity: All events'
$script:ActivityFilter.Margin = [Windows.Forms.Padding]::new(0, 0, 0, (Get-CaddyPixels 4))
$script:ActivityFilterMenu = [Windows.Forms.ContextMenuStrip]::new()
$script:ActivityFilterMenu.ShowImageMargin = $false
$script:ActivityFilterMenu.AccessibleName = 'Activity filters'
$script:ActivityFilterMenu.ForeColor = $script:Theme.Text
$script:ActivityFilterMenu.Renderer = [Windows.Forms.ToolStripProfessionalRenderer]::new(
    [SimCaddy.ActivityMenuColors]::new($script:Theme.Button, $script:Theme.Hover, $script:Theme.Border))
foreach ($key in $script:ActivityFilters.Keys) {
    $option = $script:ActivityFilters[$key]
    $item = $script:ActivityFilterMenu.Items.Add($option.Label)
    $item.Tag = $key
    $item.AccessibleDescription = $option.Detail
    $item.Padding = [Windows.Forms.Padding]::new((Get-CaddyPixels 6), (Get-CaddyPixels 3), (Get-CaddyPixels 6), (Get-CaddyPixels 3))
    $item.ForeColor = $script:Theme.Text
    $item.Add_Click({ param($sender) Set-SimCaddyActivityFilter $sender.Tag })
}
$script:ActivityFilter.Add_Click({
    param($sender)
    $script:ActivityFilterMenu.MinimumSize = [Drawing.Size]::new($sender.Width, 0)
    $script:ActivityFilterMenu.Show($sender, [Drawing.Point]::new(0, $sender.Height))
})
$script:ActivityFilter.Add_KeyDown({
    param($sender, $eventArgs)
    if ($eventArgs.KeyCode -eq 'Down') {
        $eventArgs.Handled = $true
        $sender.PerformClick()
    }
})
Add-CaddyRow $searchTools -1 @((New-CaddyLabel 'Search activity' 9 -Muted), $script:ActivitySearch,
    (New-CaddyLabel ''), $script:ActivityFilter)
Add-CaddyRow $history 32 @($searchTools)
$script:ActivityFilterDetail = New-CaddyLabel $script:ActivityFilters.All.Detail 9 -Muted
Add-CaddyRow $history 26 @($script:ActivityFilterDetail)
$script:ActivityTimeline = [Windows.Forms.RichTextBox]::new()
$script:ActivityTimeline.AccessibleName = 'Activity timeline, newest first'
$script:ActivityTimeline.Dock = 'Fill'
$script:ActivityTimeline.Margin = [Windows.Forms.Padding]::new(0)
$script:ActivityTimeline.ReadOnly = $true
$script:ActivityTimeline.DetectUrls = $false
$script:ActivityTimeline.ScrollBars = 'Vertical'
$script:ActivityTimeline.BorderStyle = 'None'
$script:ActivityTimeline.BackColor = $script:Theme.Button
$script:ActivityTimeline.ForeColor = $script:Theme.Text
$script:ActivityTimeline.Font = [Drawing.Font]::new('Segoe UI', 9)
Add-CaddyRow $history -1 @((New-CaddyScrollFrame $script:ActivityTimeline))
Add-CaddyRow $history 8
$script:ActivitySection = Add-CaddySection $diagnostics 'Activity and history' $history 184

$connection = New-CaddyTable
$connectionGrid = New-CaddyTable @(38,23,39)
Add-CaddyRow $connectionGrid 26 @(foreach ($heading in 'Application','Process','Connection evidence') {
    New-CaddyLabel $heading 9 -Muted -Bold
})
$script:ConnectionRows = @{}
foreach ($key in $script:CoreAppNames.Keys) {
    $observed = New-CaddyLabel '' 9 -SingleLine
    $proof = New-CaddyLabel '' 9 -Muted -SingleLine
    Add-CaddyRow $connectionGrid 24 @((New-CaddyLabel $script:CoreAppNames[$key] 9), $observed, $proof)
    $script:ConnectionRows[$key] = @{ Process = $observed; Link = $proof }
}
Add-CaddyRow $connection 98 @($connectionGrid)
$script:ShotRecord = New-CaddyLabel '' 9 -Muted
Add-CaddyRow $connection 37 @($script:ShotRecord)
$script:ConnectionSection = Add-CaddySection $diagnostics 'Connection details' $connection 139
Add-CaddyDivider $diagnostics

$diagnosticPage = $script:Pages.Diagnostics
$diagnosticScroll = [Windows.Forms.Panel]::new()
$diagnosticScroll.Dock = 'Fill'
$diagnosticScroll.AutoScroll = $true
$diagnosticPage.Controls.Remove($diagnostics)
$diagnosticScroll.Controls.Add($diagnostics)
$diagnosticPage.Controls.Add((New-CaddyScrollFrame $diagnosticScroll))
$diagnosticFooter = New-CaddyTable
$diagnosticFooter.Dock = 'Bottom'
$diagnosticFooter.Height = Get-CaddyPixels 51
Add-CaddyDivider $diagnosticFooter
Add-CaddyRow $diagnosticFooter 12
$diagnosticTools = New-CaddyTable @(30,2,30,2,36)
$openLogsButton = New-CaddyButton 'Open Logs'
$openLogsButton.Add_Click({
    try {
        Invoke-Item -LiteralPath $script:LogDirectory
        Write-SimLog 'Opened the controller log folder.' -Source Staff -Reason 'Open Logs'
    } catch { Write-SimLog 'Could not open the controller log folder.' 'WARN' -Source Staff -Reason 'Open Logs' }
})
$copyActivityButton = New-CaddyButton 'Copy Activity'
$copyActivityButton.Add_Click({
    Update-SimCaddyActivityView
    if (-not $script:CopyableActivity) { return }
    try {
        [Windows.Forms.Clipboard]::SetText($script:CopyableActivity)
        Write-SimLog 'Copied the filtered activity to the clipboard.' -Source Staff -Reason 'Copy Activity'
    } catch { Write-SimLog 'Could not copy activity to the clipboard.' 'WARN' -Source Staff -Reason 'Copy Activity' }
})
$exportButton = New-CaddyButton 'Export Diagnostic ZIP'
$exportButton.Add_Click({
    Write-SimLog 'Requested a redacted support bundle.' -Source Staff -Reason 'Export Diagnostic ZIP'
    Start-SimCaddyDiagnosticCapture 'Staff export' -Notify
})
Add-CaddyRow $diagnosticTools -1 @($openLogsButton, (New-CaddyLabel ''), $copyActivityButton, (New-CaddyLabel ''), $exportButton)
Add-CaddyRow $diagnosticFooter 38 @($diagnosticTools)
$diagnosticPage.Controls.Add($diagnosticFooter)

$script:ActivityEntries = @()
$script:CopyableActivity = ''
function Read-SimCaddyActivity {
    # Read a bounded tail per day. The original logs remain available in Open Logs.
    $entries = foreach ($day in 0..6) {
        $file = Join-Path $script:LogDirectory ("simulator-{0:yyyy-MM-dd}.log" -f (Get-Date).AddDays(-$day))
        foreach ($line in (Get-Content -LiteralPath $file -Tail 250 -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($line -notmatch '^(?<time>\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)?) \[(?<level>INFO|WARN|ERROR)\] (?:\[(?<source>[^\]]+)\] \[(?<bay>[^\]]*)\] \[(?<reason>[^\]]*)\] )?(?<outcome>.*)$') { continue }
            $parts = $Matches
            $time = [DateTimeOffset]::MinValue
            if (-not [DateTimeOffset]::TryParse($parts['time'], [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AssumeLocal, [ref]$time)) { continue }
            $source = if ($parts['source']) { $parts['source'] } else { 'Controller' }
            $reason = [string]$parts['reason']
            $outcome = [string]$parts['outcome']
            $recovery = $source -eq 'Recovery' -or $outcome -match 'recover|restart lockout|restart sequence|reopening'
            $audit = $source -in 'Staff','Startup','Update','Recovery' -or $outcome -match '^(Staff |Maintenance mode|Starting simulator sequence|Started )'
            [pscustomobject]@{ Time = $time; Source = $source; Bay = $parts['bay']
                Reason = $reason; Outcome = $outcome; Level = $parts['level']; Audit = $audit; Recovery = $recovery }
        }
    }
    $script:ActivityEntries = @(@($entries) + $script:WindowsActivity | Where-Object { $_ } | Sort-Object Time -Descending)
    $script:ActivityDirty = $false
}

function Set-SimCaddyActivityFilter([string]$Key) {
    $script:ActivityFilterKey = $Key
    $option = $script:ActivityFilters[$Key]
    $script:ActivityFilter.Text = $option.Label
    $script:ActivityFilter.AccessibleName = "Filter activity: $($option.Label)"
    $script:ActivityFilterDetail.Text = $option.Detail
    Update-SimCaddyActivityView
}

function Update-SimCaddyActivityView {
    if ($script:ActivityDirty) { Read-SimCaddyActivity }
    $filter = $script:ActivityFilterKey
    $query = $script:ActivitySearch.Text.Trim()
    $newline = [Environment]::NewLine
    $rendered = foreach ($item in $script:ActivityEntries) {
        $matchesFilter = switch ($filter) {
            'Actions' { $item.Audit }
            'Issues' { $item.Level -in 'WARN','ERROR' }
            'Recovery' { $item.Recovery }
            'Windows' { $item.Source -eq 'Windows' }
            default { $true }
        }
        if (-not $matchesFilter) { continue }
        $severity = switch ($item.Level) { 'ERROR' { 'Error' }; 'WARN' { 'Warning' } }
        $origin = @($item.Source, $item.Bay, $severity) | Where-Object { $_ }
        $description = if ($item.Reason) { "$($item.Reason) → $($item.Outcome)" } else { $item.Outcome }
        $entry = "$($item.Time.ToString('yyyy-MM-dd HH:mm:ss zzz'))  ·  $($origin -join ' · ')$newline$description"
        if (-not $query -or $entry.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            $color = switch ($item.Level) {
                'ERROR' { $script:Theme.Danger }
                'WARN' { $script:Theme.Warning }
                default { $script:Theme.Text }
            }
            @{ Text = $entry; Color = $color }
        }
    }
    $separator = $newline + $newline
    $script:CopyableActivity = ($rendered | ForEach-Object { $_.Text }) -join $separator
    $timeline = $script:ActivityTimeline
    if (-not $script:CopyableActivity) {
        $timeline.Text = 'No matching events.'
        return
    }
    if ($timeline.Text -ceq $script:CopyableActivity.Replace([string][char]13, '')) { return }
    $timeline.Clear()
    foreach ($entry in $rendered) {
        if ($timeline.TextLength) { $timeline.AppendText($separator) }
        $timeline.Select($timeline.TextLength, 0)
        $timeline.SelectionColor = $entry.Color
        $timeline.SelectedText = $entry.Text
    }
    $timeline.Select(0, 0)
    $timeline.ScrollToCaret()
}

function Update-SimCaddyDiagnostics {
    $script:ToggleDiagnostics.Text = if ($script:ActivitySection.Open -and $script:ConnectionSection.Open) {
        'Collapse all'
    } else { 'Expand all' }
    if ($script:ActivitySection.Open -and $script:ActivityDirty) { Update-SimCaddyActivityView }
    if (-not $script:ConnectionSection.Open) { return }
    $link = Get-CaddyLinkLabel
    foreach ($key in $script:CoreAppNames.Keys) {
        $row = $script:ConnectionRows[$key]
        $row.Process.Text = Get-CaddyProcessLabel $key
        $row.Link.Text = if ($key -eq 'UneekorLauncher') { 'Local process' }
            elseif ($link -eq 'Link observed') { 'TCP 921 peer pair observed' }
            elseif ($link -eq 'Link not observed') { 'TCP 921 peer pair not observed' }
            else { 'Unverified' }
    }
    $script:ShotRecord.Text = switch ($script:ShotEvidence) {
        'Acknowledged' { 'Shot evidence · Connect acknowledged the shot. Visual confirmation is optional.' }
        'Processed' { 'Shot evidence · Staff saw the shot in GSPro.' }
        default { 'Shot evidence · Unverified' }
    }
}

function Set-SimCaddyWindowsActivity($Review) {
    $script:WindowsActivity = @(foreach ($item in $Review.Events) {
        $time = [DateTimeOffset]::Parse($item.TimeUtc).ToLocalTime()
        $outcome = switch ($item.Type) {
            'UnexpectedRestart' { 'Windows restarted unexpectedly.' }
            'UnexpectedShutdown' { 'Windows shut down unexpectedly.' }
            'ApplicationHang' { "$($item.Application) stopped responding." }
            'ApplicationError' { "Windows recorded an error for $($item.Application)." }
            'WindowsErrorReport' { "Windows recorded a problem report for $($item.Application)." }
        }
        $level = if ($item.Type -in 'ApplicationError','UnexpectedRestart','UnexpectedShutdown') { 'ERROR' } else { 'WARN' }
        [pscustomobject]@{ Time = $time; Source = 'Windows'; Bay = $script:BayName
            Reason = "Event $($item.Id)"; Outcome = $outcome; Level = $level; Audit = $false; Recovery = $false }
    })
    $script:ActivityDirty = $true
}


$settings = $stacks.Settings
Add-CaddyRow $settings 9
$installed = New-CaddyTable @(41,59)
foreach ($pair in @(@('Installed version', $versionDisplay), @('Release channel', $channelDisplay), @('Bay', $bayDisplay))) {
    $value = New-CaddyLabel $pair[1] 11 -SingleLine
    $value.TextAlign = 'MiddleRight'
    Add-CaddyRow $installed 31 @((New-CaddyLabel $pair[0] 10 -Muted), $value)
}
Add-CaddyRow $settings 93 @($installed)
Add-CaddyRow $settings 10
Add-CaddyDivider $settings
$updatePanel = New-CaddyTable @(70,3,27)
$updateDescription = New-CaddyTable
Add-CaddyRow $updateDescription 25 @((New-CaddyLabel 'Software updates' 11 -Bold))
$script:UpdateMessage = New-CaddyLabel '' 9 -Muted
$script:UpdateMessage.TextAlign = 'TopLeft'
Add-CaddyRow $updateDescription 41 @($script:UpdateMessage)
$updateActionPanel = New-CaddyTable
$script:UpdateAction = New-CaddyButton 'Check for Updates'
$script:UpdateAction.Add_Click({
    switch ($script:UpdateAction.Text) {
        'Download Update' { Start-SimCaddyUpdateCheck -DownloadDigest $script:AvailableUpdateDigest }
        'Install Update' { Install-SimCaddyStagedUpdate }
        default { Start-SimCaddyUpdateCheck }
    }
})
Add-CaddyRow $updateActionPanel 8
Add-CaddyRow $updateActionPanel 39 @($script:UpdateAction)
Add-CaddyRow $updatePanel -1 @($updateDescription, (New-CaddyLabel ''), $updateActionPanel)
Add-CaddyRow $settings 12
Add-CaddyRow $settings 68 @($updatePanel)
$script:UpdateHistory = New-CaddyLabel '' 9 -Muted
Add-CaddyRow $settings 42 @($script:UpdateHistory)
$advanced = New-CaddyTable
Add-CaddyRow $advanced 39 @((New-CaddyLabel "Recovery checks every $($script:Config.Watchdog.CheckIntervalSeconds) seconds in normal monitoring. Settings are managed in the bay configuration file." 9 -Muted))
Add-CaddyRow $advanced 36 @((New-CaddyLabel 'Use Maintenance Mode on Overview before installing an update, restarting software, or shutting down.' 9 -Muted))
Add-CaddyRow $advanced 36 @((New-CaddyLabel "Shutdown gives each app $($script:Config.Shutdown.GracePeriodSeconds) seconds to close. Windows power off is $(if ($script:Config.Shutdown.PowerOffWindows) { 'enabled' } else { 'disabled' })." 9 -Muted))
$advancedActions = New-CaddyTable @(34,66)
$restartButton = New-CaddyButton 'Restart Software'
$restartButton.Add_Click({ Restart-SimulatorSequence })
Add-CaddyRow $advancedActions -1 @($restartButton, (New-CaddyLabel ''))
Add-CaddyRow $advanced 37 @($advancedActions)
$null = Add-CaddySection $settings 'Advanced configuration' $advanced 155

$script:UpdateWorker = $null
$script:NextUpdateCheck = [DateTime]::MinValue
$script:UpdateTimer = $null
$script:AvailableUpdateDigest = ''
$script:StagedUpdatePath = ''
$script:StagedUpdateDigest = ''
$script:StagedUpdateVersion = ''
$script:UpdateStatusMessage = 'Check for a newer release.'
$script:UpdateBusy = $false
$script:LastUpdateResult = ''
$script:LastActivationResult = ''

function Update-SimCaddyUpdateControls {
    $script:UpdateMessage.Text = $script:UpdateStatusMessage
    $script:UpdateAction.Visible = [bool]$UpdateWorkerPath
    if (-not $UpdateWorkerPath) {
        $script:UpdateMessage.Text = 'Updates are unavailable in this local session.'
        return
    }
    $script:UpdateAction.Text = 'Check for Updates'
    $script:UpdateAction.Enabled = -not $script:UpdateBusy
    if ($script:UpdateBusy) { return }
    if ($script:StagedUpdatePath -and $UpdateActivationPath) {
        $script:UpdateAction.Text = 'Install Update'
        $script:UpdateAction.Enabled = $script:MaintenanceMode
        $script:UpdateMessage.Text = if ($script:MaintenanceMode) {
            "Sim Caddy $script:StagedUpdateVersion is verified. Confirm the bay is idle before installing."
        } else { "Sim Caddy $script:StagedUpdateVersion is verified. Enable Maintenance Mode on Overview to install." }
    } elseif ($script:AvailableUpdateDigest) {
        $script:UpdateAction.Text = 'Download Update'
    }
}

function Start-SimCaddyUpdateCheck([string]$DownloadDigest) {
    if (-not $UpdateWorkerPath -or ($script:UpdateWorker -and -not $script:UpdateWorker.HasExited)) { return }
    if ($script:UpdateWorker) { $script:UpdateWorker.Dispose(); $script:UpdateWorker = $null }
    $script:NextUpdateCheck = [DateTime]::UtcNow.AddMinutes(60)
    $downloadUpdateItem.Enabled = $false
    $script:UpdateBusy = $true
    $script:UpdateStatusMessage = if ($DownloadDigest) { 'Downloading the selected update…' } else { 'Checking for updates…' }
    try {
        $program = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}"' -f $UpdateWorkerPath
        if ($DownloadDigest) {
            if ($DownloadDigest -cnotmatch '^[A-F0-9]{64}$') { throw 'The selected update digest is invalid.' }
            $arguments += " -Action Download -ExpectedDigest $DownloadDigest"
        } else { $arguments += ' -Action Poll' }
        $script:UpdateWorker = Start-Process -FilePath $program -ArgumentList $arguments -WindowStyle Hidden -PassThru
    } catch {
        $script:UpdateBusy = $false
        $script:AvailableUpdateDigest = ''
        $script:StagedUpdatePath = ''
        $script:UpdateStatusMessage = 'Update check or download could not start.'
        Write-SimLog $script:UpdateStatusMessage 'WARN' -Source Update
    }
    Update-SimCaddyUpdateControls
}

function Install-SimCaddyStagedUpdate {
    if ($script:UpdateBusy -or -not $UpdateActivationPath -or -not $script:StagedUpdatePath -or
        $script:StagedUpdateDigest -cnotmatch '^[A-F0-9]{64}$') { return }
    $path = $script:StagedUpdatePath
    $digest = $script:StagedUpdateDigest
    $reason = "Install Sim Caddy $script:StagedUpdateVersion"
    if (-not (Confirm-SimCaddyDisruptiveAction "$reason while the bay is closed")) { return }
    if ($script:UpdateBusy -or $path -cne $script:StagedUpdatePath -or $digest -cne $script:StagedUpdateDigest) {
        Write-SimLog 'The selected update changed during confirmation. Review Settings again.' 'WARN' -Source Update -Reason $reason
        return
    }
    try {
        $program = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $arguments = '//B "{0}" -InstallUpdate "{1}" {2}' -f $UpdateActivationPath, $path, $digest
        $null = Start-Process -FilePath $program -Verb RunAs -ArgumentList $arguments -PassThru
        Write-SimLog 'Requested the verified update activation.' -Source Update -Reason $reason
        $script:ShuttingDown = $true
        $script:Form.Close()
    } catch {
        Write-SimLog 'Update activation did not start.' 'WARN' -Source Update -Reason $reason
        Show-CaddyStaffPrompt 'Installation did not start' 'Check with staff before retrying.' -Warning | Out-Null
    }
}

function Read-SimCaddyUpdateStatus {
    $script:AvailableUpdateDigest = ''
    $script:StagedUpdatePath = ''
    $downloadUpdateItem.Enabled = $false
    $workerRunning = $script:UpdateWorker -and -not $script:UpdateWorker.HasExited
    $script:UpdateBusy = [bool]$workerRunning
    $historyText = ''
    try {
        if ($script:UpdateWorker -and -not $workerRunning -and $script:UpdateWorker.ExitCode -ne 0) {
            throw 'The update worker did not complete successfully.'
        }
        if (Test-Path -LiteralPath $UpdateStatusPath) {
            $status = Get-Content -LiteralPath $UpdateStatusPath -Raw | ConvertFrom-Json
            $checkedAt = [DateTimeOffset]::Parse($status.CheckedUtc)
            $busyStatus = (Get-ConfigValue $status 'Busy') -eq $true
            if ($workerRunning -and $busyStatus -and ([DateTimeOffset]::UtcNow - $checkedAt).TotalMinutes -lt 2) {
                $script:UpdateStatusMessage = [string]$status.Message
            } elseif (-not $workerRunning -and -not $busyStatus) {
                $historyText = 'Last checked ' + $checkedAt.LocalDateTime.ToString('g')
                $script:UpdateStatusMessage = if ($status.Available -eq $SimCaddyVersion) { 'Up to date.' } else { [string]$status.Message }
                if ($status.Available -and $status.Available -ne $SimCaddyVersion -and
                    $status.AvailableDigest -cmatch '^[A-F0-9]{64}$') {
                    $expectedSlot = Join-Path (Split-Path -Parent $UpdateStatusPath) "Slots\$($status.AvailableDigest)"
                    if ($status.StagedPath -ceq $expectedSlot -and $expectedSlot -match '^[A-Za-z]:\\[^"%\r\n]+$') {
                        $script:StagedUpdatePath = $expectedSlot
                        $script:StagedUpdateDigest = $status.AvailableDigest
                        $script:StagedUpdateVersion = $status.Available
                    } elseif (-not $status.StagedPath) {
                        $script:AvailableUpdateDigest = $status.AvailableDigest
                        $script:UpdateStatusMessage = "Sim Caddy $($status.Available) is available. $($status.Message)"
                        $downloadUpdateItem.Enabled = $true
                    }
                }
                if ($status.CheckedUtc -cne $script:LastUpdateResult) {
                    $script:LastUpdateResult = $status.CheckedUtc
                    $level = if ($status.Message -match 'failed|could not be verified') { 'ERROR' }
                        elseif ($status.Message -match 'rolled back') { 'WARN' } else { 'INFO' }
                    Write-SimLog $script:UpdateStatusMessage $level -Source Update -Reason 'Update check or download'
                }
            } elseif (-not $workerRunning) {
                $script:UpdateStatusMessage = 'The previous update check did not finish. Check again.'
            }
        } elseif (-not $workerRunning) {
            $script:UpdateStatusMessage = 'Check for a newer release.'
        }
        if ($UpdateActivationStatusPath -and (Test-Path -LiteralPath $UpdateActivationStatusPath)) {
            $result = Get-Content -LiteralPath $UpdateActivationStatusPath -Raw | ConvertFrom-Json
            $historyText = (@($historyText, $result.Message) -ne '') -join ' · '
            if ($result.Message -cne $script:LastActivationResult) {
                $script:LastActivationResult = $result.Message
                $level = if ($result.Message -match 'did not complete|failed') { 'ERROR' } else { 'INFO' }
                Write-SimLog $result.Message $level -Source Update -Reason 'Update activation'
            }
        }
    } catch {
        if (-not $workerRunning) { $script:UpdateStatusMessage = 'Update status is temporarily unavailable. Check again.' }
    }
    $script:UpdateHistory.Text = $historyText
    Update-SimCaddyUpdateControls
}

if ($UpdateWorkerPath) {
    $script:UpdateTimer = [Windows.Forms.Timer]::new()
    $script:UpdateTimer.Interval = 3000
    $script:UpdateTimer.Add_Tick({
        if ([DateTime]::UtcNow -ge $script:NextUpdateCheck) { Start-SimCaddyUpdateCheck }
        Read-SimCaddyUpdateStatus
    })
}

function Switch-SimCaddyMaintenance {
    if ($script:ShuttingDown -or $script:RecoveryCycleActive) { return }
    $script:MaintenanceMode = -not $script:MaintenanceMode
    $maintenanceButton.Text = if ($script:MaintenanceMode) { 'Resume Monitoring' } else { 'Maintenance Mode' }
    if ($script:MaintenanceMode) {
        if ($script:UneekorPageProbeAvailable) { [Native.UneekorPageProbe]::AllowSelection = $false }
        Set-ManagerStatus 'MAINTENANCE'
        Write-SimLog 'Paused automatic recovery.' -Source Staff -Reason 'Maintenance Mode'
    } else {
        Write-SimLog 'Resumed automatic monitoring.' -Source Staff -Reason 'Resume Monitoring'
        if ($script:ResumeInitialSequence) {
            $script:ResumeInitialSequence = $false
            Start-SimulatorSequence
        } elseif ((Get-ConfigValue $script:Config 'ConfirmStartupShot') -eq $true) {
            Request-SimCaddyShotCheck 'Monitoring resumed.'
        }
    }
    Invoke-Watchdog
}


$script:UsageSourceRoot = $PSScriptRoot
# Loaded after the normal startup sequence. The signed build substitutes literal source.
$script:UsageStore = $null
$script:UsageLoader = $null
$script:UsageTimer = $null
function Start-UsageView {
    try {
        $script:UsageNotice = New-CaddyLabel 'Starting local history…'
        Add-CaddyRow $stacks.Usage 66 @($script:UsageNotice)
        $source = @'
using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Globalization;
using System.Collections.Generic;
using System.Web.Script.Serialization;
using System.Security.Cryptography;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using System.Drawing;

namespace CaddyUsage
{
    public class Settings
    {
        public int Minutes = 15;
        public string Zone = "Eastern Standard Time";
        public Dictionary<string, string> Hours = new Dictionary<string, string>();
        public Dictionary<string, string> Exceptions = new Dictionary<string, string>();
        public TimeZoneInfo TZ
        {
            get
            {
                return TimeZoneInfo.FindSystemTimeZoneById(Zone);
            }
        }

        public DateTime Local(DateTime t)
        {
            return TimeZoneInfo.ConvertTimeFromUtc(t, TZ);
        }

        // Resolve skipped wall times forward. Include both occurrences of repeated hours.
        public DateTime Edge(DateTime day, string clock, bool end)
        {
            var t = DateTime.SpecifyKind(day.Date, DateTimeKind.Unspecified);
            t = clock == "24:00" ? t.AddDays(1) : t.Add(TimeSpan.ParseExact(clock, @"hh\:mm", CultureInfo.InvariantCulture));
            while (TZ.IsInvalidTime(t))
                t = t.AddMinutes(1);
            if (TZ.IsAmbiguousTime(t))
                return new DateTimeOffset(t, end ? TZ.GetAmbiguousTimeOffsets(t).Min() : TZ.GetAmbiguousTimeOffsets(t).Max()).UtcDateTime;
            return TimeZoneInfo.ConvertTimeToUtc(t, TZ);
        }

        public List<Span> Schedule(DateTime d)
        {
            string s;
            if (!Exceptions.TryGetValue(Store.Day(d), out s) && !Hours.TryGetValue(d.DayOfWeek.ToString(), out s))
                throw new InvalidDataException("Set weekly hours in schedule.json");
            var a = new List<Span>();
            if (s == "closed")
                return a;
            foreach (var pair in s.Split(','))
            {
                var x = pair.Trim().Split('-');
                if (x.Length != 2)
                    throw new InvalidDataException("Check operating hours");
                var l = Edge(d, x[0], false);
                var r = Edge(d, x[1], true);
                if (r < l || a.Any(b => b.B > l))
                    throw new InvalidDataException("Split overnight hours at midnight");
                if (r > l)
                    a.Add(new Span(l, r, "Open"));
            }

            return a;
        }
    }

    public class Identity
    {
        public int schemaVersion { get; set; }
        public Guid facilityId { get; set; }
        public Guid bayId { get; set; }
        public Guid deviceId { get; set; }
    }

    public class Ev
    {
        public DateTime T;
        public string Id, Kind, Ref, Line, Device;
    }

    public class Span
    {
        public DateTime A, B;
        public string Kind;
        public Span(DateTime a, DateTime b, string k)
        {
            A = a;
            B = b;
            Kind = k;
        }

        public double H
        {
            get
            {
                return (B - A).TotalHours;
            }
        }
    }

    public partial class Store
    {
        public readonly string Root, Ids, Version;
        internal Identity identity;
        public static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
        public static string Day(DateTime d)
        {
            return d.ToString("yyyy-MM-dd", Inv);
        }

        public static string Stamp(DateTime d)
        {
            return d.ToString("o", Inv);
        }

        public static string Num(double n)
        {
            return n.ToString("0.##########", Inv);
        }

        public static string Key(string s)
        {
            using (var h = SHA256.Create())
                return new Guid(h.ComputeHash(Encoding.UTF8.GetBytes(s)).Take(16).ToArray()).ToString();
        }

        public static T Load<T>(string p)
        {
            return new JavaScriptSerializer().Deserialize<T>(File.ReadAllText(p));
        }

        public Store(string data, string version)
        {
            Root = Path.Combine(data, "Data", "Usage");
            Version = version;
            identity = Load<Identity>(Path.Combine(data, "Configuration", "foundation.json"));
            var ids = new[]
            {
                identity.facilityId,
                identity.bayId,
                identity.deviceId
            };
            if (identity.schemaVersion != 1 || ids.Contains(Guid.Empty) || ids.Distinct().Count() != 3)
                throw new InvalidDataException("Invalid foundation identity");
            Ids = identity.facilityId + "," + identity.bayId;
        }

        public Settings Config()
        {
            var s = Load<Settings>(Path.Combine(Root, "schedule.json"));
            if (s.Minutes < 1 || s.Minutes > 1440)
                throw new InvalidDataException("Check inactivity threshold");
            return s;
        }

        public const string Header = "Schema,EventId,Utc,FacilityId,BayId,DeviceId,Type,Source,Version,RelatedShotId,Checksum";
        public string FileFor(DateTime t)
        {
            return Path.Combine(Root, "Events", Day(t) + ".csv");
        }

        static readonly string[] kinds =
        {
            "Start",
            "Stop",
            "Ready",
            "Recovered",
            "Unavailable",
            "Unknown",
            "Gap",
            "Shot",
            "StartupTest",
            "RecoveryTest",
            "Play"
        };
        public static FileStream Reader(string p)
        {
            return File.Open(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        }

        public IEnumerable<Ev> Read(DateTime a, DateTime b, Action bad)
        {
            for (var d = a.Date; d <= b.Date; d = d.AddDays(1))
            {
                FileStream f;
                try
                {
                    f = Reader(FileFor(d));
                }
                catch (FileNotFoundException)
                {
                    continue;
                }

                var seen = new HashSet<string>();
                using (var r = new StreamReader(f))
                {
                    if (r.ReadLine() != Header)
                    {
                        bad();
                        continue;
                    }

                    string l;
                    while ((l = r.ReadLine()) != null)
                    {
                        var x = l.Split(',');
                        DateTime t;
                        Guid id;
                        if (x.Length != 11 || x[0] != "1" || !Guid.TryParseExact(x[1], "D", out id) || !Guid.TryParseExact(x[5], "D", out id) || !DateTime.TryParseExact(x[2], "o", Inv, DateTimeStyles.RoundtripKind, out t) || t.Kind != DateTimeKind.Utc || t.Date != d || !kinds.Contains(x[6]) || Key(l.Substring(0, l.LastIndexOf(','))) != x[10] || !System.Text.RegularExpressions.Regex.IsMatch(x[7] + x[8], @"^[a-zA-Z0-9.]+$") || (x[9] != "" && !Guid.TryParseExact(x[9], "D", out id)))
                        {
                            bad();
                            continue;
                        }

                        if (t >= a && t < b && x[3] + "," + x[4] == Ids && seen.Add(x[1]))
                            yield return new Ev
                            {
                                T = t,
                                Id = x[1],
                                Kind = x[6],
                                Ref = x[9],
                                Device = x[5],
                                Line = l
                            };
                    }
                }
            }
        }

        // One collector owns the writer lease. Flush the row before advancing any source cursor.
        DateTime cached;
        HashSet<string> written;
        public void Append(DateTime t, string kind, string id = null, string related = "")
        {
            if (t.Kind != DateTimeKind.Utc || !kinds.Contains(kind))
                throw new InvalidDataException();
            if (string.IsNullOrEmpty(id))
                id = Guid.NewGuid().ToString();
            if (written == null || cached != t.Date)
            {
                written = new HashSet<string>(Read(t.Date, t.Date.AddDays(1), delegate
                {
                }).Select(e => e.Id));
                cached = t.Date;
            }

            if (written.Contains(id))
                return;
            string source = kind == "Shot" ? "Uneekor" : related != "" ? "Staff" : "Controller";
            string line = "1," + id + "," + Stamp(t) + "," + Ids + "," + identity.deviceId + "," + kind + "," + source + "," + Version + "," + related;
            using (var f = File.Open(FileFor(t), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read))
            {
                string prefix = "";
                if (f.Length == 0)
                    prefix = Header + "\r\n";
                else
                {
                    f.Position = f.Length - 1;
                    if (f.ReadByte() != 10)
                        prefix = "\r\n";
                    f.Position = 0;
                    using (var r = new StreamReader(f, Encoding.UTF8, true, 1024, true))
                    {
                        if (r.ReadLine() != Header)
                            throw new InvalidDataException("Damaged event header");
                    }

                    f.Position = f.Length;
                }

                byte[] bytes = Encoding.UTF8.GetBytes(prefix + line + "," + Key(line) + "\r\n");
                f.Write(bytes, 0, bytes.Length);
                f.Flush(true);
            }

            written.Add(id);
        }
    }
}

namespace CaddyUsage
{
    using System;
    using System.IO;
    using System.Linq;
    using System.Text;
    using System.Collections.Generic;
    using System.Threading;
    using System.Threading.Tasks;
    using System.Windows.Forms;
    using System.Drawing;
    using System.Runtime.InteropServices;
    using System.Text.RegularExpressions;
    using System.Web.Script.Serialization;

    public class Cursor
    {
        public long Offset, LastSend;
        public string Anchor;
        public int Ordinal;
    }

    public class State
    {
        public long Since, Sent;
        public string SentKey;
        public bool Initialized;
        public Dictionary<string, Cursor> Files = new Dictionary<string, Cursor>();
    }

    public partial class Store
    {
        [StructLayout(LayoutKind.Sequential)]
        struct Info
        {
            public uint Attr, CL, CH, AL, AH, WL, WH, Volume, SizeH, SizeL, Links, High, Low;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle h, out Info info);
        static string FileId(FileStream f)
        {
            Info i;
            if (!GetFileInformationByHandle(f.SafeFileHandle, out i))
                throw new IOException("Log identity unavailable");
            return string.Join(".", i.Volume, i.High, i.Low, i.CH, i.CL);
        }

        static string Anchor(FileStream f, long pos)
        {
            int n = (int)Math.Min(pos, 256);
            byte[] b = new byte[n];
            f.Position = pos - n;
            if (f.Read(b, 0, n) != n)
                throw new IOException("Log changed");
            return Key(Convert.ToBase64String(b));
        }

        static readonly Regex signal = new Regex(@"^(?<t>\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)Z \[INF\] AppConnectorGSPro\.(?<k>SendShot$|CheckInputMessage \{""Code"":200,""Message"":""Club & Ball Data received"",)");
        State state;
        bool dirty, uncertain;
        readonly Dictionary<string, DateTime> inactive = new Dictionary<string, DateTime>();
        public string StatePath
        {
            get
            {
                return Path.Combine(Root, "State", "cursor.json");
            }
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool MoveFileEx(string source, string destination, int flags);
        void Save()
        {
            var p = StatePath;
            var tmp = p + "." + Guid.NewGuid().ToString("N");
            try
            {
                using (var f = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    byte[] b = Encoding.UTF8.GetBytes(new JavaScriptSerializer().Serialize(state));
                    f.Write(b, 0, b.Length);
                    f.Flush(true);
                }

                // Same-directory rename, replace existing and write through. Never unlink the old cursor first.
                for (int retry = 0; !MoveFileEx(tmp, p, 1 | 8); retry++)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (retry >= 3 || (error != 32 && error != 5))
                        throw new IOException("Checkpoint rename failed", new System.ComponentModel.Win32Exception(error));
                    Thread.Sleep(40 << retry);
                }

                dirty = false;
            }
            finally
            {
                if (File.Exists(tmp))
                    File.Delete(tmp);
            }
        }

        void Signal(string line, Cursor cursor, DateTime now)
        {
            var m = signal.Match(line);
            if (!m.Success)
            {
                if (line.Contains("AppConnectorGSPro.SendShot") && !line.Contains("SendShotMediaPath") || line.Contains("Club & Ball Data received"))
                    uncertain = true;
                return;
            }

            DateTime t;
            if (!DateTime.TryParseExact(m.Groups["t"].Value, "yyyy-MM-dd HH:mm:ss", Inv, System.Globalization.DateTimeStyles.AssumeUniversal | System.Globalization.DateTimeStyles.AdjustToUniversal, out t) || t > now.AddSeconds(2))
            {
                uncertain = true;
                return;
            }

            if (t.Ticks < state.Since)
                return;
            if (m.Groups["k"].Value == "SendShot")
            {
                if (state.Sent != 0)
                    uncertain = true;
                // An archived copy can have a different file ID. Pair identity survives copying
                // and re-reading, while distinct sends in one timestamp retain their ordinal.
                cursor.Ordinal = cursor.LastSend == t.Ticks ? cursor.Ordinal + 1 : 1;
                cursor.LastSend = t.Ticks;
                state.Sent = t.Ticks;
                state.SentKey = Stamp(t) + "/" + cursor.Ordinal;
                return;
            }

            if (state.Sent == 0 || t.Ticks < state.Sent || t.Ticks - state.Sent > TimeSpan.FromSeconds(5).Ticks)
            {
                uncertain = true;
                state.Sent = 0;
                return;
            }

            string id = Key(identity.deviceId + "|" + state.SentKey + "|" + Stamp(t));
            if (cached == t.Date && written != null && written.Contains(id))
                uncertain = true;
            Append(t, "Shot", id);
            state.Sent = 0;
        }

        public bool Scan(string logs, DateTime now)
        {
            uncertain = false;
            try
            {
                if (state == null)
                {
                    if (File.Exists(StatePath))
                        state = Load<State>(StatePath);
                    else
                    {
                        state = new State
                        {
                            Since = now.Ticks - now.Ticks % TimeSpan.TicksPerSecond
                        };
                    }

                    if (state.Since <= 0 || state.Files == null)
                        throw new InvalidDataException("Invalid cursor");
                }

                var files = Directory.EnumerateFiles(logs, "Log_*.txt").Where(p => Regex.IsMatch(Path.GetFileName(p), @"^Log_\d{17}\.txt$")).OrderBy(p => p, StringComparer.Ordinal).ToArray();
                if (!state.Initialized)
                {
                    // Establish the initial boundary once. Later restarts resume at saved offsets.
                    foreach (var p in files)
                        using (var f = Reader(p))
                        {
                            long n = f.Length;
                            state.Files[FileId(f)] = new Cursor
                            {
                                Offset = n,
                                Anchor = Anchor(f, n)
                            };
                        }

                    state.Initialized = true;
                    Save();
                }

                if (files.Length == 0)
                    return false;
                int budget = 1024 * 1024;
                foreach (var p in files)
                {
                    var modified = File.GetLastWriteTimeUtc(p);
                    DateTime known;
                    if (p != files.Last() && inactive.TryGetValue(p, out known) && known == modified)
                        continue;
                    using (var f = Reader(p))
                    {
                        string id = FileId(f);
                        Cursor c;
                        if (!state.Files.TryGetValue(id, out c))
                        {
                            c = new Cursor();
                            state.Files.Add(id, c);
                            dirty = true;
                            c.Anchor = Anchor(f, c.Offset);
                        }

                        if (f.Length < c.Offset || Anchor(f, c.Offset) != c.Anchor)
                        {
                            c.Ordinal = 0;
                            c.LastSend = 0;
                            c.Offset = 0;
                            c.Anchor = Anchor(f, 0);
                            state.Sent = 0;
                            dirty = uncertain = true;
                        }

                        f.Position = c.Offset;
                        long pos = c.Offset, limit = f.Length;
                        if (pos == limit)
                        {
                            inactive[p] = modified;
                            continue;
                        }

                        var line = new List<byte>();
                        bool oversized = false;
                        while (pos < limit && budget-- > 0)
                        {
                            int b = f.ReadByte();
                            if (b < 0)
                                throw new IOException("Log changed");
                            pos++;
                            if (b != 10)
                            {
                                if (line.Count < 65536)
                                    line.Add((byte)b);
                                else
                                    oversized = true;
                                continue;
                            }

                            if (!oversized)
                                Signal(Encoding.UTF8.GetString(line.ToArray()).TrimEnd('\r').TrimStart('\uFEFF'), c, now);
                            else
                                uncertain = true;
                            line.Clear();
                            oversized = false;
                            c.Offset = pos;
                            dirty = true;
                        }

                        c.Anchor = Anchor(f, c.Offset);
                        if (c.Offset != limit)
                            uncertain = true;
                        if (budget <= 0)
                            break;
                    }
                }

                if (budget <= 0)
                    uncertain = true;
                else if (state.Sent > 0 && now.Ticks - state.Sent > TimeSpan.FromSeconds(10).Ticks)
                {
                    state.Sent = 0;
                    dirty = uncertain = true;
                }

                if (dirty)
                    Save();
                return !uncertain;
            }
            catch
            {
                state = null;
                written = null;
                inactive.Clear();
                throw;
            }
        }

        public volatile string Status = "Starting collector";
        public volatile string Observation = "Unknown";
        public long Observed;
        int changed;
        public void Observe(string value)
        {
            if (Observation != value)
                Interlocked.Exchange(ref changed, 1);
            Observation = value;
            Interlocked.Exchange(ref Observed, DateTime.UtcNow.Ticks);
        }

        readonly System.Collections.Concurrent.ConcurrentQueue<Tuple<Ev, string>> marks = new System.Collections.Concurrent.ConcurrentQueue<Tuple<Ev, string>>();
        public void Mark(Ev shot, string kind)
        {
            if (shot.Kind == "Shot" && new[]
            {
                "StartupTest",
                "RecoveryTest",
                "Play"
            }.Contains(kind))
                marks.Enqueue(Tuple.Create(shot, kind));
        }

        readonly ManualResetEvent stop = new ManualResetEvent(false);
        Thread worker;
        public void Start(string logs)
        {
            worker = new Thread(() => Collect(logs))
            {
                IsBackground = true,
                Name = "Sim Caddy usage",
                Priority = ThreadPriority.BelowNormal
            };
            worker.Start();
        }

        public void Stop()
        {
            stop.Set();
            if (worker != null)
                worker.Join(350);
        }

        void Collect(string logs)
        {
            while (!stop.WaitOne(0))
            {
                try
                {
                    Directory.CreateDirectory(Path.Combine(Root, "Events"));
                    Directory.CreateDirectory(Path.Combine(Root, "State"));
                    using (File.Open(StatePath + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                    {
                        state = null;
                        written = null;
                        inactive.Clear();
                        Append(DateTime.UtcNow, "Start");
                        string last = "";
                        DateTime sample = DateTime.MinValue;
                        bool recovering = false;
                        do
                        {
                            bool ok = false;
                            try
                            {
                                ok = Scan(logs, DateTime.UtcNow);
                            }
                            catch (IOException)
                            {
                            }
                            catch (UnauthorizedAccessException)
                            {
                            }

                            var now = DateTime.UtcNow;
                            // Quiet bays can have silent logs. Require readable logs AND independent live readiness.
                            var k = now.Ticks - Interlocked.Read(ref Observed) > TimeSpan.FromSeconds(15).Ticks ? "Unknown" : Observation;
                            if (!ok && k != "Unavailable")
                                k = "Gap";
                            if (Interlocked.Exchange(ref changed, 0) != 0 && k == last)
                            {
                                Append(now, "Gap");
                                last = "Gap";
                            }

                            if (k != last || (now - sample).TotalSeconds >= 30)
                            {
                                Append(now, k == "Ready" && recovering ? "Recovered" : k);
                                last = k;
                                sample = now;
                                if (k == "Unavailable")
                                    recovering = true;
                                if (k == "Ready")
                                    recovering = false;
                            }

                            Tuple<Ev, string> mark;
                            while (marks.TryPeek(out mark))
                            {
                                Append(mark.Item1.T, mark.Item2, null, mark.Item1.Id);
                                marks.TryDequeue(out mark);
                            }

                            Status = ok ? "Local history · Beta counts need staffed verification" : "Shot evidence incomplete · check Launcher logs";
                        }
                        while (!stop.WaitOne(2500));
                        Append(DateTime.UtcNow, "Stop");
                    }
                }
                catch (Exception ex)
                {
                    Status = "Collection paused · " + ex.GetType().Name;
                    stop.WaitOne(10000);
                }
            }
        }
    }
}

namespace CaddyUsage
{
    using System;
    using System.IO;
    using System.Linq;
    using System.Text;
    using System.Collections.Generic;
    using System.Threading;
    using System.Threading.Tasks;
    using System.Windows.Forms;
    using System.Drawing;

    public class Report
    {
        public List<Span> Parts = new List<Span>();
        public List<Ev> Shots = new List<Ev>();
        public Dictionary<string, string> Tags = new Dictionary<string, string>();
        public int Sessions, Tests;
        public bool Bad;
        public double Hours(string k)
        {
            return Parts.Where(x => x.Kind == k).Sum(x => x.H);
        }

        public double Elapsed
        {
            get
            {
                return Hours("Idle") + Hours("Utilized") + Hours("Downtime") + Hours("Unknown");
            }
        }

        public double Scheduled
        {
            get
            {
                return Elapsed + Hours("Future");
            }
        }

        public double Known
        {
            get
            {
                return Elapsed - Hours("Unknown");
            }
        }

        public string Percent(bool coverage, string format)
        {
            if (Elapsed <= 0 || (!coverage && Known <= 0.000000001))
                return "";
            return ((coverage ? Known : Hours("Utilized")) * 100 / Elapsed).ToString(format, Store.Inv);
        }

        public static void Add(List<Span> a, DateTime l, DateTime r, string k)
        {
            if (r <= l)
                return;
            var last = a.LastOrDefault();
            if (last != null && last.B == l && last.Kind == k)
                last.B = r;
            else
                a.Add(new Span(l, r, k));
        }
    }

    public partial class Store
    {
        static DateTime Min(DateTime a, DateTime b)
        {
            return a < b ? a : b;
        }

        static DateTime Max(DateTime a, DateTime b)
        {
            return a > b ? a : b;
        }

        public Report Calculate(DateTime d, DateTime now, Settings s)
        {
            var result = new Report();
            var hours = s.Schedule(d);
            var start = s.Edge(d, "00:00", false);
            var end = s.Edge(d, "24:00", false);
            var pad = TimeSpan.FromMinutes(s.Minutes + 2);
            var events = Read(start - pad, Min(end + pad, now.AddTicks(1)), () => result.Bad = true).OrderBy(e => e.T).ToList();
            foreach (var e in events.Where(e => e.Ref != ""))
                result.Tags[e.Ref] = e.Kind;
            var shots = events.Where(e => e.Kind == "Shot").ToList();
            result.Shots = shots.Where(e => e.T >= start && e.T < end).ToList();
            Predicate<Ev> test = e => result.Tags.ContainsKey(e.Id) && result.Tags[e.Id] != "Play";
            result.Tests = result.Shots.Count(e => test(e));
            shots.RemoveAll(test);
            // Only intervals bracketed by fresh matching samples establish availability.
            var evidence = new List<Span>();
            Ev prev = null;
            foreach (var e in events.Where(e => e.Ref == "" && e.Kind != "Shot"))
            {
                string k = e.Kind == "Unavailable" ? "Downtime" : e.Kind == "Ready" || e.Kind == "Recovered" ? "Idle" : "Unknown";
                if (prev != null && e.Device == prev.Device && (e.T - prev.T).TotalSeconds <= 75 && ((k == "Idle" && (prev.Kind == "Ready" || prev.Kind == "Recovered")) || (k == "Downtime" && prev.Kind == "Unavailable")))
                    Report.Add(evidence, prev.T, e.T, k);
                prev = e;
            }

            // A corrupt record might have been a gap or a state change. Fail closed.
            if (result.Bad)
                evidence.Clear();
            var segments = new List<Span>();
            int i = 0;
            foreach (var block in evidence)
            {
                if (block.Kind != "Idle")
                {
                    segments.Add(block);
                    continue;
                }

                while (i < shots.Count && shots[i].T < block.A)
                    i++;
                DateTime cursor = block.A;
                while (i < shots.Count && shots[i].T <= block.B)
                {
                    var first = shots[i++].T;
                    var last = first;
                    while (i < shots.Count && shots[i].T <= block.B && (shots[i].T - last).TotalMinutes <= s.Minutes)
                        last = shots[i++].T;
                    Report.Add(segments, cursor, first, "Idle");
                    Report.Add(segments, first, last, "Utilized");
                    cursor = last;
                    if (hours.Any(h => first < h.B && last >= h.A))
                        result.Sessions++;
                }

                Report.Add(segments, cursor, block.B, "Idle");
            }

            DateTime prior = start;
            foreach (var h in hours)
            {
                if (prior != start)
                    Report.Add(result.Parts, prior, h.A, "Closed");
                DateTime cursor = h.A, until = Min(h.B, now);
                foreach (var b in segments.Where(x => x.B > h.A && x.A < until))
                {
                    var left = Max(h.A, b.A);
                    var right = Min(until, b.B);
                    Report.Add(result.Parts, cursor, left, "Unknown");
                    Report.Add(result.Parts, left, right, b.Kind);
                    cursor = right;
                }

                Report.Add(result.Parts, cursor, until, "Unknown");
                Report.Add(result.Parts, Max(h.A, until), h.B, "Future");
                prior = h.B;
            }

            return result;
        }

        public void Export(string path, int type, DateTime from, DateTime to, DateTime now, Settings s)
        {
            if (to < from || type < 0 || type > 2)
                throw new ArgumentException("Check date range");
            path = Path.GetFullPath(path);
            if (path.StartsWith(Root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) || File.Exists(path))
                throw new IOException("Choose a new file outside Usage");
            string tmp = path + "." + Guid.NewGuid().ToString("N") + ".partial";
            try
            {
                using (var w = new StreamWriter(new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None), new UTF8Encoding(true)))
                {
                    w.WriteLine(new[] { "Date,FacilityId,BayId,OperatingHours,ElapsedHours,UtilizedHours,IdleHours,DowntimeHours,UnknownHours,UtilizationPercent,CoveragePercent,AcknowledgedShots,TestShots,Sessions,Method,ThresholdMinutes,Status", "Date,FacilityId,BayId,StartUtc,EndUtc,DurationHours,Classification", Header }[type]);
                    for (var d = from.Date; d <= to.Date; d = d.AddDays(1))
                    {
                        if (type == 2)
                        {
                            foreach (var e in Read(s.Edge(d, "00:00", false), s.Edge(d, "24:00", false), () =>
                            {
                                throw new InvalidDataException("Damaged raw history");
                            }))
                                w.WriteLine(e.Line);
                            continue;
                        }

                        var r = Calculate(d, now, s);
                        string prefix = Day(d) + "," + Ids + ",";
                        if (type == 1)
                        {
                            foreach (var b in r.Parts)
                                w.WriteLine(prefix + Stamp(b.A) + "," + Stamp(b.B) + "," + Num(b.H) + "," + b.Kind);
                        }
                        else
                            w.WriteLine(prefix + string.Join(",", new[] { r.Scheduled, r.Elapsed, r.Hours("Utilized"), r.Hours("Idle"), r.Hours("Downtime"), r.Hours("Unknown") }.Select(Num)) + "," + r.Percent(false, "0.########") + "," + r.Percent(true, "0.########") + "," + r.Shots.Count + "," + r.Tests + "," + r.Sessions + ",1," + s.Minutes + "," + (r.Bad ? "Damaged" : r.Hours("Unknown") > 0 ? "Incomplete" : r.Elapsed == 0 ? "No elapsed hours" : r.Hours("Future") > 0 ? "In progress" : "Complete"));
                    }
                }

                File.Move(tmp, path);
            }
            finally
            {
                if (File.Exists(tmp))
                    File.Delete(tmp);
            }
        }
    }
}

namespace CaddyUsage
{
    using System;
    using System.IO;
    using System.Linq;
    using System.Text;
    using System.Collections.Generic;
    using System.Threading;
    using System.Threading.Tasks;
    using System.Windows.Forms;
    using System.Drawing;

    public class Timeline : Panel
    {
        public Report Data;
        public Settings Config;
        readonly ToolTip tip = new ToolTip();
        string hover;
        public Timeline()
        {
            DoubleBuffered = true;
            AccessibleName = "Daily activity timeline";
        }

        public static Color Ink(string k)
        {
            return ColorTranslator.FromHtml(k == "Utilized" ? "#32966F" : k == "Idle" ? "#B2BAC6" : k == "Downtime" ? "#DF6666" : k == "Unknown" ? "#667792" : k == "Closed" ? "#151B23" : "#343E4A");
        }

        string Clock(DateTime t)
        {
            return TimeZoneInfo.ConvertTime(new DateTimeOffset(t), Config.TZ).ToString("h:mm:ss tt zzz", Store.Inv);
        }

        float X(DateTime t)
        {
            var l = Data.Parts.First().A;
            var r = Data.Parts.Last().B;
            return 22 + (Width - 44) * (float)((t - l).TotalSeconds / (r - l).TotalSeconds);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            if (Data == null)
                return;
            var b = Data.Parts.FirstOrDefault(p => X(p.A) <= e.X && X(p.B) > e.X);
            string msg = b == null ? "" : b.Kind + "   " + Clock(b.A) + " – " + Clock(b.B) + "   " + (b.B - b.A).ToString(@"d\.hh\:mm\:ss");
            if (msg != hover)
            {
                hover = msg;
                tip.SetToolTip(this, msg);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
                tip.Dispose();
            base.Dispose(disposing);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            if (Data == null || Data.Parts.Count == 0 || Width < 80)
                return;
            var g = e.Graphics;
            int y = Font.Height;
            int h = Math.Max(16, Height - 4 * y);
            using (var pen = new Pen(Color.FromArgb(64, ForeColor)))
            using (var brush = new SolidBrush(ForeColor))
            {
                var l = Data.Parts.First().A;
                var r = Data.Parts.Last().B;
                int step = Math.Max(1, (int)Math.Ceiling((r - l).TotalHours * 5 * y / (Width - 44)));
                for (var t = l; t <= r; t = t.AddHours(1))
                {
                    g.DrawLine(pen, X(t), y / 2, X(t), y + h + 4);
                    if ((int)(t - l).TotalHours % step == 0 && X(r) - X(t) > 3 * y)
                        Tick(g, t, brush, y + h + 6);
                }

                Tick(g, r, brush, y + h + 6);
                foreach (var b in Data.Parts)
                    using (var fill = new SolidBrush(Ink(b.Kind)))
                        g.FillRectangle(fill, X(b.A), y, X(b.B) - X(b.A), h);
                float x = 4;
                foreach (var k in new[]
                {
                    "Utilized",
                    "Idle",
                    "Downtime",
                    "Unknown",
                    "Future",
                    "Closed"
                }

                )
                {
                    if ((k == "Closed" || k == "Future") && !Data.Parts.Any(b => b.Kind == k))
                        continue;
                    using (var fill = new SolidBrush(Ink(k)))
                        g.FillEllipse(fill, x, Height - y + 3, 9, 9);
                    g.DrawString(k, Font, brush, x + 12, Height - y - 1);
                    x += 22 + g.MeasureString(k, Font).Width;
                }
            }
        }

        void Tick(Graphics g, DateTime t, Brush b, float y)
        {
            var local = Config.Local(t);
            var label = local.ToString(local.Minute == 0 ? "ht" : "h:mmt", Store.Inv).ToLowerInvariant();
            g.DrawString(label, Font, b, X(t) - g.MeasureString(label, Font).Width / 2, y);
        }
    }

    public class View : TableLayoutPanel
    {
        readonly Store db;
        readonly DateTimePicker date = new DateTimePicker();
        readonly Label note = new Label(), status = new Label();
        readonly Label[] values = new Label[9];
        readonly Timeline bar = new Timeline();
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer
        {
            Interval = 10000
        };
        Settings config;
        bool busy, follow = true, setting;
        int revision;
        DateTime today;
        Button export, tag;
        public static Button Btn(string text, Action click)
        {
            var b = new Button
            {
                Text = text,
                Dock = DockStyle.Fill,
                FlatStyle = FlatStyle.Flat,
                ForeColor = Color.FromArgb(229, 235, 243),
                BackColor = Color.FromArgb(38, 49, 61)
            };
            b.FlatAppearance.BorderColor = Color.FromArgb(66, 79, 94);
            b.Click += (o, e) => click();
            return b;
        }

        static TableLayoutPanel Grid(int n)
        {
            var p = new TableLayoutPanel
            {
                Dock = DockStyle.Fill,
                ColumnCount = n,
                Margin = Padding.Empty
            };
            for (int i = 0; i < n; i++)
                p.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100f / n));
            return p;
        }

        Label LabelFor(string text, float size, bool bold = false)
        {
            return new Label
            {
                Text = text,
                Font = new Font(bold ? "Segoe UI Semibold" : "Segoe UI", size),
                Dock = DockStyle.Fill,
                TextAlign = ContentAlignment.MiddleLeft,
                AutoEllipsis = true
            };
        }

        void Row(Control c, int height)
        {
            c.Dock = DockStyle.Fill;
            RowStyles.Add(new RowStyle(SizeType.Absolute, height * Font.Height / 19f));
            Controls.Add(c, 0, RowCount++);
        }

        public View(Store store, string bay)
        {
            db = store;
            Font = new Font("Segoe UI", 10);
            BackColor = Color.FromArgb(21, 27, 35);
            ForeColor = Color.FromArgb(229, 235, 243);
            ColumnCount = 1;
            RowCount = 0;
            Dock = DockStyle.Top;
            Height = 585 * Font.Height / 19;
            Padding = new Padding(6);
            Row(LabelFor(bay + "  ·  Usage", 11, true), 32);
            var nav = Grid(4);
            nav.ColumnStyles[1].Width = 55;
            nav.ColumnStyles[0].Width = 20;
            nav.ColumnStyles[2].Width = 13;
            nav.ColumnStyles[3].Width = 12;
            date.Format = DateTimePickerFormat.Custom;
            date.CustomFormat = "MMMM d, yyyy";
            date.Dock = DockStyle.Fill;
            date.AccessibleName = "Reporting date";
            date.ValueChanged += (o, e) =>
            {
                if (!setting)
                {
                    follow = false;
                    Reload(true);
                }
            };
            nav.Controls.Add(Btn("‹  Previous", () => date.Value = date.Value.Date > date.MinDate.Date ? date.Value.AddDays(-1) : date.Value));
            nav.Controls.Add(date);
            nav.Controls.Add(Btn("Next  ›", () =>
            {
                if (date.Value.Date < today)
                    date.Value = date.Value.AddDays(1);
            }));
            nav.Controls.Add(Btn("Today", () =>
            {
                follow = true;
                Reload(true);
            }));
            Row(nav, 40);
            string[] labels =
            {
                "Utilization",
                "Utilized",
                "Idle",
                "Downtime",
                "Operating hours",
                "Total shots",
                "Unknown",
                "Sessions",
                "Coverage"
            };
            for (int j = 0; j < 3; j++)
            {
                var names = Grid(3);
                var nums = Grid(3);
                for (int i = j * 3; i < j * 3 + 3; i++)
                {
                    var n = LabelFor(labels[i], 9);
                    n.ForeColor = Color.FromArgb(168, 183, 201);
                    names.Controls.Add(n);
                    values[i] = LabelFor("—", j == 0 ? 22 : 15, true);
                    nums.Controls.Add(values[i]);
                }

                Row(names, 22);
                Row(nums, j == 0 ? 47 : 34);
            }

            values[0].ForeColor = Color.FromArgb(53, 215, 170);
            Row(note, 28);
            Row(LabelFor("Daily activity timeline", 10, true), 28);
            Row(bar, 134);
            var footer = Grid(2);
            tag = Btn("Review test shots", Review);
            export = Btn("Export CSV", Export);
            footer.Controls.Add(tag);
            footer.Controls.Add(export);
            Row(footer, 40);
            status.ForeColor = Color.FromArgb(168, 183, 201);
            Row(status, 38);
            timer.Tick += (o, e) =>
            {
                if (Visible)
                    Reload(false);
            };
            VisibleChanged += (o, e) =>
            {
                if (Visible)
                    Reload(true);
            };
            timer.Start();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
                timer.Dispose();
            base.Dispose(disposing);
        }

        static string Duration(double h)
        {
            long m = (long)Math.Round(h * 60);
            return (m / 60) + "h " + (m % 60).ToString("00") + "m";
        }

        static string Pct(Report r, bool coverage)
        {
            var s = r.Percent(coverage, "0.0");
            return s == "" ? "N/A" : s + "%";
        }

        public void Display(Report r, Settings s)
        {
            config = s;
            bar.Config = s;
            bar.Data = r;
            bar.Invalidate();
            tag.Enabled = r.Shots.Count > 0;
            string[] v =
            {
                Pct(r, false),
                Duration(r.Hours("Utilized")),
                Duration(r.Hours("Idle")),
                Duration(r.Hours("Downtime")),
                Duration(r.Scheduled),
                r.Shots.Count.ToString(),
                Duration(r.Hours("Unknown")),
                r.Sessions.ToString(),
                Pct(r, true)
            };
            if (r.Known <= 0)
            {
                v[1] = v[2] = v[3] = v[7] = "—";
                if (r.Shots.Count == 0)
                    v[5] = "—";
            }

            for (int i = 0; i < v.Length; i++)
                values[i].Text = v[i];
            note.Text = (r.Bad ? "Damaged history" : r.Scheduled == 0 ? "Closed" : r.Elapsed == 0 ? "Before opening" : r.Known <= 0 ? "No verified coverage" : r.Hours("Unknown") > 0 ? "Incomplete coverage" : "Estimated play") + "   ·   " + Duration(r.Elapsed) + " elapsed   ·   " + r.Tests + (r.Tests == 1 ? " test shot" : " test shots") + " excluded from play";
            status.Text = db.Status;
        }

        public async void Reload(bool change)
        {
            if (change)
            {
                revision++;
                bar.Data = null;
                bar.Invalidate();
                tag.Enabled = false;
                foreach (var v in values)
                    v.Text = "—";
                note.Text = "Loading history…";
            }

            if (busy)
                return;
            busy = true;
            int id = revision;
            try
            {
                var s = await Task.Run(() => db.Config());
                if (IsDisposed || id != revision)
                    return;
                var now = DateTime.UtcNow;
                today = s.Local(now).Date;
                setting = true;
                date.MaxDate = today.AddDays(1).AddTicks(-1);
                if (follow)
                    date.Value = today;
                setting = false;
                var day = date.Value.Date;
                var r = await Task.Run(() => db.Calculate(day, now, s));
                if (!IsDisposed && id == revision)
                    Display(r, s);
            }
            catch (Exception ex)
            {
                if (!IsDisposed)
                {
                    note.Text = "History unavailable · " + ex.Message;
                    bar.Data = null;
                    bar.Invalidate();
                    tag.Enabled = false;
                    foreach (var v in values)
                        v.Text = "—";
                }
            }
            finally
            {
                busy = false;
                if (!IsDisposed && id != revision)
                    Reload(false);
            }
        }

        Form Dialog(string title)
        {
            return new Form
            {
                Text = title,
                StartPosition = FormStartPosition.CenterParent,
                ClientSize = new Size(440, 210),
                Font = Font,
                BackColor = BackColor,
                ForeColor = ForeColor,
                MinimizeBox = false,
                MaximizeBox = false,
                AutoScaleMode = AutoScaleMode.Font
            };
        }

        static ComboBox Choice()
        {
            return new ComboBox
            {
                DropDownStyle = ComboBoxStyle.DropDownList,
                Dock = DockStyle.Top
            };
        }

        void Review()
        {
            var r = bar.Data;
            if (r == null || r.Shots.Count == 0)
                return;
            using (var f = Dialog("Classify a confirmed test shot"))
            {
                var g = Grid(1);
                f.Controls.Add(g);
                g.Controls.Add(LabelFor("Select the exact acknowledged shot (facility time)", 10));
                var list = Choice();
                foreach (var e in r.Shots)
                    list.Items.Add(config.Local(e.T).ToString("HH:mm:ss") + "   " + e.Id.Substring(0, 8) + "   " + (r.Tags.ContainsKey(e.Id) ? r.Tags[e.Id] : "Unclassified"));
                g.Controls.Add(list);
                list.SelectedIndex = list.Items.Count - 1;
                var kind = Choice();
                kind.Items.AddRange(new object[] { "StartupTest", "RecoveryTest", "Play" });
                g.Controls.Add(kind);
                g.Controls.Add(Btn("Save classification", () =>
                {
                    if (kind.SelectedIndex >= 0)
                    {
                        db.Mark(r.Shots[list.SelectedIndex], kind.Text);
                        f.Close();
                        status.Text = "Classification queued · refresh follows collection";
                    }
                }));
                f.ShowDialog(this);
            }
        }

        async void Export()
        {
            using (var f = Dialog("Export local history"))
            {
                var g = Grid(1);
                f.Controls.Add(g);
                var type = Choice();
                type.Items.AddRange(new object[] { "Daily summaries", "Activity periods", "Raw events" });
                type.SelectedIndex = 0;
                var a = new DateTimePicker
                {
                    Value = date.Value,
                    Dock = DockStyle.Top
                };
                var b = new DateTimePicker
                {
                    Value = date.Value,
                    Dock = DockStyle.Top
                };
                g.Controls.Add(type);
                g.Controls.Add(LabelFor("First date", 9));
                g.Controls.Add(a);
                g.Controls.Add(LabelFor("Last date (inclusive)", 9));
                g.Controls.Add(b);
                g.Controls.Add(Btn("Choose new CSV file", () => f.DialogResult = DialogResult.OK));
                if (f.ShowDialog(this) != DialogResult.OK)
                    return;
                using (var save = new SaveFileDialog
                {
                    Filter = "CSV files|*.csv",
                    FileName = "Usage-" + Store.Day(a.Value) + "-" + Store.Day(b.Value) + ".csv"
                }

                )
                {
                    if (save.ShowDialog(this) != DialogResult.OK)
                        return;
                    var path = save.FileName;
                    int n = type.SelectedIndex;
                    var l = a.Value.Date;
                    var h = b.Value.Date;
                    export.Enabled = false;
                    export.Text = "Exporting…";
                    try
                    {
                        await Task.Run(() => db.Export(path, n, l, h, DateTime.UtcNow, db.Config()));
                        if (!IsDisposed)
                            status.Text = "Saved " + Path.GetFileName(path);
                    }
                    catch (Exception ex)
                    {
                        if (!IsDisposed)
                            status.Text = "Export failed · " + ex.Message;
                    }
                    finally
                    {
                        if (!IsDisposed)
                        {
                            export.Enabled = true;
                            export.Text = "Export CSV";
                        }
                    }
                }
            }
        }
    }
}

'@
        $script:UsageLoader = [PowerShell]::Create()
        $null = $script:UsageLoader.AddScript({
            param($source,$root,$version)
            $ErrorActionPreference = 'Stop'
            Add-Type -TypeDefinition $source -ReferencedAssemblies System.Core,System.Drawing,System.Windows.Forms,System.Web.Extensions
            [CaddyUsage.Store]::new($root,$version)
        }).AddArgument($source).AddArgument((Join-Path $env:ProgramData 'SimCaddy')).AddArgument($versionDisplay)
        $script:UsagePending = $script:UsageLoader.BeginInvoke()
        $script:UsageTimer = [Windows.Forms.Timer]::new()
        $script:UsageTimer.Interval = 500
        $script:UsageTimer.Add_Tick({
            if (!$script:UsagePending.IsCompleted) { return }
            $script:UsageTimer.Stop()
            try {
                $result = $script:UsageLoader.EndInvoke($script:UsagePending)
                $script:UsageStore = $result[0]
                $script:UsageStore.Start((Join-Path $env:APPDATA 'UneekorLauncher'))
                $view = [CaddyUsage.View]::new($script:UsageStore,$bayDisplay)
                $script:Pages.Usage.Controls.Clear()
                $script:Pages.Usage.Controls.Add($view)
            } catch {
                $script:UsageNotice.Text = 'Usage unavailable. Check facility setup and permissions. ' + $_.Exception.GetBaseException().Message
            } finally { $script:UsageLoader.Dispose() }
        })
        $script:UsageTimer.Start()
    } catch {
        if ($script:UsageNotice) { $script:UsageNotice.Text = 'Usage could not start. Simulator monitoring continues. ' + $_.Exception.Message }
    }
}

Show-CaddyPage Overview

Set-ManagerStatus STARTING

$diagnosticTimer = [Windows.Forms.Timer]::new()
$diagnosticTimer.Interval = 2000
$diagnosticTimer.Add_Tick({
    if ($script:DiagnosticProcess -and -not $script:DiagnosticProcess.HasExited -and
        (Get-Date) -gt $script:DiagnosticStartedAt.AddSeconds(45)) {
        try { $script:DiagnosticProcess.Kill() } catch {}
        Write-SimLog 'Diagnostic capture timed out.' 'WARN'
    }
    if ($script:DiagnosticNotify -and $script:DiagnosticProcess -and $script:DiagnosticProcess.HasExited) {
        $script:DiagnosticNotify = $false
        if ($script:DiagnosticProcess.ExitCode -eq 0) {
            Write-SimLog 'Saved the redacted support bundle.' -Source Staff -Reason 'Export Diagnostic ZIP'
            try { Invoke-Item -LiteralPath (Get-SimCaddyDiagnosticDirectory) }
            catch { Write-SimLog 'Could not open the diagnostic ZIP folder.' 'WARN' }
        } else { Write-SimLog 'Diagnostic export failed.' 'WARN' -Source Staff -Reason 'Export Diagnostic ZIP' }
    }
    if ($script:WindowsReviewProcess -and $script:WindowsReviewProcess.HasExited) {
        try {
            if ($script:WindowsReviewProcess.ExitCode -eq 0) {
                $path = Join-Path (Get-SimCaddyDiagnosticDirectory) 'windows-review.json'
                $review = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
                Set-SimCaddyWindowsActivity $review
                $crashes = @($review.Events | Where-Object Type -In 'UnexpectedRestart','UnexpectedShutdown').Count
                $hangs = @($review.Events | Where-Object Type -EQ 'ApplicationHang').Count
                if ($crashes -or $hangs) {
                    Write-SimLog "Windows recorded $crashes unexpected shutdown event entries and $hangs simulator hang entries in the past seven days." 'WARN'
                }
            } else { Write-SimLog 'Windows incident review was unavailable.' 'WARN' }
        } catch { Write-SimLog 'Windows incident review was unavailable.' 'WARN' }
        $script:WindowsReviewProcess.Dispose()
        $script:WindowsReviewProcess = $null
    }
    if ($script:Form.Visible) {
        if ($script:SelectedPage -eq 'Overview') { Update-SimCaddyOverview }
        if ($script:SelectedPage -eq 'Diagnostics') { Update-SimCaddyDiagnostics }
    }
})

$script:WatchdogTimer = [Windows.Forms.Timer]::new()
$script:WatchdogTimer.Interval = [int]$script:Config.Watchdog.CheckIntervalSeconds * 1000
$script:WatchdogTimer.Add_Tick({ Invoke-Watchdog })
$script:UpdateHealthTimer = $null
if ($UpdateHealthEvent) {
    $script:UpdateHealthTimer = [Windows.Forms.Timer]::new()
    $script:UpdateHealthTimer.Interval = 1000
    $script:UpdateHealthTimer.Add_Tick({
        $script:UpdateHealthTimer.Stop()
        try {
            if ($UpdateHealthEvent -cnotmatch '^Global\\SimCaddyUpdateReady-[a-f0-9]{32}$') { throw 'Unexpected update health event.' }
            if (-not $script:WindowHelperAvailable) { throw 'Windows projector and application controls are unavailable.' }
            $event = [Threading.EventWaitHandle]::OpenExisting($UpdateHealthEvent, [Security.AccessControl.EventWaitHandleRights]::Modify)
            try { $null = $event.Set() } finally { $event.Dispose() }
        } catch { Write-SimLog "Could not report controller startup health: $($_.Exception.Message)" 'WARN' }
    })
}

$script:Form.Add_Shown({
    $script:ManagerTrayIcon.Visible = $true
    if ($StartMinimized) { $script:Form.Hide() }
    if ($ActivationTrial) {
        $script:DeferredGSProStartup = $null
        Request-SimCaddyShotCheck 'Updated controller reached the desktop.'
        $script:MaintenanceMode = $true
        $maintenanceButton.Text = 'Resume Monitoring'
        Set-ManagerStatus 'MAINTENANCE'
    } else { Start-SimulatorSequence }
    $script:WatchdogTimer.Start()
    if ($script:UpdateHealthTimer) { $script:UpdateHealthTimer.Start() }
    if ($script:UpdateTimer) { $script:UpdateTimer.Start() }
    $diagnosticTimer.Start()
    $performanceTimer.Start()
    try { Start-UsageView } catch { }
    try {
        $program = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}" -ReviewWindows' -f
            (Join-Path $PSScriptRoot 'SimCaddy.Diagnostics.ps1')
        $script:WindowsReviewProcess = Start-Process -FilePath $program -ArgumentList $arguments -WindowStyle Hidden -PassThru
    } catch { Write-SimLog 'Windows incident review could not start.' 'WARN' }
})
$script:Form.Add_Resize({
    if ($script:Form.WindowState -ne 'Minimized') {
        $script:ManagerRestoreState = $script:Form.WindowState
    }
})
$script:Form.Add_FormClosing({
    param($sender, $eventArgs)
    if (-not $script:ShuttingDown -and $eventArgs.CloseReason -eq 'UserClosing') {
        $eventArgs.Cancel = $true
        $script:Form.Hide()
    }
})

try { [Windows.Forms.Application]::Run($script:Form) }
finally {
    try {
        if ($script:UsageTimer) { $script:UsageTimer.Dispose() }
        if ($script:UsageStore) { $script:UsageStore.Stop() }
    } catch { }
    $diagnosticTimer.Dispose()
    $performanceTimer.Dispose()
    $script:ActivityFilterMenu.Dispose()
    if ($script:DiagnosticProcess) { $script:DiagnosticProcess.Dispose() }
    if ($script:WindowsReviewProcess) { $script:WindowsReviewProcess.Dispose() }
    if ($script:TcpProbe) { $script:TcpProbe.Process.Dispose() }
    if ($script:UpdateHealthTimer) { $script:UpdateHealthTimer.Dispose() }
    if ($script:UpdateTimer) { $script:UpdateTimer.Dispose() }
    if ($script:UpdateWorker) { $script:UpdateWorker.Dispose() }
    $script:WatchdogTimer.Dispose()
    $script:ManagerTrayIcon.Visible = $false
    $script:ManagerTrayIcon.Dispose()
    $managerTrayMenu.Dispose()
    $script:Form.Dispose()
    $script:CompactStatusFont.Dispose()
    if ($null -ne $managerIcon) { $managerIcon.Dispose() }
    if ($null -ne $managerBadge) { $managerBadge.Dispose() }
    $script:Mutex.ReleaseMutex()
    $script:Mutex.Dispose()
}
