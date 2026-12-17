<#
.SYNOPSIS
    Onboards a batch of new employees from a CSV file.

.DESCRIPTION
    Reads a CSV of new hires (for example an export from the HR system),
    checks every row first, then runs New-LabEmployee.ps1 once per person.

    - If any row has a problem (missing field, bad name, unknown department,
      duplicate employee ID), nothing is changed. Fix the file and run again.
    - Employees whose EmployeeId already exists in AD are skipped, so running
      the same file twice is safe.
    - If one person fails, the rest still get processed, and the failure is
      reported at the end.

    Required columns: EmployeeId, FirstName, LastName, Department
    Optional column:  Title

.PARAMETER Path
    The CSV file to import.

.PARAMETER ResultsPath
    Where to save the results file. Default: your Documents folder, named
    onboarding-results-<date-time>.csv

.PARAMETER Ticket
    Help desk ticket number for the whole batch. It's recorded in the audit
    log for the batch and for every person in it. Default: MANUAL, which
    marks a batch run without a ticket.

.PARAMETER IncludePasswordsInFile
    Also write temporary passwords to the results file. Off by default,
    because a file of passwords is easy to leak. If you use it, store the file
    somewhere protected and delete it once the passwords are handed out.

.EXAMPLE
    .\Import-LabEmployees.ps1 -Path .\new-hires-sample.csv -WhatIf
    Checks the file and shows what would be created, without changing anything.

