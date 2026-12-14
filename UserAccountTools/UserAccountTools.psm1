#Requires -Version 5.1
<#
    UserAccountTools
    ----------------
    The shared code behind the onboarding, offboarding, password reset and audit scripts.

    The scripts can work against two kinds of "directory" (the place user accounts live):
      * Mock            - a JSON file (mock-directory/directory.json) that acts like a small
                          Active Directory, so everything can be run and tested on any computer.
      * ActiveDirectory - a real Windows domain, using Microsoft's ActiveDirectory module (RSAT).

    Every change goes through $PSCmdlet.ShouldProcess, so -WhatIf shows what would happen
    without changing anything, and -Confirm asks before each change.
#>

Set-StrictMode -Version Latest

# ============================================================================
#  Settings and CSV input
# ============================================================================

function Import-AutomationSettings {
    <# Reads config/settings.json and checks the required settings are there. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { throw "Settings file not found: $Path" }
    $settings = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json

    foreach ($name in 'CompanyName', 'EmailDomain', 'UsersOU', 'DisabledOU', 'DefaultGroups', 'DepartmentGroups') {
        if (-not ($settings.PSObject.Properties.Name -contains $name)) {
            throw "The settings file is missing '$name'."
        }
    }
    # Optional settings get a sensible default.
    $defaults = @{ TempPasswordLength = 14; DeleteDisabledAfterDays = 30; InactiveAfterDays = 90 }
    foreach ($name in $defaults.Keys) {
        if (-not ($settings.PSObject.Properties.Name -contains $name)) {
            $settings | Add-Member -NotePropertyName $name -NotePropertyValue $defaults[$name]
        }
    }
    $settings
}

function Get-DepartmentGroups {
    <# Returns the groups a new hire in this department should get (default groups + department groups), or $null if the department is unknown. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Settings, [string]$Department)

    $match = $Settings.DepartmentGroups.PSObject.Properties | Where-Object { $_.Name -eq $Department }
    if (-not $match) { return $null }
    @(@($Settings.DefaultGroups) + @($match.Value) | Select-Object -Unique)
}

function Import-UserCsv {
    <# Reads a CSV file and makes sure it has the columns the script needs. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string[]]$RequiredColumns = @())

    if (-not (Test-Path -LiteralPath $Path)) { throw "CSV file not found: $Path" }
    $rows = @(Import-Csv -LiteralPath $Path -Encoding UTF8)
    if ($rows.Count -eq 0) { throw "The CSV file has no rows: $Path" }

    $columns = @($rows[0].PSObject.Properties.Name)
    $missing = @($RequiredColumns | Where-Object { $columns -notcontains $_ })
    if ($missing.Count -gt 0) {
        throw "The CSV file is missing column(s): $($missing -join ', '). It needs: $($RequiredColumns -join ', ')."
    }
    $rows
}

function Get-RowValue {
    <# Gets a trimmed value from a CSV row, or '' if the column is missing or empty. #>
    param($Row, [string]$Name)
    $property = $Row.PSObject.Properties[$Name]
    if ($property -and $null -ne $property.Value) { return ([string]$property.Value).Trim() }
    ''
}

function ConvertTo-DateOrNull {
    <# Turns 'yyyy-MM-dd' text into a date, or returns $null if it isn't a valid date. #>
    param([string]$Text)
    $date = [datetime]::MinValue
    $ok = [datetime]::TryParseExact($Text, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::None, [ref]$date)
    if ($ok) { return $date }
    $null
}

function Test-NewHireRow {
    <# Checks one new-hire row. Returns a list of problems (empty if the row is fine). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)]$Settings)

    $problems = @()
    foreach ($column in 'EmployeeId', 'FirstName', 'LastName', 'Department', 'Title', 'StartDate') {
        if (-not (Get-RowValue $Row $column)) { $problems += "$column is empty" }
    }
    foreach ($column in 'FirstName', 'LastName') {
        $value = Get-RowValue $Row $column
        if ($value -and -not (ConvertTo-PlainName $value)) { $problems += "$column '$value' has no letters" }
    }
    $department = Get-RowValue $Row 'Department'
    if ($department -and -not (Get-DepartmentGroups -Settings $Settings -Department $department)) {
        $problems += "Department '$department' is not in settings.json"
    }
    $start = Get-RowValue $Row 'StartDate'
    if ($start -and -not (ConvertTo-DateOrNull $start)) {
        $problems += "StartDate '$start' is not a date written like 2027-01-04"
    }
    $problems
}

# ============================================================================
#  Usernames and passwords
# ============================================================================

function ConvertTo-PlainName {
    <# 'José' -> 'jose', "O'Brien" -> 'obrien', 'Lee-Wright' -> 'leewright' #>
    param([string]$Text)
    if (-not $Text) { return '' }
    # Split accented letters into letter + accent mark, then drop the accent marks.
    $decomposed = $Text.Normalize([Text.NormalizationForm]::FormD)
    $builder = New-Object System.Text.StringBuilder
    foreach ($character in $decomposed.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($character) -ne [Globalization.UnicodeCategory]::NonSpacingMark) {
            [void]$builder.Append($character)
        }
    }
    $builder.ToString().ToLowerInvariant() -replace '[^a-z]', ''
}

