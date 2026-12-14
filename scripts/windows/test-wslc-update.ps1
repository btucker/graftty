$ErrorActionPreference = 'Stop'
$update = Join-Path $PSScriptRoot 'Update-GrafttyWSLC.ps1'
$latest = 'ghcr.io/btucker/graftty-runner:latest'
$oldID = 'sha256:' + ('a' * 64)
$newID = 'sha256:' + ('b' * 64)
function Start-Sleep {}
function wslc.exe {
    $global:LASTEXITCODE = 0
    $line = $args -join ' '
    $calls.Add($line)
    switch -Wildcard ($line) {
        'container inspect *' {
            $mount = @{ Type='volume'; Destination='/home/runner'; Name='graftty-runner-home'; ReadWrite=$true }
            if ($scenario -eq 'wrongHome') { $mount.Name = 'other' }
            if ($scenario -eq 'case') { $mount.Destination = '/home/Runner' }
            $config = @{Image=$latest}
            if ($scenario -eq 'custom') { $config.Env = @('CUSTOM=1') }
            if ($scenario -eq 'pinned') { $config.Image = 'ghcr.io/btucker/graftty-runner:1.0.0' }
            $obj = @{ Id='original'; Image=$oldID; Config=$config; State=@{Running=$scenario -ne 'stopped'}
                      Mounts=@($mount); Ports=@{} }
            if ($scenario -eq 'ports') { $obj.Ports = @{'80/tcp'=@('80')} }
            if ($state.started) { $obj.Id='replacement'; $obj.Image=$state.started
                $obj.Labels=@{'io.graftty.update'=$state.label}
            }
            return ($obj | ConvertTo-Json -Depth 5)
        }
        'exec *' {
            if ($state.started -eq $newID -and $scenario -eq 'unhealthy') {
                $global:LASTEXITCODE = 1
                return 'OCI failed'
            }
            $state.checks++
            $busy = $scenario -eq 'busy' -or ($scenario -eq 'race' -and $state.checks -gt 1)
            $repos = if ($scenario -eq 'lost' -and $state.started -eq $newID) { 0 } else { 1 }
            return (@{running=$true; paneCount=[int]$busy; repositoryCount=$repos} | ConvertTo-Json)
        }
        'image inspect *' {
            if ($args[-1] -like '*:local-previous' -and !$state.tagged) {
                $global:LASTEXITCODE = 1
                return
            }
            $id = $oldID
            if ($args[-1] -eq $latest -and $state.pulled -and $scenario -ne 'same') { $id = $newID }
            return (@{Id=$id} | ConvertTo-Json)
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

foreach ($scenario in 'update','same','busy','race','stopped','wrongHome','case','pinned','ports','custom','offline','snapshot','collision','lost','unhealthy') {
    $calls = New-Object 'System.Collections.Generic.List[string]'
    $state = @{checks=0}
    $failed = $false
    try { & $update } catch {
        if ($scenario -notin 'wrongHome','case','pinned','ports','custom','offline','snapshot','collision','lost','unhealthy') { throw }
        $failed = $true
    }
    if ($scenario -in 'wrongHome','case','pinned','ports','custom' -and !$failed) { throw "Accepted $scenario" }
    $changed = $scenario -in 'update','unhealthy','lost','snapshot','collision'
    if ([bool]($calls -match '^container stop ') -ne $changed -or
        ($scenario -eq 'update' -and $state.started -ne $newID) -or
        ($scenario -in 'unhealthy','lost' -and (!$failed -or $state.started -ne $oldID)) -or
        ($scenario -eq 'snapshot' -and (!$state.restarted -or ($calls -match '^container rm '))) -or
        ($scenario -eq 'collision' -and (!$failed -or ($calls -match '^container stop replacement'))) -or
        ($scenario -eq 'offline' -and !$failed)) {
        throw "Failed $scenario : $calls"
    }
}
$global:LASTEXITCODE = 0

# Exercise the real task constructors on Windows without registering a task.
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    Import-Module ScheduledTasks
    function Get-ScheduledTask {}
    $originalData = $env:LOCALAPPDATA
    $temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    function Register-ScheduledTask($TaskName, $Description, $Action, $Trigger, $Principal, $Settings, [switch]$Force) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        if ($Principal.UserId -ne $sid -or $Principal.LogonType -ne 'Interactive' -or
            $Principal.RunLevel -ne 'Limited' -or [Xml.XmlConvert]::ToTimeSpan($Trigger.Repetition.Interval).TotalHours -ne 1 -or
            $Settings.MultipleInstances -ne 'IgnoreNew' -or $Action.Arguments -notlike '*Update-GrafttyWSLC.ps1*') {
            throw 'Unexpected WSLC task settings'
        }
        $state.registered = $true
    }
    try {
        $env:LOCALAPPDATA = $temp
        & $update -Install
        if (!$state.registered -or !(Test-Path (Join-Path $temp 'Graftty/Update-GrafttyWSLC.ps1'))) {
            throw 'Task installation failed'
        }
    } finally {
        $env:LOCALAPPDATA = $originalData
        if (Test-Path $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    }
}
