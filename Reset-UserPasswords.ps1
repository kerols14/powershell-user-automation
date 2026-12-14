<#
.SYNOPSIS
    Resets passwords (and unlocks accounts) for the users listed in a CSV file.

.DESCRIPTION
    Each user gets a new temporary password that must be changed at the next sign-in. Locked accounts
    are unlocked. Disabled accounts are skipped on purpose: a reset request for someone who has left
    is a warning sign, not a task.

    Before resetting anyone's password, the technician must confirm the person is who they say they are
    (for example, call them back on the number in the staff directory). Attackers often pretend to be
    an employee and ask the help desk for a reset.

.PARAMETER CsvPath
    Columns: Username, Ticket (optional).

.EXAMPLE
    .\Reset-UserPasswords.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvPath = (Join-Path $PSScriptRoot 'sample-data/password-resets.csv'),
    [ValidateSet('Mock', 'ActiveDirectory')][string]$Mode = 'Mock',
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'config/settings.json'),
    [string]$MockDirectoryPath = (Join-Path $PSScriptRoot 'mock-directory/directory.json'),
    [string]$OutputFolder = (Join-Path $PSScriptRoot 'output')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'UserAccountTools/UserAccountTools.psm1') -Force

$safety = @{ WhatIf = [bool]$WhatIfPreference }
if ($PSBoundParameters.ContainsKey('Confirm')) { $safety.Confirm = $PSBoundParameters['Confirm'] }

$settings = Import-AutomationSettings -Path $SettingsPath
if ($Mode -eq 'Mock') {
    Initialize-MockDirectory -Path $MockDirectoryPath -StartingPath (Join-Path $PSScriptRoot 'mock-directory/starting-directory.json')
}
$directory = Connect-UserDirectory -Mode $Mode -MockPath $MockDirectoryPath
$rows = @(Import-UserCsv -Path $CsvPath -RequiredColumns 'Username')

$run = Start-Run -OutputFolder $OutputFolder -Name 'password-reset' -Mode $Mode -InputFile $CsvPath -WhatIfRun:$safety.WhatIf
$results = @(Invoke-PasswordReset -Directory $directory -Rows $rows -Settings $settings @safety)
Complete-Run -Run $run -Results $results -Title "$($settings.CompanyName): password resets" | Out-Null

# Show the results as a table on screen.
Write-Host ($results | Format-Table Row, Name, Username, Result, Details -AutoSize -Wrap | Out-String -Width 200)
