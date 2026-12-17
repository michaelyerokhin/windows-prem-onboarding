<#
.SYNOPSIS
    Onboards a new employee in Active Directory in one run.

.DESCRIPTION
    Creates the AD user account, adds it to its department group, creates a
    personal home folder on the file server with the right NTFS permissions,
    and sets the user's home drive. Generates a random temporary password that
    the user must change at first sign-in.

    Run it on a domain-joined machine that has the ActiveDirectory PowerShell
    module (for example DC01), signed in as an account that can create users
    and write to the home share (for example a Domain Admin).

.PARAMETER FirstName
    The employee's first name.

.PARAMETER LastName
    The employee's last name.

.PARAMETER Department
    The department. A security group with this exact name must exist
    (for example "Sales"), unless -CreateGroupIfMissing is used.

.PARAMETER Title
    Optional job title, stored on the AD account.

.PARAMETER EmployeeId
    Required. The employee ID from HR, stored in the AD account's EmployeeID
    attribute. If an account already has this ID, the script refuses to
    create a second one.

.PARAMETER UserOU
    The OU to create the user in. Default: OU=LabUsers,DC=lab,DC=local

.PARAMETER HomeRoot
    The UNC path of the share that holds home folders.

.PARAMETER HomeDrive
    The drive letter the home folder is mapped to at sign-in. Default: H:

.PARAMETER Ticket
    Help desk ticket number (for example INC1234), recorded in the audit log
    so every account can be traced back to its request. Default: MANUAL,
    which marks an account created without a ticket.

.PARAMETER CreateGroupIfMissing
    Create the department group in UserOU if it doesn't exist yet.

.EXAMPLE
    .\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -EmployeeId 1000 -Title "Account Executive"

.EXAMPLE
    .\New-LabEmployee.ps1 -FirstName Jane -LastName Doe -Department Sales -EmployeeId 1000 -WhatIf
    Shows what would be created, without changing anything.

.NOTES
    Settings for your environment (UserOU, HomeRoot, HomeDrive) are read from
    onboarding.config.psd1 next to this script, if it exists. Anything you
    pass on the command line wins over the config file. Copy
    onboarding.config.example.psd1 to get started.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidatePattern("^[A-Za-z][A-Za-z' -]*$")]
    [string]$FirstName,

    [Parameter(Mandatory)]
    [ValidatePattern("^[A-Za-z][A-Za-z' -]*$")]
    [string]$LastName,

    [Parameter(Mandatory)]
    [string]$Department,

    [string]$Title,

    # Every account must be traceable to an HR record
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9-]{1,16}$')]
    [string]$EmployeeId,

    [string]$UserOU = 'OU=LabUsers,DC=lab,DC=local',

    [string]$HomeRoot = '\\FILESERVER\Home$',

    [ValidatePattern('^[D-Z]:$')]
    [string]$HomeDrive = 'H:',

    [ValidatePattern('^[A-Za-z0-9-]{1,32}$')]
    [string]$Ticket = 'MANUAL',

    [switch]$CreateGroupIfMissing
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

# Environment settings come from a config file next to the script, so
# server names live on the server and not in the code. Command-line
# parameters win over the config file.
$configPath = Join-Path -Path $PSScriptRoot -ChildPath 'onboarding.config.psd1'
#
# Plain assignments are used on purpose: Set-Variable would obey -WhatIf
# and skip loading the settings during a dry run.
if (Test-Path -Path $configPath) {
    $config = Import-PowerShellDataFile -Path $configPath
    if (-not $PSBoundParameters.ContainsKey('UserOU') -and $config.ContainsKey('UserOU')) {
        $UserOU = $config.UserOU
    }
    if (-not $PSBoundParameters.ContainsKey('HomeRoot') -and $config.ContainsKey('HomeRoot')) {
        $HomeRoot = $config.HomeRoot
    }
    if (-not $PSBoundParameters.ContainsKey('HomeDrive') -and $config.ContainsKey('HomeDrive')) {
        $HomeDrive = $config.HomeDrive
    }
    Write-Verbose "Loaded settings from $configPath (UserOU=$UserOU, HomeRoot=$HomeRoot, HomeDrive=$HomeDrive)"
}

#region Helper functions

# Every run is recorded in the Windows Application event log under this
# source. An admin registers the source once per server (see the README).
# Event IDs: 1000 started, 1001 completed, 1002 failed.
$logSource = 'LabOnboarding'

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

