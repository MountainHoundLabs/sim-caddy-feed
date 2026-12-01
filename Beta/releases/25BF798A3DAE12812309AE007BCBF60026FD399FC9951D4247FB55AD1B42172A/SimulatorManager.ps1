[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$StartMinimized,
    [switch]$ValidateConfigurationOnly,
    [string]$SimCaddyVersion,
    [string]$UpdateWorkerPath,
    [string]$UpdateStatusPath,
    [string]$UpdateHealthEvent
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$applicationName = if ($SimCaddyVersion) { 'Sim Caddy' } else { 'Simulator Manager' }
$applicationTitle = if ($SimCaddyVersion) { "$applicationName $SimCaddyVersion" } else { $applicationName }
if (-not $PSBoundParameters.ContainsKey('ConfigPath')) {
    $ConfigPath = Join-Path $PSScriptRoot 'config.json'
}
$script:Config = $null
$script:StatusBox = $null
$script:ProcessStates = @{}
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
$script:UneekorSelectionIdentity = $null
$script:UneekorInitialProbeUntil = [DateTime]::MinValue
$script:StartupPlayRequests = @{}
$script:ShuttingDown = $false
$script:UneekorUpdateSeenAt = $null
$script:StartedAt = Get-Date
$script:SequenceStartedAt = $script:StartedAt
$script:RestartHistory = @{}
$script:LogDirectory = Join-Path $env:ProgramData 'SimulatorManager\Logs'
$script:LogPath = Join-Path $script:LogDirectory ("simulator-{0:yyyy-MM-dd}.log" -f (Get-Date))

function Write-SimLog {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR')][string]$Level = 'INFO')
    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -LiteralPath $script:LogPath -Value $line
    if ($script:StatusBox) {
        $script:StatusBox.AppendText($line + [Environment]::NewLine)
        $script:StatusBox.SelectionStart = $script:StatusBox.TextLength
        $script:StatusBox.ScrollToCaret()
    }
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

public static Task<string> Start(IntPtr window, int processId, bool selectGSPro)
{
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
            if (selectGSPro && address == "https://app.local/home/" && TrySelectGSPro(document))
                return "GSProSelectionAttempted";
            return ClassifyPage(address);
        } catch (Exception) { return "Unknown"; }
    }, System.Threading.CancellationToken.None, TaskCreationOptions.None, TaskScheduler.Default);
}

private static bool TrySelectGSPro(AutomationElement document)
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

function Test-AppRunning {
    param($App)
    return @(Get-AppProcess $App).Count -gt 0
}

function Update-AppState {
    param($App)
    $processes = @(Get-AppProcess $App | Sort-Object Id)
    $name = [string]$App.ProcessName
    $identity = ($processes | ForEach-Object { $_.Id }) -join ','
    if (-not $script:ProcessStates.ContainsKey($name) -or $script:ProcessStates[$name] -ne $identity) {
        $previous = if (-not $script:ProcessStates.ContainsKey($name)) { 'UNKNOWN' } elseif ($script:ProcessStates[$name]) { 'RUNNING' } else { 'NOT RUNNING' }
        $current = if ($processes.Count) { 'RUNNING' } else { 'NOT RUNNING' }
        Write-SimLog "$($App.DisplayName): $previous -> $current; ProcessName=$name; PID=$identity"
        foreach ($process in $processes) {
            try {
                $path = $process.Path
                Write-SimLog "$($App.DisplayName): process detected PID=$($process.Id); ProcessName=$name; MainWindowTitle='$($process.MainWindowTitle)'; Path='$path'"
            } catch { Write-SimLog "$($App.DisplayName): PID=$($process.Id); process details unavailable: $($_.Exception.Message)" 'WARN' }
        }
        $script:ProcessStates[$name] = $identity
    }
    return $processes.Count -gt 0
}

