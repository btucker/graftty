# Run on the Windows host. Only the standard Tailcat-only WSLC deployment is supported.
[CmdletBinding()]
param([switch] $Install)

$ErrorActionPreference = 'Stop'
$name = 'graftty-runner'
$latest = 'ghcr.io/btucker/graftty-runner:latest'
$previous = 'ghcr.io/btucker/graftty-runner:local-previous'
$volume = 'graftty-runner-home'

if ($Install) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $task = "Graftty WSLC updates ($sid)"
    $description = 'Check for stable Graftty runner image updates on WSLC.'
    $existing = Get-ScheduledTask -TaskName $task -TaskPath '\' -ErrorAction SilentlyContinue
    if ($existing -and $existing.Description -cne $description) { throw "Task name already in use: $task" }
    $directory = Join-Path $env:LOCALAPPDATA 'Graftty'
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $path = Join-Path $directory 'Update-GrafttyWSLC.ps1'
    if ($PSCommandPath -ne $path) { Copy-Item -LiteralPath $PSCommandPath -Destination $path -Force }
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $parameters = @{
        TaskName = $task
        Description = $description
        Action = New-ScheduledTaskAction -Execute $powershell -Argument (
            '-NoProfile -NonInteractive -WindowStyle Hidden -File "' + $path + '"')
        Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Hours 1)
        Principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited
        Settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (
            New-TimeSpan -Minutes 30) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    }
    Register-ScheduledTask @parameters -Force | Out-Null
    Write-Output "Installed $task"
    return
}

function Invoke-WSLC {
    $output = wslc.exe @args
    if ($LASTEXITCODE -ne 0) { throw "wslc $($args[0]) failed ($LASTEXITCODE): $output" }
    $output
}

function Get-Inspection($kind, $reference) {
    $raw = (Invoke-WSLC $kind inspect $reference) -join "`n"
    $item = (ConvertFrom-Json -InputObject $raw)[0]
    if (!$item.Id) { throw "Missing $kind ID for $reference" }
    return $item
}

function Get-RunnerStatus {
    $raw = (Invoke-WSLC exec $name graftty-runner status --json) -join "`n"
    $status = ConvertFrom-Json -InputObject $raw
    if ($status.running -ne $true -or $null -eq $status.paneCount -or $null -eq $status.repositoryCount) {
        throw 'Runner did not return live status'
    }
    return $status
}

function Start-Image($image, $expectedID, $expectedRepos, [bool]$requireTailcat = $false) {
    $launch = @('run','-d','--name',$name,'--hostname',$name,'--label',"io.graftty.update=$updateID",
        '-v',"${volume}:/home/runner",$image)
    Invoke-WSLC @launch | Out-Null
    if ((Get-Inspection container $name).Image -ne $expectedID) { throw 'Unexpected runner image' }
    for ($attempt = 0; $attempt -lt 15; $attempt++) {
        Start-Sleep -Seconds 2
        try { $ready = Get-RunnerStatus } catch {
            if (!(Get-Inspection container $name).State.Running) { throw "Runner exited on $image" }
            continue
        }
        if ($ready.repositoryCount -ne $expectedRepos) { throw 'Repository count changed after replacement' }
        if ($requireTailcat -and $ready.tailcat -ne $true) { continue }
        return
    }
    throw "Runner did not become ready on $image"
}

$updateID = [guid]::NewGuid().ToString()
$container = Get-Inspection container $name
if (!$container.State.Running) { Write-Output 'Runner stopped; skipping.'; return }
$mount = $container.Mounts
if ($mount.Count -ne 1 -or $mount[0].Type -ne 'volume' -or $mount[0].Name -cne $volume -or
    $mount[0].Destination -cne '/home/runner' -or !$mount[0].ReadWrite -or
    ($container.Config.Hostname -and $container.Config.Hostname -cne $name) -or
    $container.HostConfig.Privileged -or $container.HostConfig.CapAdd -or
    $container.HostConfig.PortBindings.PSObject.Properties.Name -or
    $container.HostConfig.AutoRemove -or $container.HostConfig.Memory -or $container.HostConfig.NanoCpus -or
    $container.HostConfig.NetworkMode -notin $null,'','bridge','default' -or
    $container.Ports.PSObject.Properties.Name -or $container.Config.Image -cnotin $latest,$previous -or
    $container.Image -notmatch '^(sha256:)?[a-f0-9]{64}$') {
    throw 'Expected the standard WSLC runner image, no published ports and one writable home volume'
}
if ((Get-RunnerStatus).paneCount -ne 0) { Write-Output 'Runner busy; deferring.'; return }

