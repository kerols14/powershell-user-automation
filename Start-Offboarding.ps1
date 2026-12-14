<#
.SYNOPSIS
    Disables the accounts of people who are leaving, from a CSV file.

.DESCRIPTION
    For each leaver whose last day has arrived: disables the account, scrambles the password,
    removes it from every group (the report lists which ones, so access can be put back if needed),
    writes the reason and a "delete after" date in the account's description, and moves it to the
    Disabled Users OU. Accounts are kept, not deleted, so a manager can collect files and email first.

    Leavers whose last day is still in the future are skipped. Run the script again on that day.

.PARAMETER CsvPath
    The leaver file. Columns: Username, LastDay (like 2026-12-12), Ticket (optional).

.PARAMETER AsOfDate
    Treat this date as "today". Useful for testing.

.EXAMPLE
    .\Start-Offboarding.ps1 -WhatIf

.EXAMPLE
    .\Start-Offboarding.ps1 -Mode ActiveDirectory -CsvPath C:\HR\leavers.csv
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvPath = (Join-Path $PSScriptRoot 'sample-data/leavers.csv'),
    [ValidateSet('Mock', 'ActiveDirectory')][string]$Mode = 'Mock',
    [datetime]$AsOfDate = (Get-Date).Date,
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
$rows = @(Import-UserCsv -Path $CsvPath -RequiredColumns 'Username', 'LastDay')

$run = Start-Run -OutputFolder $OutputFolder -Name 'offboarding' -Mode $Mode -InputFile $CsvPath -WhatIfRun:$safety.WhatIf
$results = @(Invoke-Offboarding -Directory $directory -Rows $rows -Settings $settings -AsOfDate $AsOfDate @safety)
Complete-Run -Run $run -Results $results -Title "$($settings.CompanyName): leaver offboarding" | Out-Null

# Show the results as a table on screen.
Write-Host ($results | Format-Table Row, Name, Username, Result, Details -AutoSize -Wrap | Out-String -Width 200)
