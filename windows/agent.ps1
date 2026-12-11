# Chores agent: runs as SYSTEM from Task Scheduler every minute (and at startup).
# Asks family.sugarwatch.net whether this kid's PC should be locked, and enforces it:
#   locked   -> the kid's Windows account can't sign in, the helper locks his screen, and if he
#               is still using the PC 2 minutes later (or closed the helper) he is signed out.
#   unlocked -> the account is enabled again (only if this agent disabled it).
# It also counts the minutes the kid uses the PC (signed in, screen not locked) and reports them:
# the PC and the kid's iPad share one daily pool, and when it's used up the PC locks until tomorrow.
# In "watch" mode it only writes the status and the helper shows what would happen.
# Windows PowerShell 5.1. No family data lives in this file.

$ErrorActionPreference = 'Stop'
$Dir        = Join-Path $env:ProgramData 'ChoresAgent'
$ConfigPath = Join-Path $Dir 'config.json'   # server, token, user, mode (SYSTEM + Administrators only)
$CachePath  = Join-Path $Dir 'cache.json'    # last good server answer (SYSTEM + Administrators only)
$MemoPath   = Join-Path $Dir 'memo.json'     # what the agent did: disabledByAgent, lockedSince
$StatusPath = Join-Path $Dir 'status.json'   # what the helper reads (no secrets; Users can read)
$LogPath    = Join-Path $Dir 'agent.log'
$GraceMinutes = 2
$AgentVersion = '2026.12.11'     # sent with the health report; bump when agent.ps1 changes
$HealthEveryMinutes = 10

function Log($msg) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $msg
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
    if ((Get-Item $LogPath).Length -gt 1MB) {
        $keep = Get-Content $LogPath -Tail 2000
        Set-Content -Path $LogPath -Value $keep -Encoding UTF8
    }
}

