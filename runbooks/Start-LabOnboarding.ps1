<#
.SYNOPSIS
    Azure Automation runbook: onboards one new employee when its webhook is called.

.DESCRIPTION
    Runs on the on-premises Hybrid Runbook Worker (the Arc-connected
    management server), as the hybrid worker group's run-as account
    (LAB\svc-onboarding). It reads the new hire's details from the webhook
    request and calls the onboarding script that's already deployed on the
    server from Git.

    Expected request body (JSON):
    {
      "EmployeeId": "1006",
      "FirstName":  "Lena",
      "LastName":   "Ortiz",
      "Department": "Sales",
      "Title":      "Sales Associate",   (optional)
      "Ticket":     "INC1006"            (optional)
    }

    The temporary password is never sent back to Azure. Job output can be read
    by anyone with access to the Automation account, so the help desk sets the
    employee's first password on day one instead.
#>
param(
    [Parameter(Mandatory = $false)]
    [object]$WebhookData
)

$ErrorActionPreference = 'Stop'
$onboardScript = 'C:\Scripts\Onboarding\New-LabEmployee.ps1'

if (-not $WebhookData) {
    throw 'This runbook is meant to be started by its webhook, with the new hire in the request body.'
}

# 1. Read and check the request
$request = $WebhookData.RequestBody | ConvertFrom-Json

$missing = @('EmployeeId', 'FirstName', 'LastName', 'Department' |
    Where-Object { [string]::IsNullOrWhiteSpace("$($request.$_)") })
if ($missing.Count) {
    throw "The request is missing: $($missing -join ', ')."
}

$params = @{
    EmployeeId = "$($request.EmployeeId)".Trim()
    FirstName  = "$($request.FirstName)".Trim()
    LastName   = "$($request.LastName)".Trim()
    Department = "$($request.Department)".Trim()
}
if ("$($request.Title)".Trim())  { $params.Title  = "$($request.Title)".Trim() }
if ("$($request.Ticket)".Trim()) { $params.Ticket = "$($request.Ticket)".Trim() }

Write-Output "Webhook '$($WebhookData.WebhookName)' requested onboarding for employee $($params.EmployeeId) ($($params.FirstName) $($params.LastName)), ticket '$($params.Ticket)'."
Write-Output "Running as $([Security.Principal.WindowsIdentity]::GetCurrent().Name) on $env:COMPUTERNAME."

# 2. Run the same onboarding script the help desk uses. It checks for
#    duplicates, writes the audit events, and stops on any problem.
$result = & $onboardScript @params

# 3. Report back, without the password
$result |
    Select-Object -Property * -ExcludeProperty TemporaryPassword |
    Format-List |
    Out-String |
    Write-Output

Write-Output 'Done. No password was stored: the help desk sets the first password on day one.'
