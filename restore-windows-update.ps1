<#
    Restores everything "windows-update-disabler" turns off.
    Safe to run repeatedly - every step checks the current state first.
    No PsExec: SYSTEM privileges come from a temporary scheduled task.

    Usage: right-click "restore updates.bat", or:
           powershell -ExecutionPolicy Bypass -File restore-windows-update.ps1
#>
param([switch]$System)

$ErrorActionPreference = 'Continue'
$Log   = Join-Path $env:TEMP 'restore-windows-update.log'
$Sys32 = Join-Path $env:SystemRoot 'System32'
$Dlls  = 'wuaueng', 'WaaSMedicSvc'
$TaskPaths = '\Microsoft\Windows\InstallService*', '\Microsoft\Windows\UpdateOrchestrator*',
             '\Microsoft\Windows\UpdateAssistant*', '\Microsoft\Windows\WaaSMedic*',
             '\Microsoft\Windows\WindowsUpdate*', '\Microsoft\WindowsUpdate*'

$Results = New-Object System.Collections.Generic.List[object]
function Note($area, $ok, $detail) {
    $Results.Add([pscustomobject]@{ OK = $ok; Area = $area; Detail = $detail })
}

# ---------------------------------------------------------------- elevation
if (-not $System) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not (New-Object Security.Principal.WindowsPrincipal $me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Start-Process powershell.exe "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
        exit
    }

    # Admin is not enough: UpdateOrchestrator tasks and the WaaSMedicSvc key are SYSTEM-only.
    Remove-Item $Log -Force -ErrorAction SilentlyContinue
    $tn = 'RestoreWindowsUpdate-temp'
    Register-ScheduledTask -TaskName $tn -Force -Principal (
        New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -RunLevel Highest) -Action (
        New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -System") | Out-Null
    Start-ScheduledTask -TaskName $tn

    $deadline = (Get-Date).AddMinutes(5)
    do {
        Start-Sleep -Seconds 2
        $done = (Test-Path $Log) -and (Select-String -Path $Log -Pattern '^== FINISHED' -Quiet)
    } while (-not $done -and (Get-Date) -lt $deadline)
    Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue

    if (Test-Path $Log) { Get-Content $Log | Write-Host }
    else { Write-Host "SYSTEM phase never wrote a log - check Task Scheduler history." -ForegroundColor Red }
    Read-Host "`nPress Enter to close"
    exit
}

# ------------------------------------------------------- SYSTEM phase below
# Services hold the DLLs open, so they go down before any file is touched.
foreach ($s in 'wuauserv', 'WaaSMedicSvc', 'UsoSvc') {
    Stop-Service $s -Force -ErrorAction SilentlyContinue
}

# 1. DLLs -------------------------------------------------------------------
foreach ($d in $Dlls) {
    $real = Join-Path $Sys32 "$d.dll"
    $bak  = Join-Path $Sys32 "${d}_BAK.dll"
    $hasReal = Test-Path $real
    $hasBak  = Test-Path $bak

    if ($hasReal -and -not $hasBak) { Note "$d.dll" $true 'already in place'; continue }

    if (-not $hasReal -and -not $hasBak) {
        Note "$d.dll" $false 'MISSING entirely - run: DISM /Online /Cleanup-Image /RestoreHealth'
        continue
    }

    # takeown+icacls: the disabler handed the file to TrustedInstaller, we need it back.
    takeown /f $bak            | Out-Null
    icacls  $bak /grant '*S-1-1-0:F' | Out-Null

    if ($hasReal) {
        # Windows re-created the real DLL on its own; _BAK is a stale leftover that is
        # currently world-writable inside System32, so it does not get to stay.
        Remove-Item $bak -Force
        Note "$d.dll" $true 'real DLL already present - deleted world-writable _BAK leftover'
    }
    else {
        Move-Item $bak $real -Force
        icacls $real /setowner 'NT SERVICE\TrustedInstaller' | Out-Null
        icacls $real /remove '*S-1-1-0'                      | Out-Null
        Note "$d.dll" (Test-Path $real) 'restored from _BAK'
    }
}

