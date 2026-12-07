# Pure recovery policy. A process in an unknown state is never treated as missing.
function Get-SimCaddyRecoveryDecision {
    param($Apps, [bool]$ProjectorReady, [bool]$ProjectorDeferred, [bool]$PastGrace, [bool]$Paused)
    if ($Paused) { return 'None' }
    $gs = $Apps['GSPro']
    $launcher = $Apps['UneekorLauncher']
    $connector = $Apps['GSPconnect']
    foreach ($name in ($Apps.Keys | Sort-Object)) {
        if ($name -in 'GSPro','UneekorLauncher','GSPconnect') { continue }
        if ($Apps[$name].State -eq 'Missing' -and $Apps[$name].CanRestart -and $PastGrace) { return $name }
    }
    foreach ($core in @($gs,$launcher,$connector)) {
        if ($core -and $core.State -in 'Duplicate','Unknown') { return 'Staff' }
    }
    if ($gs -and $gs.State -eq 'Missing' -and $gs.CanRestart -and $PastGrace -and $ProjectorReady -and -not $ProjectorDeferred) {
        return 'GSPro'
    }
    $hung = $gs -and $gs.State -eq 'Running' -and $gs.Responding -eq $false
    if (!$hung -and $launcher -and $launcher.State -eq 'Missing' -and $launcher.CanRestart -and $PastGrace) { return 'UneekorLauncher' }
    if ($connector -and $connector.State -eq 'Missing' -and $connector.CanRestart -and $PastGrace -and
        (Test-SimCaddyConnectorReady $Apps $ProjectorDeferred)) { return 'GSPconnect' }
    foreach ($app in $Apps.Values) {
        if ($app.State -in 'Duplicate','Unknown') { return 'Staff' }
    }
    if ($gs -and $gs.State -eq 'Running' -and $gs.Responding -eq $false) { return 'GSProUnresponsive' }
    if ($gs -and $gs.State -eq 'Missing' -and -not $ProjectorReady) { return 'Projector' }
    return 'None'
}

function Test-SimCaddyConnectorReady {
    param($Apps, [bool]$ProjectorDeferred)
    $gs = $Apps['GSPro']
    $launcher = $Apps['UneekorLauncher']
    return (-not $ProjectorDeferred -and $null -ne $gs -and $gs.State -eq 'Running' -and
        $gs.GameWindow -and $gs.Responding -eq $true -and $null -ne $launcher -and
        $launcher.State -eq 'Running' -and $launcher.Responding -ne $false)
}

function Get-SimCaddyPortOwners {
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($line -match '^\s*TCP\s+\S+:921\s+\S+\s+LISTENING\s+(?<Owner>\d+)\s*$') { [int]$Matches.Owner }
    }
}

function Get-SimCaddyConnectionKey {
    param([string[]]$Lines, [int[]]$OwnerIds)
    $connections = foreach ($line in $Lines) {
        if ($line -match '^\s*TCP\s+(?<Local>\S+)\s+(?<Remote>\S+)\s+ESTABLISHED\s+(?<Owner>\d+)\s*$' -and
            ($Matches.Local.EndsWith(':921') -or $Matches.Remote.EndsWith(':921')) -and
            [int]$Matches.Owner -in $OwnerIds) {
            "$($Matches.Owner)|$($Matches.Local)|$($Matches.Remote)"
        }
    }
    return (@($connections | Sort-Object -Unique) -join ';')
}

function Test-SimCaddyPeerPair([string]$Key) {
    $peers = @{}
    foreach ($entry in $Key.Split(';')) {
        $owner,$local,$remote = $entry.Split('|')
        if (!$remote) { continue }
        if ($peers["$remote|$local"] -and $peers["$remote|$local"] -ne $owner) { return $true }
        $peers["$local|$remote"] = $owner
    }
    return $false
}

