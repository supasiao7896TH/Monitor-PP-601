# scripts/sync-excel.ps1
# Automated Sync: Cloudflare D1 API -> K:\PE1\Daily report PTA1\Monitor temp pump PP-601.xlsx
param(
    [string]$ExcelPath = "K:\PE1\Daily report PTA1\Monitor temp pump PP-601.xlsx",
    [string]$ApiUrl = "https://monitor-pp-601.supasiao.workers.dev/api/readings?limit=200"
)

$ErrorActionPreference = "Stop"

# Exit codes (read by Sync-PP601-Excel.bat; the 5-min task ignores them):
#   0 = Excel synced (or already up to date)
#   1 = failed (API error, unexpected exception)
#   2 = skipped Excel this cycle (another sync running, workbook open/locked, K: not reachable) - D1/PI may still be updated

# Security Guard: Script must only run on Local Drive (C:), never from Network Share (K:, D:\GCMSection, UNC)
if ($PSScriptRoot -match '^(K:|\\\\|D:\\GCMSection)') {
    Write-Error "SECURITY POLICY VIOLATION: sync-excel.ps1 must NOT be stored or executed from a Network Share. Corporate FSRM blocks scripts on server shares. Please execute from C:\ProgramData\PP601-Monitor."
    exit 1
}

Write-Host "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] Starting PP-601 Excel Sync ($env:USERNAME)..."

# Single-run guard across ALL logged-on users (shared B/M PC, one task per user): only one sync at a time,
# so two sessions never open the K: workbook via COM simultaneously. Global\ = machine-wide namespace;
# the ACL lets every local user open a mutex created by someone else. Released automatically on exit.
$script:syncMutex = $null
try {
    $sec = New-Object System.Security.AccessControl.MutexSecurity
    $sid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($sid, 'Synchronize, Modify', 'Allow')))
    $createdNew = $false
    $script:syncMutex = New-Object System.Threading.Mutex($false, "Global\PP601-Excel-Sync", [ref]$createdNew, $sec)
    $acquired = $false
    try { $acquired = $script:syncMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) {
        Write-Host "[SKIP] Another user's sync is running on this PC. Will retry next cycle."
        exit 2
    }
} catch [System.UnauthorizedAccessException] {
    Write-Host "[SKIP] Sync mutex held by another session (no access). Will retry next cycle."
    exit 2
} catch {
    # Never block the sync because of the guard itself; the Excel file-lock check below still protects the workbook
    Write-Warning "Sync mutex unavailable ($($_.Exception.Message)) - continuing without cross-session guard."
}

# 1. Fetch readings from Cloudflare D1
try {
    $res = Invoke-RestMethod -Uri $ApiUrl -Method GET -TimeoutSec 10
    if (-not $res.ok) {
        Write-Warning "API returned ok=false"
        exit 1
    }
    $readings = @($res.readings | Where-Object { $_ })   # @($null) would be a 1-item array
    if ($readings.Count -eq 0) { Write-Warning "API is up but returned no readings - nothing to sync." }
    Write-Host "Fetched $($readings.Count) readings from Cloudflare D1"
} catch {
    Write-Error "Failed to fetch from Cloudflare API: $($_.Exception.Message)"
    exit 1
}

# Index readings by slotTime and pump (Bangkok date = slotTime + 7 hours)
$readingsBySlot = @{}
foreach ($r in $readings) {
    $utcMs = [long]$r.slotTime
    $bkkDt = [DateTimeOffset]::FromUnixTimeMilliseconds($utcMs).AddHours(7).DateTime
    $slotKey = $bkkDt.ToString("yyyy-MM-dd HH:mm")
    if (-not $readingsBySlot.ContainsKey($slotKey)) {
        $readingsBySlot[$slotKey] = @{}
    }
    $readingsBySlot[$slotKey][$r.pump] = $r
}

