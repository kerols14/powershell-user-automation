# Pester 5 tests. Run from the project folder with:  Invoke-Pester ./tests -Output Detailed

BeforeAll {
    $projectRoot = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $projectRoot 'UserAccountTools/UserAccountTools.psm1') -Force
    $settings = Import-AutomationSettings -Path (Join-Path $projectRoot 'config/settings.json')
    $startingDirectory = Join-Path $projectRoot 'mock-directory/starting-directory.json'

    # A fresh copy of the practice directory for each test, so tests can't affect each other.
    function New-TestDirectory {
        $path = Join-Path $TestDrive "directory-$([guid]::NewGuid()).json"
        Copy-Item $startingDirectory $path
        Connect-UserDirectory -Mode Mock -MockPath $path
    }
    function New-HireRow($EmployeeId, $FirstName, $LastName, $Department = 'Clinical', $Title = 'Dental Assistant', $StartDate = '2027-01-04') {
        [pscustomobject]@{ EmployeeId = $EmployeeId; FirstName = $FirstName; LastName = $LastName; Department = $Department; Title = $Title; StartDate = $StartDate }
    }
    # Keep the test output tidy.
    Mock -ModuleName UserAccountTools Write-Host { }
}

Describe 'New-TempPassword' {
    It 'is the requested length' {
        (New-TempPassword -Length 16).Length | Should -Be 16
    }
    It 'always has an upper case letter, a lower case letter, a number and a symbol' {
        foreach ($i in 1..200) {
            $password = New-TempPassword
            $password | Should -MatchExactly '[A-Z]'
            $password | Should -MatchExactly '[a-z]'
            $password | Should -Match '[0-9]'
            $password | Should -Match '[^A-Za-z0-9]'
        }
    }
    It 'never uses characters that are easy to mix up (I, l, O, 0, 1)' {
        $all = -join (1..200 | ForEach-Object { New-TempPassword })
        $all | Should -Not -MatchExactly '[IlO01]'
    }
    It 'is different every time' {
        $passwords = 1..500 | ForEach-Object { New-TempPassword }
        ($passwords | Select-Object -Unique).Count | Should -Be 500
    }
    It 'refuses lengths that are too short to be safe' {
        { New-TempPassword -Length 8 } | Should -Throw
    }
}

Describe 'ConvertTo-Username' {
    It 'uses first initial + last name in lower case' {
        ConvertTo-Username -FirstName 'Samuel' -LastName 'Okafor' | Should -Be 'sokafor'
    }
    It 'removes accents, apostrophes, hyphens and spaces' {
        ConvertTo-Username -FirstName 'José' -LastName 'Núñez' | Should -Be 'jnunez'
        ConvertTo-Username -FirstName 'Aoife' -LastName "O'Brien" | Should -Be 'aobrien'
        ConvertTo-Username -FirstName 'Hannah' -LastName 'Lee-Wright' | Should -Be 'hleewright'
        ConvertTo-Username -FirstName 'Maria' -LastName 'de la Cruz' | Should -Be 'mdelacruz'
    }
    It 'adds a number when the name is taken' {
        ConvertTo-Username -FirstName 'Miguel' -LastName 'Garcia' -TakenNames 'mgarcia' | Should -Be 'mgarcia2'
        ConvertTo-Username -FirstName 'Miguel' -LastName 'Garcia' -TakenNames 'mgarcia', 'MGARCIA2' | Should -Be 'mgarcia3'
    }
    It 'never goes over 20 characters, even with a number added' {
        $name = ConvertTo-Username -FirstName 'Bartholomew' -LastName 'Vanderwoodsenberg-Smith'
        $name.Length | Should -BeLessOrEqual 20
        $next = ConvertTo-Username -FirstName 'Bartholomew' -LastName 'Vanderwoodsenberg-Smith' -TakenNames $name
        $next.Length | Should -BeLessOrEqual 20
        $next | Should -Match '2$'
    }
    It 'refuses a name with no letters' {
        { ConvertTo-Username -FirstName '123' -LastName 'Smith' } | Should -Throw
    }
}

