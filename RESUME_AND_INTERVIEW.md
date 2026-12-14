# How to present this project

## Resume entry
**PowerShell User Account Automation** | PowerShell, Active Directory, Pester, CSV | *link to your GitHub repo*

Pick 2 to 3 of these bullets:
- Automated the employee joiner/leaver process with PowerShell scripts that create, disable and reset user accounts in bulk from HR CSV files, assigning security groups by department (role-based access).
- Built in safety for production use: `-WhatIf` practice runs, `-Confirm` prompts, row-by-row validation and error handling, and duplicate protection keyed on HR employee ID so re-running a file never creates a second account.
- Wrote timestamped logs and HTML/CSV reports for every run, kept temporary passwords out of all logs, and recorded removed group memberships so offboarding can be reversed.
- Built an account audit that flags security risks: accounts inactive for 90+ days, never-used accounts, locked accounts and disabled accounts still holding group access.
- Designed the scripts to run against Active Directory (`New-ADUser`, `Disable-ADAccount`, etc.) or a mock directory, and covered them with 31 automated Pester tests.

## The 60-second interview explanation
> "Creating and removing accounts is one of the most common tasks in IT, and doing it by hand is slow and easy to get wrong. So I wrote PowerShell scripts that do it from the CSV file HR sends.
>
> For a new hire, the script checks the row, makes a username like first initial plus last name, and handles collisions, so if there's already an mgarcia, the new person gets mgarcia2. It creates the account with a random temporary password they have to change at first sign-in, and adds the groups for their department, so a billing person gets billing access and nothing more.
>
> For someone leaving, it waits until their last day, then disables the account, scrambles the password, removes them from every group, and moves the account to a Disabled Users OU. It doesn't delete it, so their manager can still get to their files, and the report lists the groups that were removed in case it needs to be undone.
>
> I focused on making it safe to run for real: there's a -WhatIf mode that shows what would happen without changing anything, a bad row gets reported instead of crashing the script, and running the same file twice doesn't create duplicates because it matches on employee ID. Every run writes a log and a report, and passwords never go in the log.
>
> It works against real Active Directory, or a mock directory so anyone can run the demo without a server, and I wrote 31 Pester tests for it."

## Questions you might get, and good answers

**What's the difference between disabling and deleting an account? Why disable?**
A disabled account can't sign in, but it still exists, along with its files, mailbox and group history.
Deleting it is permanent, and in AD a new account with the same name is a different account
(a different SID), so permissions don't come back. Companies disable first, keep the account for a set time
(here 30 days) while the manager collects what they need, then delete.

**Why disable first, then remove groups?**
Disabling is the step that stops someone from signing in, so it goes first. Even if a later step failed,
the person is already locked out.

**What does -WhatIf do, and how did you make it work?**
It shows what a command would do without doing it. My functions use `[CmdletBinding(SupportsShouldProcess)]`
and wrap every change in `if ($PSCmdlet.ShouldProcess(...))`. With -WhatIf, that returns false and the script
just reports "would create". One catch I found: script modules don't automatically pick up -WhatIf from the
script that calls them, so the scripts pass it along explicitly. There's a test that checks a -WhatIf run
leaves the directory file exactly the same.

**Why match on employee ID instead of name?**
Names aren't unique and they change (marriage, typos). The employee ID from HR always means the same person.
That makes the script *idempotent*: running it twice gives the same result as running it once.

**How do you make the temporary password secure?**
It uses .NET's cryptographic random number generator, not `Get-Random`, which is predictable. Every password
has upper and lower case, a number and a symbol, and leaves out look-alike characters (I, l, O, 0, 1) because
it might be read out loud. The account is set to require a change at first sign-in, and the password is never
written to the log.

**Someone calls and asks for a password reset. What do you do first?**
Verify who they are, for example by calling back on the number in the staff directory or checking with their
manager. Pretending to be an employee and asking the help desk for a reset is a very common attack
(social engineering). My script also refuses to reset a disabled account, because a reset request for someone
who has left is a warning sign.

**What's an OU? What's a security group?**
An organizational unit is a folder in Active Directory for organizing accounts and applying Group Policy.
A security group is a list of accounts that is given access to something (a shared folder, an app). Giving
access to groups instead of individual people is role-based access: change someone's department and you change
their groups, not dozens of permissions.

**What is least privilege?**
Each person gets only the access their job needs. Here, the department-to-groups map in settings.json decides
access, so a front desk receptionist doesn't get the finance share.

**How did you test it without Active Directory?**
Two ways. The mock directory is a JSON file that acts like a small AD, so the scripts really run end to end.
For AD mode, the Pester tests replace the AD commands with mocks and check that, for example, `New-ADUser` was
called with the right username, OU and "change password at logon" setting.

**What was the trickiest part?**
Usernames. Names with accents, apostrophes and hyphens (José Núñez, Aoife O'Brien) have to become plain
letters, collisions need a number, and everything must fit in AD's 20-character limit even after adding a number.
The apostrophe also breaks AD search filters unless it's escaped, which I tested too.

**Why does the audit flag inactive accounts?**
An account nobody uses is one nobody would notice being misused. Inactive and leftover accounts are a common
finding in security audits, so checking for them regularly is part of keeping a domain clean.

**Is the data real?**
No, Riverbend Dental Group and its staff are made up. The scripts work the same way with real data.

**What would you do next?**
Run it against my Active Directory home lab, create accounts disabled until the start date, schedule the
offboarding script with Task Scheduler, and add Microsoft 365 accounts through Microsoft Graph.

## Key terms to know
- **Joiner / mover / leaver (JML):** the account life cycle: someone is hired, changes role, leaves.
- **Active Directory (AD):** Microsoft's directory of users, computers and groups in a Windows domain.
- **sAMAccountName:** the classic Windows logon name (like `mgarcia2`), at most 20 characters.
- **UPN:** user principal name, the email-style sign-in name (`mgarcia2@riverbenddental.example`).
- **OU:** organizational unit, a folder in AD.
- **RSAT:** Remote Server Administration Tools, which include the ActiveDirectory PowerShell module.
- **Idempotent:** safe to run more than once; the second run changes nothing.
- **Pester:** the testing framework for PowerShell.
- **CmdletBinding / ShouldProcess:** what gives a PowerShell function `-WhatIf` and `-Confirm`.
