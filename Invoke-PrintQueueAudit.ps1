#Requires -Version 5.1
<#
.SYNOPSIS
    Audits a Windows print server: printers that are offline, queues that are paused,
    jobs that are stuck, and duplicate queues pointing at the same device.

.DESCRIPTION
    Reads two CSV exports, Get-Printer and Get-PrintJob (see README.md for the
    one-liner), and prints the printers and jobs that need attention. Console report,
    CSV and HTML output, and an exit code for a monitoring check.

.PARAMETER PrinterCsv
    Path to the Get-Printer export.

.PARAMETER JobCsv
    Optional path to the Get-PrintJob export. Without it the job checks are skipped.

.PARAMETER StuckHours
    A job still printing or paused after this many hours is reported as stuck (default 2).

.PARAMETER Html
    Optional path for a standalone HTML report.

.PARAMETER OutCsv
    Optional path for a findings CSV.

.PARAMETER SelfTest
    Runs the built-in checks against an embedded fixture and exits.

.EXAMPLE
    .\Invoke-PrintQueueAudit.ps1 -PrinterCsv .\printers.csv -JobCsv .\jobs.csv

.NOTES
    Exit codes: 0 = no findings, 2 = warnings, 3 = at least one critical finding.
#>
[CmdletBinding()]
param(
    [string]$PrinterCsv,
    [string]$JobCsv,
    [int]$StuckHours = 2,
    [string]$OutCsv,
    [string]$Html,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

# PrinterStatus values that need no attention.
$Script:HealthyStatus = @('Normal', 'Idle', 'Printing', 'Warmup', 'Processing', '')

function Get-RowValue {
    param($Row, [string[]]$Names)
    foreach ($name in $Names) {
        $property = $Row.PSObject.Properties | Where-Object { $_.Name -eq $name } | Select-Object -First 1
        if ($null -ne $property) {
            $value = [string]$property.Value
            if (-not [string]::IsNullOrWhiteSpace($value)) { return $value.Trim() }
        }
    }
    return ''
}

function ConvertTo-Flag {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return ($Value.Trim() -in @('True', 'TRUE', 'true', '1', 'Yes'))
}

function ConvertTo-Time {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse($Value.Trim(), [ref]$parsed)) { return $parsed }
    return $null
}

function Read-Printers {
    param([string]$Path)

    $rows = Import-Csv -LiteralPath $Path
    $printers = New-Object System.Collections.ArrayList

    foreach ($row in $rows) {
        $name = Get-RowValue $row @('Name', 'PrinterName', 'Printer')
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        [void]$printers.Add([pscustomobject]@{
            Name        = $name
            DriverName  = Get-RowValue $row @('DriverName', 'Driver')
            PortName    = Get-RowValue $row @('PortName', 'Port')
            PrinterStatus = Get-RowValue $row @('PrinterStatus', 'Status')
            WorkOffline = ConvertTo-Flag (Get-RowValue $row @('WorkOffline', 'Offline'))
            Shared      = ConvertTo-Flag (Get-RowValue $row @('Shared'))
            Published   = ConvertTo-Flag (Get-RowValue $row @('Published'))
            JobCount    = Get-RowValue $row @('JobCount')
        })
    }
    return $printers
}

function Read-Jobs {
    param([string]$Path)

    $rows = Import-Csv -LiteralPath $Path
    $jobs = New-Object System.Collections.ArrayList

    foreach ($row in $rows) {
        $id = Get-RowValue $row @('Id', 'JobId', 'ID')
        $printer = Get-RowValue $row @('PrinterName', 'Printer')
        if ([string]::IsNullOrWhiteSpace($id) -and [string]::IsNullOrWhiteSpace($printer)) { continue }

        [void]$jobs.Add([pscustomobject]@{
            Id            = $id
            PrinterName   = $printer
            DocumentName  = Get-RowValue $row @('DocumentName', 'Document', 'Name')
            UserName      = Get-RowValue $row @('UserName', 'Owner', 'User')
            JobStatus     = Get-RowValue $row @('JobStatus', 'Status')
            SubmittedTime = ConvertTo-Time (Get-RowValue $row @('SubmittedTime', 'Submitted', 'TimeSubmitted'))
            Size          = Get-RowValue $row @('Size', 'JobSize')
        })
    }
    return $jobs
}

