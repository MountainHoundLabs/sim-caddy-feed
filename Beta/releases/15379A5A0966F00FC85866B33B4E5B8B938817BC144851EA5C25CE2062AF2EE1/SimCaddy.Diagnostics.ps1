[CmdletBinding()]
param(
    [switch]$Export,
    [switch]$ReviewWindows,
    [string]$Reason = 'Staff export',
    [string]$Version,
    [string]$Channel
)

function Get-SimCaddyDiagnosticDirectory {
    Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'SimCaddy\Diagnostics'
}

function Get-SimCaddyDiagnosticSignals {
    param([string[]]$Lines)
    $patterns = [ordered]@{
        PortBindFailure = '(?:address already in use|WSAEADDRINUSE|only one usage of each socket|failed to bind|\b10048\b)'
        ConnectionInterrupted = 'disconnected|connection.{0,32}(?:reset|refused|closed|fail|lost)|socketexception|broken pipe'
        ShotAcknowledged = 'Club & Ball Data received'
        ShotSent = 'AppConnectorGSPro\.SendShot(?:$|\s)'
        UneekorProbeTimeout = 'Uneekor.*(?:probe|page).*(?:timeout|timed out|exceeded|took \d+)'
        UnknownTcpOwner = 'unexpected PID is listening.*TCP port 921'
        ApplicationExit = '(?:GSPro|GSPconnect|UneekorLauncher).*\b(?:exited|unexpectedly closed)\b'
        NullReferenceException = '\bNullReferenceException\b'
        Recovery = 'recover|reopening'
        Shutdown = 'shutdown'
        Startup = 'startup|starting'
        Update = 'update'
        Warning = '\[(?:WARN|WRN)\]'
        Error = '\[(?:ERROR|ERR)\]|\bException\b'
    }
    foreach ($line in $Lines) {
        foreach ($signal in $patterns.Keys) {
            if ($line -notmatch $patterns[$signal]) { continue }
            $time = if ($line -match '^\[?(?<Time>\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:[.,]\d{1,7})?(?:Z|[+-]\d{2}:\d{2})?)') { $Matches.Time }
            [pscustomobject]@{ Time = $time; Signal = $signal }
            break
        }
    }
}

function Get-SimCaddyWindowsEvents {
    param([DateTime]$Since = (Get-Date).AddDays(-30))
    $filters = @(
        @{ LogName = 'System'; Id = 41,6008; StartTime = $Since }
        @{ LogName = 'Application'; Id = 1000,1001,1002; StartTime = $Since }
    )
    foreach ($filter in $filters) {
        foreach ($event in (Get-WinEvent -FilterHashtable $filter -MaxEvents 300 -ErrorAction SilentlyContinue)) {
            $provider = [string]$event.ProviderName
            $type = switch ("$($event.Id)/$provider") {
                '41/Microsoft-Windows-Kernel-Power' { 'UnexpectedRestart' }
                '6008/EventLog' { 'UnexpectedShutdown' }
                '1000/Application Error' { 'ApplicationError' }
                '1001/Windows Error Reporting' { 'WindowsErrorReport' }
                '1002/Application Hang' { 'ApplicationHang' }
            }
            if (-not $type) { continue }
            $app = $null
            if ($event.LogName -eq 'Application') {
                foreach ($property in $event.Properties) {
                    if ([string]$property.Value -match '(?i)(?:^|[\\/])(?<Name>GSPro|GSPconnect|UneekorLauncher|GSPLauncher)\.exe$') {
                        $app = $Matches.Name
                        break
                    }
                }
                if (-not $app) { continue }
            }
            [pscustomobject]@{ TimeUtc = $event.TimeCreated.ToUniversalTime().ToString('o'); Type = $type
                Id = [int]$event.Id; RecordId = [long]$event.RecordId; Application = $app }
        }
    }
}

