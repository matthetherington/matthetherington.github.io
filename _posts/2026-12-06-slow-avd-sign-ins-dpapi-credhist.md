---
title: "Slow Azure Virtual Desktop sign-ins and DPAPI CREDHIST"
description: "What to look for in the FSLogix logs and Windows performance traces, plus a PowerShell script for checking credential history."
categories: [Windows, Azure Virtual Desktop]
tags: [fslogix, dpapi, credhist, troubleshooting]
---

Several users on our Azure Virtual Desktop hosts waited around 10 minutes
at “Please wait for the User Profile Service.” In the worst case I remember,
one user waited more than 25 minutes and had about 800 `CREDHIST` entries.
My account was less affected: I could sign out after a slow sign-in and get
back in to the same host in seconds.

We use FSLogix with Azure Files and a storage account key. In the logs I
checked, the profile disk attached quickly even on a slow sign-in.

## What the logs and trace showed

In one of the shorter cases, the FSLogix profile log
(`C:\ProgramData\FSLogix\Logs\Profile`) recorded a `loadProfile` time of 3.7
seconds, followed by a gap of **2 minutes 19 seconds** between
`End Session: Logon` and `Begin Session: Post Profiles Logon`. The FSLogix log
didn’t explain what was happening in between. In Event Viewer, the
**User Profile Service → Operational** log showed `UsrClass.dat` loading
(event 5) at the start of the gap. “Finished processing user logon
notification” (event 2) appeared just before the gap ended. Upgrading FSLogix
didn’t resolve the delay.

I recorded a slow sign-in with Windows Performance Recorder (WPR) and opened
the trace in Windows Performance Analyzer (WPA). A thread in `lsass.exe`,
the Windows security process, was doing sustained CPU work in `cloudAP.dll`,
`dpapisrv.dll`, and `bcryptprimitives.dll`. That pointed to credential
processing, though CPU activity alone doesn’t tell you whether it held up a
particular sign-in. On a shared host, compare the trace with the timestamps
for the affected user’s sign-in.

In Liu’s investigation, the Winlogon `Profiles` step went from about half a
second to over five minutes while the FSLogix `frxsvc` timing stayed similar.
The trace showed the User Profile Service
(`ProfSvc`) waiting while `lsass.exe` was actively doing cryptographic work in
`dpapisrv!DPAPISynchronizeMasterKeys` and `dpapisrv!DecryptCredentialHistory`.

## DPAPI master keys and `CREDHIST`

Windows Data Protection API (DPAPI) helps apps protect things like saved
credentials. It uses **DPAPI master keys** to unlock protected data. Windows
keeps encrypted credential history in a file called **`CREDHIST`** in the
user’s `AppData\Roaming\Microsoft\Protect` folder. That history helps Windows
keep older protected data readable when credentials change. Processing a
large history can delay sign-in. In Liu’s case, processing took roughly one
second per key. That was an observation from that trace, not a way to predict
the total sign-in time from the number of `CREDHIST` entries.

A large `CREDHIST` is a useful clue, not a diagnosis on its own. We also found
`LoadCredKeyFromProfile` missing on a session host. It’s worth checking that
setting against [Microsoft’s FSLogix guidance for Entra ID](https://learn.microsoft.com/en-us/fslogix/how-to-configure-profile-container-entra-id-hybrid),
but its absence didn’t establish the cause of the delay. Liu reproduced the
slow sign-in with the setting already enabled.

## A workaround for FSLogix profiles

[Download `dpapi-cleanup.ps1`]({{ "/downloads/dpapi-cleanup.ps1" | relative_url }})

The PowerShell script finds the profile containers from FSLogix’s `VHDLocations`
setting, or from a share you specify. It supports `SID_username` and
`username_SID` folders with `Profile*.vhd` or `Profile*.vhdx` disks. Custom
names, flat layouts, and Cloud Cache locations aren’t supported. It opens each
matching disk read-only and estimates the `CREDHIST` entry count from the file
size, using the layout reported on Reddit: a 24-byte header plus 144 bytes per
entry. The script flags profiles with an estimated 40 entries or more by
default. You can change that threshold; it isn’t a Windows limit.

A reset removes the old DPAPI master keys as well as `CREDHIST`. Windows can
create new keys, but apps may ask users to sign in again, and some data
protected by the old keys may no longer be readable.

1. **Start with the dry run.** Run it from an elevated PowerShell session with
   access to the profile share. Leave `$DryRun = $true` and look for
   `WOULD RESET` in the output or in `C:\Temp\DpapiMaintenance`.
2. **Test on a copy of one offline profile.** Point `$ShareRoot` at a test share
   containing only that copy. Make sure the user is signed
   out across the pool, keep a secure backup of the original container, and
   set `$BackupRoot` to a location only trusted administrators can access.
   With `$DryRun = $false`, the script copies the whole `Protect` folder to a
   new backup directory and verifies the paths and file contents before
   clearing the `Protect` folder on the mounted disk.
3. **Verify the result and test the restore.** Confirm the test host is loading
   the modified copy. Compare the same log interval across several sign-ins,
   check that the user can still access their apps and saved data, and make
   sure you can restore the backup.

This clears the buildup but doesn’t prevent it from coming back. It’s not a
proven fix for the separate host-wide `0x1CC` hang discussed on Reddit.

## Further reading

- [The Five Minute Login Mystery in Azure Virtual Desktop](https://medium.com/@liusv3l/the-five-minute-login-mystery-in-azure-virtual-desktop-602f1ae41d9d) — Liu’s investigation and performance traces.
- [r/fslogix: Host-wide hang (LiveKernelReport 0x1CC)](https://old.reddit.com/r/fslogix/comments/1x7cpql/hostwide_hang_livekernelreport_0x1cc_smb_session/19toh2n4yd1wh/?context=3) — the Reddit discussion about DPAPI and FSLogix profiles.
