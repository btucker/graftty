$ErrorActionPreference = 'Stop'
$update = Join-Path $PSScriptRoot 'Update-GrafttyWSLC.ps1'
$latest = 'ghcr.io/btucker/graftty-runner:latest'
$oldID = 'sha256:' + ('a' * 64)
$newID = 'sha256:' + ('b' * 64)
function Start-Sleep {}
function Write-Inspection($item) {
    (ConvertTo-Json -InputObject @($item) -Depth 6) -split '\r?\n'
}
$stock = @{ Env=@('HOME=/home/runner','SHELL=/bin/bash'); Cmd=@('serve'); User='runner' }
function wslc.exe {
    $global:LASTEXITCODE = 0
    $line = $args -join ' '
    $calls.Add($line)
    switch -Wildcard ($line) {
        'container inspect *' {
            $mount = @{ Type='volume'; Destination='/home/runner'; Name='graftty-runner-home'; ReadWrite=$true }
            if ($scenario -eq 'wrongHome') { $mount.Name = 'other' }
            if ($scenario -eq 'case') { $mount.Destination = '/home/Runner' }
            $config = $stock.Clone()
            $config.Image = $latest
            $config.Env = @('SHELL=/bin/bash','HOSTNAME=graftty-runner','HOME=/home/runner')
            if ($scenario -eq 'emptyCmd') { $config.Cmd = @() }
            if ($scenario -eq 'hostname') { $config.Hostname = 'custom' }
            if ($scenario -eq 'custom') { $config.Env = @('CUSTOM=1') }
            if ($scenario -eq 'pinned') { $config.Image = 'ghcr.io/btucker/graftty-runner:1.0.0' }
            $obj = @{ Id='original'; Image=$oldID; Config=$config; State=@{Running=$scenario -ne 'stopped'}
                      Mounts=@($mount); Ports=@{} }
            if ($scenario -eq 'ports') { $obj.Ports = @{'80/tcp'=@('80')} }
            if ($state.started) { $obj.Id='replacement'; $obj.Image=$state.started
                $labels = @{'io.graftty.update'=$state.label}
                if ($scenario -eq 'lost') { $config.Labels = $labels } else { $obj.Labels = $labels }
            }
            return Write-Inspection $obj
        }
        'exec *' {
            if ($state.started -eq $newID -and $scenario -eq 'unhealthy') {
                $global:LASTEXITCODE = 1
                return 'OCI failed'
            }
            $state.checks++
            $busy = $scenario -eq 'busy' -or ($scenario -eq 'race' -and $state.checks -gt 1)
            $repos = if ($scenario -eq 'lost' -and $state.started -eq $newID) { 0 } else { 1 }
            $listener = $true
            if ($state.started -eq $newID) {
                $state.probes++
                $listener = $scenario -ne 'noTailcat' -and $state.probes -gt 1
            }
            $status = @{running=$true; paneCount=[int]$busy; repositoryCount=$repos; tailcat=$listener}
            return (($status | ConvertTo-Json) -split '\r?\n')
        }
        'image inspect *' {
            if ($args[-1] -like '*:local-previous' -and !$state.tagged) {
                $global:LASTEXITCODE = 1
                return
            }
            $id = $oldID
            if ($args[-1] -eq $latest -and $state.pulled -and $scenario -ne 'same') { $id = $newID }
            return Write-Inspection @{Id=$id; Config=$stock}
        }
        'pull *' {
            if ($scenario -eq 'offline') { $global:LASTEXITCODE = 1 }
            $state.pulled = $true
        }
        'image tag *' { $state.tagged = $true }
        'container stop *' {}
        'container rm *' {
            if (!$state.backedUp -or $args -contains '-v') { throw 'Removal without backup or with volumes' }
        }
        'container start original' { $state.restarted = $true }
        'run --rm *' {
            if ($line -like '*pre-update.tar*') {
                if ($scenario -eq 'snapshot') { $global:LASTEXITCODE = 1; return }
                if ($line -notlike '*state.json worktree-history*') { throw 'Incomplete state backup' }
                $state.backedUp = $true
            }
        }
        'run -d *' {
            if ($args -notcontains 'graftty-runner-home:/home/runner') { throw 'Missing persistent volume' }
            $state.started = if ($args[-1] -eq $latest) { $newID } else { $oldID }
            if ($scenario -eq 'collision') { throw 'Name already in use' }
            $state.label = ($args[($args.IndexOf('--label') + 1)] -split '=')[1]
            return 'replacement'
        }
        default { throw "Unexpected command $line" }
    }
}

