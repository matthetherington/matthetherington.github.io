---
title: "Slow Azure Virtual Desktop sign-ins and DPAPI CREDHIST"
description: "What to look for in the FSLogix logs and Windows performance traces, plus a PowerShell script for checking credential history."
categories: [Windows, Azure Virtual Desktop]
tags: [fslogix, dpapi, credhist, troubleshooting]
---

A colleague mentioned in passing that they were waiting more than 25 minutes
every day to sign in to Azure Virtual Desktop. They said it like it was just
part of the morning routine. I was alarmed. Several other users were waiting
around 10 minutes, often at “Please wait for the User Profile Service.”

My account was less affected. I could get a slow sign-in, sign out, and get
back into the same host in seconds. I wanted to find out what Windows was
doing during the wait.

## 1. Find the gap in the FSLogix logs

We use FSLogix with Azure Files and a storage account key. I started with
`C:\ProgramData\FSLogix\Logs\Profile` to see if the profile disk was taking a
long time to attach. In one of the shorter cases, the log recorded just 3.7
seconds for `loadProfile`. What stood out was the **2 minutes 19 seconds**
between `End Session: Logon` and `Begin Session: Post Profiles Logon`. The
disk was already attached, and the FSLogix log didn’t say what was happening
in between.

I checked the same time window in Event Viewer under **User Profile Service →
Operational**. Event 5 showed that Windows loaded `UsrClass.dat`, part of the
user’s registry, at the start of the gap. Event 2, “Finished processing user
logon notification,” didn’t appear until just before the gap ended. That
put the wait after the disk and registry had loaded, but before Windows had
finished processing the profile.

## 2. Capture a slow sign-in and look for DPAPI work

I recorded a slow sign-in with Windows Performance Recorder (WPR) and opened
the trace in Windows Performance Analyzer (WPA). I initially looked at Office
update and Intune activity, but their log timings didn’t explain the wait.
Back in the trace, I found a thread in `lsass.exe`, the Windows security
process, spending CPU time in `cloudAP.dll`, `dpapisrv.dll`, and
`bcryptprimitives.dll`.

That gave me a lead: Windows was doing cryptographic work related to
credentials. The trace covered more than the sign-in, though. Seeing DPAPI
in the call stack wasn’t enough to show that it was responsible for the
whole gap.

I reproduced the delay after upgrading FSLogix. I also found
`LoadCredKeyFromProfile` missing on one host. It tells Windows to load
credential keys from the roaming profile and is worth checking against
[Microsoft’s FSLogix guidance for Entra ID](https://learn.microsoft.com/en-us/fslogix/how-to-configure-profile-container-entra-id-hybrid){: target="_blank" rel="noopener"}.
I didn’t establish that the missing setting caused our delay.

## 3. Check the credential history

Liu traced a similar delay in [*The Five Minute Login Mystery in Azure Virtual Desktop*](https://medium.com/@liusv3l/the-five-minute-login-mystery-in-azure-virtual-desktop-602f1ae41d9d){: target="_blank" rel="noopener"}.
In that case, Winlogon’s `Profiles` step went from about half a second to
more than five minutes, while the FSLogix service (`frxsvc`) took about the
same time. The trace showed what the User Profile Service (`ProfSvc`) was waiting for:
`lsass.exe` was processing credentials in
`dpapisrv!DPAPISynchronizeMasterKeys` and `dpapisrv!DecryptCredentialHistory`.
That happened even with `LoadCredKeyFromProfile` enabled.

The Windows Data Protection API (DPAPI) lets apps protect data such as saved
credentials. Windows uses **DPAPI master keys** to unlock that data. It keeps
encrypted credential history in a file called **`CREDHIST`** at
`%APPDATA%\Microsoft\Protect\CREDHIST` so it can still unlock older master
keys after credentials change.

As I remember it, the colleague with the 25-minute wait had about **800
`CREDHIST` entries**. In the separate investigation above, Liu reported
roughly one second of processing per key. That’s not a fixed rate, and the
number of `CREDHIST` entries doesn’t tell you how many keys Windows will
process at sign-in. I used the file size to flag profiles worth looking at,
not to estimate how long sign-in would take.

## 4. Check and reset affected FSLogix profiles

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
