# Lab employee onboarding

PowerShell scripts that onboard new employees in Active Directory, one at a time or in bulk from an HR file. Built for my Windows Server 2025 home lab (Hyper-V, Active Directory, Azure Arc).

| Script | Use it to |
|---|---|
| `New-LabEmployee.ps1` | Onboard one person |
| `Import-LabEmployees.ps1` | Onboard a batch of people from a CSV file |
| `runbooks/Start-LabOnboarding.ps1` | Azure Automation runbook: onboard one person when a webhook is called |

## What onboarding does

1. Creates the AD user (`first.last`), with a unique username if one is taken
2. Stores the HR employee ID on the account, and refuses to create a second account for the same ID
3. Generates a random temporary password that meets complexity rules, and requires a change at first sign-in
4. Adds the user to their department's security group
5. Creates a personal home folder on the file server and gives only that user (plus admins) access
6. Maps the home folder as the user's `H:` drive
7. Prints a summary, including the temporary password to hand to the employee

If a step fails partway, it lists the steps already completed so they can be undone.

## Requirements

- A domain-joined Windows Server with the ActiveDirectory PowerShell module (for example, a management server with RSAT)
- An account that can create users in the users OU and write to the home share (for example, a member of a delegated onboarding group)
- A security group for each department (for example, `Sales`)
- A home share. One-time setup on the file server:

```powershell
New-Item -Path C:\Shares\Home -ItemType Directory
New-SmbShare -Name 'Home$' -Path C:\Shares\Home -FullAccess 'LAB\Domain Admins' -ChangeAccess 'LAB\Domain Users' -FolderEnumerationMode AccessBased
icacls C:\Shares\Home /inheritance:r /grant 'LAB\Domain Admins:(OI)(CI)F' 'SYSTEM:(OI)(CI)F' 'LAB\Domain Users:(RX)'

# Let the onboarding operators create home folders and set their permissions
icacls C:\Shares\Home /grant 'LAB\GG-Onboarding-Operators:(RX,AD)'
Grant-SmbShareAccess -Name 'Home$' -AccountName 'LAB\GG-Onboarding-Operators' -AccessRight Full -Force
```

The operators need Full Control on the share because changing permissions over the network isn't allowed with Change. NTFS still limits them to creating folders and setting permissions on the folders they create; they can't read anyone's files.

`Home$` is a hidden share (the `$` keeps it out of network browsing). Access-based enumeration means each user only sees their own folder.

## Logging and auditing

Every run is recorded in the Windows **Application** event log under the source `LabOnboarding`:

| Event ID | Meaning |
|---|---|
| 1000 | Onboarding started (who, from where, ticket, employee details) |
| 1001 | Onboarding completed |
| 1002 | Onboarding failed (error and the steps already done) |
| 1100 / 1101 | Batch started / finished (file, row count, results) |

Passwords are never logged. If the start event can't be written, the script stops before changing anything.

One-time setup, as an administrator, on each server that runs the scripts:

```powershell
New-EventLog -LogName Application -Source LabOnboarding
```

View the log:

```powershell
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'LabOnboarding' } -MaxEvents 20 |
    Format-List TimeCreated, Id, Message
```

## Configuration

Settings that differ between environments live in a config file on the server, not in the code. Copy the example and fill in your values:

```powershell
Copy-Item .\onboarding.config.example.psd1 .\onboarding.config.psd1
notepad .\onboarding.config.psd1
```

`onboarding.config.psd1` is ignored by Git. Parameters passed on the command line override it.

## Onboard one person

```powershell
# Preview without changing anything
.\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -EmployeeId 1000 -WhatIf

# Create the employee, linked to its help desk ticket
.\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -EmployeeId 1000 -Title "Account Executive" -Ticket INC1234
```

## Onboard a batch from a CSV

The CSV needs the columns `EmployeeId, FirstName, LastName, Department`, and optionally `Title`. See `new-hires-sample.csv`.

```powershell
# Check the file and preview
.\Import-LabEmployees.ps1 -Path .\new-hires-sample.csv -WhatIf

# Run it
.\Import-LabEmployees.ps1 -Path .\new-hires-sample.csv
```

- Every row is checked first. If any row has a problem, nothing is changed.
- People whose employee ID already exists in AD are skipped, so running the same file twice is safe.
- If one person fails, the rest are still processed, and failures are listed at the end.
- A results file is saved to your Documents folder. It leaves out passwords unless you add `-IncludePasswordsInFile`.

## Automated onboarding (Azure Automation)

`runbooks/Start-LabOnboarding.ps1` is an Azure Automation runbook. It runs on an on-premises Hybrid Runbook Worker (an Arc-connected server) as a dedicated service account, and calls `New-LabEmployee.ps1` with the details sent to its webhook:

```bash
curl -X POST -H "Content-Type: application/json" \
  -d '{"EmployeeId":"1006","FirstName":"Lena","LastName":"Ortiz","Department":"Sales","Title":"Sales Associate","Ticket":"INC1006"}' \
  "$WEBHOOK_URL"
```

The webhook URL is a secret: anyone who has it can start the runbook. The runbook never returns the temporary password, because job output is visible in Azure.

## Ideas for next versions

- An offboarding script: disable the account, remove groups, archive the home folder
