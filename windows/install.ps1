# Chores PC setup. Run in PowerShell as Administrator (from the Parent account):
#   irm https://family.sugarwatch.net/pc | iex
# A menu offers: install and pair, switch test/enforce, status, and uninstall.
# Windows PowerShell 5.1.

$ErrorActionPreference = 'Stop'
$Server   = 'https://family.sugarwatch.net'
$RawBase  = 'https://raw.githubusercontent.com/tcaproberts/family-control/main/windows'
$AppDir   = Join-Path $env:ProgramFiles 'ChoresAgent'
$DataDir  = Join-Path $env:ProgramData 'ChoresAgent'
$Config   = Join-Path $DataDir 'config.json'
$AgentTask  = 'Chores Agent'
$HelperTask = 'Chores Helper'

function Say($text, $color = 'Gray') { Write-Host $text -ForegroundColor $color }
function Ask($q) { Read-Host $q }

function Assert-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Say 'Please run PowerShell as Administrator (right-click > Run as administrator), then try again.' Red
        throw 'not administrator'
    }
}

function Get-Admins {
    @(Get-LocalGroupMember -SID 'S-1-5-32-544' | ForEach-Object { ($_.Name -split '\\')[-1] })
}

function Lock-Down($path, [bool]$usersRead) {
    # SYSTEM and Administrators: full control. Users: read only if asked. Nothing inherited.
    $acl = New-Object Security.AccessControl.DirectorySecurity
    if (Test-Path $path -PathType Leaf) { $acl = New-Object Security.AccessControl.FileSecurity }
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = 'ContainerInherit,ObjectInherit'
    if (Test-Path $path -PathType Leaf) { $inherit = 'None' }
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', $inherit, 'None', 'Allow')))
    }
    if ($usersRead) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadAndExecute', $inherit, 'None', 'Allow')))
    }
    Set-Acl -Path $path -AclObject $acl
}

function Choose-Kid {
    $admins = Get-Admins
    # Skip Windows' built-in accounts (Administrator, Guest, DefaultAccount, WDAGUtilityAccount).
    $users = @(Get-LocalUser | Where-Object { $_.SID.Value -notmatch '-50[0-4]$' })
    Say ''
    Say 'Windows accounts on this PC:' White
    for ($i = 0; $i -lt $users.Count; $i++) {
        $u = $users[$i]; $kind = 'Standard'
        if ($u.Name -in $admins) { $kind = 'ADMIN' }
        $full = ''; if ($u.FullName) { $full = " ($($u.FullName))" }
        Say ("  {0}. {1}{2}  [{3}]" -f ($i + 1), $u.Name, $full, $kind)
    }
    $n = [int](Ask 'Number of the boy''s account')
    if ($n -lt 1 -or $n -gt $users.Count) { throw 'no such account' }
    $kid = $users[$n - 1].Name
    if ($kid -eq $env:USERNAME) { Say 'That''s the account you are signed in with. Sign in as the Parent account to install.' Red; throw 'wrong account' }
    if ($kid -in $admins) {
        $others = @($admins | Where-Object { $_ -ne $kid -and (Get-LocalUser -Name $_ -ErrorAction SilentlyContinue).Enabled })
        if (-not $others.Count) { Say 'There is no other admin account. Make a Parent admin account first.' Red; throw 'no parent admin' }
        if ((Ask "$kid is an administrator. Make $kid a Standard user now? (y/n)") -ne 'y') { throw 'kid is admin' }
        Remove-LocalGroupMember -SID 'S-1-5-32-544' -Member $kid
        $usersGroup = Get-LocalGroupMember -SID 'S-1-5-32-545' | Where-Object { ($_.Name -split '\\')[-1] -eq $kid }
        if (-not $usersGroup) { Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $kid }
        Say "$kid is now a Standard user. (It takes effect at his next sign-in.)" Green
    }
    return $kid
}

