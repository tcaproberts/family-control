# Chores helper: runs hidden in the kid's own Windows session (started at sign-in by Task Scheduler).
# Reads the status the SYSTEM agent writes, shows notifications, and locks the screen while locked.
# If it is closed while the PC should be locked, the agent signs the kid out.
# Windows PowerShell 5.1.

$StatusPath = Join-Path $env:ProgramData 'ChoresAgent\status.json'
$warned = @{}
$lastLocked = $null
$lastLockCall = [datetime]::MinValue

Add-Type -Namespace Chores -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool LockWorkStation();'

function Notify($title, $text) {
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
        $esc = { param($s) [Security.SecurityElement]::Escape([string]$s) }
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast scenario='reminder'><visual><binding template='ToastGeneric'><text>$(& $esc $title)</text><text>$(& $esc $text)</text></binding></visual><actions><action content='OK' arguments='ok' activationType='foreground'/></actions><audio src='ms-winsoundevent:Notification.Reminder'/></toast>")
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch {
        # Fallback: a plain message box that doesn't block this loop.
        Start-Process -WindowStyle Hidden -FilePath msg.exe -ArgumentList @('*', '/TIME:60', "$title - $text") -ErrorAction SilentlyContinue
    }
}

function Minutes-Until($iso) { (([DateTimeOffset]::Parse($iso)).UtcDateTime - (Get-Date).ToUniversalTime()).TotalMinutes }

while ($true) {
    $s = $null
    try { $s = Get-Content $StatusPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    if ($s -and $s.user -and $s.user -ne $env:USERNAME) { exit 0 }   # a parent signed in: nothing to do

    if ($s -and $s.mode -ne 'unpaired') {
        $test = ($s.mode -ne 'enforce')
        $prefix = ''
        if ($test) { $prefix = '(Test) ' }

        if ($s.locked -and $lastLocked -ne $true) {
            if ($test) { Notify ($prefix + 'The PC would lock now') $s.message }
            else { Notify 'The PC is locking' $s.message }
        } elseif ($lastLocked -eq $true -and -not $s.locked) {
            Notify ($prefix + 'Unlocked') 'You can use the PC now.'
        }
        $lastLocked = [bool]$s.locked

        if ($s.locked -and -not $test -and ((Get-Date) - $lastLockCall).TotalSeconds -ge 20) {
            Start-Sleep -Seconds 5   # time to see the message
            [Chores.Native]::LockWorkStation() | Out-Null
            $lastLockCall = Get-Date
        }

        # Warnings: bedtime 15 minutes ahead, everything 1 minute ahead, routine gates 5 minutes ahead.
        if (-not $s.locked) {
            # PC and iPad time (shared with the iPad): once a day, with 5 minutes or less left.
            $timeKey = 'time|' + (Get-Date).ToString('yyyy-MM-dd')
            if ($null -ne $s.minutesLeft -and $s.minutesLeft -gt 0 -and $s.minutesLeft -le 5 -and -not $warned[$timeKey]) {
                $warned[$timeKey] = $true
                Notify ($prefix + "$($s.minutesLeft) minute" + $(if ($s.minutesLeft -ne 1) { 's' } else { '' }) + ' of PC and iPad time left') 'Save your game and start wrapping up.'
            }
            foreach ($u in @($s.upcoming)) {
                if (-not $u -or -not $u.at) { continue }
                $mins = Minutes-Until $u.at
                # A parent started a Lock In countdown: say so once, right away.
                if ($u.reason -eq 'paused' -and $mins -gt 1.5 -and -not $warned["$($u.at)|set"]) {
                    $warned["$($u.at)|set"] = $true
                    Notify ($prefix + "Screens pause in $([math]::Ceiling($mins)) minutes") 'A parent started a countdown. Find a place to save.'
                }
                foreach ($lead in 15, 5, 1) {
                    if ($lead -eq 15 -and $u.reason -ne 'bedtime') { continue }
                    if ($lead -eq 5 -and $u.reason -ne 'routine') { continue }
                    $key = "$($u.at)|$lead"
                    if ($mins -le $lead -and $mins -gt ($lead - 1.5) -and -not $warned[$key]) {
                        $warned[$key] = $true
                        $what = $u.title
                        Notify ($prefix + "$what in $lead minute" + $(if ($lead -ne 1) { 's' } else { '' })) 'Save your game now. The PC will lock.'
                    }
                }
            }
        }
    }
    Start-Sleep -Seconds 5
}