function ConvertTo-Username {
    <#
        Builds a username: first initial + last name, lower case, letters only, at most 20 characters
        (the limit for a Windows "pre-Windows 2000" logon name). If the name is taken, adds 2, 3, 4...
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FirstName,
        [Parameter(Mandatory)][string]$LastName,
        [string[]]$TakenNames = @(),
        [int]$MaxLength = 20
    )

    $first = ConvertTo-PlainName $FirstName
    $last = ConvertTo-PlainName $LastName
    if (-not $first -or -not $last) { throw "Can't make a username from '$FirstName $LastName'." }

    $base = $first.Substring(0, 1) + $last
    if ($base.Length -gt $MaxLength) { $base = $base.Substring(0, $MaxLength) }

    $taken = @{}
    foreach ($name in $TakenNames) { if ($name) { $taken[$name.ToLowerInvariant()] = $true } }

    $candidate = $base
    $number = 2
    while ($taken.ContainsKey($candidate)) {
        $suffix = [string]$number
        $candidate = $base.Substring(0, [Math]::Min($base.Length, $MaxLength - $suffix.Length)) + $suffix
        $number++
    }
    $candidate
}

function Get-SecureRandomIndex {
    <# A random whole number from 0 to Max-1, using the operating system's secure random generator. #>
    param([Parameter(Mandatory)]$Generator, [Parameter(Mandatory)][int]$Max)
    # Throw away bytes above the largest multiple of Max so every index is equally likely.
    $limit = 256 - (256 % $Max)
    $buffer = New-Object byte[] 1
    do { $Generator.GetBytes($buffer) } while ($buffer[0] -ge $limit)
    [int]$buffer[0] % $Max
}

function New-TempPassword {
    <#
        Makes a random temporary password with at least one upper case letter, lower case letter,
        number and symbol. Letters that are easy to mix up (I, l, O, 0, 1) are left out, because
        someone may have to read the password out loud.
    #>
    [CmdletBinding()]
    param([ValidateRange(12, 64)][int]$Length = 14)

    $upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ'
    $lower = 'abcdefghijkmnopqrstuvwxyz'
    $digits = '23456789'
    $symbols = '!@#$%*?-+='
    $all = $upper + $lower + $digits + $symbols

    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $characters = New-Object System.Collections.Generic.List[char]
        foreach ($set in $upper, $lower, $digits, $symbols) {
            $characters.Add($set[(Get-SecureRandomIndex -Generator $generator -Max $set.Length)])
        }
        while ($characters.Count -lt $Length) {
            $characters.Add($all[(Get-SecureRandomIndex -Generator $generator -Max $all.Length)])
        }
        # Shuffle so the guaranteed characters aren't always at the start.
        for ($i = $characters.Count - 1; $i -gt 0; $i--) {
            $j = Get-SecureRandomIndex -Generator $generator -Max ($i + 1)
            $swap = $characters[$i]; $characters[$i] = $characters[$j]; $characters[$j] = $swap
        }
        -join $characters
    }
    finally {
        $generator.Dispose()
    }
}

# ============================================================================
#  Logging
# ============================================================================

$script:LogFile = $null

function Write-RunLog {
    <# Writes a time-stamped line to the screen and to the run's log file. Never pass a password to this. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'WHATIF')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogFile) {
        # -WhatIf:$false so the log is still written during a -WhatIf practice run.
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -WhatIf:$false -Confirm:$false
    }
    $colors = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red'; WHATIF = 'Cyan' }
    Write-Host $line -ForegroundColor $colors[$Level]
}

function Start-Run {
    <# Makes a folder for this run (log + reports) and writes the log header. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputFolder,
        [Parameter(Mandatory)][string]$Name,
        [string]$Mode = 'Mock',
        [string]$InputFile = '',
        [switch]$WhatIfRun
    )
    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
    $folder = Join-Path $OutputFolder "$stamp-$Name"
    New-Item -ItemType Directory -Path $folder -Force -WhatIf:$false -Confirm:$false | Out-Null
    $script:LogFile = Join-Path $folder 'run.log'

    $run = [pscustomobject]@{
        Name      = $Name
        Folder    = $folder
        LogFile   = $script:LogFile
        Mode      = $Mode
        InputFile = $InputFile
        WhatIfRun = [bool]$WhatIfRun
        StartedAt = Get-Date
        RunBy     = [Environment]::UserName
    }
    Write-RunLog "Started $Name. Mode: $Mode. Run by $($run.RunBy) on $([Environment]::MachineName)."
    if ($InputFile) { Write-RunLog "Input file: $InputFile" }
    if ($run.WhatIfRun) { Write-RunLog 'This is a -WhatIf practice run. Nothing will be changed.' -Level WHATIF }
    $run
}

function Stop-RunLog { $script:LogFile = $null }

# ============================================================================
#  The directory: Mock (JSON file) or ActiveDirectory
# ============================================================================