function Start-SimApp {
    param($App, [string]$Reason = 'startup', [switch]$SkipStartupDelay)
    if (Test-AppRunning $App) {
        Write-SimLog "$($App.DisplayName) is already running."
        return $true
    }
    $executable = $App.Executable
    if ($Reason -eq 'startup' -or $App.ProcessName -eq 'GSPro') {
        $startupExecutable = Get-ConfigValue $App 'StartupExecutable'
        if ($startupExecutable) {
            $executable = $startupExecutable
            $launcherName = [IO.Path]::GetFileNameWithoutExtension($startupExecutable)
            if (Get-AppProcess ([pscustomobject]@{ ProcessName = $launcherName; Executable = $startupExecutable })) {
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
        Start-Process @startArgs | Out-Null
        Write-SimLog "Started $($App.DisplayName) ($Reason) via '$executable'."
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
    $null = Update-AppState $App
}

function Stop-SimApp {
    param($App)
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
    $signInRequired = $Status -eq 'SIGN IN TO UNEEKOR'
    $uneekorShot = $Status -eq 'VERIFY UNEEKOR DATA'
    $shotRequired = $Status -eq 'CONFIRM STARTUP SHOT' -or $uneekorShot
    $tone = 'Accent'
    $detail = switch ($Status) {
        'STARTING' { $tone = 'Warning'; 'Opening the simulator applications.' }
        'UNEEKOR UPDATING' { $tone = 'Warning'; 'Uneekor is updating. Automatic recovery is paused until installation finishes.' }
        'UNEEKOR UPDATE NEEDS ATTENTION' { $tone = 'Warning'; 'Uneekor installation is still open. Check its installer for a prompt or error. Recovery will resume when it closes.' }
        'WAITING AFTER UNEEKOR UPDATE' { $tone = 'Warning'; 'Giving Uneekor time to finish updating and reopen.' }
        'WAITING FOR PROJECTOR' { $tone = 'Warning'; 'Turn on the projector and select the PC input. GSPro opens when Windows detects the projector.' }
        'WAITING FOR SIMULATOR APPS' { $tone = 'Warning'; 'Waiting for the simulator apps and connector. Watch the activity log for progress.' }
        'WAITING FOR GSPRO PLAY' { $tone = 'Warning'; 'If GSPro Configuration stays open, select Play in that window.' }
        'REOPENING GSPRO' { $tone = 'Warning'; "$applicationName is reopening GSPro. Wait for the test-shot prompt." }
        'CHECKING UNEEKOR' { $tone = 'Warning'; 'Checking Uneekor Launcher before the startup shot.' }
        'SIGN IN TO UNEEKOR' { $tone = 'Danger'; 'Open Uneekor Launcher to sign in. Select GSPro there if Connect is still waiting afterward.' }
        'CONFIRM STARTUP SHOT' { "Hit one real shot in GSPro. $applicationName will confirm it automatically.`r`nIf Connect is still waiting, select GSPro at the bottom of Uneekor Launcher." }
        'UNEEKOR LAUNCHER OFFLINE' { $tone = 'Warning'; 'Uneekor Launcher is required for shot data. Waiting for it to open.' }
        'REOPENING UNEEKOR LAUNCHER' { $tone = 'Warning'; "$applicationName is giving Uneekor Launcher time to start before checking shot data." }
        'UNEEKOR RECOVERY FAILED' { $tone = 'Danger'; 'The Launcher restart limit was reached. Open Uneekor Launcher or contact staff.' }
        'WAITING AFTER UNEEKOR RECOVERY' { $tone = 'Warning'; 'Uneekor Launcher is running. Open GSPro and reset GSPro Connect if needed.' }
        'VERIFY UNEEKOR DATA' { "Hit one real shot in GSPro. $applicationName checks for shot data and media automatically.`r`nIf the shot and its Uneekor details appear while $applicationName is still waiting, select Confirm Shot." }
        'UNEEKOR LAUNCHER IN TRAY' { $tone = 'Warning'; 'Uneekor Launcher is running in the background. Select its icon in the Windows system tray to reopen the window.' }
        'CORE PROCESSES RUNNING' {
            $tone = 'Success'
            if ($script:StartupShotVerified) { "Startup shot verified. $applicationName is monitoring the required apps." }
            elseif ($script:ProcessStates['UneekorLauncher']) { "Uneekor Launcher is running. $applicationName is monitoring the required apps." }
            else { 'Required processes are running. The watchdog is monitoring them.' }
        }
        'MONITORING' { $tone = 'Warning'; 'The watchdog is monitoring. A required application is missing.' }
        'RECOVERING' { $tone = 'Warning'; 'The watchdog is attempting to reopen a required application.' }
        'RECOVERY FAILED' { $tone = 'Danger'; 'The restart limit was reached. Check the activity log before restarting.' }
        'MAINTENANCE' { $tone = 'Warning'; 'The watchdog is paused. Select Resume Monitoring when service is complete.' }
        'RESTARTING' { $tone = 'Warning'; 'Closing the simulator applications before reopening them. Allow up to a minute.' }
        'SHUTTING DOWN' { $tone = 'Warning'; 'Closing the configured simulator applications.' }
    }
    $color = $script:Theme[$tone]
    $script:StatusCaption.Text = if ($signInRequired) { 'ACTION REQUIRED' } elseif ($uneekorShot) { 'RECOVERY CHECK' }
    elseif ($shotRequired) { 'STARTUP CHECK' } else { 'CURRENT STATUS' }
    $script:StateLabel.Text = if ($uneekorShot) { 'Check Uneekor shot data' } elseif ($shotRequired) { 'Hit a test shot' } else { $Status }
    $script:StateLabel.ForeColor = $color
    $script:StateDetail.Text = $detail
    $script:StatusAccent.BackColor = $color
    $height = if ($shotRequired) { 178 } else { 128 }
    if ($script:StatusRow.Height -ne $height) { $script:StatusRow.Height = $height }
    $script:ConfirmShotButton.Enabled = $shotRequired
    $script:ShotActions.Visible = $shotRequired
    if ($signInRequired) {
        if (-not $script:SignInFlashTimer.Enabled) {
            $script:StatusCard.BackColor = $script:Theme.AlertRed
            $script:SignInFlashTimer.Start()
            if (-not $script:Form.Visible) {
                $script:ManagerTrayIcon.ShowBalloonTip(5000, 'Sign in to Uneekor',
                    'Open Uneekor Launcher to sign in and continue simulator startup.', 'Warning')
            }
        }
    } elseif ($script:SignInFlashTimer.Enabled) {
        $script:SignInFlashTimer.Stop()
        $script:StatusCard.BackColor = $script:Theme.Surface
    }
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
    $script:GSProRecoveryPending = $false
    $script:DeferredGSProStartup = $null
    $script:GSProSelectionDeadline = $null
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
    $maintenanceButton.Text = 'Maintenance Mode'
    $maintenanceButton.Enabled = -not $script:StartupShotPending
    Set-ManagerStatus 'STARTING'
    $script:Form.Refresh()
    Write-SimLog 'Starting simulator sequence; restart counters reset. Process presence does not verify shot readiness.'
    foreach ($app in $script:Config.Applications) {
        $null = Update-AppState $app
        if ($app.StartOnLaunch) {
            if (-not $script:ProcessStates[$app.ProcessName] -and -not (Test-GSProProjectorReady $app)) {
                $script:DeferredGSProStartup = $app
                if (-not (Test-GSProProjectorReady $app)) {
                    Write-SimLog "Waiting for projector $($app.ProjectorMonitorId) before starting GSPro."
                }
            } else {
                $null = Start-SimApp $app
            }
        }
        $null = Update-AppState $app
        if (-not $script:StartupShotPending) { Hide-AppWindow $app }
    }
    if ($script:StartupShotPending) {
        Write-SimLog 'Monitoring is paused for startup. Hit a test shot and wait for automatic confirmation.'
        Invoke-Watchdog
    } elseif ($script:DeferredGSProStartup) {
        Set-ManagerStatus 'WAITING FOR PROJECTOR'
    }
}

function Restart-SimulatorSequence {
    $script:MaintenanceMode = $true
    Set-ManagerStatus 'RESTARTING'
    $script:Form.Refresh()
    Write-SimLog 'Staff initiated simulator software restart.'
    foreach ($app in @($script:Config.Applications)[-1..-($script:Config.Applications.Count)]) {
        Stop-SimApp $app
    }
    Start-SimulatorSequence
}

function Get-StartupProcessIdentity {
    $identities = [Collections.Generic.List[string]]::new()
    foreach ($app in $script:Config.Applications) {
        if ($app.StartOnLaunch -or $app.Required) {
            $identity = $script:ProcessStates[$app.ProcessName]
            if (-not $identity) { return $null }
            $identities.Add("$($app.ProcessName)=$identity")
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
            if (-not $script:WindowHelperAvailable -or $script:MaintenanceMode -or $process.StartTime -lt $script:StartedAt) { continue }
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

function Test-UneekorLauncherAvailable {
    param($Launcher, [bool]$PastGrace)
    $running = Update-AppState $Launcher
    $name = $Launcher.ProcessName
    if ($script:ConfirmedUneekorIdentity -and $script:ProcessStates[$name] -ne $script:ConfirmedUneekorIdentity) {
        $script:ConfirmedUneekorIdentity = $null
        $script:UneekorShotPending = $true
        Write-SimLog 'Uneekor Launcher changed after shot confirmation. A new shot check is required.' 'WARN'
    }

    $attempts = @($script:RestartHistory[$name] | Where-Object { $null -ne $_ })
    $recoveryGrace = Get-ConfigValue $Launcher 'RecoveryGraceSeconds'
    if ($null -eq $recoveryGrace) { $recoveryGrace = $Launcher.StartupDelaySeconds }
    if ($attempts.Count -gt 0 -and (Get-Date) -lt $attempts[-1].AddSeconds($recoveryGrace)) {
        Set-ManagerStatus 'REOPENING UNEEKOR LAUNCHER'
        return $false
    }
    if ($running) {
        $launcherProcessId = Update-UneekorLauncherWindow $Launcher
        Update-UneekorTrayRecovery $launcherProcessId
        return $true
    }
    $script:UneekorWindowInTray = $false

    if ($PastGrace -and $Launcher.RestartIfClosed) {
        # Supporting applications are recovered once at the start of the watchdog.
        if ($script:RestartLocked[$name]) { Set-ManagerStatus 'UNEEKOR RECOVERY FAILED' }
        else { Set-ManagerStatus 'REOPENING UNEEKOR LAUNCHER' }
    } else { Set-ManagerStatus 'UNEEKOR LAUNCHER OFFLINE' }
    return $false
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
            $script:UneekorInitialProbeUntil = (Get-Date).AddSeconds(8)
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
                    $script:UneekorSelectionIdentity = $identity
                    Write-SimLog 'Requested the GSPro tile in Uneekor Launcher. Waiting for a test shot.'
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
        if ($window -ne [IntPtr]::Zero -and -not $script:UneekorPageProbe) {
            $selectGSPro = ($script:StartupShotPending -or $script:UneekorShotPending) -and
                ($script:GSProRecoveryPending -or $process.StartTime -ge $script:SequenceStartedAt) -and
                $script:UneekorSelectionIdentity -ne $identity -and
                ($script:DeferredGSProStartup -or $script:ProcessStates['GSPro'])
            $script:UneekorPageProbe = @{ Identity = $identity; StartedAt = Get-Date; Task = [Native.UneekorPageProbe]::Start($window, $process.Id, $selectGSPro) }
        }
        if ($window -ne [IntPtr]::Zero -and $script:UneekorPageStatus -eq 'Unknown' -and (Get-Date) -lt $script:UneekorInitialProbeUntil) {
            return 'Checking'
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
    param([string]$Message)
    if ($script:StartupShotPending) { $script:StartupShotVerified = $true }
    $script:StartupShotPending = $false
    $script:GSProRecoveryPending = $false
    $script:UneekorShotPending = $false
    $script:ConfirmedUneekorIdentity = $script:ProcessStates['UneekorLauncher']
    $maintenanceButton.Enabled = $true
    Write-SimLog $Message
}

function Invoke-GSProRecovery {
    param($GSPro)
    if (-not $script:GSProRecoveryPending) {
        $script:GSProRecoveryPending = $true
        $script:StartupShotPending = $true
        $script:StartupShotVerified = $false
        $script:StartupShotNotBeforeUtc = [DateTime]::UtcNow
        $script:UneekorSelectionIdentity = $null
        Write-SimLog 'GSPro exited. A fresh test shot is required after recovery.' 'WARN'
    }

    $attempts = @($script:RestartHistory[$GSPro.ProcessName] | Where-Object { $null -ne $_ })
    $recoveryGrace = Get-ConfigValue $GSPro 'RecoveryGraceSeconds'
    if ($null -eq $recoveryGrace) { $recoveryGrace = $script:Config.Watchdog.InitialGraceSeconds }
    $launcherName = [IO.Path]::GetFileNameWithoutExtension($GSPro.StartupExecutable)
    $startupLauncher = [pscustomobject]@{ ProcessName = $launcherName; Executable = $GSPro.StartupExecutable; DisplayName = 'GSPro Launcher' }
    $launcherProcesses = @(Get-AppProcess $startupLauncher)
    if ($launcherProcesses.Count) {
        $latestStart = ($launcherProcesses | Sort-Object StartTime -Descending | Select-Object -First 1).StartTime
        if ((Get-Date) -gt $latestStart.AddSeconds([Math]::Max(120, $recoveryGrace))) {
            Write-SimLog 'GSPro Launcher timed out without opening GSPro. Closing it before bounded recovery.' 'WARN'
            Stop-SimApp $startupLauncher
            if (Test-AppRunning $startupLauncher) {
                Set-ManagerStatus 'RECOVERY FAILED'
                return
            }
        } else {
            Set-ManagerStatus 'REOPENING GSPRO'
            return
        }
    }
    if ($attempts.Count -and (Get-Date) -lt $attempts[-1].AddSeconds($recoveryGrace)) {
        Set-ManagerStatus 'REOPENING GSPRO'
        return
    }

    if (-not (Test-GSProProjectorReady $GSPro)) {
        Set-ManagerStatus 'WAITING FOR PROJECTOR'
        return
    }

    if (Test-RestartAllowed $GSPro) {
        $connector = $script:Config.Applications | Where-Object ProcessName -eq 'GSPconnect' | Select-Object -First 1
        if ($connector) { Stop-SimApp $connector }
    }
    Restart-ProtectedApp $GSPro -SkipStartupDelay
    $status = if ($script:RestartLocked[$GSPro.ProcessName]) { 'RECOVERY FAILED' } else { 'REOPENING GSPRO' }
    Set-ManagerStatus $status
}

function Invoke-Watchdog {
    if ($script:ShuttingDown) { return }
    $normalInterval = [int]$script:Config.Watchdog.CheckIntervalSeconds * 1000
    $script:WatchdogTimer.Interval = if (-not $script:MaintenanceMode -and
        ($script:StartupShotPending -or $script:UneekorShotPending -or $script:DeferredGSProStartup)) {
        [Math]::Min(1000, $normalInterval)
    } else { $normalInterval }
    if ($script:WindowHelperAvailable) {
        $repairProcessId = [Native.WindowActions]::FindGSProConnectRepairDialog()
        if ($repairProcessId -ne $script:GSProConnectRepairProcessId) {
            if ($repairProcessId) {
                Write-SimLog "GSPro Connect displayed 'Missing Critical Files' (dialog PID=$repairProcessId). The dialog reports a connector crash or missing files." 'ERROR'
            } elseif ($script:GSProConnectRepairProcessId) {
                Write-SimLog 'GSPro Connect Missing Critical Files dialog is no longer visible.'
            }
            $script:GSProConnectRepairProcessId = $repairProcessId
        }
    }
    if ($script:MaintenanceMode) {
        foreach ($app in $script:Config.Applications) { $null = Update-AppState $app }
        return
    }
    # The vendor installer can run elevated, making its path inaccessible.
    # Its exact process name is used only to pause recovery, never to close it.
    if (Get-Process -Name 'UneekorLauncher_Update' -ErrorAction SilentlyContinue) {
        if ($null -eq $script:UneekorUpdateSeenAt) {
            $script:UneekorUpdateSeenAt = Get-Date
            Write-SimLog 'Uneekor installer detected. Pausing automatic launches until installation completes.'
        }
        $script:StartedAt = Get-Date
        $script:StartupShotNotBeforeUtc = [DateTime]::UtcNow
        foreach ($app in $script:Config.Applications) { $null = Update-AppState $app }
        $status = if ((Get-Date) -gt $script:UneekorUpdateSeenAt.AddMinutes(15)) { 'UNEEKOR UPDATE NEEDS ATTENTION' } else { 'UNEEKOR UPDATING' }
        Set-ManagerStatus $status
        return
    }
    if ($null -ne $script:UneekorUpdateSeenAt) {
        if ((Get-Date) -lt $script:StartedAt.AddSeconds([int]$script:Config.Watchdog.InitialGraceSeconds)) {
            Set-ManagerStatus 'WAITING AFTER UNEEKOR UPDATE'
            return
        }
        $script:UneekorUpdateSeenAt = $null
        $script:StartupShotPending = $true
        $script:StartupShotVerified = $false
        $script:UneekorShotPending = $true
        $script:ConfirmedUneekorIdentity = $null
        $script:UneekorSelectionIdentity = $null
        $script:SequenceStartedAt = $script:StartedAt
        Write-SimLog 'Uneekor update finished. Resuming recovery and requiring a fresh shot with Uneekor data.'
    }
    $pastGrace = (Get-Date) -gt $script:StartedAt.AddSeconds([int]$script:Config.Watchdog.InitialGraceSeconds)
    # Keep supporting applications supervised during projector and shot waits.
    foreach ($supportApp in $script:Config.Applications) {
        if ($supportApp.ProcessName -eq 'GSPro') { continue }
        $running = Update-AppState $supportApp
        if (-not $running -and $pastGrace -and $supportApp.Required -and $supportApp.RestartIfClosed) {
            $attempts = @($script:RestartHistory[$supportApp.ProcessName] | Where-Object { $null -ne $_ })
            $grace = Get-ConfigValue $supportApp 'RecoveryGraceSeconds'
            if ($null -eq $grace) { $grace = $script:Config.Watchdog.InitialGraceSeconds }
            if (-not $attempts.Count -or (Get-Date) -ge $attempts[-1].AddSeconds($grace)) {
                Restart-ProtectedApp $supportApp -SkipStartupDelay
            }
        }
    }
    if ($script:DeferredGSProStartup) {
        $app = $script:DeferredGSProStartup
        if (-not (Test-AppRunning $app) -and -not (Test-GSProProjectorReady $app)) {
            $script:GSProSelectionDeadline = $null
            Set-ManagerStatus 'WAITING FOR PROJECTOR'
            return
        }
    }
    $pastGrace = (Get-Date) -gt $script:StartedAt.AddSeconds([int]$script:Config.Watchdog.InitialGraceSeconds)
    $launcher = if ((Get-ConfigValue $script:Config 'ConfirmStartupShot') -eq $true) {
        $script:Config.Applications | Where-Object { $_.Required -and $_.ProcessName -eq 'UneekorLauncher' } | Select-Object -First 1
    }
    $launcherAvailable = -not $launcher -or (Test-UneekorLauncherAvailable $launcher $pastGrace)
    $shotPending = $script:StartupShotPending -or $script:UneekorShotPending
    if ($shotPending -or -not $launcherAvailable) {
        foreach ($app in $script:Config.Applications) {
            if ($app -ne $launcher) { $null = Update-AppState $app }
        }
    }
    if (-not $launcherAvailable) { return }
    if ($launcher) {
        $uneekorPage = Get-UneekorPageStatus $launcher
        if ($uneekorPage -eq 'SignIn') {
            $script:StartupShotNotBeforeUtc = [DateTime]::UtcNow
            if (-not $script:StartupShotPending) {
                $script:UneekorShotPending = $true
                $script:ConfirmedUneekorIdentity = $null
            }
            if (-not $shotPending) {
                foreach ($app in $script:Config.Applications) {
                    if ($app -ne $launcher) { $null = Update-AppState $app }
                }
            }
            Set-ManagerStatus 'SIGN IN TO UNEEKOR'
            return
        }
        if ($uneekorPage -eq 'Checking' -and ($script:StartupShotPending -or $script:UneekorShotPending)) {
            Set-ManagerStatus 'CHECKING UNEEKOR'
            return
        }
    }
    if ($script:DeferredGSProStartup) {
        $app = $script:DeferredGSProStartup
        $script:DeferredGSProStartup = $null
        $script:StartedAt = Get-Date
        Set-ManagerStatus 'STARTING'
        $null = Start-SimApp $app
        return
    }
    $gsPro = $script:Config.Applications | Where-Object {
        $_.ProcessName -eq 'GSPro' -and $_.Required -and $_.RestartIfClosed -and (Get-ConfigValue $_ 'StartupExecutable')
    } | Select-Object -First 1
    if ($gsPro -and -not (Update-AppState $gsPro) -and ($pastGrace -or $script:StartupShotVerified)) {
        Invoke-GSProRecovery $gsPro
        return
    }
    # Require shot verification after recovering missing supporting applications.
    if ($script:StartupShotPending -or $script:UneekorShotPending) {
        $waitingForPlay = $false
        foreach ($app in $script:Config.Applications) {
            if ($script:StartupShotPending -and (Get-ConfigValue $app 'AutoPlayGSProDialog') -eq $true -and
                (Update-StartupPlayDialog $app)) {
                $waitingForPlay = $true
            }
        }
        $status = if ($waitingForPlay) { 'WAITING FOR GSPRO PLAY' }
        elseif (Get-StartupProcessIdentity) {
            if ($script:UneekorShotPending) { 'VERIFY UNEEKOR DATA' } else { 'CONFIRM STARTUP SHOT' }
        } elseif ($script:UneekorShotPending) { 'WAITING AFTER UNEEKOR RECOVERY' }
        else { 'WAITING FOR SIMULATOR APPS' }
        if ($status -in 'CONFIRM STARTUP SHOT', 'VERIFY UNEEKOR DATA' -and $launcher -and (Test-CurrentStartupShot)) {
            $message = if ($script:UneekorShotPending) { 'GSPro acknowledged a fresh shot and Uneekor sent its media after recovery. Resuming monitoring.' }
            else { 'GSPro acknowledged a fresh startup shot. Resuming monitoring.' }
            Complete-ShotCheck $message
        } else {
            if ($script:UneekorWindowInTray -and $status -in 'WAITING FOR SIMULATOR APPS', 'WAITING AFTER UNEEKOR RECOVERY') {
                $status = 'UNEEKOR LAUNCHER IN TRAY'
            }
            Set-ManagerStatus $status
            return
        }
    }
    $allHealthy = $true
    $recovering = $false
    $locked = $false
    foreach ($app in $script:Config.Applications) {
        $running = if ($app -eq $launcher) { $true } elseif ($app -eq $gsPro) { [bool]$script:ProcessStates[$app.ProcessName] } else { Update-AppState $app }
        if (-not $app.Required) { continue }
        if ($running) {
            Hide-AppWindow $app
        } else {
            $allHealthy = $false
            if ($pastGrace -and $app.RestartIfClosed) {
                $recovering = $true
                if ($app.ProcessName -eq 'GSPro') { Restart-ProtectedApp $app }
                if ($script:RestartLocked[$app.ProcessName]) { $locked = $true }
            }
        }
    }
    if ($locked) {
        Set-ManagerStatus 'RECOVERY FAILED'
    } elseif ($allHealthy) {
        $status = if ($script:UneekorWindowInTray) { 'UNEEKOR LAUNCHER IN TRAY' } else { 'CORE PROCESSES RUNNING' }
        Set-ManagerStatus $status
    } else {
        $status = if ($recovering) { 'RECOVERING' } elseif (-not $pastGrace) { 'STARTING' } else { 'MONITORING' }
        Set-ManagerStatus $status
    }
}

function Confirm-StaffAction {
    param([string]$Action)
    $message = "${Action}? This control is intended for staff."
    return [Windows.Forms.MessageBox]::Show($script:Form, $message, $applicationTitle, 'YesNo', 'Warning') -eq 'Yes'
}

function Confirm-StartupShot {
    if ($script:MaintenanceMode -or -not ($script:StartupShotPending -or $script:UneekorShotPending)) { return }
    Invoke-Watchdog
    if (-not $script:ConfirmShotButton.Enabled) { return }
    $identity = Get-StartupProcessIdentity
    if (-not $identity) { return }
    $action = if ($script:UneekorShotPending) { 'Confirm the test shot and its Uneekor data appeared in GSPro and start monitoring' }
    else { 'Confirm the test shot appeared in GSPro and start monitoring' }
    if (-not (Confirm-StaffAction $action)) { return }
    Invoke-Watchdog
    if (-not $script:ConfirmShotButton.Enabled -or (Get-StartupProcessIdentity) -ne $identity) {
        Write-SimLog 'Simulator startup state changed during confirmation. Confirm a new test shot in the current session.' 'WARN'
        return
    }
    Complete-ShotCheck 'Staff confirmed a new shot registered in GSPro. Resuming monitoring.'
    Invoke-Watchdog
}

function Invoke-SafeShutdown {
    $action = if ($script:Config.Shutdown.PowerOffWindows) { 'Close configured simulator software and shut down this computer' } else { "Close configured simulator software and exit $applicationName (Windows will remain on)" }
    if (-not (Confirm-StaffAction $action)) { return }
    $script:ShuttingDown = $true
    $script:MaintenanceMode = $true
    $script:WatchdogTimer.Stop()
    Set-ManagerStatus 'SHUTTING DOWN'
    $script:Form.Refresh()
    Write-SimLog 'Staff initiated safe shutdown.'
    foreach ($app in @($script:Config.Applications)[-1..-($script:Config.Applications.Count)]) {
        Stop-SimApp $app
    }
    $remaining = @($script:Config.Applications | Where-Object { Test-AppRunning $_ } | ForEach-Object { $_.DisplayName })
    $remainingDescription = if ($remaining.Count) { $remaining -join ', ' } else { 'None' }
    Write-SimLog "Application shutdown sequence complete. Configured applications still running: $remainingDescription"
    if ($script:Config.Shutdown.PowerOffWindows) {
        Stop-Computer
    } else {
        if ($remaining.Count) {
            [Windows.Forms.MessageBox]::Show($script:Form, "These apps are still running: $remainingDescription. Windows remains on.", $applicationTitle, 'OK', 'Warning') | Out-Null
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
        $result = [Native.WindowActions]::SetCurrentProcessExplicitAppUserModelID('CarolinaIndoorGolf.SimulatorManager')
        if ($result -ne 0) { throw "Taskbar application ID returned HRESULT $result." }
    } catch { Write-SimLog "Could not set the taskbar application ID: $($_.Exception.Message)" 'WARN' }
}

$script:Theme = @{
    Canvas      = [Drawing.ColorTranslator]::FromHtml('#101722')
    Surface     = [Drawing.ColorTranslator]::FromHtml('#192532')
    Log         = [Drawing.ColorTranslator]::FromHtml('#111B27')
    Border      = [Drawing.ColorTranslator]::FromHtml('#3A4C61')
    Text        = [Drawing.ColorTranslator]::FromHtml('#EDF3FA')
    Muted       = [Drawing.ColorTranslator]::FromHtml('#A8B9CD')
    Accent      = [Drawing.ColorTranslator]::FromHtml('#76E3CC')
    AccentHover = [Drawing.ColorTranslator]::FromHtml('#A0EEDD')
    AccentText  = [Drawing.ColorTranslator]::FromHtml('#0C2C26')
    Success     = [Drawing.ColorTranslator]::FromHtml('#86E6AB')
    Warning     = [Drawing.ColorTranslator]::FromHtml('#F6CD81')
    Danger      = [Drawing.ColorTranslator]::FromHtml('#FFC0C5')
    AlertRed    = [Drawing.ColorTranslator]::FromHtml('#44232D')
    AlertPulse  = [Drawing.ColorTranslator]::FromHtml('#63303D')
    Button      = [Drawing.ColorTranslator]::FromHtml('#233245')
    ButtonHover = [Drawing.ColorTranslator]::FromHtml('#30445A')
    Stop        = [Drawing.ColorTranslator]::FromHtml('#372733')
    StopHover   = [Drawing.ColorTranslator]::FromHtml('#4A3443')
}

function New-ManagerButton {
    param([string]$Text, [Drawing.Color]$Background, [Drawing.Color]$Foreground, [Drawing.Color]$Hover)
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.Dock = 'Fill'
    $button.Font = [Drawing.Font]::new('Segoe UI Semibold', 10)
    $button.FlatStyle = 'Flat'
    $button.UseVisualStyleBackColor = $false
    $button.BackColor = $Background
    $button.ForeColor = $Foreground
    $button.FlatAppearance.BorderColor = $script:Theme.Border
    $button.FlatAppearance.MouseOverBackColor = $Hover
    return $button
}

$script:Form = [Windows.Forms.Form]::new()
$script:Form.Text = $applicationTitle
$managerIcon = $null
try {
    $managerIcon = [Drawing.Icon]::new((Join-Path $PSScriptRoot 'assets\SimulatorManager.ico'))
    $script:Form.Icon = $managerIcon
} catch { Write-SimLog "Could not load the $applicationName icon: $($_.Exception.Message)" 'WARN' }
$script:Form.ClientSize = [Drawing.Size]::new(820, 582)
$script:Form.MinimumSize = [Drawing.Size]::new(680, 557)
$script:Form.StartPosition = 'CenterScreen'
$script:Form.Font = [Drawing.Font]::new('Segoe UI', 10)
$script:Form.BackColor = $script:Theme.Canvas
$script:Form.ForeColor = $script:Theme.Text
$script:ManagerRestoreState = [Windows.Forms.FormWindowState]::Normal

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
    $checkUpdatesItem.Add_Click({ Show-ManagerWindow; Start-SimCaddyUpdateCheck })
    $downloadUpdateItem = $managerTrayMenu.Items.Add('Download Update')
    $downloadUpdateItem.Enabled = $false
    $downloadUpdateItem.Add_Click({
        Show-ManagerWindow
        if ($script:AvailableUpdateDigest) { Start-SimCaddyUpdateCheck -DownloadDigest $script:AvailableUpdateDigest }
    })
}
$exitForUpdateItem = $managerTrayMenu.Items.Add("Exit for $applicationName maintenance")
$exitForUpdateItem.Add_Click({
    if (-not $script:MaintenanceMode) {
        [Windows.Forms.MessageBox]::Show('Enable Maintenance Mode before exiting the controller.', $applicationTitle) | Out-Null
        return
    }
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

$layout = [Windows.Forms.TableLayoutPanel]::new()
$layout.Dock = 'Fill'
$layout.Padding = [Windows.Forms.Padding]::new(26)
$layout.ColumnCount = 1
$layout.RowCount = 4
$null = $layout.RowStyles.Add([Windows.Forms.RowStyle]::new('Absolute', 105))
$script:StatusRow = [Windows.Forms.RowStyle]::new('Absolute', 128)
$null = $layout.RowStyles.Add($script:StatusRow)
$null = $layout.RowStyles.Add([Windows.Forms.RowStyle]::new('Percent', 100))
$null = $layout.RowStyles.Add([Windows.Forms.RowStyle]::new('Absolute', 48))
$script:Form.Controls.Add($layout)

$header = [Windows.Forms.Panel]::new()
$header.Dock = 'Fill'
$header.Margin = [Windows.Forms.Padding]::new(0)
$managerBadge = $null
$headerTextLeft = 0
try {
    $sourceBadge = [Drawing.Image]::FromFile((Join-Path $PSScriptRoot 'assets\SimulatorManagerBadge.png'))
    try { $managerBadge = [Drawing.Bitmap]::new($sourceBadge) }
    finally { $sourceBadge.Dispose() }
    $badge = [Windows.Forms.PictureBox]::new()
    $badge.Size = [Drawing.Size]::new(88, 88)
    $badge.SizeMode = 'Zoom'
    $badge.Image = $managerBadge
    $badge.TabStop = $false
    $badge.AccessibleName = 'Carolina Indoor Golf badge'
    $header.Controls.Add($badge)
    $headerTextLeft = 106
} catch { Write-SimLog "Could not load the Carolina Indoor Golf badge: $($_.Exception.Message)" 'WARN' }
$brand = [Windows.Forms.Label]::new()
$brand.Text = 'CAROLINA INDOOR GOLF'
$brand.Location = [Drawing.Point]::new($headerTextLeft, 8)
$brand.Font = [Drawing.Font]::new('Segoe UI Semibold', 9)
$brand.ForeColor = $script:Theme.Accent
$brand.AutoSize = $true
$header.Controls.Add($brand)
$title = [Windows.Forms.Label]::new()
$title.Text = $applicationTitle
$title.Location = [Drawing.Point]::new($headerTextLeft, 23)
$title.AutoSize = $true
$title.Font = [Drawing.Font]::new('Segoe UI Semibold', 25)
$header.Controls.Add($title)
$subtitle = [Windows.Forms.Label]::new()
$subtitle.Text = 'Startup, monitoring, and staff controls'
$subtitle.Location = [Drawing.Point]::new(($headerTextLeft + 2), 65)
$subtitle.AutoSize = $true
$subtitle.ForeColor = $script:Theme.Muted
$header.Controls.Add($subtitle)
$layout.Controls.Add($header, 0, 0)

$script:UpdateWorker = $null
$script:NextUpdateCheck = [DateTime]::MinValue
$script:UpdateTimer = $null
$script:AvailableUpdateDigest = ''
function Start-SimCaddyUpdateCheck([string]$DownloadDigest) {
    if (-not $UpdateWorkerPath -or ($script:UpdateWorker -and -not $script:UpdateWorker.HasExited)) { return }
    if ($script:UpdateWorker) { $script:UpdateWorker.Dispose(); $script:UpdateWorker = $null }
    $script:NextUpdateCheck = [DateTime]::UtcNow.AddMinutes(60)
    $downloadUpdateItem.Enabled = $false
    $subtitle.Text = if ($DownloadDigest) { 'Downloading the selected update...' } else { 'Checking for updates...' }
    try {
        $program = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}"' -f $UpdateWorkerPath
        if ($DownloadDigest) {
            if ($DownloadDigest -cnotmatch '^[A-F0-9]{64}$') { throw 'The selected update digest is invalid.' }
            $arguments += " -Action Download -ExpectedDigest $DownloadDigest"
        } else { $arguments += ' -Action Poll' }
        $script:UpdateWorker = Start-Process -FilePath $program -ArgumentList $arguments -WindowStyle Hidden -PassThru
    } catch { $subtitle.Text = 'Update check could not start.' }
}

if ($UpdateWorkerPath) {
    $subtitle.Text = 'Waiting for the first update check.'
    $script:UpdateTimer = [Windows.Forms.Timer]::new()
    $script:UpdateTimer.Interval = 3000
    $script:UpdateTimer.Add_Tick({
        if ([DateTime]::UtcNow -ge $script:NextUpdateCheck) { Start-SimCaddyUpdateCheck }
        if ($script:UpdateWorker -and -not $script:UpdateWorker.HasExited) { return }
        $script:AvailableUpdateDigest = ''
        $downloadUpdateItem.Enabled = $false
        try {
            if (Test-Path -LiteralPath $UpdateStatusPath) {
                $status = Get-Content -LiteralPath $UpdateStatusPath -Raw | ConvertFrom-Json
                $subtitle.Text = if ($status.Available -and $status.Available -ne $SimCaddyVersion) {
                    if ($status.PSObject.Properties['AvailableDigest'] -and
                        $status.AvailableDigest -cmatch '^[A-F0-9]{64}$' -and -not $status.StagedPath) {
                        $script:AvailableUpdateDigest = $status.AvailableDigest
                        $downloadUpdateItem.Enabled = $true
                    }
                    "$($status.Available) - $($status.Message)"
                } elseif ($status.Available -eq $SimCaddyVersion) { 'Up to date.' } else { [string]$status.Message }
            } elseif ($script:UpdateWorker -and $script:UpdateWorker.ExitCode -ne 0) { $subtitle.Text = 'Update check failed.' }
        } catch { $subtitle.Text = 'Update status is temporarily unavailable.' }
    })
}

$statusCard = [Windows.Forms.Panel]::new()
$script:StatusCard = $statusCard
$statusCard.Dock = 'Fill'
$statusCard.Padding = [Windows.Forms.Padding]::new(20, 11, 16, 8)
$statusCard.BackColor = $script:Theme.Surface
$script:StatusCaption = [Windows.Forms.Label]::new()
$script:StatusCaption.Font = [Drawing.Font]::new('Segoe UI Semibold', 9)
$script:StatusCaption.ForeColor = $script:Theme.Muted
$script:StatusCaption.Dock = 'Top'
$script:StatusCaption.Height = 22
$script:StateLabel = [Windows.Forms.Label]::new()
$script:StateLabel.Font = [Drawing.Font]::new('Segoe UI Semibold', 18)
$script:StateLabel.Dock = 'Top'
$script:StateLabel.Height = 34
$script:StateDetail = [Windows.Forms.Label]::new()
$script:StateDetail.Dock = 'Fill'
$script:StateDetail.ForeColor = $script:Theme.Muted
$script:StateDetail.Font = [Drawing.Font]::new('Segoe UI', 11)
$statusCard.Controls.Add($script:StateDetail)
$statusCard.Controls.Add($script:StateLabel)
$statusCard.Controls.Add($script:StatusCaption)

$script:ShotActions = [Windows.Forms.Panel]::new()
$script:ShotActions.Dock = 'Right'
$script:ShotActions.Width = 176
$script:ShotActions.Padding = [Windows.Forms.Padding]::new(12, 30, 0, 0)
$script:ConfirmShotButton = New-ManagerButton 'Confirm Shot' $script:Theme.Accent $script:Theme.AccentText $script:Theme.AccentHover
$script:ConfirmShotButton.Dock = 'Top'
$script:ConfirmShotButton.Height = 48
$script:ConfirmShotButton.Add_Click({ Confirm-StartupShot })
$monitoringNote = [Windows.Forms.Label]::new()
$monitoringNote.Text = 'Monitoring paused'
$monitoringNote.Dock = 'Top'
$monitoringNote.Height = 28
$monitoringNote.TextAlign = 'MiddleCenter'
$monitoringNote.ForeColor = $script:Theme.Muted
$script:ShotActions.Controls.Add($monitoringNote)
$script:ShotActions.Controls.Add($script:ConfirmShotButton)
$statusCard.Controls.Add($script:ShotActions)
$script:StatusAccent = [Windows.Forms.Panel]::new()
$script:StatusAccent.Width = 4
$statusFrame = [Windows.Forms.Panel]::new()
$statusFrame.Dock = 'Fill'
$statusFrame.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 14)
$script:StatusAccent.Dock = 'Left'
$statusFrame.Controls.Add($statusCard)
$statusFrame.Controls.Add($script:StatusAccent)
$layout.Controls.Add($statusFrame, 0, 1)
$script:SignInFlashTimer = [Windows.Forms.Timer]::new()
$script:SignInFlashTimer.Interval = 900
$script:SignInFlashTimer.Add_Tick({
    $script:StatusCard.BackColor = if ($script:StatusCard.BackColor -eq $script:Theme.AlertRed) { $script:Theme.AlertPulse }
    else { $script:Theme.AlertRed }
})
Set-ManagerStatus 'STARTING'

$activity = [Windows.Forms.Panel]::new()
$activity.Dock = 'Fill'
$activity.Margin = [Windows.Forms.Padding]::new(0, 0, 0, 16)
$activity.Padding = [Windows.Forms.Padding]::new(18, 12, 18, 14)
$activity.BackColor = $script:Theme.Log
$activityHeading = [Windows.Forms.Label]::new()
$activityHeading.Text = 'Activity log'
$activityHeading.Font = [Drawing.Font]::new('Segoe UI Semibold', 11)
$activityHeading.Dock = 'Top'
$activityHeading.Height = 30
$script:StatusBox = [Windows.Forms.RichTextBox]::new()
$script:StatusBox.Dock = 'Fill'
$script:StatusBox.Multiline = $true
$script:StatusBox.ReadOnly = $true
$script:StatusBox.DetectUrls = $false
$script:StatusBox.ScrollBars = 'Vertical'
$script:StatusBox.BorderStyle = 'None'
$script:StatusBox.BackColor = $script:Theme.Log
$script:StatusBox.ForeColor = $script:Theme.Muted
$script:StatusBox.Font = [Drawing.Font]::new('Consolas', 10)
$script:StatusBox.TabStop = $false
$script:StatusBox.AccessibleName = 'Activity log'
$activity.Controls.Add($script:StatusBox)
$activity.Controls.Add($activityHeading)
$layout.Controls.Add($activity, 0, 2)

$actions = [Windows.Forms.TableLayoutPanel]::new()
$actions.Dock = 'Fill'
$actions.Margin = [Windows.Forms.Padding]::new(0)
$actions.ColumnCount = 3
$actions.RowCount = 1
$null = $actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 33))
$null = $actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 34))
$null = $actions.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new('Percent', 33))
$layout.Controls.Add($actions, 0, 3)

$restartButton = New-ManagerButton 'Restart Software' $script:Theme.Button $script:Theme.Text $script:Theme.ButtonHover
$restartButton.Margin = [Windows.Forms.Padding]::new(0, 0, 6, 0)
$restartButton.Add_Click({ if (Confirm-StaffAction 'Restart simulator software') { Restart-SimulatorSequence } })
$actions.Controls.Add($restartButton, 0, 0)

$maintenanceButton = New-ManagerButton 'Maintenance Mode' $script:Theme.Accent $script:Theme.AccentText $script:Theme.AccentHover
$maintenanceButton.Margin = [Windows.Forms.Padding]::new(6, 0, 6, 0)
$maintenanceButton.Add_EnabledChanged({
    param($button)
    $button.BackColor = if ($button.Enabled) { $script:Theme.Accent } else { $script:Theme.Button }
    $button.ForeColor = if ($button.Enabled) { $script:Theme.AccentText } else { $script:Theme.Muted }
})
$maintenanceButton.Add_Click({
    $script:MaintenanceMode = -not $script:MaintenanceMode
    $maintenanceButton.Text = if ($script:MaintenanceMode) { 'Resume Monitoring' } else { 'Maintenance Mode' }
    if ($script:MaintenanceMode) { Set-ManagerStatus 'MAINTENANCE' }
    Write-SimLog "Maintenance mode set to $script:MaintenanceMode."
    Invoke-Watchdog
})
$actions.Controls.Add($maintenanceButton, 1, 0)

$shutdownButton = New-ManagerButton 'Safe Shutdown' $script:Theme.Stop $script:Theme.Danger $script:Theme.StopHover
$shutdownButton.Margin = [Windows.Forms.Padding]::new(6, 0, 0, 0)
$shutdownButton.Add_Click({ Invoke-SafeShutdown })
$actions.Controls.Add($shutdownButton, 2, 0)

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
            $event = [Threading.EventWaitHandle]::OpenExisting($UpdateHealthEvent, [Security.AccessControl.EventWaitHandleRights]::Modify)
            try { $null = $event.Set() } finally { $event.Dispose() }
        } catch { Write-SimLog "Could not report controller startup health: $($_.Exception.Message)" 'WARN' }
    })
}

$script:Form.Add_Shown({
    $script:ManagerTrayIcon.Visible = $true
    if ($StartMinimized) { $script:Form.Hide() }
    Start-SimulatorSequence
    $script:WatchdogTimer.Start()
    if ($script:UpdateHealthTimer) { $script:UpdateHealthTimer.Start() }
    if ($script:UpdateTimer) { $script:UpdateTimer.Start() }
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
    if ($script:UpdateHealthTimer) { $script:UpdateHealthTimer.Dispose() }
    if ($script:UpdateTimer) { $script:UpdateTimer.Dispose() }
    if ($script:UpdateWorker) { $script:UpdateWorker.Dispose() }
    $script:WatchdogTimer.Dispose()
    $script:SignInFlashTimer.Dispose()
    $script:ManagerTrayIcon.Visible = $false
    $script:ManagerTrayIcon.Dispose()
    $managerTrayMenu.Dispose()
    $script:Form.Dispose()
    if ($null -ne $managerIcon) { $managerIcon.Dispose() }
    if ($null -ne $managerBadge) { $managerBadge.Dispose() }
    $script:Mutex.ReleaseMutex()
    $script:Mutex.Dispose()
}