function Get-TemporaryPassword {
    # Builds a random password that always meets Windows complexity rules:
    # at least one uppercase, lowercase, digit and symbol. Look-alike
    # characters (I, l, O, 0, 1) are left out so it's easy to read out.
    param([int]$Length = 16)

    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnopqrstuvwxyz',
        '23456789',
        '!@#$%^&*-_=+?'
    )
    $all = -join $sets
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()

    function Get-RandomIndex([int]$Max) {
        $bytes = New-Object byte[] 4
        $rng.GetBytes($bytes)
        return [int]([BitConverter]::ToUInt32($bytes, 0) % [uint32]$Max)
    }

    # One character from each set, then fill the rest from all sets
    $chars = New-Object System.Collections.Generic.List[char]
    foreach ($set in $sets) { $chars.Add($set[(Get-RandomIndex $set.Length)]) }
    while ($chars.Count -lt $Length) { $chars.Add($all[(Get-RandomIndex $all.Length)]) }

    # Shuffle so the guaranteed characters aren't always at the start
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = Get-RandomIndex ($i + 1)
        $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
    }
    $rng.Dispose()
    return -join $chars
}

function Get-UniqueSamAccountName {
    # first.last in lower case, cut to AD's 20-character limit. If that's
    # taken, tries first.last2, first.last3 and so on.
    param([string]$First, [string]$Last)

    $base = ("{0}.{1}" -f $First, $Last).ToLower() -replace "[^a-z.-]", ''
    $base = $base.Substring(0, [Math]::Min(20, $base.Length))

    $candidate = $base
    $n = 2
    while (Get-ADUser -Filter "SamAccountName -eq '$candidate'") {
        $suffix = [string]$n
        $candidate = $base.Substring(0, [Math]::Min(20 - $suffix.Length, $base.Length)) + $suffix
        $n++
        if ($n -gt 99) { throw "Couldn't find a free username for $First $Last." }
    }
    return $candidate
}

#endregion

#region Work out names and paths

$sam         = Get-UniqueSamAccountName -First $FirstName -Last $LastName
$domain      = Get-ADDomain
$upn         = "$sam@$($domain.DNSRoot)"
$displayName = "$FirstName $LastName"
$homePath    = Join-Path -Path $HomeRoot -ChildPath $sam

# The object name (CN) must be unique inside the OU
$cn = $displayName
if (Get-ADObject -Filter "Name -eq '$($cn -replace "'", "''")'" -SearchBase $UserOU -SearchScope OneLevel) {
    $cn = "$displayName ($sam)"
}

# Check the department group before changing anything
$group = Get-ADGroup -Filter "Name -eq '$($Department -replace "'", "''")'"
if (-not $group -and -not $CreateGroupIfMissing) {
    throw "Group '$Department' doesn't exist. Create it first, or run again with -CreateGroupIfMissing."
}

# Never create a second account for the same employee
$existing = Get-ADUser -Filter "EmployeeID -eq '$EmployeeId'"
if ($existing) {
    throw "Employee ID $EmployeeId already belongs to '$(@($existing)[0].SamAccountName)'. Not creating a duplicate."
}

# Check the home share is reachable before changing anything
if (-not (Test-Path -Path $HomeRoot)) {
    throw "Can't reach the home share $HomeRoot. Check that it exists and that you have access."
}

#endregion

$plan = "Create user '$sam' ($displayName) in $UserOU, add to group '$Department', create home folder $homePath mapped as $HomeDrive"
if (-not $PSCmdlet.ShouldProcess($sam, $plan)) { return }

# Audit: record who is doing what before anything changes. If the event
# can't be written, stop: changes that can't be audited aren't allowed.
# Passwords are never written to the log.
$runBy = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$auditDetails = @(
    "RunBy=$runBy"
    "Computer=$env:COMPUTERNAME"
    "Ticket=$Ticket"
    "EmployeeId=$EmployeeId"
    "Name=$displayName"
    "Department=$Department"
    "Title=$Title"
    "Username=$sam"
    "HomeFolder=$homePath"
) -join "`r`n"
try {
    Write-OnboardingEvent -EventId 1000 -Level Information -Message "Onboarding started`r`n$auditDetails"
}
catch {
    throw "Couldn't write to the event log (source '$logSource'). Ask an admin to run the one-time logging setup from the README. Nothing was changed. Details: $($_.Exception.Message)"
}

