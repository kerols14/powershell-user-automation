# PowerShell User Account Automation

PowerShell scripts that handle the most repeated job in IT support: **creating accounts for new hires,
shutting off accounts for people who leave, resetting passwords, and checking for risky accounts.**
They read a CSV file (the kind of spreadsheet HR sends), do the work, and write a log and a report of
every change.

The scripts work against **Active Directory** (a real Windows domain) or a built-in **mock directory**,
a practice copy of a small company's accounts, so anyone can run them on any computer without a server.
The company is made up: **Riverbend Dental Group**, the same dental office as my
[Help Desk Ticket System](https://github.com/kerols14/help-desk-ticket-system).

![Onboarding run](docs/screenshots/onboarding-run.png)

## What it does

| Script | What it does |
|---|---|
| `Start-Onboarding.ps1` | Creates an account for each new hire: username, email, temporary password (must be changed at first sign-in), and the groups for their department. |
| `Start-Offboarding.ps1` | For each leaver whose last day has come: disables the account, scrambles the password, removes every group, moves it to the *Disabled Users* folder and writes a "delete after" date on it. |
| `Reset-UserPasswords.ps1` | Gives each listed user a new temporary password and unlocks the account if it was locked. |
| `Start-AccountAudit.ps1` | Read-only check of every account. Flags accounts unused for 90+ days, accounts never signed in to, locked accounts, and disabled accounts still in groups. |
| `Reset-MockDirectory.ps1` | Puts the practice directory back to the start so you can run the demo again. |

### Safety features
- **`-WhatIf` practice runs.** Every script can show exactly what it *would* do without changing anything.
  `-Confirm` asks before each change.
- **Bad rows don't stop the run.** A row with a missing name or an unknown department is reported as an
  error and the script carries on with the rest.
- **Safe to run twice.** New hires are matched on their HR **employee ID**, so running the same file again
  skips people who already have an account instead of creating duplicates.
- **No passwords in logs.** Temporary passwords go only to a separate `temp-passwords.csv`, to be handed over
  securely and deleted. A test checks that a password never shows up in the log or report.
- **Offboarding is reversible.** Accounts are disabled, not deleted, and the report lists every group that
  was removed, so access can be put back if HR made a mistake.
- **Waits for the right day.** A leaver whose last day is still in the future is skipped.
- **Least privilege.** Each department gets only the groups it needs, set in one place (`config/settings.json`).

## How to run it

You need **PowerShell** (Windows PowerShell 5.1, already on Windows, or PowerShell 7 on Windows, Mac or Linux).

```powershell
# 1. Download the project and open PowerShell in its folder
cd powershell-user-automation

# 2. Windows only, if scripts are blocked: allow them for this window only
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass

# 3. Practice run: see what would happen, change nothing
.\Start-Onboarding.ps1 -WhatIf

# 4. Real runs against the practice (mock) directory
.\Start-Onboarding.ps1
.\Start-Offboarding.ps1
.\Reset-UserPasswords.ps1
.\Start-AccountAudit.ps1

# 5. Start over
.\Reset-MockDirectory.ps1
```

Each run makes a folder in `output\` with:
- `run.log`: every action, with a time stamp
- `report.html` and `report.csv`: one row per person and what happened
- `temp-passwords.csv`: only when passwords were set

![Onboarding report](docs/screenshots/onboarding-report.png)

### Using it with real Active Directory
On a domain controller, or a PC with RSAT (Remote Server Administration Tools) installed:

```powershell
# Edit config\settings.json first: your email domain, OUs and department groups
.\Start-Onboarding.ps1 -Mode ActiveDirectory -CsvPath C:\HR\new-hires.csv -WhatIf
.\Start-Onboarding.ps1 -Mode ActiveDirectory -CsvPath C:\HR\new-hires.csv
```

The groups and OUs in the settings file must already exist. In AD mode the scripts use Microsoft's
`New-ADUser`, `Add-ADGroupMember`, `Disable-ADAccount`, `Set-ADAccountPassword`, `Unlock-ADAccount` and
`Move-ADObject`. Always do a `-WhatIf` run first.

## The CSV files

**New hires** (`sample-data/new-hires.csv`)
```
EmployeeId,FirstName,LastName,Department,Title,StartDate
E1051,Miguel,Garcia,Clinical,Dental Assistant,2027-01-04
```

**Leavers** (`sample-data/leavers.csv`)
```
Username,LastDay,Ticket
rwilliams,2026-12-12,INC-1042
```

**Password resets** (`sample-data/password-resets.csv`)
```
Username,Ticket
kbrown,INC-1050
```

The sample files include problems on purpose, to show how they're handled: a missing last name, a
department that doesn't exist, a person who already has an account, a repeated row, two people named
Garcia, names with accents and apostrophes (José Núñez, Aoife O'Brien), a leaver whose last day hasn't come
yet, an account that was already disabled, and a username that doesn't exist.

## Username rules
First initial + last name, lower case, letters only, at most 20 characters (the Windows limit).
Accents are removed and hyphens, spaces and apostrophes dropped: *José Núñez* → `jnunez`,
*Aoife O'Brien* → `aobrien`. If the name is taken, a number is added: *Miguel Garcia* → `mgarcia2`
because Maria Garcia already has `mgarcia`.

## Department groups (from `config/settings.json`)

| Department | Groups (everyone also gets *All Staff*) |
|---|---|
| Front Desk | Front Desk, Scheduling App |
| Clinical | Clinical Staff, Patient Records |
| Billing | Billing, Patient Records, Finance Share |
| IT | IT Staff, Help Desk Technicians |
| Management | Managers, Finance Share, Scheduling App |

## Account audit

![Account audit report](docs/screenshots/account-audit-report.png)

Unused and half-removed accounts are a common way attackers get in, because nobody notices when they're
used. The audit flags them for a person to review; it never changes anything.

## Tests

31 automated tests written with **Pester** (PowerShell's test framework) check the username rules, the
password rules, each script's results, that `-WhatIf` really changes nothing, that passwords never reach the
log, and, using stand-ins for the Active Directory commands, that AD mode calls `New-ADUser` with the right
settings.

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser   # once
Invoke-Pester .\tests -Output Detailed
```

![Pester tests](docs/screenshots/pester-tests.png)

## Project layout
```
Start-Onboarding.ps1         Reset-UserPasswords.ps1     Reset-MockDirectory.ps1
Start-Offboarding.ps1        Start-AccountAudit.ps1
UserAccountTools/            the shared code (a PowerShell module)
config/settings.json         email domain, OUs, department groups, time limits
sample-data/                 example CSV files from "HR"
mock-directory/              the practice directory (starting-directory.json is the clean copy)
tests/                       Pester tests
output/                      logs and reports (created when you run a script, not saved in Git)
```

## What I'd add next
- Run it against my [Active Directory home lab](https://kerols14.github.io/projects/active-directory-lab.html).
- Create accounts disabled and turn them on automatically on the start date.
- Email the manager when an account is ready, instead of a password file.
- Schedule the offboarding script to run every evening with Task Scheduler.
- Microsoft 365 / Entra ID accounts using the Microsoft Graph PowerShell module.

*All people, names and data in this project are made up.*

**Topics:** PowerShell · Active Directory · automation · IT support · sysadmin