$unsupported = 'wrongHome','case','pinned','ports','custom','hostname','emptyCmd'
$revert = 'unhealthy','lost','noTailcat'
$failures = $unsupported + $revert + @('offline','snapshot','collision')
$scenarios = $failures + @('update','same','busy','race','stopped')
foreach ($scenario in $scenarios) {
    $calls = New-Object 'System.Collections.Generic.List[string]'
    $state = @{checks=0; probes=0}
    $failed = $false
    try { & $update } catch {
        if ($scenario -notin $failures) { throw }
        $failed = $true
    }
    $changed = $scenario -in $revert -or $scenario -in 'update','snapshot','collision'
    if ($failed -ne ($scenario -in $failures) -or [bool]($calls -match '^container stop ') -ne $changed -or
        ($scenario -eq 'update' -and ($state.started -ne $newID -or $state.probes -ne 2)) -or
        ($scenario -in $revert -and $state.started -ne $oldID) -or
        ($scenario -eq 'snapshot' -and (!$state.restarted -or ($calls -match '^container rm '))) -or
        ($scenario -eq 'collision' -and ($calls -match '^container stop replacement'))) {
        throw "Failed $scenario : $calls"
    }
}
$global:LASTEXITCODE = 0

# Exercise the real task constructors on Windows without registering a task.
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    Import-Module ScheduledTasks
    function Get-ScheduledTask { $state.task }
    function Assert-Setting($field, $actual, [string[]]$expected) {
        if ($null -eq $actual -or [string]$actual -notin $expected) {
            throw "$field expected $expected, got '$actual'"
        }
    }
    $originalData = $env:LOCALAPPDATA
    $temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    function Register-ScheduledTask($TaskName, $Description, $Action, $Trigger, $Principal, $Settings, [switch]$Force) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $user = [string]$Principal.UserId
        if ($user -notmatch '^S-1-') {
            $user = ([Security.Principal.NTAccount]::new($user)).Translate([Security.Principal.SecurityIdentifier]).Value
        }
        Assert-Setting UserId $user $sid
        Assert-Setting TaskName $TaskName "Graftty WSLC updates ($sid)"
        Assert-Setting Force ([bool]$Force) $true
        # ScheduledTasks CIM properties can expose the underlying Task Scheduler enum values.
        Assert-Setting LogonType $Principal.LogonType @('Interactive','3')
        Assert-Setting RunLevel $Principal.RunLevel @('Limited','0')
        Assert-Setting MultipleInstances $Settings.MultipleInstances @('IgnoreNew','2')
        Assert-Setting Interval ([Xml.XmlConvert]::ToTimeSpan($Trigger.Repetition.Interval).TotalHours) 1
        Assert-Setting Limit ([Xml.XmlConvert]::ToTimeSpan($Settings.ExecutionTimeLimit).TotalMinutes) 30
        Assert-Setting DisallowStartIfOnBatteries $Settings.DisallowStartIfOnBatteries $false
        Assert-Setting StopIfGoingOnBatteries $Settings.StopIfGoingOnBatteries $false
        Assert-Setting Execute $Action.Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
        Assert-Setting Script ($Action.Arguments -like '*Update-GrafttyWSLC.ps1*') $true
        $state.task = @{ Description=$Description }
        $state.registrations++
    }
    try {
        $env:LOCALAPPDATA = $temp
        & $update -Install
        & $update -Install
        $state.task.Description = 'Someone else'
        try { & $update -Install } catch { if ($_ -notlike '*Task name already in use*') { throw } }
        if ($state.registrations -ne 2 -or !(Test-Path (Join-Path $temp 'Graftty/Update-GrafttyWSLC.ps1'))) {
            throw 'Task installation failed'
        }
    } finally {
        $env:LOCALAPPDATA = $originalData
        if (Test-Path $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    }
}