function Read-Json($path) {
    if (-not (Test-Path $path)) { return $null }
    try { return Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

function Write-Json($path, $obj) {
    $tmp = "$path.tmp"
    $obj | ConvertTo-Json -Depth 8 | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $path -Force
}

function Parse-Time($s) { if ($s) { return ([DateTimeOffset]::Parse($s)).UtcDateTime } else { return $null } }

# ---------- deciding ----------

function Get-State($cfg) {
    try {
        $r = Invoke-WebRequest -Uri ($cfg.server.TrimEnd('/') + '/api/kid/state') -UseBasicParsing -TimeoutSec 20 `
            -Headers @{ Authorization = "Bearer $($cfg.token)" }
        $state = $r.Content | ConvertFrom-Json
        if (-not $state.pc) { throw 'server answer has no pc field' }
        $cache = [ordered]@{ fetchedAt = (Get-Date).ToUniversalTime().ToString('o'); pc = $state.pc; kid = $state.kid.name }
        Write-Json $CachePath $cache
        return @{ online = $true; pc = $state.pc; kid = $state.kid.name }
    } catch {
        $code = $null
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        if ($code -eq 401) { return @{ unauthorized = $true } }
        Log "offline: $($_.Exception.Message)"
        $c = Read-Json $CachePath
        if (-not $c) { return @{ online = $false; pc = $null } }
        return @{ online = $false; pc = (Offline-Decision $c.pc); kid = $c.kid; fetchedAt = $c.fetchedAt }
    }
}

# With no server: lock windows from the saved schedule (bedtime, routine gates), keep a pause or
# "chores due" that was in force, and start a new day locked for kids on the daily chore list.
function Offline-Decision($pc) {
    $now = (Get-Date).ToUniversalTime()
    $out = [ordered]@{ locked = $false; reason = $null; until = $null; message = ''; upcoming = $pc.upcoming; schedule = $pc.schedule; date = $pc.date; routinesOn = $pc.routinesOn; time = $pc.time }
    foreach ($w in @($pc.schedule)) {
        if ($w -and (Parse-Time $w.start) -le $now -and $now -lt (Parse-Time $w.end)) {
            $out.locked = $true; $out.reason = $w.reason; $out.until = $w.end
            $out.message = 'Locked on schedule (' + $w.reason + '). The PC is offline, so it can''t check for changes.'
            return $out
        }
    }
    $until = Parse-Time $pc.until
    if ($pc.reason -eq 'paused' -and (-not $until -or $until -gt $now)) {
        $out.locked = $true; $out.reason = 'paused'; $out.until = $pc.until; $out.message = $pc.message; return $out
    }
    if ($pc.reason -eq 'choresDue') { $out.locked = $true; $out.reason = 'choresDue'; $out.message = $pc.message; return $out }
    # Time up: Invoke-Once checks it again on this PC's own count, so only today's server answer counts here.
    if ($pc.reason -eq 'timeUp' -and $pc.date -eq (Get-Date).ToString('yyyy-MM-dd')) { $out.locked = $true; $out.reason = 'timeUp'; $out.message = $pc.message; return $out }
    if (-not $pc.routinesOn -and $pc.date -ne (Get-Date).ToString('yyyy-MM-dd')) {
        $out.locked = $true; $out.reason = 'choresDue'; $out.message = 'New day: chores first. (The PC is offline.)'; return $out
    }
    return $out
}

# ---------- screen time (the PC and iPad pool) ----------

# Count the time since the last check while the kid is using the PC: signed in, his screen not
# locked, and the PC not locked by this agent. A gap of more than 2 minutes (PC asleep, agent not
# running) isn't counted. Kept per local day in the memo.
function Update-Usage($memo, $user) {
    foreach ($n in 'usageDate', 'usageSeconds', 'usageAt', 'usageReported') {
        if ($null -eq $memo.PSObject.Properties[$n]) { $memo | Add-Member -NotePropertyName $n -NotePropertyValue $null }
    }
    $now = Get-Date
    $today = $now.ToString('yyyy-MM-dd')
    if ($memo.usageDate -ne $today) { $memo.usageDate = $today; $memo.usageSeconds = 0; $memo.usageReported = $null }
    $inUse = $false
    if (-not $memo.lockedSince) {
        foreach ($sid in (Get-KidSessions $user)) { if (-not (Test-ScreenLocked $sid)) { $inUse = $true } }
    }
    if ($inUse -and $memo.usageAt) {
        $gap = ($now - [datetime]::Parse($memo.usageAt)).TotalSeconds
        if ($gap -gt 0 -and $gap -le 120) { $memo.usageSeconds = [double]$memo.usageSeconds + $gap }
    }
    $memo.usageAt = $(if ($inUse) { $now.ToString('o') } else { $null })
}

function Get-UsedMinutes($memo) {
    if ($memo.usageDate -ne (Get-Date).ToString('yyyy-MM-dd')) { return 0 }
    return [int][math]::Floor([double]$memo.usageSeconds / 60)
}

# Tell the server this PC's minutes today, when they changed. Before asking for the state, so the
# answer counts them.
function Send-Usage($cfg, $memo) {
    $m = Get-UsedMinutes $memo
    $key = "$($memo.usageDate)|$m"
    if ($memo.usageReported -eq $key) { return }
    try {
        $body = [ordered]@{ date = $memo.usageDate; minutes = $m; device = 'pc' }
        Invoke-WebRequest -Uri ($cfg.server.TrimEnd('/') + '/api/kid/usage') -Method Post -UseBasicParsing -TimeoutSec 20 `
            -ContentType 'application/json' -Body ($body | ConvertTo-Json) -Headers @{ Authorization = "Bearer $($cfg.token)" } | Out-Null
        $memo.usageReported = $key
    } catch { }
}

# Minutes left in the PC and iPad pool by this PC's own count, or $null with no limit (or a Day Pass).
# On a new day before the server is heard from: the plain daily minutes.
function Get-MinutesLeft($pc, $memo) {
    $t = $pc.time
    if (-not $t) { return $null }
    $used = Get-UsedMinutes $memo
    if ($pc.date -eq (Get-Date).ToString('yyyy-MM-dd')) {
        if (-not $t.applies -or $null -eq $t.allowance) { return $null }
        return [math]::Max(0, [int]$t.allowance - [int]$t.ipadMinutes - $used)
    }
    if (-not $t.daily -or [int]$t.daily -le 0) { return $null }
    return [math]::Max(0, [int]$t.daily - $used)
}

# ---------- enforcing ----------

Add-Type -Namespace Chores -Name Wts -MemberDefinition '[DllImport("wtsapi32.dll")] public static extern bool WTSLogoffSession(System.IntPtr server, int sessionId, bool wait);'

# The kid's signed-in sessions: any session where a process runs as him (killing Explorer doesn't hide him).
function Get-KidSessions($user) {
    $ids = @()
    foreach ($p in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue)) {
        if ($p.SessionId -eq 0 -or -not $p.UserName) { continue }
        if (($p.UserName -split '\\')[-1] -eq $user -and $ids -notcontains [int]$p.SessionId) { $ids += [int]$p.SessionId }
    }
    return $ids
}

function SignOut($sessionId) { [void][Chores.Wts]::WTSLogoffSession([IntPtr]::Zero, $sessionId, $false) }

function Test-ScreenLocked($sessionId) {
    [bool](Get-Process -Name LogonUI -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sessionId })
}