.EXAMPLE
    .\Import-LabEmployees.ps1 -Path C:\HR\new-hires-2026-12.csv
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -Path $_ -PathType Leaf })]
    [string]$Path,

    [string]$ResultsPath = (Join-Path -Path ([Environment]::GetFolderPath('MyDocuments')) `
        -ChildPath ("onboarding-results-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))),

    [ValidatePattern('^[A-Za-z0-9-]{1,32}$')]
    [string]$Ticket = 'MANUAL',

    [switch]$IncludePasswordsInFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

$onboardScript = Join-Path -Path $PSScriptRoot -ChildPath 'New-LabEmployee.ps1'
$required      = 'EmployeeId', 'FirstName', 'LastName', 'Department'
$namePattern   = "^[A-Za-z][A-Za-z' -]*$"
$idPattern     = '^[A-Za-z0-9-]{1,16}$'
$logSource     = 'LabOnboarding'   # same event source as New-LabEmployee.ps1
$runBy         = [Security.Principal.WindowsIdentity]::GetCurrent().Name

# Event IDs for batches: 1100 batch started, 1101 batch finished
function Write-OnboardingEvent {
    param(
        [int]$EventId,
        [ValidateSet('Information', 'Warning', 'Error')]
        [string]$Level,
        [string]$Message
    )
    [System.Diagnostics.EventLog]::WriteEntry(
        $logSource, $Message, [System.Diagnostics.EventLogEntryType]::$Level, $EventId)
}

$rows = @(Import-Csv -Path $Path)
if ($rows.Count -eq 0) { throw "$Path has no rows." }

#region 1. Check the columns

$columns = $rows[0].PSObject.Properties.Name
$missingColumns = @($required | Where-Object { $_ -notin $columns })
if ($missingColumns.Count) {
    throw "The CSV is missing these columns: $($missingColumns -join ', '). Required: $($required -join ', '). Title is optional."
}
$hasTitle = 'Title' -in $columns

#endregion

#region 2. Check every row before changing anything

$problems   = New-Object System.Collections.Generic.List[string]
$seenIds    = @{}
$groupCache = @{}
$line       = 1   # line 1 is the header

foreach ($row in $rows) {
    $line++

    foreach ($field in $required) {
        if ([string]::IsNullOrWhiteSpace($row.$field)) {
            $problems.Add("Line ${line}: $field is empty.")
        }
    }

    $id = "$($row.EmployeeId)".Trim()
    if ($id) {
        if ($id -notmatch $idPattern) {
            $problems.Add("Line ${line}: EmployeeId '$id' should be 1-16 letters, numbers or hyphens.")
        }
        if ($seenIds.ContainsKey($id)) {
            $problems.Add("Line ${line}: EmployeeId $id is also on line $($seenIds[$id]).")
        } else {
            $seenIds[$id] = $line
        }
    }

    foreach ($field in 'FirstName', 'LastName') {
        $value = "$($row.$field)".Trim()
        if ($value -and $value -notmatch $namePattern) {
            $problems.Add("Line ${line}: $field '$value' can only contain letters, spaces, hyphens and apostrophes.")
        }
    }

    $dept = "$($row.Department)".Trim()
    if ($dept) {
        if (-not $groupCache.ContainsKey($dept)) {
            $groupCache[$dept] = [bool](Get-ADGroup -Filter "Name -eq '$($dept -replace "'", "''")'")
        }
        if (-not $groupCache[$dept]) {
            $problems.Add("Line ${line}: department group '$dept' doesn't exist.")
        }
    }
}

if ($problems.Count) {
    $problems | ForEach-Object { Write-Warning $_ }
    throw "Found $($problems.Count) problem(s) in $Path. Nothing was changed. Fix the file and run it again."
}

#endregion

#region 3. Onboard each person

$batchDetails = "RunBy=$runBy`r`nComputer=$env:COMPUTERNAME`r`nTicket=$Ticket`r`nFile=$((Resolve-Path -Path $Path).Path)`r`nRows=$($rows.Count)"
if (-not $WhatIfPreference) {
    try {
        Write-OnboardingEvent -EventId 1100 -Level Information -Message "Batch onboarding started`r`n$batchDetails"
    }
    catch {
        throw "Couldn't write to the event log (source '$logSource'). Ask an admin to run the one-time logging setup from the README. Nothing was changed. Details: $($_.Exception.Message)"
    }
}

$results = foreach ($row in $rows) {
    $id = "$($row.EmployeeId)".Trim()
    $result = [ordered]@{
        EmployeeId        = $id
        Name              = "$("$($row.FirstName)".Trim()) $("$($row.LastName)".Trim())"
        Department        = "$($row.Department)".Trim()
        Status            = ''
        SamAccountName    = ''
        TemporaryPassword = ''
        Detail            = ''
    }

    $existing = @(Get-ADUser -Filter "EmployeeID -eq '$id'")
    if ($existing.Count) {
        # Already onboarded (for example, the same file was run twice)
        $result.Status         = 'Skipped'
        $result.SamAccountName = $existing[0].SamAccountName
        $result.Detail         = 'Already onboarded'
    } else {
        $params = @{
            FirstName  = "$($row.FirstName)".Trim()
            LastName   = "$($row.LastName)".Trim()
            Department = $result.Department
            EmployeeId = $id
            Ticket     = $Ticket
            WhatIf     = [bool]$WhatIfPreference
        }
        if ($hasTitle -and "$($row.Title)".Trim()) { $params.Title = "$($row.Title)".Trim() }

        try {
            $created = & $onboardScript @params
            if ($created) {
                $result.Status            = 'Created'
                $result.SamAccountName    = $created.SamAccountName
                $result.TemporaryPassword = $created.TemporaryPassword
            } else {
                $result.Status = 'Preview'
                $result.Detail = 'WhatIf: nothing was created'
            }
        }
        catch {
            # Record the failure and carry on with the next person
            $result.Status = 'Failed'
            $result.Detail = $_.Exception.Message
        }
    }

    [pscustomobject]$result
}

#endregion

#region 4. Report

$results | Format-Table EmployeeId, Name, Status, SamAccountName, TemporaryPassword, Detail -AutoSize -Wrap | Out-Host

$counts = $results | Group-Object Status | ForEach-Object { "$($_.Name): $($_.Count)" }
"Summary  $($counts -join '   ')" | Out-Host

if (-not $WhatIfPreference) {
    if ($IncludePasswordsInFile) {
        $fileRows = $results
        Write-Warning "The results file contains passwords. Keep it somewhere protected and delete it once they're handed out."
    } else {
        $fileRows = $results | Select-Object -Property * -ExcludeProperty TemporaryPassword
    }
    $fileRows | Export-Csv -Path $ResultsPath -NoTypeInformation
    "Results saved to $ResultsPath" | Out-Host
}

if (-not $WhatIfPreference) {
    $failedCount = @($results | Where-Object Status -eq 'Failed').Count
    $level = if ($failedCount) { 'Warning' } else { 'Information' }
    try {
        Write-OnboardingEvent -EventId 1101 -Level $level -Message (
            "Batch onboarding finished`r`n$batchDetails`r`n$($counts -join "`r`n")")
    }
    catch {
        Write-Warning "The 'batch finished' event couldn't be written to the event log: $($_.Exception.Message)"
    }
}

if ($results | Where-Object Status -eq 'Failed') {
    Write-Warning "Some employees failed. See the Detail column, fix the cause, and run the same file again; people already created will be skipped."
}

#endregion