function Initialize-MockDirectory {
    <# Creates the mock directory from the starting copy if it doesn't exist yet (or always, with -Reset). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$StartingPath, [switch]$Reset)
    if ($Reset -or -not (Test-Path -LiteralPath $Path)) {
        Copy-Item -LiteralPath $StartingPath -Destination $Path -Force -WhatIf:$false -Confirm:$false
    }
}

function Connect-UserDirectory {
    <# Returns an object the other functions use to reach the directory. #>
    [CmdletBinding()]
    param(
        [ValidateSet('Mock', 'ActiveDirectory')][string]$Mode = 'Mock',
        [string]$MockPath
    )

    if ($Mode -eq 'ActiveDirectory') {
        if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
            throw "The ActiveDirectory module isn't installed on this computer. Install RSAT (Active Directory tools), run on a domain controller, or use -Mode Mock."
        }
        Import-Module ActiveDirectory -ErrorAction Stop
        return [pscustomobject]@{ Mode = 'ActiveDirectory'; Path = $null; Users = $null }
    }

    if (-not $MockPath -or -not (Test-Path -LiteralPath $MockPath)) { throw "Mock directory file not found: $MockPath" }
    $data = Get-Content -LiteralPath $MockPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $users = New-Object System.Collections.Generic.List[object]
    foreach ($user in @($data.Users)) {
        $user.Groups = @($user.Groups)
        $users.Add($user)
    }
    [pscustomobject]@{ Mode = 'Mock'; Path = (Resolve-Path -LiteralPath $MockPath).Path; Users = $users }
}

function Save-UserDirectory {
    <# Writes the mock directory back to its JSON file. (Active Directory saves each change itself.) #>
    param([Parameter(Mandatory)]$Directory)
    if ($Directory.Mode -ne 'Mock') { return }
    $json = [pscustomobject]@{ Users = $Directory.Users.ToArray() } | ConvertTo-Json -Depth 6
    Set-Content -LiteralPath $Directory.Path -Value $json -Encoding UTF8 -WhatIf:$false -Confirm:$false
}

function Protect-AdFilterValue {
    <# Doubles single quotes so a name like O'Brien can't break (or change) an Active Directory filter. #>
    param([string]$Value)
    $Value -replace "'", "''"
}

function ConvertFrom-ADUserObject {
    <# Turns an Active Directory user into the same shape as a mock user. #>
    param([Parameter(Mandatory)]$AdUser)
    $groups = @()
    if ($AdUser.PSObject.Properties['MemberOf'] -and $AdUser.MemberOf) {
        # MemberOf holds full names like "CN=Billing,OU=Groups,DC=riverbend,DC=local". Keep just "Billing".
        $groups = @($AdUser.MemberOf | ForEach-Object { ($_ -split ',')[0] -replace '^CN=', '' })
    }
    $lastLogon = $null
    if ($AdUser.PSObject.Properties['LastLogonDate'] -and $AdUser.LastLogonDate) { $lastLogon = $AdUser.LastLogonDate.ToString('yyyy-MM-dd') }
    $passwordLastSet = $null
    if ($AdUser.PSObject.Properties['PasswordLastSet'] -and $AdUser.PasswordLastSet) { $passwordLastSet = $AdUser.PasswordLastSet.ToString('yyyy-MM-dd') }
    $created = $null
    if ($AdUser.PSObject.Properties['whenCreated'] -and $AdUser.whenCreated) { $created = $AdUser.whenCreated.ToString('yyyy-MM-dd') }

    [pscustomobject]@{
        Username          = $AdUser.SamAccountName
        EmployeeId        = $AdUser.EmployeeID
        FirstName         = $AdUser.GivenName
        LastName          = $AdUser.Surname
        DisplayName       = $AdUser.Name
        Email             = $AdUser.EmailAddress
        Department        = $AdUser.Department
        Title             = $AdUser.Title
        Enabled           = [bool]$AdUser.Enabled
        LockedOut         = [bool]$AdUser.LockedOut
        PasswordLastSet   = $passwordLastSet
        LastLogon         = $lastLogon
        Groups            = $groups
        Description       = $AdUser.Description
        OU                = ($AdUser.DistinguishedName -replace '^CN=.+?(?<!\\),', '')
        Created           = $created
        DistinguishedName = $AdUser.DistinguishedName
    }
}

$script:AdUserProperties = @('EmployeeID', 'GivenName', 'Surname', 'EmailAddress', 'Department', 'Title', 'Enabled',
    'LockedOut', 'Description', 'MemberOf', 'LastLogonDate', 'PasswordLastSet', 'whenCreated')

function Find-DirectoryUser {
    <# Finds one user by username or by HR employee ID. Returns $null if there's no match. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Directory, [string]$Username, [string]$EmployeeId)

    if ($Directory.Mode -eq 'Mock') {
        foreach ($user in $Directory.Users) {
            if ($Username -and $user.Username -eq $Username) { return $user }
            if ($EmployeeId -and $user.EmployeeId -eq $EmployeeId) { return $user }
        }
        return $null
    }

    if ($Username) { $filter = "SamAccountName -eq '$(Protect-AdFilterValue $Username)'" }
    else { $filter = "EmployeeID -eq '$(Protect-AdFilterValue $EmployeeId)'" }
    $adUser = Get-ADUser -Filter $filter -Properties $script:AdUserProperties | Select-Object -First 1
    if (-not $adUser) { return $null }
    ConvertFrom-ADUserObject $adUser
}