Describe 'Test-NewHireRow' {
    It 'accepts a good row' {
        @(Test-NewHireRow -Row (New-HireRow 'E2000' 'Ana' 'Silva') -Settings $settings).Count | Should -Be 0
    }
    It 'reports empty fields, unknown departments and bad dates' {
        $row = New-HireRow 'E2000' 'Ana' '' -Department 'Marketing' -StartDate '01/04/2027'
        $problems = @(Test-NewHireRow -Row $row -Settings $settings)
        $problems | Should -Contain 'LastName is empty'
        ($problems -join ' ') | Should -Match "Department 'Marketing'"
        ($problems -join ' ') | Should -Match 'StartDate'
    }
}

Describe 'Invoke-Onboarding (mock directory)' {
    It 'creates the account with the right username, email, groups and must-change-password' {
        $directory = New-TestDirectory
        $result = Invoke-Onboarding -Directory $directory -Rows (New-HireRow 'E2001' 'Miguel' 'Garcia') -Settings $settings

        $result.Result | Should -Be 'Created'
        $result.Username | Should -Be 'mgarcia2'   # mgarcia already belongs to Maria Garcia
        $user = Find-DirectoryUser -Directory $directory -Username 'mgarcia2'
        $user.Email | Should -Be 'mgarcia2@riverbenddental.example'
        $user.Groups | Should -Be @('All Staff', 'Clinical Staff', 'Patient Records')
        $user.MustChangePassword | Should -BeTrue
        $user.Enabled | Should -BeTrue
    }
    It 'saves the change to the directory file' {
        $directory = New-TestDirectory
        Invoke-Onboarding -Directory $directory -Rows (New-HireRow 'E2002' 'Ana' 'Silva') -Settings $settings | Out-Null
        $reloaded = Connect-UserDirectory -Mode Mock -MockPath $directory.Path
        Find-DirectoryUser -Directory $reloaded -Username 'asilva' | Should -Not -BeNullOrEmpty
    }
    It 'skips someone who already has an account, so running the file twice is safe' {
        $directory = New-TestDirectory
        $rows = @(New-HireRow 'E2003' 'Ana' 'Silva')
        Invoke-Onboarding -Directory $directory -Rows $rows -Settings $settings | Out-Null
        $second = Invoke-Onboarding -Directory $directory -Rows $rows -Settings $settings

        $second.Result | Should -Be 'Skipped'
        @($directory.Users | Where-Object EmployeeId -eq 'E2003').Count | Should -Be 1
    }
    It 'gives two new hires with the same name different usernames' {
        $directory = New-TestDirectory
        $results = Invoke-Onboarding -Directory $directory -Settings $settings -Rows @(
            (New-HireRow 'E2004' 'Ana' 'Silva'), (New-HireRow 'E2005' 'Andre' 'Silva'))
        $results.Username | Should -Be @('asilva', 'asilva2')
    }
    It 'reports bad rows and keeps going instead of stopping' {
        $directory = New-TestDirectory
        $results = Invoke-Onboarding -Directory $directory -Settings $settings -Rows @(
            (New-HireRow 'E2006' 'Grace' ''), (New-HireRow 'E2007' 'Ana' 'Silva'))
        $results[0].Result | Should -Be 'Error'
        $results[1].Result | Should -Be 'Created'
    }
    It 'with -WhatIf, changes nothing (not in memory and not on disk)' {
        $directory = New-TestDirectory
        $before = Get-Content $directory.Path -Raw
        $result = Invoke-Onboarding -Directory $directory -Rows (New-HireRow 'E2008' 'Ana' 'Silva') -Settings $settings -WhatIf

        $result.Result | Should -Be 'WhatIf'
        $result.Username | Should -Be 'asilva'
        Find-DirectoryUser -Directory $directory -Username 'asilva' | Should -BeNullOrEmpty
        Get-Content $directory.Path -Raw | Should -Be $before
    }
}