function Get-SimCaddyReadiness($Shot,$Connection) {
    if ($Shot -eq 'Acknowledged') {
        if ($Connection -eq 'Established') { return 'SHOT ACKNOWLEDGED' }
        return 'ACKNOWLEDGED - CHECK CONNECTION'
    }
    if ($Connection -ne 'Established') { return 'CHECK CONNECTION' }
    if ($Shot -eq 'Processed') { return 'HEALTHY' }
    return 'CORE PROCESSES RUNNING'
}

function Update-SimCaddyGenerations {
    $launcher = $script:AppObservations['UneekorLauncher']
    $game = $script:AppObservations['GSPro']
    $connector = $script:AppObservations['GSPconnect']
    if ($connector -and $connector.State -eq 'Running') { $script:ConnectStartup = $false }
    if ($launcher -and $launcher.Generation) {
        if ($script:LauncherGeneration -and $launcher.Generation -ne $script:LauncherGeneration) {
            Request-SimCaddyShotCheck 'Launcher replaced.' -RequireUneekorMedia
        }
        $script:LauncherGeneration = $launcher.Generation
    }
    if ($game -and $script:GameGeneration -and $game.State -eq 'Missing') {
        if ($connector -and $connector.State -eq 'Running') { $script:RecycleConnector = $connector.Generation }
        $script:GameGeneration = ''
        $script:GSProRecoveryPending = $false
    }
    if ($game -and $game.Generation -and $game.Generation -ne $script:GameGeneration) {
        $script:GameGeneration = $game.Generation
        $script:PlayedGeneration = $false
        $script:RecycleConnector = ''
    }
}

function Get-NextRecoveryAction($ProjectorReady,$PastGrace) {
    # Consider each missing app separately so a blocked or slow launch cannot monopolize the timer.
    $snapshot = @{}
    $names = @($script:AppObservations.Keys | Sort-Object)
    $locked = $false
    foreach ($name in $names) {
        $item = $script:AppObservations[$name].PSObject.Copy()
        $item.CanRestart = $false
        $snapshot[$name] = $item
    }
    $deferred = [bool]$script:DeferredGSProStartup
    for ($i=0; $i -lt $names.Count; $i++) {
        $index = ($script:NextDecision + $i) % $names.Count
        $name = $names[$index]
        $item = $snapshot[$name]
        $initial = $name -eq 'GSPconnect' -and $script:ConnectStartup
        if ($item.State -ne 'Missing' -or (!$initial -and (!$PastGrace -or !$script:AppObservations[$name].CanRestart))) { continue }
        if ($name -eq 'GSPconnect' -and $script:GSProConnectRepairProcessId) { continue }
        if ($script:PendingStarts[$name] -gt (Get-Date)) { continue }
        if (!(Test-RestartAllowed $item.App)) {
            $locked = $true
            if (!$script:RestartLocked[$name]) { Write-SimLog "$name reached its restart limit." 'WARN' }
            $script:RestartLocked[$name] = $true
            continue
        }
        $item.CanRestart = $true
        $action = Get-SimCaddyRecoveryDecision $snapshot $ProjectorReady $deferred $true $false
        $item.CanRestart = $false
        if ($action -eq $name) {
            $script:NextDecision = $index + 1
            return $action
        }
    }
    $status = Get-SimCaddyRecoveryDecision $snapshot $ProjectorReady $deferred $false $false
    if ($locked -and $status -eq 'None') { return 'Locked' }
    return $status
}

function Test-SimCaddyTileEligible($Game, $Selection) {
    if ($script:MaintenanceMode -or !$script:StartupShotPending -or $script:DeferredGSProStartup -or
        $script:TileIdentity -eq $Selection -or $script:ConfirmedShotIdentity -or $script:PlayedGeneration -or
        !$Game -or $Game.State -ne 'Running' -or !$Game.GameWindow -or $Game.Responding -ne $true -or
        !$script:LastGSProLaunchRequest) { return $false }
    $started = $Game.Processes[0].StartTime
    return $started -ge $script:LastGSProLaunchRequest -and $started -le $script:LastGSProLaunchRequest.AddMinutes(2)
}