# 1.1 Fetch pump status from Cloudflare D1 (/api/state) to know which pumps are RUN
$pumpStatus = @{ A = 'RUN'; B = 'RUN'; C = 'STANDBY' }
try {
    $stateUrl = $ApiUrl -replace '/api/readings.*$', '/api/state'
    $stateRes = Invoke-RestMethod -Uri $stateUrl -Method GET -TimeoutSec 10
    if ($stateRes.ok -and $stateRes.state -and $stateRes.state.status -and $stateRes.state.status.value) {
        $parsedStatus = $stateRes.state.status.value | ConvertFrom-Json
        foreach ($p in @('A', 'B', 'C')) {
            if ($parsedStatus.$p) { $pumpStatus[$p] = "$($parsedStatus.$p)".ToUpper() }
        }
        Write-Host "Pump status from D1: A=$($pumpStatus.A), B=$($pumpStatus.B), C=$($pumpStatus.C)"
    }
} catch {
    Write-Warning "Could not fetch /api/state (using default A=RUN, B=RUN, C=STANDBY): $($_.Exception.Message)"
}

# 1.2 OSIsoft PI Auto-Pull Setup (Multi-Tag)
#   PP-601A/C Out -> TI-3603A (1-PTA.2M.1TI3603A.PV) [shared by active RUN pump between A and C]
#   PP-601B In    -> TI-3602B (1-PTA.2M.1TI3602B.PV)
#   PP-601B Out   -> TI-2610B (1-pTA.2M.1TI2610B.PV)
$piServerName = "gcmppisvr"
$piTagMap = @{
    TI3603A = "1-PTA.2M.1TI3603A.PV"
    TI3602B = "1-PTA.2M.1TI3602B.PV"
    TI2610B = "1-pTA.2M.1TI2610B.PV"
}
$piPoints = @{}
$afDll = "C:\Program Files (x86)\PIPC\AF\PublicAssemblies\4.0\OSIsoft.AFSDK.dll"

if (Test-Path $afDll) {
    try {
        [System.Reflection.Assembly]::LoadFrom($afDll) | Out-Null
        $srvs = New-Object OSIsoft.AF.PI.PIServers
        $srv = $srvs[$piServerName]
        if (-not $srv) { $srv = $srvs.Add($piServerName) }
        $srv.Connect()
        foreach ($k in $piTagMap.Keys) {
            try {
                $pt = [OSIsoft.AF.PI.PIPoint]::FindPIPoint($srv, $piTagMap[$k])
                if ($pt) {
                    $piPoints[$k] = $pt
                    Write-Host "Connected PI Tag [$k]: $($pt.Name)"
                }
            } catch {
                Write-Warning "PI Tag [$k] ($($piTagMap[$k])) not found: $($_.Exception.Message)"
            }
        }
    } catch {
        Write-Warning "PI Auto-Pull initialization failed: $($_.Exception.Message)"
    }
}

function Get-PIValueForSlot {
    param($Point, [DateTime]$SlotDt)
    if (-not $Point) { return $null }
    try {
        $now = Get-Date
        # PI Server returns No Data for future timestamps; use current time as a provisional value
        # until the slot arrives (the 12h-recent sync after slot time overwrites with the exact slot value).
        $queryDt = if ($SlotDt -gt $now) { $now } else { $SlotDt }
        $localDt = [DateTime]::SpecifyKind($queryDt, [DateTimeKind]::Local)
        $afTime = [OSIsoft.AF.Time.AFTime]::new($localDt)
        $valObj = $Point.InterpolatedValue($afTime)
        if ($valObj -and $valObj.IsGood) {
            return [Math]::Round([double]$valObj.Value, 1)
        }
    } catch {}
    return $null
}

function Get-ShiftIdForBkk {
    param([DateTime]$BkkDt)
    $mins = $BkkDt.Hour * 60 + $BkkDt.Minute
    if ($mins -ge 450 -and $mins -lt 1170) {
        return "$($BkkDt.ToString('yyyy-MM-dd'))_D"
    }
    if ($mins -lt 450) {
        return "$($BkkDt.AddDays(-1).ToString('yyyy-MM-dd'))_N"
    }
    return "$($BkkDt.ToString('yyyy-MM-dd'))_N"
}