function Get-AllDirectoryUsers {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Directory)
    if ($Directory.Mode -eq 'Mock') { return $Directory.Users.ToArray() }
    @(Get-ADUser -Filter * -SearchBase (Get-ADDomain).DistinguishedName -Properties $script:AdUserProperties |
        ForEach-Object { ConvertFrom-ADUserObject $_ })
}

function Get-DirectoryUsernames {
    <# Usernames that start with the given text (used to find a free username). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Directory, [Parameter(Mandatory)][string]$StartsWith)
    if ($Directory.Mode -eq 'Mock') {
        return @($Directory.Users | Where-Object { $_.Username -like "$StartsWith*" } | ForEach-Object { $_.Username })
    }
    @(Get-ADUser -Filter "SamAccountName -like '$(Protect-AdFilterValue $StartsWith)*'" | Where-Object { $_ } | ForEach-Object { $_.SamAccountName })
}

function New-DirectoryUser {
    <# Creates the account, sets the temporary password (must be changed at first sign-in) and adds the groups. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)]$NewUser,
        [Parameter(Mandatory)][string]$Password,
        [Parameter(Mandatory)]$Settings
    )

    if ($Directory.Mode -eq 'Mock') {
        $Directory.Users.Add([pscustomobject]@{
                Username           = $NewUser.Username
                EmployeeId         = $NewUser.EmployeeId
                FirstName          = $NewUser.FirstName
                LastName           = $NewUser.LastName
                DisplayName        = $NewUser.DisplayName
                Email              = $NewUser.Email
                Department         = $NewUser.Department
                Title              = $NewUser.Title
                Enabled            = $true
                LockedOut          = $false
                MustChangePassword = $true
                PasswordLastSet    = (Get-Date -Format 'yyyy-MM-dd')
                LastLogon          = $null
                Groups             = @($NewUser.Groups)
                Description        = $NewUser.Description
                OU                 = $Settings.UsersOU
                Created            = (Get-Date -Format 'yyyy-MM-dd')
            })
        return
    }

    $securePassword = ConvertTo-SecureString -String $Password -AsPlainText -Force
    $adParameters = @{
        Name                  = $NewUser.DisplayName
        GivenName             = $NewUser.FirstName
        Surname               = $NewUser.LastName
        DisplayName           = $NewUser.DisplayName
        SamAccountName        = $NewUser.Username
        UserPrincipalName     = $NewUser.Email
        EmailAddress          = $NewUser.Email
        EmployeeID            = $NewUser.EmployeeId
        Department            = $NewUser.Department
        Title                 = $NewUser.Title
        Description           = $NewUser.Description
        Path                  = $Settings.UsersOU
        AccountPassword       = $securePassword
        ChangePasswordAtLogon = $true
        Enabled               = $true
        ErrorAction           = 'Stop'
    }
    New-ADUser @adParameters
    foreach ($group in $NewUser.Groups) {
        Add-ADGroupMember -Identity $group -Members $NewUser.Username -ErrorAction Stop
    }
}

function Get-DirectoryUserGroups {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Directory, [Parameter(Mandatory)][string]$Username)
    if ($Directory.Mode -eq 'Mock') { return @((Find-DirectoryUser -Directory $Directory -Username $Username).Groups) }
    # "Domain Users" is every account's primary group and can't be removed, so leave it out.
    @(Get-ADPrincipalGroupMembership -Identity $Username | Where-Object { $_.Name -ne 'Domain Users' } | ForEach-Object { $_.Name })
}

function Remove-DirectoryUserFromGroups {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Directory, [Parameter(Mandatory)][string]$Username, [string[]]$Groups = @())
    if ($Directory.Mode -eq 'Mock') {
        (Find-DirectoryUser -Directory $Directory -Username $Username).Groups = @()
        return
    }
    foreach ($group in $Groups) {
        Remove-ADGroupMember -Identity $group -Members $Username -Confirm:$false -ErrorAction Stop
    }
}

function Set-DirectoryPassword {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Password,
        [switch]$MustChange,
        [switch]$Unlock
    )
    if ($Directory.Mode -eq 'Mock') {
        $user = Find-DirectoryUser -Directory $Directory -Username $Username
        $user.PasswordLastSet = Get-Date -Format 'yyyy-MM-dd'
        $user.MustChangePassword = [bool]$MustChange
        if ($Unlock) { $user.LockedOut = $false }
        return
    }
    $securePassword = ConvertTo-SecureString -String $Password -AsPlainText -Force
    Set-ADAccountPassword -Identity $Username -Reset -NewPassword $securePassword -ErrorAction Stop
    Set-ADUser -Identity $Username -ChangePasswordAtLogon ([bool]$MustChange) -ErrorAction Stop
    if ($Unlock) { Unlock-ADAccount -Identity $Username -ErrorAction Stop }
}

