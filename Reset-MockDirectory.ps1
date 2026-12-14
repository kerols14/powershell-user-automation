<#
.SYNOPSIS
    Puts the practice (mock) directory back to how it started, so you can run the demo again.
#>
[CmdletBinding()]
param()
Import-Module (Join-Path $PSScriptRoot 'UserAccountTools/UserAccountTools.psm1') -Force
Initialize-MockDirectory -Reset -Path (Join-Path $PSScriptRoot 'mock-directory/directory.json') `
    -StartingPath (Join-Path $PSScriptRoot 'mock-directory/starting-directory.json')
Write-Host 'The mock directory is back to its starting state (14 Riverbend Dental staff accounts).' -ForegroundColor Green