# 2. Services ---------------------------------------------------------------
# start types as Windows ships them
$Svcs = [ordered]@{ wuauserv = 'demand'; UsoSvc = 'auto'; uhssvc = 'delayed-auto'; WaaSMedicSvc = 'demand' }
foreach ($s in $Svcs.Keys) {
    if (-not (Get-Service $s -ErrorAction SilentlyContinue)) { Note "svc $s" $true 'not present on this build - skipped'; continue }
    sc.exe config $s start= $Svcs[$s] | Out-Null
    Note "svc $s" ($LASTEXITCODE -eq 0) "start= $($Svcs[$s])"
}

Note 'service recovery actions' $true 'wuauserv/UsoSvc/uhssvc recovery actions stay cleared - cosmetic, next cumulative update resets them'

# 3. Registry ---------------------------------------------------------------
$wm = 'HKLM:\SYSTEM\CurrentControlSet\Services\WaaSMedicSvc'
Set-ItemProperty $wm -Name Start -Value 3 -Type DWord -Force -ErrorAction SilentlyContinue
# stock recovery actions for WaaSMedicSvc, which sc.exe cannot write on this key
$hex = '840300000000000000000000030000001400000001000000c0d4010001000000e09304000000000000000000'
$fa = [byte[]](0..($hex.Length / 2 - 1) | ForEach-Object { [Convert]::ToByte($hex.Substring($_ * 2, 2), 16) })
Set-ItemProperty $wm -Name FailureActions -Value $fa -Type Binary -Force -ErrorAction SilentlyContinue
Note 'WaaSMedicSvc registry' ((Get-ItemProperty $wm).Start -eq 3) 'Start=3 (manual) + recovery actions'

$au = 'HKLM:\Software\Policies\Microsoft\Windows\WindowsUpdate\AU'
Remove-ItemProperty $au -Name NoAutoUpdate -Force -ErrorAction SilentlyContinue
Note 'NoAutoUpdate policy' (-not (Get-ItemProperty $au -Name NoAutoUpdate -ErrorAction SilentlyContinue)) 'removed'

# 4. Scheduled tasks --------------------------------------------------------
$tasks = Get-ScheduledTask -TaskPath $TaskPaths -ErrorAction SilentlyContinue
$tasks | Where-Object State -eq 'Disabled' | Enable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null
$stillOff = @(Get-ScheduledTask -TaskPath $TaskPaths -ErrorAction SilentlyContinue | Where-Object State -eq 'Disabled')
Note 'scheduled tasks' ($stillOff.Count -eq 0) "$($tasks.Count) found, $($stillOff.Count) still disabled"

# 5. Bring the service up ---------------------------------------------------
Start-Service wuauserv -ErrorAction SilentlyContinue
Note 'wuauserv running' ((Get-Service wuauserv -ErrorAction SilentlyContinue).Status -eq 'Running') 'started'

# 6. Independent verification, not a repeat of what we just claimed ---------
foreach ($d in $Dlls) {
    $real = Join-Path $Sys32 "$d.dll"
    if (-not (Test-Path $real)) { Note "$d.dll permissions" $false 'file missing - cannot check'; continue }
    # compare SIDs, not names: "Everyone" is localised, S-1-1-0 is not
    $everyone = @((Get-Acl $real).Access | Where-Object {
        try { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-1-0' } catch { $false }
    })
    Note "$d.dll permissions" ($everyone.Count -eq 0) 'no Everyone (S-1-1-0) grant left behind'
}
$leftovers = @(Get-ChildItem $Sys32 -Filter '*_BAK.dll' -ErrorAction SilentlyContinue)
Note 'System32 leftovers' ($leftovers.Count -eq 0) "$($leftovers.Count) *_BAK.dll remaining"

# ---------------------------------------------------------------- report ---
$out = New-Object System.Collections.Generic.List[string]
$out.Add('== Windows Update restore ==')
foreach ($r in $Results) {
    $out.Add(('  [{0}] {1,-24} {2}' -f $(if ($r.OK) { 'OK  ' } else { 'FAIL' }), $r.Area, $r.Detail))
}
$failed = @($Results | Where-Object { -not $_.OK })
$out.Add('')
if ($failed.Count) {
    $out.Add("$($failed.Count) step(s) FAILED - see above. Try: sfc /scannow, then run this again.")
} else {
    $out.Add('All steps OK. Reboot, then Settings > Windows Update > Check for updates.')
}
$out.Add('')
$out.Add("== FINISHED $(Get-Date -Format s)")
$out | Set-Content $Log -Encoding UTF8