function Disable-DirectoryUser {
    <# Turns the account off, writes why in its description and moves it to the Disabled Users OU. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string]$TargetOU
    )
    if ($Directory.Mode -eq 'Mock') {
        $user = Find-DirectoryUser -Directory $Directory -Username $Username
        $user.Enabled = $false
        $user.Description = $Description
        $user.OU = $TargetOU
        return
    }
    Disable-ADAccount -Identity $Username -ErrorAction Stop
    Set-ADUser -Identity $Username -Description $Description -ErrorAction Stop
    $distinguishedName = (Get-ADUser -Identity $Username).DistinguishedName
    Move-ADObject -Identity $distinguishedName -TargetPath $TargetOU -ErrorAction Stop
}

# ============================================================================
#  The three jobs: onboarding, offboarding, password resets
# ============================================================================

function New-ResultRecord {
    param([int]$Row, [string]$Name, [string]$EmployeeId, [string]$Username, [string]$Result, [string]$Details, [string]$TempPassword = '')
    [pscustomobject]@{
        Row          = $Row
        Name         = $Name
        EmployeeId   = $EmployeeId
        Username     = $Username
        Result       = $Result
        Details      = $Details
        TempPassword = $TempPassword   # never written to the log or the report
    }
}

function Invoke-Onboarding {
    <#
        Creates an account for each new hire in the CSV rows.
        Results: Created, WhatIf (would be created), Skipped (already has an account / repeated row), Error (bad row).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)]$Settings
    )

    $results = New-Object System.Collections.Generic.List[object]
    $reservedNames = New-Object System.Collections.Generic.List[string]   # usernames given out earlier in this run
    $seenIds = @{}
    $changed = $false
    $rowNumber = 1   # line 1 of the CSV is the header

    foreach ($row in $Rows) {
        $rowNumber++
        $employeeId = Get-RowValue $row 'EmployeeId'
        $firstName = Get-RowValue $row 'FirstName'
        $lastName = Get-RowValue $row 'LastName'
        $name = "$firstName $lastName".Trim()

        $problems = @(Test-NewHireRow -Row $row -Settings $Settings)
        if ($problems.Count -gt 0) {
            $details = $problems -join '; '
            Write-RunLog "Row ${rowNumber} ($name): not created. $details" -Level ERROR
            $results.Add((New-ResultRecord $rowNumber $name $employeeId '' 'Error' $details))
            continue
        }
        if ($seenIds.ContainsKey($employeeId)) {
            $details = "Employee ID $employeeId is already on row $($seenIds[$employeeId]) of this file"
            Write-RunLog "Row ${rowNumber} ($name): skipped. $details" -Level WARN
            $results.Add((New-ResultRecord $rowNumber $name $employeeId '' 'Skipped' $details))
            continue
        }
        $seenIds[$employeeId] = $rowNumber

        try {
            # The employee ID from HR is the real "who is this" key. Matching on it means running the
            # same file twice never creates a second account for the same person.
            $existing = Find-DirectoryUser -Directory $Directory -EmployeeId $employeeId
            if ($existing) {
                $details = "Employee ID $employeeId already has the account '$($existing.Username)'"
                Write-RunLog "Row ${rowNumber} ($name): skipped. $details" -Level WARN
                $results.Add((New-ResultRecord $rowNumber $name $employeeId $existing.Username 'Skipped' $details))
                continue
            }

            $base = (ConvertTo-PlainName $firstName).Substring(0, 1) + (ConvertTo-PlainName $lastName)
            if ($base.Length -gt 20) { $base = $base.Substring(0, 20) }
            $taken = @(Get-DirectoryUsernames -Directory $Directory -StartsWith $base) + $reservedNames.ToArray()
            $username = ConvertTo-Username -FirstName $firstName -LastName $lastName -TakenNames $taken
            $reservedNames.Add($username)

            $department = Get-RowValue $row 'Department'
            $groups = @(Get-DepartmentGroups -Settings $Settings -Department $department)
            $newUser = [pscustomobject]@{
                Username    = $username
                EmployeeId  = $employeeId
                FirstName   = $firstName
                LastName    = $lastName
                DisplayName = $name
                Email       = "$username@$($Settings.EmailDomain)"
                Department  = $department
                Title       = Get-RowValue $row 'Title'
                Groups      = $groups
                Description = "Start date $(Get-RowValue $row 'StartDate'). Created by onboarding script."
            }

            $groupText = $groups -join ', '
            if ($PSCmdlet.ShouldProcess("$username ($name)", "Create account and add to groups: $groupText")) {
                $password = New-TempPassword -Length $Settings.TempPasswordLength
                New-DirectoryUser -Directory $Directory -NewUser $newUser -Password $password -Settings $Settings
                $changed = $true
                $details = "Groups: $groupText. Must change password at first sign-in."
                Write-RunLog "Row ${rowNumber}: created $username for $name ($($newUser.Title), $department). Groups: $groupText"
                $results.Add((New-ResultRecord $rowNumber $name $employeeId $username 'Created' $details $password))
            }
            else {
                $details = "Would create $username with groups: $groupText"
                Write-RunLog "Row ${rowNumber}: $details" -Level WHATIF
                $results.Add((New-ResultRecord $rowNumber $name $employeeId $username 'WhatIf' $details))
            }
        }
        catch {
            $details = $_.Exception.Message
            Write-RunLog "Row ${rowNumber} ($name): failed. $details" -Level ERROR
            $results.Add((New-ResultRecord $rowNumber $name $employeeId '' 'Error' $details))
        }
    }

    if ($changed) { Save-UserDirectory -Directory $Directory }
    $results.ToArray()
}

