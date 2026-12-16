# New-LabEmployee

A PowerShell script that onboards a new employee in Active Directory in one run. Built for my Windows Server 2025 home lab (Hyper-V, Active Directory, Azure Arc).

## What it does

1. Creates the AD user (`first.last`), with a unique username if one is taken
2. Generates a random temporary password that meets complexity rules, and requires a change at first sign-in
3. Adds the user to their department's security group
4. Creates a personal home folder on the file server and gives only that user (plus admins) access
5. Maps the home folder as the user's `H:` drive
6. Prints a summary, including the temporary password to hand to the employee

If a step fails partway, it lists the steps already completed so they can be undone.

## Requirements

- A domain-joined Windows Server with the ActiveDirectory PowerShell module (for example, a domain controller)
- An account that can create users and write to the home share (for example, a member of Domain Admins)
- A security group for each department (for example, `Sales`), or use `-CreateGroupIfMissing`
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

## Usage

```powershell
# Preview without changing anything
.\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -WhatIf

# Create the employee
.\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -Title "Account Executive"

# Show each step as it runs
.\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -Verbose
```

Defaults (change with parameters): users go in `OU=LabUsers,DC=lab,DC=local`, home folders in `\\VM1\Home$`, drive letter `H:`.

## Ideas for next versions

- Bulk onboarding from a CSV file
- An offboarding script: disable the account, remove groups, archive the home folder
- Email the manager when an account is created
