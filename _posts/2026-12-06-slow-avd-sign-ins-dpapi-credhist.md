---
title: "Slow Azure Virtual Desktop sign-ins and DPAPI CREDHIST"
description: "What to look for in the FSLogix logs and Windows performance traces, plus a PowerShell script for checking credential history."
categories: [Windows, Azure Virtual Desktop]
tags: [fslogix, dpapi, credhist, troubleshooting]
---

Several users on our Azure Virtual Desktop hosts spent around 10 minutes on
the “Please wait for the User Profile Service” screen. In the worst case I
remember, one user waited more than 25 minutes. Their Windows credential
history file (`CREDHIST`) had about 800 entries. My account was less affected:
after a slow sign-in, I could sign out and sign back in to the same host in
seconds.

We use FSLogix with Azure Files and a storage account key. In the logs I
checked, the profile disk attached quickly even on a slow sign-in.

## What the logs and trace showed

In one of the shorter cases, the FSLogix profile log
(`C:\ProgramData\FSLogix\Logs\Profile`) recorded 3.7 seconds for `loadProfile`.
Then there was a gap of **2 minutes 19 seconds** between
`End Session: Logon` and `Begin Session: Post Profiles Logon`. The FSLogix log
didn’t explain what was happening in between. In Event Viewer, the
**User Profile Service → Operational** log showed `UsrClass.dat` loading
(event 5) at the start of the gap. “Finished processing user logon
notification” (event 2) appeared just before the gap ended. Upgrading FSLogix
didn’t resolve the delay.

I recorded a slow sign-in with Windows Performance Recorder (WPR) and opened
the trace in Windows Performance Analyzer (WPA). A thread in `lsass.exe`,
the Windows security process, was doing sustained CPU work in `cloudAP.dll`,
`dpapisrv.dll`, and `bcryptprimitives.dll`. That gave me a lead: Windows was
spending time processing credentials. What I hadn’t established from that
trace was whether the work lined up with the gap in the FSLogix log.

Liu traced a similar delay in [*The Five Minute Login Mystery in Azure Virtual Desktop*](https://medium.com/@liusv3l/the-five-minute-login-mystery-in-azure-virtual-desktop-602f1ae41d9d){: target="_blank" rel="noopener"}.
In that case, Winlogon showed the `Profiles` step taking more than five
minutes on a slow sign-in, compared with about half a second on a fast one.
The FSLogix service (`frxsvc`) took about the same time in both. The trace
showed the User Profile Service (`ProfSvc`) waiting while `lsass.exe` did
cryptographic work in
`dpapisrv!DPAPISynchronizeMasterKeys` and `dpapisrv!DecryptCredentialHistory`.

## DPAPI master keys and `CREDHIST`

The Windows Data Protection API (DPAPI) lets apps protect data such as saved
credentials. Windows uses **DPAPI master keys** to unlock that data. It keeps
encrypted credential history in `%APPDATA%\Microsoft\Protect\CREDHIST` so it
can still unlock older master keys after credentials change.

Working through a large credential history can delay sign-in. Liu reported
roughly one second of processing per key in that case. That’s not a fixed
rate, and the number of `CREDHIST` entries doesn’t tell you how many keys
Windows will process at sign-in.

We also found `LoadCredKeyFromProfile` missing on a session host. That setting
tells Windows to load credential keys from the roaming profile. It’s worth
checking [Microsoft’s FSLogix guidance for Entra ID](https://learn.microsoft.com/en-us/fslogix/how-to-configure-profile-container-entra-id-hybrid){: target="_blank" rel="noopener"},
but we didn’t establish that the missing setting caused our delay. Liu
reproduced the slow sign-in with it enabled.

## A workaround for FSLogix profiles

[Download `dpapi-cleanup.ps1`]({{ "/downloads/dpapi-cleanup.ps1" | relative_url }})

The PowerShell script finds the profile containers from FSLogix’s `VHDLocations`
setting, or from a share you specify. It supports `SID_username` and
`username_SID` folders with `Profile*.vhd` or `Profile*.vhdx` disks. Custom
names, flat layouts, and Cloud Cache locations aren’t supported. It opens each
matching disk read-only to check the size of `CREDHIST`. It estimates the entry
count using the layout reported in the [r/fslogix thread below](#further-reading):
a 24-byte header plus 144 bytes per entry. It flags profiles with an estimated
40 entries or more by default. That’s a starting point for review, not a
Windows limit or a reason to reset a profile on its own.

A reset removes the old DPAPI master keys as well as `CREDHIST`. Windows can
create new keys, but apps may ask users to sign in again, and some data
protected by the old keys may no longer be readable.

1. **Start with the dry run.** Run it from an elevated PowerShell session with
   access to the profile share. Leave `$DryRun = $true` and look for
   `WOULD RESET` in the output or in `C:\Temp\DpapiMaintenance`.
2. **Test on a copy of one offline profile.** Point `$ShareRoot` at a test share
   containing only that copy. Make sure the user is signed out across the pool,
   keep a secure backup of the original container, and set `$BackupRoot` to a
   location only trusted administrators can access.
   With `$DryRun = $false`, the script copies the whole `Protect` folder to a
   new backup directory and verifies the paths and file contents before
   clearing the `Protect` folder on the mounted disk.
3. **Verify the result and test the restore.** Confirm the test host is loading
   the modified copy. Compare the same log interval across several sign-ins,
   check that the user can still access their apps and saved data, and make
   sure you can restore the backup.

The reset removes the existing credential history but doesn’t address why it
grew. It hasn’t been shown to fix host-wide hangs.

The r/AzureVirtualDesktop report below sounds closer to the r/fslogix
`0x1CC` hang than to our slow sign-ins. In that report, new sign-ins on an
affected host got stuck at “Please wait for the FSLogix Apps Services” and
then timed out. The logs showed waits during SMB authentication to Azure
Files and profile disk I/O timeouts. That’s different from the delay we saw
after the profile disk had attached. I suggested checking `CREDHIST` in the
thread, but the report doesn’t establish that credential history caused the
hang.

## Further reading

- [The Five Minute Login Mystery in Azure Virtual Desktop](https://medium.com/@liusv3l/the-five-minute-login-mystery-in-azure-virtual-desktop-602f1ae41d9d){: target="_blank" rel="noopener"} — Liu’s investigation and performance traces.
- [r/fslogix: Host-wide hang (LiveKernelReport 0x1CC)](https://old.reddit.com/r/fslogix/comments/1x7cpql/hostwide_hang_livekernelreport_0x1cc_smb_session/19toh2n4yd1wh/?context=3){: target="_blank" rel="noopener"} — the Reddit discussion about DPAPI and FSLogix profiles.
- [r/AzureVirtualDesktop: FSLogix 26.08 and Entra Kerberos on Azure Files](https://old.reddit.com/r/AzureVirtualDesktop/comments/1ycpan1/fslogix_2608_entra_kerberos_on_azure_files/){: target="_blank" rel="noopener"} — a related report of host-wide sign-in timeouts.