function Invoke-Offboarding {
    <#
        For each leaver whose last day has arrived: disable the account first (so it can't be used),
        scramble the password, remove it from every group (and record which ones), and move it to the
        Disabled Users OU. The account is kept, not deleted, so files and mail can be handed over.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)]$Settings,
        [datetime]$AsOfDate = (Get-Date).Date
    )

    $results = New-Object System.Collections.Generic.List[object]
    $changed = $false
    $rowNumber = 1
    $today = $AsOfDate.ToString('yyyy-MM-dd')

    foreach ($row in $Rows) {
        $rowNumber++
        $username = Get-RowValue $row 'Username'
        $lastDayText = Get-RowValue $row 'LastDay'
        $ticket = Get-RowValue $row 'Ticket'
        $lastDay = ConvertTo-DateOrNull $lastDayText

        if (-not $username -or -not $lastDay) {
            $details = 'Username is empty or LastDay is not a date written like 2026-12-12'
            Write-RunLog "Row ${rowNumber}: not processed. $details" -Level ERROR
            $results.Add((New-ResultRecord $rowNumber '' '' $username 'Error' $details))
            continue
        }

        try {
            $user = Find-DirectoryUser -Directory $Directory -Username $username
            if (-not $user) {
                $details = "No account named '$username'. Check the spelling with HR."
                Write-RunLog "Row ${rowNumber}: $details" -Level ERROR
                $results.Add((New-ResultRecord $rowNumber '' '' $username 'Error' $details))
                continue
            }
            $name = $user.DisplayName
            if ($lastDay -gt $AsOfDate) {
                $details = "Last day is $lastDayText. Not disabled yet; run again on or after that day."
                Write-RunLog "Row ${rowNumber} ($username): skipped. $details" -Level WARN
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'Skipped' $details))
                continue
            }
            if (-not $user.Enabled) {
                $details = 'Account is already disabled'
                $leftoverGroups = @(Get-DirectoryUserGroups -Directory $Directory -Username $username)
                if ($leftoverGroups.Count -gt 0) { $details += ", but it is still in groups: $($leftoverGroups -join ', '). Review by hand." }
                Write-RunLog "Row ${rowNumber} ($username): skipped. $details" -Level WARN
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'Skipped' $details))
                continue
            }

            $groups = @(Get-DirectoryUserGroups -Directory $Directory -Username $username)
            $groupText = if ($groups.Count -gt 0) { $groups -join ', ' } else { '(none)' }
            $deleteAfter = $AsOfDate.AddDays($Settings.DeleteDisabledAfterDays).ToString('yyyy-MM-dd')
            $ticketText = if ($ticket) { " Ticket $ticket." } else { '' }
            $description = "Disabled $today by offboarding script. Last day $lastDayText.$ticketText Delete after $deleteAfter."

            if ($PSCmdlet.ShouldProcess("$username ($name)", "Disable account, reset password, remove from groups ($groupText), move to $($Settings.DisabledOU)")) {
                Disable-DirectoryUser -Directory $Directory -Username $username -Description $description -TargetOU $Settings.DisabledOU
                Set-DirectoryPassword -Directory $Directory -Username $username -Password (New-TempPassword -Length 24)
                Remove-DirectoryUserFromGroups -Directory $Directory -Username $username -Groups $groups
                $changed = $true
                # Writing the removed groups down means access can be put back if HR made a mistake.
                $details = "Disabled, password scrambled, moved to Disabled Users. Removed from groups: $groupText. Delete after $deleteAfter."
                Write-RunLog "Row ${rowNumber}: disabled $username ($name).$ticketText Removed from groups: $groupText"
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'Disabled' $details))
            }
            else {
                $details = "Would disable $username and remove from groups: $groupText"
                Write-RunLog "Row ${rowNumber}: $details" -Level WHATIF
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'WhatIf' $details))
            }
        }
        catch {
            $details = $_.Exception.Message
            Write-RunLog "Row ${rowNumber} ($username): failed. $details" -Level ERROR
            $results.Add((New-ResultRecord $rowNumber '' '' $username 'Error' $details))
        }
    }

    if ($changed) { Save-UserDirectory -Directory $Directory }
    $results.ToArray()
}