function Test-BadJobStatus {
    param([string]$Status)
    if ([string]::IsNullOrWhiteSpace($Status)) { return $false }
    return ($Status -match 'Error|Blocked|Offline|PaperOut|UserIntervention|Paused|Retained|Deleted')
}

function Invoke-Audit {
    param($Printers, $Jobs, [int]$Stuck, [datetime]$Now)

    $findings = New-Object System.Collections.ArrayList

    foreach ($printer in $Printers) {
        $status = [string]$printer.PrinterStatus

        if ($printer.WorkOffline) {
            [void]$findings.Add([pscustomobject]@{
                Severity = 'CRITICAL'
                Code     = 'PRINTER_OFFLINE'
                Target   = $printer.Name
                Message  = ('Queue is set to "work offline" on port {0}; every job sent here waits until someone clears it' -f $printer.PortName)
            })
        }
        elseif ($Script:HealthyStatus -notcontains $status) {
            $severity = 'WARNING'
            if ($status -match 'Error|Jam|NoToner|DoorOpen|PaperOut|PaperProblem|Offline') { $severity = 'CRITICAL' }
            [void]$findings.Add([pscustomobject]@{
                Severity = $severity
                Code     = 'PRINTER_STATE'
                Target   = $printer.Name
                Message  = ('Printer status is {0}' -f $status)
            })
        }
    }

    # Two queues on one port: the same device installed twice, usually by two people.
    $byPort = @{}
    foreach ($printer in $Printers) {
        if ([string]::IsNullOrWhiteSpace($printer.PortName)) { continue }
        $key = $printer.PortName.ToUpper()
        if (-not $byPort.ContainsKey($key)) { $byPort[$key] = New-Object System.Collections.ArrayList }
        [void]$byPort[$key].Add($printer.Name)
    }
    foreach ($port in $byPort.Keys) {
        if ($byPort[$port].Count -gt 1) {
            [void]$findings.Add([pscustomobject]@{
                Severity = 'WARNING'
                Code     = 'DUPLICATE_QUEUE'
                Target   = ($byPort[$port] -join ', ')
                Message  = ('{0} queues share port {1}: the same device installed more than once' -f $byPort[$port].Count, $port)
            })
        }
    }

    foreach ($printer in $Printers) {
        if ($printer.PortName -match '^WSD') {
            [void]$findings.Add([pscustomobject]@{
                Severity = 'INFO'
                Code     = 'WSD_PORT'
                Target   = $printer.Name
                Message  = 'Uses a WSD port; a fixed TCP/IP port is more reliable across reboots and VLAN changes'
            })
        }
    }

    foreach ($job in $Jobs) {
        $age = $null
        if ($null -ne $job.SubmittedTime) { $age = $Now - $job.SubmittedTime }

        if (Test-BadJobStatus $job.JobStatus) {
            [void]$findings.Add([pscustomobject]@{
                Severity = 'CRITICAL'
                Code     = 'JOB_ERROR'
                Target   = ('{0} (job {1})' -f $job.PrinterName, $job.Id)
                Message  = ('Job "{0}" for {1} is in state {2}{3}; it blocks everything queued behind it' -f $job.DocumentName, $job.UserName, $job.JobStatus, (Get-AgeNote $age))
            })
        }
        elseif ($null -ne $age -and $age.TotalHours -ge $Stuck -and $job.JobStatus -match 'Printing|Spooling|Paused|Retained') {
            [void]$findings.Add([pscustomobject]@{
                Severity = 'WARNING'
                Code     = 'JOB_STUCK'
                Target   = ('{0} (job {1})' -f $job.PrinterName, $job.Id)
                Message  = ('Job "{0}" for {1} has been {2} for {3}' -f $job.DocumentName, $job.UserName, $job.JobStatus, (Format-Age $age))
            })
        }
    }

    $rank = @{ CRITICAL = 3; WARNING = 2; INFO = 1 }
    return [pscustomobject]@{
        Printers = $Printers.Count
        Jobs     = $Jobs.Count
        Findings = @($findings | Sort-Object @{ Expression = { $rank[$_.Severity] }; Descending = $true }, Target, Code)
    }
}