function Test-HelperRunning($sessionId) {
    $p = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $sessionId -and $_.CommandLine -like '*ChoresAgent*helper.ps1*' }
    [bool]$p
}

function Test-IsAdmin($user) {
    try {
        $members = Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop
        return [bool]($members | Where-Object { ($_.Name -split '\\')[-1] -eq $user })
    } catch { return $false }
}

function Set-Account($user, [bool]$enabled, $memo) {
    $acct = Get-LocalUser -Name $user -ErrorAction SilentlyContinue
    if (-not $acct) { Log "account $user not found"; return }
    if ($enabled) {
        if (-not $acct.Enabled) { Enable-LocalUser -Name $user; Log "enabled $user" }
        $memo.disabledByAgent = $false
    } else {
        if ($acct.Enabled) { Disable-LocalUser -Name $user; $memo.disabledByAgent = $true; Log "disabled $user" }
    }
}

function Invoke-Once($cfg) {
    $memo = Read-Json $MemoPath
    if (-not $memo) { $memo = [pscustomobject]@{ disabledByAgent = $false; lockedSince = $null } }
    if ($null -eq $memo.PSObject.Properties['unauthorized']) { $memo | Add-Member -NotePropertyName unauthorized -NotePropertyValue 0 }
    $user = $cfg.user
    Update-Usage $memo $user
    Send-Usage $cfg $memo
    $s = Get-State $cfg
    $enforce = ($cfg.mode -eq 'enforce')
    $admin = Test-IsAdmin $user

    # Only several 401s in a row mean the PC was unpaired (not a captive portal or a one-off error).
    if ($s.unauthorized) { $memo.unauthorized = [int]$memo.unauthorized + 1 } else { $memo.unauthorized = 0 }
    if ($s.unauthorized -and $memo.unauthorized -lt 3) {
        Log "server said 401 ($($memo.unauthorized) of 3); keeping the last state"
        Write-Json $MemoPath $memo
        $c = Read-Json $CachePath
        $s = @{ online = $false; pc = $(if ($c) { Offline-Decision $c.pc } else { $null }); kid = $(if ($c) { $c.kid } else { $null }) }
    }
    if ($s.unauthorized) {
        # The PC was removed in the parent app: stop locking.
        Set-Account $user $true $memo
        Write-Json $MemoPath $memo
        Write-Json $StatusPath ([ordered]@{ updatedAt = (Get-Date).ToString('o'); user = $user; mode = 'unpaired'; locked = $false; message = 'This PC is no longer paired. A parent can run the installer again.' })
        Log 'unpaired (401 three times): lock off'
        return
    }

    $pc = $s.pc
    $locked = [bool]($pc -and $pc.locked)
    # Time up by this PC's own count (the server may not have its latest minutes, or is offline).
    $left = $null
    if ($pc) { $left = Get-MinutesLeft $pc $memo }
    if (-not $locked -and $null -ne $left -and $left -le 0) {
        $locked = $true
        $pc = [pscustomobject]@{ locked = $true; reason = 'timeUp'; until = $null; upcoming = $pc.upcoming
            message = "That's your PC and iPad time for today. The PC unlocks again tomorrow." }
    }
    $now = Get-Date
    if ($locked) { if (-not $memo.lockedSince) { $memo.lockedSince = $now.ToString('o'); Log "locked: $($pc.reason) - $($pc.message)" } }
    elseif ($memo.lockedSince) { $memo.lockedSince = $null; Log 'unlocked' }

    if (-not $enforce) {
        # Test mode never locks: if an earlier enforce run disabled the account, turn it back on.
        Set-Account $user $true $memo
    } else {
        if ($admin) {
            Log "WARNING: $user is an administrator; can't disable the account. Make it a Standard user."
        } else {
            Set-Account $user (-not $locked) $memo
        }
        Write-Json $MemoPath $memo
        if ($locked) {
            $since = [datetime]::Parse($memo.lockedSince)
            foreach ($sid in (Get-KidSessions $user)) {
                $screenLocked = Test-ScreenLocked $sid
                $helper = Test-HelperRunning $sid
                if (-not $helper -and -not $screenLocked) {
                    Log "helper missing in session $sid while locked: signing $user out"; SignOut $sid
                } elseif (-not $screenLocked -and ($now - $since).TotalMinutes -ge $GraceMinutes) {
                    Log "still in use $GraceMinutes min after lock: signing $user out"; SignOut $sid
                }
            }
        }
    }

    # Keep the helper running in the kid's session (he can't stop this task; it restarts the helper).
    foreach ($sid in (Get-KidSessions $user)) {
        if (-not (Test-HelperRunning $sid)) { try { Start-ScheduledTask -TaskName 'Chores Helper' } catch { } }
    }

    $helperOk = $true
    foreach ($sid in (Get-KidSessions $user)) { if (-not (Test-HelperRunning $sid)) { $helperOk = $false } }
    if ($s.online) {
        $found = [bool](Get-LocalUser -Name $user -ErrorAction SilentlyContinue)
        Send-Health $cfg $memo ([ordered]@{ mode = $cfg.mode; admin = $admin; accountFound = $found; helperRunning = $helperOk; online = $true })
    }
    Write-Json $MemoPath $memo
    Write-Json $StatusPath ([ordered]@{
        helperRunning = $helperOk; updatedAt = $now.ToString('o'); user = $user; kid = $s.kid; mode = $cfg.mode; online = [bool]$s.online; admin = $admin
        locked = $locked; reason = $pc.reason; until = $pc.until; message = $pc.message; upcoming = $pc.upcoming
        minutesLeft = $left; usedMinutes = (Get-UsedMinutes $memo)
    })
}