function Get-RecentSlots {
    param([DateTime]$NowBkk, [int]$HoursBack = 12)
    $hours = @(1, 4, 7, 10, 13, 16, 19, 22)
    $slots = @()
    $startDate = $NowBkk.Date.AddDays(-1)
    $endDate = $NowBkk.Date
    $d = $startDate
    while ($d -le $endDate) {
        foreach ($h in $hours) {
            $dt = $d.AddHours($h)
            if ($dt -ge $NowBkk.AddHours(-$HoursBack) -and $dt -le $NowBkk.AddMinutes(30)) {
                $slots += $dt
            }
        }
        $d = $d.AddDays(1)
    }
    return $slots
}

# 1.3 Decoupled PI Auto-Pull & Smart Backfill (Cloud First: runs BEFORE touching Excel)
if ($piPoints.Count -gt 0) {
    $now = Get-Date
    $postEndpoint = ($ApiUrl -replace '/api/readings.*$', '/api/readings')

    # Build target map of (pump, slotDt) to pull:
    #   1) All recent 3h slots (last 12h) for RUN pumps (auto-creates slots for B even without LINE messages)
    #   2) Any existing reading in D1 missing PI-sourced values (Smart Backfill)
    $targets = @{}
    $recentSlots = Get-RecentSlots -NowBkk $now -HoursBack 12
    foreach ($slotDt in $recentSlots) {
        $slotKey = $slotDt.ToString("yyyy-MM-dd HH:mm")
        if ($pumpStatus.B -eq 'RUN') {
            $targets["B|$slotKey"] = @{ pump = 'B'; bkkDt = $slotDt }
        }
        if ($pumpStatus.A -eq 'RUN') {
            $targets["A|$slotKey"] = @{ pump = 'A'; bkkDt = $slotDt }
        }
        if ($pumpStatus.C -eq 'RUN') {
            $targets["C|$slotKey"] = @{ pump = 'C'; bkkDt = $slotDt }
        }
    }
    foreach ($r in $readings) {
        $utcMs = [long]$r.slotTime
        $bkkDt = [DateTimeOffset]::FromUnixTimeMilliseconds($utcMs).AddHours(7).DateTime
        if ($bkkDt -gt $now.AddMinutes(30)) { continue }
        $slotKey = $bkkDt.ToString("yyyy-MM-dd HH:mm")
        $missIn = ($null -eq $r.tg3602 -or $r.tg3602 -eq '')
        $missOut = ($null -eq $r.tg3603 -or $r.tg3603 -eq '')
        if ($r.pump -eq 'B' -and ($missIn -or $missOut)) {
            $targets["B|$slotKey"] = @{ pump = 'B'; bkkDt = $bkkDt }
        } elseif (($r.pump -eq 'A' -or $r.pump -eq 'C') -and $missOut -and $pumpStatus[$r.pump] -eq 'RUN') {
            $targets["$($r.pump)|$slotKey"] = @{ pump = $r.pump; bkkDt = $bkkDt }
        }
    }

    foreach ($t in ($targets.Values | Sort-Object { $_.bkkDt }, { $_.pump })) {
        $pump = $t.pump
        $bkkDt = $t.bkkDt
        $slotKey = $bkkDt.ToString("yyyy-MM-dd HH:mm")
        $utcMs = [DateTimeOffset]::new([DateTime]::SpecifyKind($bkkDt.AddHours(-7), [DateTimeKind]::Utc)).ToUnixTimeMilliseconds()
        $id = "${pump}_$($bkkDt.ToString('yyyyMMddHHmm'))"

        $existing = $null
        if ($readingsBySlot.ContainsKey($slotKey) -and $readingsBySlot[$slotKey].ContainsKey($pump)) {
            $existing = $readingsBySlot[$slotKey][$pump]
        }

        $newIn = $null
        $newOut = $null
        $changed = $false
        $logParts = @()

        if ($pump -eq 'B') {
            if ($piPoints.ContainsKey('TI3602B')) {
                $piIn = Get-PIValueForSlot -Point $piPoints['TI3602B'] -SlotDt $bkkDt
                $curIn = if ($existing -and $null -ne $existing.tg3602 -and $existing.tg3602 -ne '') { [double]$existing.tg3602 } else { $null }
                if ($null -ne $piIn -and ($null -eq $curIn -or [Math]::Abs($curIn - $piIn) -gt 0.05)) {
                    $newIn = $piIn
                    $changed = $true
                    $logParts += "TI-3602B=$piIn (was: $curIn)"
                }
            }
            if ($piPoints.ContainsKey('TI2610B')) {
                $piOut = Get-PIValueForSlot -Point $piPoints['TI2610B'] -SlotDt $bkkDt
                $curOut = if ($existing -and $null -ne $existing.tg3603 -and $existing.tg3603 -ne '') { [double]$existing.tg3603 } else { $null }
                if ($null -ne $piOut -and ($null -eq $curOut -or [Math]::Abs($curOut - $piOut) -gt 0.05)) {
                    $newOut = $piOut
                    $changed = $true
                    $logParts += "TI-2610B=$piOut (was: $curOut)"
                }
            }
        } elseif ($pump -eq 'A' -or $pump -eq 'C') {
            if ($piPoints.ContainsKey('TI3603A')) {
                $piOut = Get-PIValueForSlot -Point $piPoints['TI3603A'] -SlotDt $bkkDt
                $curOut = if ($existing -and $null -ne $existing.tg3603 -and $existing.tg3603 -ne '') { [double]$existing.tg3603 } else { $null }
                if ($null -ne $piOut -and ($null -eq $curOut -or [Math]::Abs($curOut - $piOut) -gt 0.05)) {
                    $newOut = $piOut
                    $changed = $true
                    $logParts += "TI-3603A=$piOut (was: $curOut)"
                }
            }
        }

        if ($changed) {
            try {
                $prevRec = if ($existing) { $existing.recordedBy } else { '' }
                $recBy = if ($prevRec -and $prevRec -notmatch "PI DataLink") {
                    "$prevRec / PI DataLink"
                } else {
                    "PI DataLink"
                }

                $payloadHash = @{
                    id = $id
                    pump = $pump
                    slotTime = $utcMs
                    shiftId = if ($existing -and $existing.shiftId) { $existing.shiftId } else { Get-ShiftIdForBkk -BkkDt $bkkDt }
                    recordedBy = $recBy
                }
                if ($null -ne $newIn) { $payloadHash['tg3602'] = $newIn }
                if ($null -ne $newOut) { $payloadHash['tg3603'] = $newOut }

                $postBody = $payloadHash | ConvertTo-Json
                Invoke-RestMethod -Uri $postEndpoint -Method POST -Body $postBody -ContentType "application/json" -TimeoutSec 5 | Out-Null
                Write-Host "  [PI AUTO-PULL] $slotKey PP-601$pump -> $($logParts -join ', ') synced to D1"

                # Update local reading in memory so Excel sync gets the new value immediately
                if (-not $readingsBySlot.ContainsKey($slotKey)) {
                    $readingsBySlot[$slotKey] = @{}
                }
                if (-not $readingsBySlot[$slotKey].ContainsKey($pump)) {
                    $readingsBySlot[$slotKey][$pump] = [PSCustomObject]@{
                        id = $id
                        pump = $pump
                        slotTime = $utcMs
                        shiftId = $payloadHash['shiftId']
                        tg3602 = $newIn
                        tg3603 = $newOut
                        recordedBy = $recBy
                    }
                } else {
                    if ($null -ne $newIn) { $readingsBySlot[$slotKey][$pump].tg3602 = $newIn }
                    if ($null -ne $newOut) { $readingsBySlot[$slotKey][$pump].tg3603 = $newOut }
                }
            } catch {
                Write-Warning "Failed to push PI reading ($id) to D1: $($_.Exception.Message)"
            }
        }
    }
}

