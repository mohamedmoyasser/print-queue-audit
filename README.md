# print-queue-audit

A PowerShell script that reads a print server export and lists the queues people will
call about before they call: printers set to work offline, queues paused or in error,
jobs stuck for hours, the same device installed twice, and ports that go stale.

Console report, CSV and HTML output, and an exit code you can put on a schedule.

## The problem

A print server fails quietly. One queue is switched to "Use Printer Offline" by someone
troubleshooting, another is paused after a paper jam, and a job sits in the spooler for
two days. Every job sent to those queues waits behind it, and the first symptom is a
user at the printer saying "it's not printing".

The information is all in the spooler, spread across two cmdlets and one row per printer
and per job. This script reads both exports and prints the short list of things that are
actually wrong.

![Example HTML report](report-example.png)

## What it reports

| Code | Severity | Meaning |
| --- | --- | --- |
| `PRINTER_OFFLINE` | critical | The queue is set to "work offline": every job sent there waits |
| `PRINTER_STATE` | critical or warning | The printer reports Error, Jam, NoToner, DoorOpen, PaperOut or Offline (critical), or Paused (warning) |
| `JOB_ERROR` | critical | A job is in Error, Blocked, Offline, PaperOut or UserIntervention state and blocks the queue |
| `JOB_STUCK` | warning | A job has been printing, spooling or paused for longer than `-StuckHours` |
| `DUPLICATE_QUEUE` | warning | Two or more queues share one port: the same device installed more than once |
| `WSD_PORT` | info | The queue uses a WSD port, which is less reliable than a fixed TCP/IP port |

Exit codes: `0` no findings, `2` warnings, `3` at least one critical finding.

## Requirements

Windows PowerShell 5.1 or PowerShell 7. Run the export on the print server (or against
it with `-ComputerName`), then the audit anywhere.

## Quick start

Export the printers and the queue:

```powershell
Get-Printer |
    Select-Object Name, DriverName, PortName, PrinterStatus, WorkOffline, Shared, Published, JobCount |
    Export-Csv C:\tools\printers.csv -NoTypeInformation -Encoding UTF8

Get-Printer | ForEach-Object {
    $name = $_.Name
    Get-PrintJob -PrinterName $name -ErrorAction SilentlyContinue |
        Select-Object @{ n = 'PrinterName'; e = { $name } }, Id, DocumentName, UserName, JobStatus, SubmittedTime, Size
} | Export-Csv C:\tools\jobs.csv -NoTypeInformation -Encoding UTF8
```

Then audit them:

```powershell
.\Invoke-PrintQueueAudit.ps1 -PrinterCsv C:\tools\printers.csv -JobCsv C:\tools\jobs.csv
```

Try it with the included sample:

```powershell
.\Invoke-PrintQueueAudit.ps1 -PrinterCsv .\sample-printers.csv -JobCsv .\sample-jobs.csv -Html .\report.html
```

`-JobCsv` is optional. Without it, the printer checks still run and the job checks are
skipped.

## Example output

From the included sample files (8 printers, 8 jobs, fictional names):

```
==============================================================================
 Print queue audit
==============================================================================
 Source  : sample-printers.csv + sample-jobs.csv
 Time    : 2026-12-26 10:01
 Scope   : 8 printer(s), 8 job(s)

 Findings
   [CRITICAL] PRINTER_STATE  Floor1 Xerox
      Printer status is Error
   [CRITICAL] JOB_ERROR  Floor1 Xerox (job 41)
      Job "December invoices" for CONTOSO\s.adel is in state Error (submitted 1.0 days ago); it blocks everything queued behind it
   [CRITICAL] PRINTER_OFFLINE  Floor2 Brother
      Queue is set to "work offline" on port IP_10.20.1.23; every job sent here waits until someone clears it
   [WARNING] PRINTER_STATE  Accounts HP
      Printer status is Paused
   [WARNING] JOB_STUCK  Floor2 Brother (job 43)
      Job "Carton labels" for CONTOSO\warehouse has been Printing for 11.9 h
   [WARNING] DUPLICATE_QUEUE  Floor2 Brother, Floor2 Brother Copy
      2 queues share port IP_10.20.1.23: the same device installed more than once
   [INFO] WSD_PORT  Warehouse Zebra
      Uses a WSD port; a fixed TCP/IP port is more reliable across reboots and VLAN changes

 Result: 7 finding(s); exit code 3
```

## Options

| Option | Default | Meaning |
| --- | --- | --- |
| `-PrinterCsv FILE` | required | Export of `Get-Printer` |
| `-JobCsv FILE` | none | Export of `Get-PrintJob`; without it the job checks are skipped |
| `-StuckHours N` | 2 | A job in Printing, Spooling or Paused longer than this is reported |
| `-OutCsv FILE` | none | Also write the findings as a CSV |
| `-Html FILE` | none | Also write a standalone HTML report |
| `-SelfTest` | off | Run the built-in checks (18 of them) and exit |

## Putting it on a schedule

```powershell
& C:\tools\Invoke-PrintQueueAudit.ps1 -PrinterCsv C:\tools\printers.csv -JobCsv C:\tools\jobs.csv -OutCsv C:\tools\findings.csv
if ($LASTEXITCODE -ne 0) {
    Send-MailMessage -SmtpServer mail.example.com -From print@example.com -To it@example.com `
        -Subject "Print queue audit: $LASTEXITCODE" -Attachments C:\tools\findings.csv
}
```

## How it reads the data

- Printer status is taken from `PrinterStatus`. `Normal`, `Idle`, `Printing`, `Warmup` and
  `Processing` need no attention; everything else is reported, at critical severity when
  the status names a hardware condition.
- `WorkOffline` is treated as critical even when the status looks fine, because the queue
  keeps accepting jobs that will never print.
- A job is stuck when its `SubmittedTime` is older than `-StuckHours` and its status is
  still Printing, Spooling, Paused or Retained. A job in a named error state is reported
  as critical regardless of age.
- Duplicate queues are found by port name, not by printer name, so a device installed
  under two different names is still caught.
- Column names are matched loosely (`PrinterName`, `Name`, `Printer`; `JobStatus`,
  `Status`), so a slightly different export still works.
- `-SelfTest` runs 18 checks against an embedded fixture: parsing, each finding code, the
  stuck-job threshold, the duplicate port rule, the exit code and the HTML.

## Limitations

- It reads exports. It does not query the spooler itself, clear a queue or delete a job.
- A printer that is powered off often still reports `Normal` until a job fails, because
  the status comes from the port monitor. `WorkOffline` and job errors are the reliable
  signals; the status field is a hint.
- Only the printers in the export are audited. A branch office print server needs its own
  export.
- Driver architecture (v3 versus v4), driver age and per-printer security descriptors are
  not covered.
- The report lists printer names, user names and document names. Treat the CSV and the
  HTML as internal documents.

## License

MIT. See `LICENSE`.