function Install-Files {
    # Start from fresh folders so nothing a Standard user created beforehand survives (owner included).
    Remove-Item -Recurse -Force $AppDir, $DataDir -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $AppDir, $DataDir | Out-Null
    $adm = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    foreach ($d in $AppDir, $DataDir) { $a = Get-Acl $d; $a.SetOwner($adm); Set-Acl -Path $d -AclObject $a }
    foreach ($f in 'agent.ps1', 'helper.ps1') {
        Invoke-WebRequest -Uri "$RawBase/$f" -OutFile (Join-Path $AppDir $f) -UseBasicParsing
    }
    Lock-Down $AppDir $true
    Lock-Down $DataDir $true
}

function Register-Tasks {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # The agent: SYSTEM, at startup and every minute, forever.
    $a = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$AppDir\agent.ps1`""
    $t1 = New-ScheduledTaskTrigger -AtStartup
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 3)
    $p = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $AgentTask -Action $a -Trigger $t1, $t2 -Settings $s -Principal $p -Force | Out-Null

    # The helper: in each user's own session at sign-in (it exits for anyone but the boy).
    $launch = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$AppDir\helper.ps1`""
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $ha = New-ScheduledTaskAction -Execute $ps -Argument $launch
    if ([Environment]::OSVersion.Version.Build -ge 22621) { $ha = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$ps`" $launch" }
    $ht = New-ScheduledTaskTrigger -AtLogOn
    $hs = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
    $hp = New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-545' -RunLevel Limited
    Register-ScheduledTask -TaskName $HelperTask -Action $ha -Trigger $ht -Settings $hs -Principal $hp -Force | Out-Null
}

function Do-Install {
    Assert-Admin
    $kid = Choose-Kid
    Say 'Downloading the Chores agent...'
    Install-Files
    Say ''
    Say 'In the Chores app on your phone: open the boy''s page, tap "Add a device for ...", and type the 8-character code here.' White
    $code = (Ask 'Pairing code').Trim()
    $name = "$env:COMPUTERNAME (PC)"
    $r = Invoke-RestMethod -Method Post -Uri "$Server/api/pair" -ContentType 'application/json' -Body (@{ code = $code; deviceName = $name } | ConvertTo-Json)
    if ($r.role -ne 'kid') { Say 'That was a parent code. Use the code from the boy''s page.' Red; throw 'not a kid code' }
    Say "Paired with $($r.kid.name) as `"$name`"." Green

    $cfg = [ordered]@{ server = $Server; token = $r.token; user = $kid; mode = 'watch'; installedAt = (Get-Date).ToString('o') }
    $cfg | ConvertTo-Json | Set-Content -Path $Config -Encoding UTF8
    Lock-Down $Config $false
    Register-Tasks
    Start-ScheduledTask -TaskName $AgentTask
    Say ''
    Say 'Installed in TEST mode: it shows messages but doesn''t lock anything yet.' Green
    Say 'Run this again and choose "Turn on locking" when the tests look right.' Green
    Start-Sleep -Seconds 20
    Show-Status
}

function Set-Mode($mode) {
    Assert-Admin
    $cfg = Get-Content $Config -Raw | ConvertFrom-Json
    $cfg.mode = $mode
    $cfg | ConvertTo-Json | Set-Content -Path "$Config.tmp" -Encoding UTF8
    Move-Item -Path "$Config.tmp" -Destination $Config -Force
    Lock-Down $Config $false
    Start-ScheduledTask -TaskName $AgentTask
    Say "Mode is now: $mode" Green
}

# Newer agent and helper files, keeping the pairing, mode, and account (Install-Files starts over).
function Do-Update {
    Assert-Admin
    if (-not (Test-Path $Config)) { Say 'This PC isn''t set up yet. Choose 1 to install.' Yellow; return }
    foreach ($f in 'agent.ps1', 'helper.ps1') {
        $tmp = Join-Path $env:TEMP "chores-$f"
        Invoke-WebRequest -Uri "$RawBase/$f" -OutFile $tmp -UseBasicParsing
        Copy-Item -Path $tmp -Destination (Join-Path $AppDir $f) -Force
        Remove-Item $tmp -Force
    }
    Lock-Down $AppDir $true
    Start-ScheduledTask -TaskName $AgentTask
    Say 'Updated the Chores agent. Pairing and mode are unchanged.' Green
}

function Show-Status {
    $st = Join-Path $DataDir 'status.json'
    if (-not (Test-Path $st)) { Say 'No status yet. Wait a minute and try again.' Yellow; return }
    $s = Get-Content $st -Raw | ConvertFrom-Json
    Say ''
    Say ("Account: {0}   Kid: {1}   Mode: {2}   Online: {3}" -f $s.user, $s.kid, $s.mode, $s.online) White
    if ($s.locked) { Say ("LOCKED ({0}): {1}" -f $s.reason, $s.message) Yellow } else { Say 'Unlocked.' Green }
    if ($s.admin) { Say "Warning: $($s.user) is an administrator, so the lock can't hold. Make the account Standard." Red }
    foreach ($u in @($s.upcoming)) { if ($u) { Say ("  next: {0} at {1}" -f $u.title, ([DateTimeOffset]::Parse($u.at)).LocalDateTime) } }
    Say ("Updated {0}. Log: {1}" -f $s.updatedAt, (Join-Path $DataDir 'agent.log'))
}

function Do-Uninstall {
    Assert-Admin
    if ((Ask 'Remove the Chores lock from this PC? (y/n)') -ne 'y') { return }
    $cfg = $null; try { $cfg = Get-Content $Config -Raw | ConvertFrom-Json } catch { }
    foreach ($t in $AgentTask, $HelperTask) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    if ($cfg) {
        try { Invoke-RestMethod -Method Delete -Uri "$Server/api/device" -Headers @{ Authorization = "Bearer $($cfg.token)" } | Out-Null } catch { }
    }
    # Turn sign-in back on for the boy, even if config.json is damaged.
    $names = @()
    if ($cfg) { $names += $cfg.user }
    foreach ($f in 'status.json', 'memo.json') {
        try { $j = Get-Content (Join-Path $DataDir $f) -Raw | ConvertFrom-Json; if ($j.user) { $names += $j.user } } catch { }
    }
    foreach ($n in ($names | Select-Object -Unique)) {
        $acct = Get-LocalUser -Name $n -ErrorAction SilentlyContinue
        if ($acct -and -not $acct.Enabled) { Enable-LocalUser -Name $n; Say "Turned $n's sign-in back on." Green }
    }
    $off = @(Get-LocalUser | Where-Object { -not $_.Enabled -and $_.SID.Value -notmatch '-50[0-4]$' })
    foreach ($u in $off) {
        if ((Ask "$($u.Name)'s account is turned off. Turn it back on? (y/n)") -eq 'y') { Enable-LocalUser -Name $u.Name; Say "Turned $($u.Name) back on." Green }
    }
    Say 'If a sign-in is ever still blocked: open PowerShell as admin and run  net user <name> /active:yes' White
    Remove-Item -Recurse -Force $AppDir, $DataDir -ErrorAction SilentlyContinue
    Say 'Removed.' Green
}

Say ''
Say 'Chores PC setup' Cyan
Say '  1. Install and pair this PC'
Say '  2. Show status'
Say '  3. Turn on locking (enforce)'
Say '  4. Back to test mode (no locking)'
Say '  5. Uninstall'
Say '  6. Update the agent (keeps the pairing)'
switch (Ask 'Choose 1-6') {
    '1' { Do-Install }
    '2' { Show-Status }
    '3' { Set-Mode 'enforce'; Start-Sleep -Seconds 20; Show-Status }
    '4' { Set-Mode 'watch' }
    '5' { Do-Uninstall }
    '6' { Do-Update; Start-Sleep -Seconds 20; Show-Status }
    default { Say 'Nothing done.' }
}