# Pin the current image before moving latest. Verify rollback works without a registry.
$rollback = $null
try { $rollback = Get-Inspection image $previous } catch { } # Missing before the first run.
if ($rollback.Id -ne $container.Image) {
    $local = $null
    try { $local = Get-Inspection image $latest } catch { } # Tag may have been removed.
    $source = if ($local.Id -eq $container.Image) { $latest } else { $container.Image }
    Invoke-WSLC image tag $source $previous | Out-Null
    $rollback = Get-Inspection image $previous
}
if ($rollback.Id -ne $container.Image) { throw 'Cannot pin previous runner image' }
# Container replacement cannot reproduce per-container overrides.
foreach ($field in 'Entrypoint','Cmd','User','WorkingDir','Env') {
    $actual = $container.Config.$field
    if ($null -eq $actual) { continue }
    $expected = $rollback.Config.$field
    if ($field -eq 'Env') {
        $actual = $actual | Where-Object { $_ -cne "HOSTNAME=$name" } | Sort-Object -CaseSensitive
        $expected = $expected | Sort-Object -CaseSensitive
    }
    if (($actual -join "`n") -cne ($expected -join "`n")) {
        throw "Custom runner $field requires a manual update"
    }
}
Invoke-WSLC pull $latest | Out-Null
$candidate = Get-Inspection image $latest
if ($candidate.Id -notmatch '^(sha256:)?[a-f0-9]{64}$') { throw 'Invalid image ID' }
if ($candidate.Id -eq $container.Image) { Write-Output 'Already current.'; return }
Invoke-WSLC run --rm --entrypoint /opt/graftty/libexec/graftty-runner $latest --help | Out-Null

# The pull can take minutes. Recheck the original container and live panes.
if ((Get-Inspection container $name).Id -ne $container.Id) { throw 'Runner changed during update' }
if ((Get-Inspection image $latest).Id -ne $candidate.Id) { throw 'Image changed during preflight' }
$before = Get-RunnerStatus
if ($before.paneCount -ne 0) { Write-Output 'Runner busy; deferring.'; return }
Invoke-WSLC container stop $container.Id | Out-Null
try {
    # Save manifest and sidecars together after shutdown, before a newer version can migrate them.
    $snapshot = @(
        'set -eu; umask 077; cd /home/runner/.local/share/graftty;'
        'set -- state.json; if test -d worktree-history; then set -- state.json worktree-history; fi;'
        'backup=$(mktemp ./update-backup.XXXXXX);'
        'trap ''rm -f -- $backup'' EXIT;'
        'tar -cf $backup $@; mv -T $backup pre-update.tar'
    ) -join ' '
    $backupArgs = @('run','--rm','-v',"${volume}:/home/runner",'--entrypoint','/bin/bash',$previous,'-c',$snapshot)
    Invoke-WSLC @backupArgs | Out-Null
    Invoke-WSLC container rm $container.Id | Out-Null
} catch {
    $failure = $_
    try { Invoke-WSLC container start $container.Id | Out-Null }
    catch { throw "Update failed ($failure) and the original runner could not restart: $_" }
    throw $failure
}
try {
    Start-Image $latest $candidate.Id $before.repositoryCount ($before.tailcat -eq $true)
    Write-Output "Updated to $($candidate.Id)"
} catch {
    $failure = $_
    # A failed run can leave an exited container or no container at all.
    $replacement = $null
    try { $replacement = Get-Inspection container $name } catch {}
    if ($replacement) {
        $owner = $replacement.Labels.'io.graftty.update'
        if (!$owner) { $owner = $replacement.Config.Labels.'io.graftty.update' }
        if ($owner -cne $updateID) {
            throw 'Container name belongs to another launch; refusing removal'
        }
        if ($replacement.State.Running) { Invoke-WSLC container stop $replacement.Id | Out-Null }
        Invoke-WSLC container rm $replacement.Id | Out-Null
    }
    Start-Image $previous $container.Image $before.repositoryCount
    throw "Restored previous image after update failure: $failure"
}
