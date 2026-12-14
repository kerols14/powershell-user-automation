<#
.SYNOPSIS
    Creates user accounts for the new hires listed in a CSV file.

.DESCRIPTION
    For each row: checks the data, makes a username (first initial + last name), creates the account
    with a temporary password that must be changed at first sign-in, and adds the groups for the
    person's department (from config/settings.json). People who already have an account (same HR
    employee ID) are skipped, so the same file can safely be run twice.

    Writes a log, a CSV + HTML report and a separate temp-passwords.csv to output/<date>-onboarding/.

.PARAMETER CsvPath
    The new-hire file. Columns: EmployeeId, FirstName, LastName, Department, Title, StartDate.

.PARAMETER Mode
    Mock (default) uses the practice directory in mock-directory/directory.json.
    ActiveDirectory uses a real Windows domain (needs the ActiveDirectory module).

.EXAMPLE
    .\Start-Onboarding.ps1 -WhatIf
    Practice run: shows what would be created and changes nothing.

.EXAMPLE
    .\Start-Onboarding.ps1
    Creates the sample new hires in the mock directory.

.EXAMPLE
    .\Start-Onboarding.ps1 -Mode ActiveDirectory -CsvPath C:\HR\new-hires.csv -Confirm
    Real domain, asking before each account.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvPath = (Join-Path $PSScriptRoot 'sample-data/new-hires.csv'),
    [ValidateSet('Mock', 'ActiveDirectory')][string]$Mode = 'Mock',
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'config/settings.json'),
    [string]$MockDirectoryPath = (Join-Path $PSScriptRoot 'mock-directory/directory.json'),
    [string]$OutputFolder = (Join-Path $PSScriptRoot 'output')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'UserAccountTools/UserAccountTools.psm1') -Force

# Pass -WhatIf / -Confirm on to the module (modules don't pick them up from the script on their own).
$safety = @{ WhatIf = [bool]$WhatIfPreference }
if ($PSBoundParameters.ContainsKey('Confirm')) { $safety.Confirm = $PSBoundParameters['Confirm'] }

$settings = Import-AutomationSettings -Path $SettingsPath
if ($Mode -eq 'Mock') {
    Initialize-MockDirectory -Path $MockDirectoryPath -StartingPath (Join-Path $PSScriptRoot 'mock-directory/starting-directory.json')
}
$directory = Connect-UserDirectory -Mode $Mode -MockPath $MockDirectoryPath
$rows = @(Import-UserCsv -Path $CsvPath -RequiredColumns 'EmployeeId', 'FirstName', 'LastName', 'Department', 'Title', 'StartDate')

$run = Start-Run -OutputFolder $OutputFolder -Name 'onboarding' -Mode $Mode -InputFile $CsvPath -WhatIfRun:$safety.WhatIf
$results = @(Invoke-Onboarding -Directory $directory -Rows $rows -Settings $settings @safety)
Complete-Run -Run $run -Results $results -Title "$($settings.CompanyName): new hire onboarding" | Out-Null

# Show the results as a table on screen.
Write-Host ($results | Format-Table Row, Name, Username, Result, Details -AutoSize -Wrap | Out-String -Width 200)