$done = New-Object System.Collections.Generic.List[string]
try {
    # 1. Department group (only if it's missing and -CreateGroupIfMissing was used)
    if (-not $group) {
        $group = New-ADGroup -Name $Department -GroupScope Global -GroupCategory Security -Path $UserOU -PassThru
        $done.Add("Created group '$Department'")
        Write-Verbose "Created group $Department"
    }

    # 2. User account
    $tempPassword = Get-TemporaryPassword
    # Build the secure version one character at a time, so the password is
    # never passed around as plain text to ConvertTo-SecureString
    $securePassword = New-Object System.Security.SecureString
    foreach ($c in $tempPassword.ToCharArray()) { $securePassword.AppendChar($c) }
    $securePassword.MakeReadOnly()
    $userParams = @{
        Name                  = $cn
        GivenName             = $FirstName
        Surname               = $LastName
        DisplayName           = $displayName
        SamAccountName        = $sam
        UserPrincipalName     = $upn
        Department            = $Department
        Path                  = $UserOU
        AccountPassword       = $securePassword
        ChangePasswordAtLogon = $true
        Enabled               = $true
        EmployeeID            = $EmployeeId
        PassThru              = $true
    }
    if ($Title) { $userParams.Title = $Title }
    $user = New-ADUser @userParams
    $done.Add("Created user '$sam'")
    Write-Verbose "Created user $sam"

    # 3. Group membership
    Add-ADGroupMember -Identity $group -Members $user
    $done.Add("Added '$sam' to '$Department'")
    Write-Verbose "Added $sam to $Department"

    # 4. Home folder with NTFS permissions. The folder inherits the admin and
    #    SYSTEM permissions from the share's root; this adds Modify for the
    #    user. The user's SID is used instead of their name, so it works even
    #    before the new account is visible everywhere.
    if (Test-Path -Path $homePath) {
        Write-Warning "Home folder $homePath already exists; adding permissions to it."
    } else {
        New-Item -Path $homePath -ItemType Directory | Out-Null
    }
    #    (OI)(CI)M = Modify, applied to the folder, its subfolders and files.
    #    The * in front tells icacls the value is a SID, not a name.
    #    Over a share, changing permissions needs Full Control on the share
    #    itself, not just Change.
    $icaclsOutput = & icacls.exe $homePath /grant "*$($user.SID.Value):(OI)(CI)M" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("icacls couldn't set permissions on $homePath (exit code $LASTEXITCODE): " +
               ($icaclsOutput -join ' ') +
               " If this says access is denied, check that the account running the script has Full Control on the share.")
    }
    $done.Add("Created home folder $homePath with Modify for '$sam'")
    Write-Verbose "Home folder ready at $homePath"

    # 5. Point the account at its home folder
    Set-ADUser -Identity $user -HomeDirectory $homePath -HomeDrive $HomeDrive
    $done.Add("Set home drive $HomeDrive")
}
catch {
    $failure = $_
    Write-Warning "Onboarding stopped partway: $($failure.Exception.Message)"
    if ($done.Count) {
        Write-Warning "These steps were already done and may need undoing:"
        $done | ForEach-Object { Write-Warning "  - $_" }
    }
    try {
        $completed = if ($done.Count) { $done -join '; ' } else { 'none' }
        Write-OnboardingEvent -EventId 1002 -Level Error -Message (
            "Onboarding failed`r`n$auditDetails`r`nError=$($failure.Exception.Message)`r`nCompletedSteps=$completed")
    }
    catch {
        Write-Warning "Also couldn't write the failure to the event log: $($_.Exception.Message)"
    }
    throw $failure
}

try {
    Write-OnboardingEvent -EventId 1001 -Level Information -Message (
        "Onboarding completed`r`n$auditDetails`r`nUPN=$upn`r`nGroup=$Department`r`nHomeDrive=$HomeDrive`r`nSteps=$($done -join '; ')")
}
catch {
    # The account was created successfully, so don't fail the run here
    Write-Warning "Onboarding finished, but the 'completed' event couldn't be written to the event log: $($_.Exception.Message)"
}

# Summary for whoever runs the script. The temporary password is shown once;
# give it to the employee securely. They must change it at first sign-in.
[pscustomobject]@{
    Ticket            = $Ticket
    EmployeeId        = $EmployeeId
    DisplayName       = $displayName
    SamAccountName    = $sam
    UserPrincipalName = $upn
    Department        = $Department
    HomeFolder        = $homePath
    HomeDrive         = $HomeDrive
    TemporaryPassword = $tempPassword
}