function New-SimCaddyDiagnosticZip {
    param([string]$CaptureReason, [string]$InstalledVersion, [string]$ReleaseChannel)
    $directory = Get-SimCaddyDiagnosticDirectory
    $null = [IO.Directory]::CreateDirectory($directory)
    $zipPath = Join-Path $directory ('Sim-Caddy-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8) + '.zip')
    $appNames = 'GSPro','GSPconnect','UneekorLauncher','GSPLauncher','UneekorLauncher_Update'
    $processes = @(Get-Process -Name $appNames -ErrorAction SilentlyContinue)
    $owners = @($PID) + @($processes | ForEach-Object Id)
    $tcp = @()
    $tcpCollected = $false
    try {
        $tcp = @(Get-NetTCPConnection -ErrorAction Stop | Where-Object {
            $_.LocalPort -eq 921 -or $_.RemotePort -eq 921 -or $_.OwningProcess -in $owners
        } | Select-Object LocalPort,RemotePort,State,OwningProcess)
        $tcpCollected = $true
    } catch {}
    $device = $null
    try {
        $guid = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop).MachineGuid
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $device = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes("SimCaddy diagnostics $guid"))).Replace('-','').Substring(0,16) }
        finally { $hash.Dispose() }
    } catch {}
    $entries = [ordered]@{
        'capture.json' = [ordered]@{ TimeUtc = [DateTime]::UtcNow.ToString('o'); Reason = $CaptureReason; Device = $device
            Windows = [Environment]::OSVersion.Version.ToString(); SimCaddy = $InstalledVersion; Channel = $ReleaseChannel
            ControllerCapturePid = $PID; TcpCollectionSucceeded = $tcpCollected; EventLookbackDays = 30
            Privacy = 'Only classified log signals, timestamps and selected system fields are exported. Raw text, names, paths and network addresses are omitted.' }
        'processes.json' = @(foreach ($process in $processes) {
            $softwareVersion = try { $process.FileVersionInfo.FileVersion } catch { $null }
            if ($softwareVersion -notmatch '^\d+(?:\.\d+){1,5}$') { $softwareVersion = $null }
            $responding = try { if ($process.MainWindowHandle -ne [IntPtr]::Zero) { $process.Responding } } catch { $null }
            [pscustomobject]@{ Name = $process.ProcessName; Pid = $process.Id; Session = $process.SessionId
                Version = $softwareVersion; WindowResponding = $responding }
        })
        'tcp-ownership.json' = $tcp
        'windows-events.json' = @(Get-SimCaddyWindowsEvents)
    }
    $logSources = [ordered]@{
        'sim-caddy' = @{ Directory = (Join-Path $env:ProgramData 'SimulatorManager\Logs'); Pattern = '*.log' }
        'gspro' = @{ Directory = (Join-Path $env:USERPROFILE 'AppData\LocalLow\GSPro\GSPro'); Pattern = 'Player*.log' }
        'uneekor' = @{ Directory = (Join-Path $env:APPDATA 'UneekorLauncher'); Pattern = 'Log_*.txt' }
    }
    foreach ($label in $logSources.Keys) {
        $source = $logSources[$label]
        $index = 0
        $entries["$label-signals.json"] = @(foreach ($file in (Get-ChildItem -LiteralPath $source.Directory -File -Filter $source.Pattern -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 5)) {
            $index++
            [pscustomobject]@{ Log = $index; ModifiedUtc = $file.LastWriteTimeUtc.ToString('o')
                Signals = @(Get-SimCaddyDiagnosticSignals @(Get-Content -LiteralPath $file.FullName -Tail 1200 -ErrorAction SilentlyContinue)) }
        })
    }
    Add-Type -AssemblyName System.IO.Compression
    $stream = [IO.File]::Open($zipPath, 'CreateNew')
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
        try {
            foreach ($name in $entries.Keys) {
                $writer = [IO.StreamWriter]::new($zip.CreateEntry($name).Open())
                try { $writer.Write((ConvertTo-Json -InputObject $entries[$name] -Depth 6)) }
                finally { $writer.Dispose() }
            }
        } finally { $zip.Dispose() }
    } catch {
        $stream.Dispose()
        [IO.File]::Delete($zipPath)
        throw
    } finally { $stream.Dispose() }
    return $zipPath
}

if ($Export) {
    $ErrorActionPreference = 'Stop'
    New-SimCaddyDiagnosticZip $Reason $Version $Channel
} elseif ($ReviewWindows) {
    $directory = Get-SimCaddyDiagnosticDirectory
    $null = [IO.Directory]::CreateDirectory($directory)
    $statusFile = Join-Path $directory 'windows-review.json'
    $events = @(Get-SimCaddyWindowsEvents -Since (Get-Date).AddDays(-7))
    $review = [ordered]@{ CheckedUtc = [DateTime]::UtcNow.ToString('o'); Events = $events }
    [IO.File]::WriteAllText($statusFile, (ConvertTo-Json -InputObject $review -Depth 4))
}