Describe 'Invoke-Offboarding (mock directory)' {
    BeforeAll { $asOf = [datetime]'2026-12-14' }

    It 'disables the account, removes all groups, moves it and records what was removed' {
        $directory = New-TestDirectory
        $row = [pscustomobject]@{ Username = 'rwilliams'; LastDay = '2026-12-12'; Ticket = 'INC-1042' }
        $result = Invoke-Offboarding -Directory $directory -Rows $row -Settings $settings -AsOfDate $asOf

        $result.Result | Should -Be 'Disabled'
        $result.Details | Should -Match 'Clinical Staff'
        $user = Find-DirectoryUser -Directory $directory -Username 'rwilliams'
        $user.Enabled | Should -BeFalse
        @($user.Groups).Count | Should -Be 0
        $user.OU | Should -Be $settings.DisabledOU
        $user.Description | Should -Match 'INC-1042'
        $user.Description | Should -Match 'Delete after 2027-01-13'
    }
    It 'waits if the last day has not come yet' {
        $directory = New-TestDirectory
        $row = [pscustomobject]@{ Username = 'jlee'; LastDay = '2026-12-31'; Ticket = '' }
        (Invoke-Offboarding -Directory $directory -Rows $row -Settings $settings -AsOfDate $asOf).Result | Should -Be 'Skipped'
        (Find-DirectoryUser -Directory $directory -Username 'jlee').Enabled | Should -BeTrue
    }
    It 'skips an account that is already disabled, and points out leftover groups' {
        $directory = New-TestDirectory
        $row = [pscustomobject]@{ Username = 'lthompson'; LastDay = '2026-10-17'; Ticket = '' }
        $result = Invoke-Offboarding -Directory $directory -Rows $row -Settings $settings -AsOfDate $asOf
        $result.Result | Should -Be 'Skipped'
        $result.Details | Should -Match 'still in groups'
    }
    It 'reports a username that does not exist' {
        $directory = New-TestDirectory
        $row = [pscustomobject]@{ Username = 'rmoore'; LastDay = '2026-12-05'; Ticket = '' }
        (Invoke-Offboarding -Directory $directory -Rows $row -Settings $settings -AsOfDate $asOf).Result | Should -Be 'Error'
    }
    It 'with -WhatIf, leaves the account alone' {
        $directory = New-TestDirectory
        $row = [pscustomobject]@{ Username = 'rwilliams'; LastDay = '2026-12-12'; Ticket = '' }
        (Invoke-Offboarding -Directory $directory -Rows $row -Settings $settings -AsOfDate $asOf -WhatIf).Result | Should -Be 'WhatIf'
        (Find-DirectoryUser -Directory $directory -Username 'rwilliams').Enabled | Should -BeTrue
    }
}

Describe 'Invoke-PasswordReset (mock directory)' {
    It 'sets must-change-password and unlocks a locked account' {
        $directory = New-TestDirectory
        $result = Invoke-PasswordReset -Directory $directory -Rows ([pscustomobject]@{ Username = 'kbrown'; Ticket = 'INC-1050' }) -Settings $settings

        $result.Result | Should -Be 'Reset'
        $result.TempPassword.Length | Should -Be 14
        $user = Find-DirectoryUser -Directory $directory -Username 'kbrown'
        $user.LockedOut | Should -BeFalse
        $user.MustChangePassword | Should -BeTrue
    }
    It 'never resets the password of a disabled account' {
        $directory = New-TestDirectory
        $result = Invoke-PasswordReset -Directory $directory -Rows ([pscustomobject]@{ Username = 'lthompson'; Ticket = '' }) -Settings $settings
        $result.Result | Should -Be 'Skipped'
        $result.TempPassword | Should -BeNullOrEmpty
    }
}

Describe 'Logs and reports' {
    It 'never writes a temporary password to the log or the report, only to the separate password file' {
        $directory = New-TestDirectory
        $run = Start-Run -OutputFolder (Join-Path $TestDrive 'output') -Name 'test'
        $results = @(Invoke-Onboarding -Directory $directory -Rows (New-HireRow 'E2009' 'Ana' 'Silva') -Settings $settings)
        $files = Complete-Run -Run $run -Results $results -Title 'Test'
        $password = $results[0].TempPassword

        $password | Should -Not -BeNullOrEmpty
        Get-Content $files.Log -Raw | Should -Not -Match ([regex]::Escape($password))
        Get-Content $files.Csv -Raw | Should -Not -Match ([regex]::Escape($password))
        Get-Content $files.Report -Raw | Should -Not -Match ([regex]::Escape($password))
        Get-Content $files.PasswordFile -Raw | Should -Match ([regex]::Escape($password))
    }
    It 'still writes the log and report during a -WhatIf run' {
        $directory = New-TestDirectory
        $run = Start-Run -OutputFolder (Join-Path $TestDrive 'output') -Name 'whatif' -WhatIfRun
        $results = @(Invoke-Onboarding -Directory $directory -Rows (New-HireRow 'E2010' 'Ana' 'Silva') -Settings $settings -WhatIf)
        $files = Complete-Run -Run $run -Results $results -Title 'Test'
        $files.Report | Should -Exist
        Get-Content $files.Log -Raw | Should -Match 'WHATIF'
        $files.PasswordFile | Should -BeNullOrEmpty
    }
}