function Invoke-PasswordReset {
    <#
        Gives each listed user a new temporary password that must be changed at next sign-in,
        and unlocks the account if it was locked. Disabled accounts are never reset.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)]$Settings
    )

    $results = New-Object System.Collections.Generic.List[object]
    $changed = $false
    $rowNumber = 1

    foreach ($row in $Rows) {
        $rowNumber++
        $username = Get-RowValue $row 'Username'
        $ticket = Get-RowValue $row 'Ticket'
        $ticketText = if ($ticket) { " Ticket $ticket." } else { '' }

        try {
            $user = if ($username) { Find-DirectoryUser -Directory $Directory -Username $username } else { $null }
            if (-not $user) {
                $details = "No account named '$username'"
                Write-RunLog "Row ${rowNumber}: $details." -Level ERROR
                $results.Add((New-ResultRecord $rowNumber '' '' $username 'Error' $details))
                continue
            }
            $name = $user.DisplayName
            if (-not $user.Enabled) {
                $details = 'Account is disabled. Passwords are not reset on disabled accounts; check with the manager or HR.'
                Write-RunLog "Row ${rowNumber} ($username): skipped. $details" -Level WARN
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'Skipped' $details))
                continue
            }

            $wasLocked = [bool]$user.LockedOut
            $action = if ($wasLocked) { 'Reset password and unlock account' } else { 'Reset password' }
            if ($PSCmdlet.ShouldProcess("$username ($name)", $action)) {
                $password = New-TempPassword -Length $Settings.TempPasswordLength
                Set-DirectoryPassword -Directory $Directory -Username $username -Password $password -MustChange -Unlock:$wasLocked
                $changed = $true
                $details = 'Temporary password set; must change at next sign-in.'
                if ($wasLocked) { $details += ' Account was locked and is now unlocked.' }
                Write-RunLog "Row ${rowNumber}: reset password for $username ($name).$ticketText$(if ($wasLocked) { ' Unlocked.' })"
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'Reset' $details $password))
            }
            else {
                $details = "Would: $($action.ToLower())"
                Write-RunLog "Row ${rowNumber} ($username): $details" -Level WHATIF
                $results.Add((New-ResultRecord $rowNumber $name $user.EmployeeId $username 'WhatIf' $details))
            }
        }
        catch {
            $details = $_.Exception.Message
            Write-RunLog "Row ${rowNumber} ($username): failed. $details" -Level ERROR
            $results.Add((New-ResultRecord $rowNumber '' '' $username 'Error' $details))
        }
    }

    if ($changed) { Save-UserDirectory -Directory $Directory }
    $results.ToArray()
}

# ============================================================================
#  Account audit
# ============================================================================

function Get-AccountAudit {
    <#
        Checks every account for common security problems:
          * Inactive      - enabled, but no sign-in for InactiveAfterDays days (a forgotten account is an easy way in)
          * NeverSignedIn - enabled for 14+ days and never used
          * DisabledWithGroups - disabled, but still a member of groups (someone skipped a step)
          * LockedOut     - locked after too many wrong passwords
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Directory,
        [Parameter(Mandatory)]$Settings,
        [datetime]$AsOfDate = (Get-Date).Date
    )

    foreach ($user in (Get-AllDirectoryUsers -Directory $Directory | Sort-Object Username)) {
        $flags = @()
        $groups = @($user.Groups | Where-Object { $_ })
        $lastLogon = ConvertTo-DateOrNull ([string]$user.LastLogon)
        $created = ConvertTo-DateOrNull ([string]$user.Created)
        $daysSinceLogon = if ($lastLogon) { [int]($AsOfDate - $lastLogon).TotalDays } else { $null }

        if ($user.Enabled) {
            if ($lastLogon -and $daysSinceLogon -ge $Settings.InactiveAfterDays) { $flags += "Inactive $daysSinceLogon days" }
            if (-not $lastLogon -and $created -and ($AsOfDate - $created).TotalDays -ge 14) { $flags += 'Never signed in' }
            if ($user.LockedOut) { $flags += 'Locked out' }
        }
        elseif ($groups.Count -gt 0) {
            $flags += 'Disabled but still in groups'
        }

        [pscustomobject]@{
            Username       = $user.Username
            Name           = $user.DisplayName
            Department     = $user.Department
            Enabled        = [bool]$user.Enabled
            LastSignIn     = if ($lastLogon) { $lastLogon.ToString('yyyy-MM-dd') } else { 'Never' }
            DaysSinceLogon = $daysSinceLogon
            Groups         = $groups -join ', '
            Result         = if ($flags.Count -gt 0) { 'Review' } else { 'OK' }
            Details        = $flags -join '; '
        }
    }
}

# ============================================================================
#  Reports
# ============================================================================

function Export-HtmlReport {
    <# Saves rows as a simple, readable HTML page with a summary at the top. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Title,
        [string]$Subtitle = '',
        [string[]]$Properties
    )

    $style = @'