# 2. Check File Lock and Open Excel via COM
if (-not (Test-Path $ExcelPath)) {
    Write-Warning "Excel file not found at: $ExcelPath (Drive K: may be disconnected. Cloud sync succeeded.)"
    exit 2
}

# Function to test file lock without crashing
function Test-ExcelLocked {
    param([string]$FilePath)
    try {
        $fileStream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        if ($fileStream) {
            $fileStream.Close()
            $fileStream.Dispose()
        }
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch {
        return $false
    }
}

if (Test-ExcelLocked -FilePath $ExcelPath) {
    Write-Warning "[FILE LOCK] Excel file is currently open by another user or process ($ExcelPath)."
    Write-Host "[WARN] Skipping Excel update this cycle. Cloud D1 was updated. Will retry Excel on next run."
    exit 2
}

$excel = New-Object -ComObject Excel.Application
$excel.Visible = $false
$excel.DisplayAlerts = $false

$updatedRows = 0

try {
    $wb = $excel.Workbooks.Open($ExcelPath, $false, $false)
    $ws = $wb.Sheets.Item(1)
    $lastRow = $ws.UsedRange.Rows.Count

    # -------------------------------------------------------------
    # Template Headroom & Smart Auto-Extend Engine
    # -------------------------------------------------------------
    $lastTemplateRow = 6
    $lastTemplateDate = $null
    $scanDate = $null

    # Accurately scan sheet to identify last configured template row and date
    for ($checkR = 6; $checkR -le $lastRow; $checkR++) {
        $chkVal = $ws.Cells.Item($checkR, 1).Value2
        $chkText = $ws.Cells.Item($checkR, 1).Text
        $tText = $ws.Cells.Item($checkR, 2).Text

        $normT = $null
        if ($tText -match '^\s*(\d{1,2}):(\d{2})\s*$') {
            $normT = "{0:D2}:{1:D2}" -f [int]$Matches[1], [int]$Matches[2]
        }

        if ($chkVal -and $chkText) {
            if ($chkVal -is [double] -and $chkVal -gt 40000) {
                $scanDate = [DateTime]::new(1899, 12, 30).AddDays([int]$chkVal)
            } elseif ($chkText -match '^\s*(\d{1,2})/(\d{1,2})/(\d{4})\s*$') {
                try {
                    $scanDate = [DateTime]::new([int]$Matches[3], [int]$Matches[2], [int]$Matches[1])
                } catch {}
            }
        } elseif ($normT -eq "01:00" -and $scanDate) {
            $scanDate = $scanDate.AddDays(1)
        }

        if ($normT -and $scanDate) {
            $lastTemplateRow = $checkR
            $lastTemplateDate = $scanDate
        }
    }

    $daysAhead = if ($lastTemplateDate) { ($lastTemplateDate.Date - (Get-Date).Date).Days } else { 0 }
    if ($lastTemplateDate) {
        Write-Host "Template valid through: $($lastTemplateDate.ToString('yyyy-MM-dd')) ($daysAhead day(s) ahead, Row $lastTemplateRow)"
    }

    # Auto-Extend Trigger: If template headroom is less than 7 days, automatically extend through the end of next month
    if ($daysAhead -lt 7 -and $lastTemplateDate) {
        $targetMonth = $lastTemplateDate.AddMonths(1)
        $daysInTargetMonth = [DateTime]::DaysInMonth($targetMonth.Year, $targetMonth.Month)
        $targetEndDate = [DateTime]::new($targetMonth.Year, $targetMonth.Month, $daysInTargetMonth)

        Write-Host "[AUTO-EXTEND] Template headroom is low ($daysAhead day(s) < 7 days)."
        Write-Host "[AUTO-EXTEND] Automatically extending template through $($targetEndDate.ToString('yyyy-MM-dd'))..."

        $hours = @(1, 4, 7, 10, 13, 16, 19, 22)
        $currDate = $lastTemplateDate.AddDays(1)
        $newRow = $lastTemplateRow + 1

        while ($currDate -le $targetEndDate) {
            for ($hIdx = 0; $hIdx -lt 8; $hIdx++) {
                $hour = $hours[$hIdx]

                # Copy format from previous row to retain border/font/alignment
                try {
                    $ws.Range("A$($newRow-1):M$($newRow-1)").Copy() | Out-Null
                    $ws.Range("A${newRow}:M${newRow}").PasteSpecial(-4122) | Out-Null # -4122 = xlPasteFormats
                } catch {}

                # Col 1: Date on 01:00 slot
                if ($hour -eq 1) {
                    $ws.Cells.Item($newRow, 1).NumberFormat = "dd/mm/yyyy"
                    $ws.Cells.Item($newRow, 1).Value2 = $currDate.ToOADate()
                } else {
                    # NOTE: assigning $null to a COM property throws NullReferenceException in PowerShell - use ClearContents()
                    $ws.Cells.Item($newRow, 1).ClearContents() | Out-Null
                }

                # Col 2: Time
                $ws.Cells.Item($newRow, 2).NumberFormat = "h:mm"
                $ws.Cells.Item($newRow, 2).Value2 = [double]$hour / 24.0

                # Clear temperature cells for safety
                $ws.Range("C${newRow}:H${newRow}").ClearContents() | Out-Null

                # Col 9 & 13: Limits
                $ws.Cells.Item($newRow, 9).Value2 = 70
                $ws.Cells.Item($newRow, 13).Value2 = 20

                # Col 10, 11, 12: Diff left truly blank (same as the original template rows). Any formula - even
                # =IF(..,"") - returns text that a line chart plots as 0; real blanks honour "Not plotted".
                # The sync loop writes the guarded Diff formula once a reading arrives.
                $ws.Range("J${newRow}:L${newRow}").ClearContents() | Out-Null

                $newRow++
            }
            $currDate = $currDate.AddDays(1)
        }

        try { $excel.CutCopyMode = $false } catch {}

        $lastRow = $newRow - 1
        $wb.Save()
        Write-Host "[AUTO-EXTEND] Extended successfully up to Row $lastRow ($($targetEndDate.ToString('yyyy-MM-dd')))."
    }

    # -------------------------------------------------------------
    # Chart range self-heal: auto-extend adds rows but the charts' series stopped at the old template end
    # (e.g. $786), so new months never appeared on the charts. Move every series' range END that equals the
    # charts' common last row up to the sheet's last template row. Range starts and other refs are untouched.
    # -------------------------------------------------------------
    $chartsChanged = $false

    # Trailing empty rows must hold NO formulas in Diff J:L before charts cover them: =IF(..,"") returns text
    # that a line chart plots as 0. Walk up from the last row while C:H are empty and clear any J:L content.
    # (Bulk-read via Range.Value2/.Formula = 2 COM calls instead of thousands.)
    $cleanupOk = $true
    try {
        $vals = $ws.Range("C1:H$lastRow").Value2
        $fmls = $ws.Range("J1:L$lastRow").Formula
        $clearedDiff = 0
        for ($cr = $lastRow; $cr -ge 6; $cr--) {
            $hasData = $false
            for ($cc = 1; $cc -le 6; $cc++) { if ($null -ne $vals[$cr, $cc] -and "$($vals[$cr, $cc])" -ne "") { $hasData = $true; break } }
            if ($hasData) { break }
            if ("$($fmls[$cr,1])$($fmls[$cr,2])$($fmls[$cr,3])" -ne "") {
                $ws.Range("J${cr}:L${cr}").ClearContents() | Out-Null
                $clearedDiff++
            }
        }
        if ($clearedDiff -gt 0) {
            $chartsChanged = $true
            Write-Host "[CLEANUP] Cleared Diff formulas on $clearedDiff empty future row(s) (prevents false 0 on charts)."
        }
    } catch {
        $cleanupOk = $false
        Write-Warning "Diff cleanup failed: $($_.Exception.Message) - chart ranges NOT extended this run."
    }

    if ($cleanupOk) { try {
        $seriesList = @()
        foreach ($co in $ws.ChartObjects()) { foreach ($s in $co.Chart.SeriesCollection()) { $seriesList += $s } }
        $endRows = foreach ($s in $seriesList) {
            foreach ($m in [regex]::Matches($s.Formula, ':\$[A-Z]{1,3}\$(\d+)')) { [int]$m.Groups[1].Value }
        }
        if ($endRows) {
            $chartEnd = ($endRows | Measure-Object -Maximum).Maximum
            if ($chartEnd -lt $lastRow) {
                foreach ($s in $seriesList) {
                    $newF = [regex]::Replace($s.Formula, "(:\$[A-Z]{1,3}\$)$chartEnd(?!\d)", "`${1}$lastRow")
                    if ($newF -ne $s.Formula) { $s.Formula = $newF; $chartsChanged = $true }
                }
                if ($chartsChanged) { Write-Host "[CHART] Extended chart ranges from row $chartEnd to row $lastRow." }
            }
        }
    } catch {
        Write-Warning "Chart range update skipped: $($_.Exception.Message)"
    } }

    $currentDate = $null

    for ($r = 6; $r -le $lastRow; $r++) {
        $c1Val = $ws.Cells.Item($r, 1).Value2
        $c1Text = $ws.Cells.Item($r, 1).Text
        $timeText = $ws.Cells.Item($r, 2).Text

        # Normalize time from "1:00", "01:00", etc. to standard "HH:mm"
        $normalizedTime = $null
        if ($timeText -match '^\s*(\d{1,2}):(\d{2})\s*$') {
            $normalizedTime = "{0:D2}:{1:D2}" -f [int]$Matches[1], [int]$Matches[2]
        }

        if ($c1Val -and $c1Text) {
            # Read the date from Excel's serial number (Value2) first: it does not depend on the
            # Windows regional format. Parsing .Text broke on an en-US PC (M/d/yyyy: "8/21/2026"
            # was read as month 21) and failed the whole run.
            if ($c1Val -is [double] -and $c1Val -gt 40000) {
                $currentDate = [DateTime]::new(1899, 12, 30).AddDays([int]$c1Val)
            } elseif ($c1Text -match '^\s*(\d{1,2})/(\d{1,2})/(\d{4})\s*$') {
                # Plain-text cell: only d/M/yyyy is understood; an impossible date skips the row
                try {
                    $currentDate = [DateTime]::new([int]$Matches[3], [int]$Matches[2], [int]$Matches[1])
                } catch {
                    Write-Warning "Row ${r}: unreadable date text '$c1Text' - skipped"
                }
            }
        } elseif ($normalizedTime -eq "01:00" -and $currentDate) {
            $currentDate = $currentDate.AddDays(1)
            # เติมวันที่ลงช่องซ้ายสุด (Col 1) ที่รอบ 01:00 หากยังไม่ได้กรอก
            if (-not $c1Val -or $c1Text -eq "") {
                $ws.Cells.Item($r, 1).NumberFormat = "dd/mm/yyyy"
                $ws.Cells.Item($r, 1).Value2 = $currentDate.ToOADate()
                $updatedRows++
                Write-Host "  Filled Date in Row $r [$($currentDate.ToString('dd/MM/yyyy'))]"
            }
        }

        if (-not $currentDate -or -not $normalizedTime) {
            continue
        }

        # Future Safety Guard: Never write readings into future slots
        $slotDateTime = $currentDate.Date.AddHours([int]$normalizedTime.Substring(0,2)).AddMinutes([int]$normalizedTime.Substring(3,2))
        if ($slotDateTime -gt (Get-Date).AddMinutes(30)) {
            continue
        }

        $rowSlotKey = "$($currentDate.ToString('yyyy-MM-dd')) $normalizedTime"

        $hasD1Readings = $readingsBySlot.ContainsKey($rowSlotKey)

        if ($hasD1Readings) {
            $pumpReadings = $readingsBySlot[$rowSlotKey]
            $rowModified = $false

            # Pump A
            if ($pumpReadings.ContainsKey('A')) {
                $pA = $pumpReadings['A']
                $currIn = $ws.Cells.Item($r, 3).Value2
                $currOut = $ws.Cells.Item($r, 4).Value2
                $aMod = $false
                if ($null -ne $pA.tg3602 -and $pA.tg3602 -ne "" -and ($null -eq $currIn -or $currIn -eq "" -or [double]$currIn -ne [double]$pA.tg3602)) {
                    $ws.Cells.Item($r, 3).Value2 = [double]$pA.tg3602
                    $aMod = $true
                }
                if ($null -ne $pA.tg3603 -and $pA.tg3603 -ne "" -and ($null -eq $currOut -or $currOut -eq "" -or [double]$currOut -ne [double]$pA.tg3603)) {
                    $ws.Cells.Item($r, 4).Value2 = [double]$pA.tg3603
                    $aMod = $true
                }
                if ($aMod) {
                    $ws.Cells.Item($r, 10).Formula = "=IF(AND(ISNUMBER(C$r),ISNUMBER(D$r)),C$r-D$r,"""")"
                    $rowModified = $true
                }
            }

            # Pump B
            $pB = if ($pumpReadings.ContainsKey('B')) { $pumpReadings['B'] } else { $null }
            $bInVal = if ($pB -and $null -ne $pB.tg3602 -and $pB.tg3602 -ne "") { [double]$pB.tg3602 } else { $null }
            $bOutVal = if ($pB -and $null -ne $pB.tg3603 -and $pB.tg3603 -ne "") { [double]$pB.tg3603 } else { $null }

            $currBIn = $ws.Cells.Item($r, 5).Value2
            $currBOut = $ws.Cells.Item($r, 6).Value2
            $bMod = $false
            if ($null -ne $bInVal -and ($null -eq $currBIn -or $currBIn -eq "" -or [double]$currBIn -ne $bInVal)) {
                $ws.Cells.Item($r, 5).Value2 = $bInVal
                $bMod = $true
            }
            if ($null -ne $bOutVal -and ($null -eq $currBOut -or $currBOut -eq "" -or [double]$currBOut -ne $bOutVal)) {
                $ws.Cells.Item($r, 6).Value2 = $bOutVal
                $bMod = $true
            }
            if ($bMod) {
                $ws.Cells.Item($r, 11).Formula = "=IF(AND(ISNUMBER(E$r),ISNUMBER(F$r)),E$r-F$r,"""")"
                $rowModified = $true
            }

            # Pump C
            if ($pumpReadings.ContainsKey('C')) {
                $pC = $pumpReadings['C']
                $currIn = $ws.Cells.Item($r, 7).Value2
                $currOut = $ws.Cells.Item($r, 8).Value2
                $cMod = $false
                if ($null -ne $pC.tg3602 -and $pC.tg3602 -ne "" -and ($null -eq $currIn -or $currIn -eq "" -or [double]$currIn -ne [double]$pC.tg3602)) {
                    $ws.Cells.Item($r, 7).Value2 = [double]$pC.tg3602
                    $cMod = $true
                }
                if ($null -ne $pC.tg3603 -and $pC.tg3603 -ne "" -and ($null -eq $currOut -or $currOut -eq "" -or [double]$currOut -ne [double]$pC.tg3603)) {
                    $ws.Cells.Item($r, 8).Value2 = [double]$pC.tg3603
                    $cMod = $true
                }
                if ($cMod) {
                    $ws.Cells.Item($r, 12).Formula = "=IF(AND(ISNUMBER(G$r),ISNUMBER(H$r)),G$r-H$r,"""")"
                    $rowModified = $true
                }
            }

            if ($rowModified) {
                if (-not $ws.Cells.Item($r, 9).Value2) { $ws.Cells.Item($r, 9).Value2 = 70 }
                if (-not $ws.Cells.Item($r, 13).Value2) { $ws.Cells.Item($r, 13).Value2 = 20 }
                $logA = if ($pumpReadings.ContainsKey('A')) { "$($pumpReadings['A'].tg3602)/$($pumpReadings['A'].tg3603)" } else { "-/-" }
                $logB = "$($bInVal)/$($bOutVal)"
                $logC = if ($pumpReadings.ContainsKey('C')) { "$($pumpReadings['C'].tg3602)/$($pumpReadings['C'].tg3603)" } else { "-/-" }
                $updatedRows++
                Write-Host "  Updated Row $r [$rowSlotKey] -> A: $logA | B: $logB | C: $logC"
            }
        }
    }

    if ($updatedRows -gt 0 -or $chartsChanged) {
        $wb.Save()
        Write-Host "Successfully updated $updatedRows row(s) and saved Excel."
    } else {
        Write-Host "No new readings to update. Excel is up to date."
    }

    $wb.Close($false)
} finally {
    if ($ws) { [System.Runtime.InteropServices.Marshal]::ReleaseComObject($ws) | Out-Null; $ws = $null }
    if ($wb) { [System.Runtime.InteropServices.Marshal]::ReleaseComObject($wb) | Out-Null; $wb = $null }
    if ($excel) {
        $excel.Quit()
        [System.Runtime.InteropServices.Marshal]::ReleaseComObject($excel) | Out-Null
        $excel = $null
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
}
exit 0