Describe 'Get-AccountAudit' {
    It 'flags inactive, never-used, locked and half-offboarded accounts' {
        $directory = New-TestDirectory
        $audit = @(Get-AccountAudit -Directory $directory -Settings $settings -AsOfDate ([datetime]'2026-12-14'))
        $flagged = @($audit | Where-Object Result -eq 'Review' | ForEach-Object Username)
        $flagged | Should -Be @('cwhite', 'jsmith', 'kbrown', 'lthompson')
        ($audit | Where-Object Username -eq 'cwhite').Details | Should -Match 'Inactive 131 days'
    }
}

Describe 'Active Directory mode' {
    # There's no domain here, so we stand in for Microsoft's AD commands and check the script
    # calls them the right way. On a real domain the same code runs against the real commands.
    BeforeAll {
        # Simple stand-ins with the same parameter names as the real commands (only used when the
        # ActiveDirectory module isn't installed). Pester's Mock then replaces them in each test.
        if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
            function global:Get-ADUser { param($Identity, $Filter, $Properties, $SearchBase) }
            function global:New-ADUser {
                param($Name, $GivenName, $Surname, $DisplayName, $SamAccountName, $UserPrincipalName, $EmailAddress,
                    $EmployeeID, $Department, $Title, $Description, $Path, $AccountPassword, $ChangePasswordAtLogon, $Enabled)
            }
            function global:Add-ADGroupMember { param($Identity, $Members) }
        }
        $adDirectory = [pscustomobject]@{ Mode = 'ActiveDirectory'; Path = $null; Users = $null }
    }

    It 'creates the user with New-ADUser in the Staff OU, then adds each group' {
        Mock -ModuleName UserAccountTools Get-ADUser { $null }
        Mock -ModuleName UserAccountTools New-ADUser { }
        Mock -ModuleName UserAccountTools Add-ADGroupMember { }

        $result = Invoke-Onboarding -Directory $adDirectory -Rows (New-HireRow 'E2011' 'Aoife' "O'Brien" -Department 'Billing') -Settings $settings

        $result.Result | Should -Be 'Created'
        Should -Invoke -ModuleName UserAccountTools New-ADUser -Times 1 -Exactly -ParameterFilter {
            $SamAccountName -eq 'aobrien' -and $Path -eq 'OU=Staff,DC=riverbend,DC=local' -and
            $ChangePasswordAtLogon -eq $true -and $EmployeeID -eq 'E2011' -and $AccountPassword -is [securestring]
        }
        Should -Invoke -ModuleName UserAccountTools Add-ADGroupMember -Times 4 -Exactly
    }
    It "escapes the apostrophe in O'Brien when searching Active Directory" {
        Mock -ModuleName UserAccountTools Get-ADUser { $null }
        Find-DirectoryUser -Directory $adDirectory -Username "o'brien" | Out-Null
        Should -Invoke -ModuleName UserAccountTools Get-ADUser -ParameterFilter { $Filter -eq "SamAccountName -eq 'o''brien'" }
    }
    It 'with -WhatIf, never calls New-ADUser' {
        Mock -ModuleName UserAccountTools Get-ADUser { $null }
        Mock -ModuleName UserAccountTools New-ADUser { }
        Invoke-Onboarding -Directory $adDirectory -Rows (New-HireRow 'E2012' 'Ana' 'Silva') -Settings $settings -WhatIf | Out-Null
        Should -Invoke -ModuleName UserAccountTools New-ADUser -Times 0 -Exactly
    }
}