function Get-AgeNote {
    param($Age)
    if ($null -eq $Age) { return '' }
    return (' (submitted {0} ago)' -f (Format-Age $Age))
}

function Format-Age {
    param($Age)
    if ($null -eq $Age) { return 'unknown time' }
    if ($Age.TotalHours -lt 1) { return ('{0:N0} min' -f $Age.TotalMinutes) }
    if ($Age.TotalDays -lt 1) { return ('{0:N1} h' -f $Age.TotalHours) }
    return ('{0:N1} days' -f $Age.TotalDays)
}

function Get-ExitCode {
    param($Findings)
    if (($Findings | Where-Object { $_.Severity -eq 'CRITICAL' }).Count -gt 0) { return 3 }
    if (($Findings | Where-Object { $_.Severity -eq 'WARNING' }).Count -gt 0) { return 2 }
    return 0
}

function Write-Report {
    param($Result, [string]$Source)

    Write-Host ('=' * 78)
    Write-Host ' Print queue audit'
    Write-Host ('=' * 78)
    Write-Host (' Source  : {0}' -f $Source)
    Write-Host (' Time    : {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    Write-Host (' Scope   : {0} printer(s), {1} job(s)' -f $Result.Printers, $Result.Jobs)
    Write-Host ''

    Write-Host ' Findings'
    if ($Result.Findings.Count -eq 0) {
        Write-Host '   None. No offline printers, no stuck jobs, no duplicate queues.'
    }
    else {
        foreach ($finding in $Result.Findings) {
            Write-Host ('   [{0}] {1}  {2}' -f $finding.Severity, $finding.Code, $finding.Target)
            Write-Host ('      {0}' -f $finding.Message)
        }
    }
    Write-Host ''
    Write-Host (' Result: {0} finding(s); exit code {1}' -f $Result.Findings.Count, (Get-ExitCode $Result.Findings))
}

function Write-HtmlReport {
    param($Result, [string]$Path, [string]$Source)

    $style = @'
<style>
 body { font-family: -apple-system, "Segoe UI", Roboto, Arial, sans-serif; margin: 0; padding: 32px; background: #f6f7f9; color: #1d232b; }
 h1 { font-size: 22px; margin: 0 0 4px; }
 .meta { color: #5b6773; font-size: 13px; margin-bottom: 24px; }
 table { border-collapse: collapse; width: 100%; background: #fff; border: 1px solid #e2e6ea; }
 th, td { padding: 8px 12px; text-align: left; font-size: 13px; border-bottom: 1px solid #eef1f4; vertical-align: top; }
 th { background: #f0f3f6; font-size: 12px; text-transform: uppercase; color: #5b6773; }
 td.critical { color: #b3261e; font-weight: 600; }
 td.warning { color: #a86400; }
 td.info { color: #3a7bbf; }
</style>
'@

    $rank = @{ CRITICAL = 3; WARNING = 2; INFO = 1 }
    $rows = $Result.Findings | Sort-Object @{ Expression = { $rank[$_.Severity] }; Descending = $true }, Target | ForEach-Object {
        [pscustomobject]@{ Severity = $_.Severity; Code = $_.Code; Target = $_.Target; Message = $_.Message }
    }

    $header = @"
<h1>Print queue audit</h1>
<div class="meta">$Source &middot; $(Get-Date -Format 'yyyy-MM-dd HH:mm') &middot; $($Result.Printers) printers &middot; $($Result.Jobs) jobs &middot; $($Result.Findings.Count) findings</div>
"@

    if ($rows) {
        $table = $rows | ConvertTo-Html -Fragment
        $table = $table -replace '<td>CRITICAL</td>', '<td class="critical">CRITICAL</td>'
        $table = $table -replace '<td>WARNING</td>', '<td class="warning">WARNING</td>'
        $table = $table -replace '<td>INFO</td>', '<td class="info">INFO</td>'
        $body = $header + $table
    }
    else {
        $body = $header + '<p>No findings.</p>'
    }

    $document = "<!DOCTYPE html><html lang=`"en`"><head><meta charset=`"utf-8`"><title>Print queue audit</title>$style</head><body>$body</body></html>"
    Set-Content -LiteralPath $Path -Value $document -Encoding UTF8
}

function Invoke-SelfTest {
    $script:checks = 0
    $script:failures = 0

    function Assert($name, $condition) {
        $script:checks++
        if ($condition) { Write-Host ('PASS  {0}' -f $name) }
        else { $script:failures++; Write-Host ('FAIL  {0}' -f $name) }
    }

    $printerFixture = @'
Name,DriverName,PortName,PrinterStatus,WorkOffline,Shared,JobCount
Reception HP,HP Universal Printing PCL 6,IP_10.20.1.21,Normal,False,True,0
Floor1 Xerox,Xerox GPD PCL6,IP_10.20.1.22,Error,False,True,2
Floor2 Brother,Brother Mono,IP_10.20.1.23,Normal,True,True,5
Floor2 Brother Copy,Brother Mono,IP_10.20.1.23,Normal,False,True,0
Warehouse Zebra,ZDesigner ZPL,WSD-1a2b3c4d,Normal,False,False,0
Accounts Paused,HP Universal Printing PCL 6,IP_10.20.1.25,Paused,False,True,1
'@

    $jobFixture = @'
Id,PrinterName,DocumentName,UserName,JobStatus,SubmittedTime,Size
12,Floor1 Xerox,Invoice batch,CONTOSO\s.adel,Error,2026-12-24 09:00:00,2048
13,Floor1 Xerox,Contract,CONTOSO\k.mostafa,Normal,2026-12-26 08:00:00,512
14,Floor2 Brother,Carton labels,CONTOSO\warehouse,Printing,2026-12-25 22:00:00,900
15,Accounts Paused,Trial balance,CONTOSO\m.hassan,Printing,2026-12-26 08:55:00,300
16,Reception HP,Visitor badge,CONTOSO\reception,Printed,2026-12-26 08:59:00,120
'@

    $printerTemp = [System.IO.Path]::GetTempFileName()
    $jobTemp = [System.IO.Path]::GetTempFileName()
    try {
        Set-Content -LiteralPath $printerTemp -Value $printerFixture -Encoding UTF8
        Set-Content -LiteralPath $jobTemp -Value $jobFixture -Encoding UTF8

        $printers = Read-Printers -Path $printerTemp
        $jobs = Read-Jobs -Path $jobTemp
        Assert 'printers are read' ($printers.Count -eq 6)
        Assert 'jobs are read' ($jobs.Count -eq 5)
        Assert 'work offline flag parsed' ($printers[2].WorkOffline -eq $true)
        Assert 'job time parsed' ($jobs[0].SubmittedTime -ne $null)

        $now = Get-Date '2026-12-26 09:00:00'
        $result = Invoke-Audit -Printers $printers -Jobs $jobs -Stuck 2 -Now $now
        $codes = $result.Findings | ForEach-Object { $_.Code }

        Assert 'offline queue detected' (($result.Findings | Where-Object { $_.Code -eq 'PRINTER_OFFLINE' -and $_.Target -eq 'Floor2 Brother' }).Count -eq 1)
        Assert 'error state detected' (($result.Findings | Where-Object { $_.Code -eq 'PRINTER_STATE' -and $_.Target -eq 'Floor1 Xerox' }).Count -eq 1)
        Assert 'paused queue detected' (($result.Findings | Where-Object { $_.Code -eq 'PRINTER_STATE' -and $_.Target -eq 'Accounts Paused' }).Count -eq 1)
        Assert 'healthy printers are not flagged' (($result.Findings | Where-Object { $_.Target -eq 'Reception HP' }).Count -eq 0)
        Assert 'duplicate queue detected' (($result.Findings | Where-Object { $_.Code -eq 'DUPLICATE_QUEUE' }).Count -eq 1)
        Assert 'WSD port noted' (($result.Findings | Where-Object { $_.Code -eq 'WSD_PORT' -and $_.Target -eq 'Warehouse Zebra' }).Count -eq 1)
        Assert 'errored job detected' (($result.Findings | Where-Object { $_.Code -eq 'JOB_ERROR' }).Count -eq 1)
        Assert 'stuck job detected' (($result.Findings | Where-Object { $_.Code -eq 'JOB_STUCK' }).Count -eq 1)
        Assert 'fresh job is not stuck' (($result.Findings | Where-Object { $_.Target -like 'Accounts Paused*' -and $_.Code -eq 'JOB_STUCK' }).Count -eq 0)
        Assert 'critical exit code' ((Get-ExitCode $result.Findings) -eq 3)
        Assert 'findings sorted critical first' ($result.Findings[0].Severity -eq 'CRITICAL')

        $cleanPrinters = @([pscustomobject]@{
            Name = 'Clean'; DriverName = 'HP'; PortName = 'IP_10.0.0.5'; PrinterStatus = 'Normal'
            WorkOffline = $false; Shared = $true; Published = $false; JobCount = '0'
        })
        $clean = Invoke-Audit -Printers $cleanPrinters -Jobs @() -Stuck 2 -Now $now
        Assert 'clean printer has no findings' ($clean.Findings.Count -eq 0)
        Assert 'clean printer exits 0' ((Get-ExitCode $clean.Findings) -eq 0)

        $htmlPath = [System.IO.Path]::GetTempFileName() + '.html'
        Write-HtmlReport -Result $result -Path $htmlPath -Source 'selftest'
        Assert 'html report written' ((Test-Path $htmlPath) -and ((Get-Content -LiteralPath $htmlPath -Raw) -match '<table'))
        Remove-Item -LiteralPath $htmlPath -ErrorAction SilentlyContinue
    }
    finally {
        Remove-Item -LiteralPath $printerTemp -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $jobTemp -ErrorAction SilentlyContinue
    }

    Write-Host ''
    Write-Host ('{0} checks, {1} failure(s)' -f $script:checks, $script:failures)
    if ($script:failures -gt 0) { exit 1 }
    exit 0
}

if ($SelfTest) {
    Invoke-SelfTest
}

if ([string]::IsNullOrWhiteSpace($PrinterCsv)) {
    Write-Host 'error: -PrinterCsv is required (or use -SelfTest)'
    exit 1
}

$printers = Read-Printers -Path $PrinterCsv
if ($printers.Count -eq 0) {
    Write-Host ('error: no printers found in {0}. Expected a CSV from Get-Printer.' -f $PrinterCsv)
    exit 1
}

$jobs = @()
if (-not [string]::IsNullOrWhiteSpace($JobCsv)) {
    $jobs = Read-Jobs -Path $JobCsv
}

$result = Invoke-Audit -Printers $printers -Jobs $jobs -Stuck $StuckHours -Now (Get-Date)
Write-Report -Result $result -Source ($PrinterCsv + $(if ($JobCsv) { ' + ' + $JobCsv } else { '' }))

if ($OutCsv) {
    $result.Findings | Select-Object Severity, Code, Target, Message | Export-Csv -LiteralPath $OutCsv -NoTypeInformation -Encoding UTF8
    Write-Host (' Wrote findings to {0}' -f $OutCsv)
}
if ($Html) {
    Write-HtmlReport -Result $result -Path $Html -Source $PrinterCsv
    Write-Host (' Wrote HTML report to {0}' -f $Html)
}

exit (Get-ExitCode $result.Findings)