<style>
  body { font-family: Segoe UI, Arial, sans-serif; margin: 32px; color: #1b2433; }
  h1 { margin-bottom: 4px; }
  .sub { color: #5b6577; margin-top: 0; }
  .summary span { display: inline-block; margin: 0 8px 16px 0; padding: 6px 12px; border-radius: 6px; background: #eef1f6; font-weight: 600; }
  table { border-collapse: collapse; width: 100%; font-size: 14px; }
  th { background: #1f3a5f; color: #fff; text-align: left; padding: 8px; }
  td { border-bottom: 1px solid #dde2ea; padding: 7px 8px; vertical-align: top; }
  td.Created, td.Disabled, td.Reset, td.OK { color: #17663a; font-weight: 600; }
  td.Skipped, td.Review { color: #8a5a00; font-weight: 600; }
  td.Error { color: #b3261e; font-weight: 600; }
  td.WhatIf { color: #1d5fa8; font-weight: 600; }
</style>
'@
    $counts = $Rows | Group-Object Result | Sort-Object Name | ForEach-Object { "<span>$($_.Name): $($_.Count)</span>" }
    $encodedTitle = [System.Net.WebUtility]::HtmlEncode($Title)
    $encodedSubtitle = [System.Net.WebUtility]::HtmlEncode($Subtitle)
    $pre = "<h1>$encodedTitle</h1><p class='sub'>$encodedSubtitle</p><div class='summary'>$($counts -join '')</div>"

    if (-not $Properties) { $Properties = @($Rows[0].PSObject.Properties.Name) }
    $table = $Rows | Select-Object $Properties | ConvertTo-Html -Fragment
    # Colour the Result column: <td>Created</td> -> <td class="Created">Created</td>
    $table = $table -replace '<td>(Created|Disabled|Reset|Skipped|Error|WhatIf|OK|Review)</td>', '<td class="$1">$1</td>'

    $html = "<!DOCTYPE html><html><head><meta charset='utf-8'><title>$encodedTitle</title>$style</head><body>$pre$($table -join "`n")</body></html>"
    Set-Content -LiteralPath $Path -Value $html -Encoding UTF8 -WhatIf:$false -Confirm:$false
}

function Export-CsvFile {
    <# Export-Csv that works the same in Windows PowerShell 5.1 and PowerShell 7. #>
    param([Parameter(Mandatory, ValueFromPipeline)]$InputObject, [Parameter(Mandatory)][string]$Path)
    begin { $items = New-Object System.Collections.Generic.List[object] }
    process { $items.Add($InputObject) }
    end {
        $options = @{ LiteralPath = $Path; Encoding = 'UTF8'; WhatIf = $false; Confirm = $false }
        if ($PSVersionTable.PSVersion.Major -lt 6) { $options.NoTypeInformation = $true }   # 5.1 adds a "#TYPE" line without it
        $items | Export-Csv @options
    }
}

function Complete-Run {
    <# Saves the CSV + HTML report (and temporary passwords, if any) and prints a summary. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [Parameter(Mandatory)][string]$Title,
        [string[]]$Properties = @('Row', 'Name', 'EmployeeId', 'Username', 'Result', 'Details')
    )

    $csvPath = Join-Path $Run.Folder 'report.csv'
    $htmlPath = Join-Path $Run.Folder 'report.html'
    $mode = if ($Run.WhatIfRun) { "$($Run.Mode) mode, -WhatIf practice run (nothing was changed)" } else { "$($Run.Mode) mode" }
    $subtitle = "Run $($Run.StartedAt.ToString('yyyy-MM-dd HH:mm')) by $($Run.RunBy). $mode."
    if ($Run.InputFile) { $subtitle += " Input: $(Split-Path $Run.InputFile -Leaf)." }

    if (@($Results).Count -gt 0) {
        $Results | Select-Object $Properties | Export-CsvFile -Path $csvPath
        Export-HtmlReport -Rows $Results -Path $htmlPath -Title $Title -Subtitle $subtitle -Properties $Properties
    }

    # Temporary passwords go in their own file, never in the log or report. Hand them over
    # securely (in person or through a password manager), then delete the file.
    $withPasswords = @($Results | Where-Object { $_.PSObject.Properties['TempPassword'] -and $_.TempPassword })
    $passwordPath = $null
    if ($withPasswords.Count -gt 0) {
        $passwordPath = Join-Path $Run.Folder 'temp-passwords.csv'
        $withPasswords | Select-Object Username, Name, TempPassword |
            Export-CsvFile -Path $passwordPath
    }

    $summary = (@($Results) | Group-Object Result | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
    if (-not $summary) { $summary = 'nothing to do' }
    Write-RunLog "Finished. $summary."
    Write-RunLog "Report: $htmlPath"
    if ($passwordPath) {
        Write-RunLog "Temporary passwords saved to $passwordPath. Hand them over securely, then delete the file." -Level WARN
    }
    Stop-RunLog

    [pscustomobject]@{ Summary = $summary; Report = $htmlPath; Csv = $csvPath; Log = $Run.LogFile; PasswordFile = $passwordPath }
}

Export-ModuleMember -Function @(
    'Import-AutomationSettings', 'Get-DepartmentGroups', 'Import-UserCsv', 'Test-NewHireRow',
    'ConvertTo-PlainName', 'ConvertTo-Username', 'New-TempPassword',
    'Write-RunLog', 'Start-Run', 'Complete-Run', 'Export-HtmlReport',
    'Initialize-MockDirectory', 'Connect-UserDirectory', 'Save-UserDirectory', 'Find-DirectoryUser',
    'Get-AllDirectoryUsers', 'Get-DirectoryUserGroups', 'New-DirectoryUser',
    'Invoke-Onboarding', 'Invoke-Offboarding', 'Invoke-PasswordReset', 'Get-AccountAudit'
)