# ---------- health report (the server's health check) ----------

# Every 10 minutes: test or enforce mode, whether the boy's account is an administrator (the lock
# can't hold then), and whether it exists. No family data; the server keeps only the last report.
function Send-Health($cfg, $memo, $fields) {
    if ($null -eq $memo.PSObject.Properties['healthAt']) { $memo | Add-Member -NotePropertyName healthAt -NotePropertyValue $null }
    if ($memo.healthAt -and ((Get-Date) - [datetime]::Parse($memo.healthAt)).TotalMinutes -lt $HealthEveryMinutes) { return }
    try {
        $body = [ordered]@{ platform = 'windows'; agentVersion = $AgentVersion }
        foreach ($k in $fields.Keys) { $body[$k] = $fields[$k] }
        Invoke-WebRequest -Uri ($cfg.server.TrimEnd('/') + '/api/kid/health') -Method Post -UseBasicParsing -TimeoutSec 20 `
            -ContentType 'application/json' -Body ($body | ConvertTo-Json) -Headers @{ Authorization = "Bearer $($cfg.token)" } | Out-Null
        $memo.healthAt = (Get-Date).ToString('o')
    } catch { Log "health report failed: $($_.Exception.Message)" }
}

# ---------- main: 4 checks, 15 seconds apart (the task starts this every minute) ----------
$cfg = Read-Json $ConfigPath
if (-not $cfg) { exit 1 }
for ($i = 0; $i -lt 4; $i++) {
    try { Invoke-Once $cfg } catch { Log "error: $($_.Exception.Message)" }
    if ($i -lt 3) { Start-Sleep -Seconds 15 }
}
