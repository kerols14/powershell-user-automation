<#
.SYNOPSIS
    Checks every account and flags the ones that need a look.

.DESCRIPTION
    Read-only: changes nothing. Flags enabled accounts nobody has used in 90+ days (InactiveAfterDays
    in settings.json), enabled accounts that were never used, locked accounts, and disabled accounts
    that are still in groups. Saves a CSV + HTML report to output/<date>-account-audit/.

.EXAMPLE
    .\Start-AccountAudit.ps1

.EXAMPLE
    .\Start-AccountAudit.ps1 -Mode ActiveDirectory
#>
[CmdletBinding()]
param(
    [ValidateSet('Mock', 'ActiveDirectory')][string]$Mode = 'Mock',
    [datetime]$AsOfDate = (Get-Date).Date,
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'config/settings.json'),
    [string]$MockDirectoryPath = (Join-Path $PSScriptRoot 'mock-directory/directory.json'),
    [string]$OutputFolder = (Join-Path $PSScriptRoot 'output')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'UserAccountTools/UserAccountTools.psm1') -Force

$settings = Import-AutomationSettings -Path $SettingsPath
if ($Mode -eq 'Mock') {
    Initialize-MockDirectory -Path $MockDirectoryPath -StartingPath (Join-Path $PSScriptRoot 'mock-directory/starting-directory.json')
}
$directory = Connect-UserDirectory -Mode $Mode -MockPath $MockDirectoryPath

$run = Start-Run -OutputFolder $OutputFolder -Name 'account-audit' -Mode $Mode
$results = @(Get-AccountAudit -Directory $directory -Settings $settings -AsOfDate $AsOfDate)
foreach ($account in $results | Where-Object Result -eq 'Review') {
    Write-RunLog "$($account.Username): $($account.Details)" -Level WARN
}
Complete-Run -Run $run -Results $results -Title "$($settings.CompanyName): account audit as of $($AsOfDate.ToString('yyyy-MM-dd'))" `
    -Properties Username, Name, Department, Enabled, LastSignIn, Groups, Result, Details | Out-Null

# Show the results as a table on screen.
Write-Host ($results | Format-Table Username, Name, Enabled, LastSignIn, Result, Details -AutoSize -Wrap | Out-String -Width 200)
