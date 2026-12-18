# AutopilotOverlay

> Part of **[Autopilot V2: from box to desk](https://github.com/AdytaNL/autopilot-v2)**, a chain of five small parts that takes a new Windows laptop from the box to the desk.

**A calm, fullscreen "your device is being set up" screen for the first sign-in after Windows
Autopilot device preparation. The user sees a countdown; behind it, the device finishes itself.
It waits until the essential apps and policies are on the device, or until a maximum time has
passed, and then restarts the device once.**

The sign-in during OOBE carries straight through to Windows: no second sign-in, and the overlay starts right away.

Think of it as the curtain in a theatre: the audience sees a closed curtain, while behind it
apps arrive, policies land and a list of checks turns green. When the curtain goes up, the device
is ready for work.

The overlay is a small set of PowerShell scripts, packaged as one Intune Win32 app. What "done"
means is defined in one configuration file, `overlay.ini`: the scripts are the same for every
organization.

## Why

With Autopilot device preparation, only the apps and PowerShell scripts that you select in the
device preparation policy are installed during OOBE. Other apps and scripts assigned to the
device group install after the deployment has finished, and policies may be applied during or
after the deployment
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)).
So the user reaches the desktop while the device is still being set up:

- apps are still installing;
- policies (security, Windows Hello for Business, VPN) are still arriving;
- some changes, such as a new computer name, only take effect after a restart.

If the user starts working right away, you get half-finished installations, notifications on top
of each other, a Windows Hello prompt at a random moment, and a user who calls because "it does
not work".

Microsoft's own option for this phase is the desktop onboarding experience in Company Portal. It
shows the progress of required apps and compliance, and it is non-blocking: users can start
working while the remaining setup continues
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)).

AutopilotOverlay does the opposite, on purpose: it keeps the user out until the device is ready,
and finishes with one restart. After that restart the device is ready for work, and Windows Hello for
Business can be started at a fixed moment (see [Related repositories](#related-repositories)).
Software assigned with the `Staging` filter only comes in after that, at the next check-in after
`Clear`.

## What the user sees

1. The user signs in for the first time.
2. A dark, fullscreen window appears with a title, a countdown (20:00 in the example
   configuration), a progress bar, and two lines: the device restarts by itself, and it has to
   stay on (lid open, charger connected).

   ![The overlay at the first sign-in: "Your device is being set up", a countdown, a progress bar and the two notices](docs/images/overlay-countdown-start.png)

   *Seconds after the first sign-in: the overlay covers the desktop and counts down from `TotalSeconds`.*

3. Extra screens are covered as well, also screens that are connected during the countdown
   (for example through a dock).
4. The window stays on top, takes the focus back and cannot be closed while the timer runs.
5. As soon as all checks pass, the timer jumps to 2:00. Otherwise it simply runs out.

   ![The overlay half a minute later, with the countdown at 01:39](docs/images/overlay-checks-passed.png)

   *Half a minute later every check is green, so the timer has jumped to `MinimumSeconds`.*

6. At 00:00 the device restarts after 10 seconds. If the webhook calls are still running, the
   overlay waits for them at 00:00 first: in the worst case about 80 seconds (`[Webhook]`: up to
   three reads of the device ID 5 seconds apart and one call of at most 15 seconds;
   `[StagingWebhook]`: three calls of at most 15 seconds, 3 seconds apart). The calls start at
   `MinimumSeconds` (at least 120 seconds) before 00:00 or earlier, so this wait only shows when
   `TotalSeconds` equals `MinimumSeconds`, or when a call takes longer than its timeout.
7. The overlay does not come back after the restart.

All texts are configurable in `overlay.ini`, in any language.

## The full chain

This repository is one part of a zero-touch setup for Windows Autopilot device preparation. Each part
works on its own. Used together, this is what runs in each phase:

| Phase | What runs | How it reaches the device | What it calls |
|---|---|---|---|
| **1. OOBE** (device preparation, before the desktop) | `Register-CorporateIdentifier.ps1` ([autopilot-corporate-identifier-registration](https://github.com/AdytaNL/autopilot-corporate-identifier-registration)) | Platform script, **selected** in the device preparation policy | Azure Function: adds the device as a corporate identifier |
| | `Set-ComputerName.ps1` ([intune-naming-authority](https://github.com/AdytaNL/intune-naming-authority)) | Platform script, **selected** | Azure Function: claims a unique computer name. The new name takes effect at the restart in phase 3 |
| | `Invoke-SetStaging.ps1` ([intune-staging-category](https://github.com/AdytaNL/intune-staging-category)) | Platform script, **selected** | Automation runbook webhook, `Set`: the device gets the category `Staging` |
| | AutopilotOverlay ([autopilot-overlay](https://github.com/AdytaNL/autopilot-overlay)) and the apps that must be there before the first sign-in, for example Microsoft 365 Apps | Win32 apps, **selected** | |
| **2. First sign-in** | AutopilotOverlay: a full-screen status screen that starts straight after OOBE, without a second sign-in, and waits until every check in `overlay.ini` is green | Already installed in phase 1 | |
| | The apps the overlay waits for, for example a browser and TriggerWHfB ([trigger-whfb](https://github.com/AdytaNL/trigger-whfb)) | Assigned to the device group, **not selected**, and **without** the `Staging` filter | |
| **3. All checks green** (or, as a fallback, the countdown reaches `MinimumSeconds`) | AutopilotOverlay | | Runbook webhook `Clear` (`[StagingWebhook]`): the category `Staging` is removed. Then one restart |
| | Apps that can wait | Assigned with the `Staging` filter in Exclude mode | Arrive at the next check-in after `Clear` |
| **4. After the restart** | TriggerWHfB starts the Windows Hello for Business setup as soon as the user has a PRT. The overlay has removed itself | | |

Only the apps and scripts that are selected in the device preparation policy run during OOBE. Other
apps and scripts assigned to the device group install after the deployment
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview#enrollment-time-grouping)).
An app the overlay waits for must not get the `Staging` filter: it would only arrive after `Clear`,
so its check never turns green. The overlay then sends `Clear` only as its fallback, when the
countdown reaches `MinimumSeconds`, and the user waits the full time for nothing.

Set the parts up in this order: registration, naming authority, staging category, TriggerWHfB, and
the overlay last, because its `overlay.ini` needs the `Staging` webhook URL and the marker of
TriggerWHfB.

Step by step for the whole chain, including the groups, the assignments and the device preparation
policy: [FULL-CHAIN-SETUP.md](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md).

## How it works

```
 DEVICE PREPARATION (OOBE, SYSTEM)
   Win32 app "AutopilotOverlay" (Install-AutopilotOverlay.ps1)
     -> C:\ProgramData\AutopilotOverlay with its own permissions; anything else in it is removed
     -> files to that folder, state.json + installed.flag
     -> Active Setup entry {AutopilotOverlay} in HKLM
     -> scheduled tasks AutopilotOverlayCleanup (at startup) and AutopilotOverlayWatchdog
        (2 minutes after startup), both SYSTEM
     -> StartShownOnUpgrade = 1 in the default user profile
     -> marker HKLM\SOFTWARE\AutopilotOverlay  Version = "1.0", Installed = 1

 FIRST SIGN-IN (user context)
   Active Setup -> wscript.exe AutopilotOverlayLauncher.vbs -> AutopilotOverlay.ps1
     1. blocks sleep and display-off
     2. shows the overlay on all screens, starts the timers
     3. triggers an IME sync and an MDM sync
     4. after ~30 seconds: removes its own HKCU Active Setup key
     5. runs the checks from overlay.ini at the start and then every 30 seconds
          all green           -> [Webhook] + [StagingWebhook] in the background, timer to MinimumSeconds
          not green at MinimumSeconds -> same webhooks (fallback)
     6. timer at 0 -> completedUtc in state.json, read back -> shutdown /r /t 10
                      (completedUtc not on disk: no restart, the overlay comes back at the next sign-in)

 RESTART (SYSTEM, before sign-in)
   AutopilotOverlayCleanup  sees completedUtc -> removes the Active Setup key
                            webhooks done      -> removes the watchdog task, the scripts and
                                                  overlay.ini -> removes itself
                            a webhook still open -> keeps the watchdog and its files, runs again
                                                  at the next startup
   AutopilotOverlayWatchdog sees completedUtc -> sends any webhook that is still open, then
                                                 removes itself
```

### What the log shows

The user only sees a clock counting down. The overlay log
(`%LOCALAPPDATA%\Microsoft\IntuneManagementExtension\Logs\AutopilotOverlay.log`) tells the rest.
These are selected lines from the end of a run in my test setup. Times are in UTC, the second pair of brackets
holds the signed-in user, and the JSON body with the device name and device ID is left out:

```
2026-12-13 16:22:58 [INFO] [PersonaFiction] All checks green - timer reset to 120 sec - calling the webhooks in the background
2026-12-13 16:23:01 [INFO] [PersonaFiction] Staging webhook called (Clear)
2026-12-13 16:23:29 [INFO] [PersonaFiction] Passed (4): TriggerWHfB, Office365, Chrome, WHfBSuppressed
2026-12-13 16:25:01 [INFO] [PersonaFiction] Countdown expired
2026-12-13 16:25:01 [INFO] [PersonaFiction] Overlay completed - writing completedUtc
2026-12-13 16:25:06 [INFO] [PersonaFiction] completedUtc written - restarting in 10 seconds
```

At 16:22:58 every check turns green. The timer jumps to `MinimumSeconds` (two minutes here), and
the overlay calls the webhooks in the background, asking the runbook to clear `Staging`. Three
seconds later, at 16:23:01, the `Clear` call has been accepted. The checks keep running every 30
seconds; the next round, at 16:23:29, lists all four once more. At 16:25:01, just over two minutes
after the green light, the clock reaches zero. Then the step that matters most: the overlay writes `completedUtc` to `state.json`
and reads it back. Only when that worked does it schedule the restart, ten seconds later. If
`completedUtc` is not on disk, there is no restart and the overlay comes back at the next sign-in.

### Components

| File | Runs as | When | Purpose |
|---|---|---|---|
| `Install-AutopilotOverlay.ps1` | SYSTEM | Win32 app install | Sets everything up (see above). Exits at once when started in user context. |
| `AutopilotOverlay.ps1` | User | First sign-in, through Active Setup | The overlay itself. |
| `AutopilotOverlayLauncher.vbs` | User | Called by Active Setup | Starts PowerShell without a console window. |
| `overlay.ini` | - | Read by the overlay, the watchdog and the cleanup | Checks, countdown, webhooks, texts. |
| `OverlayState.ps1` | Both | Dot-sourced by the installer, the overlay (also in its webhook runspace) and the watchdog | Reads and writes `state.json`, with protection against corruption. |
| `AutopilotOverlayWatchdog.ps1` | SYSTEM | Every startup, after 2 minutes (scheduled task) | Safety net when the overlay has not completed within 2 hours; sends webhooks that are still open. |
| `AutopilotOverlayCleanup.ps1` | SYSTEM | Every startup (scheduled task) | Removes everything after completion. Generated by the installer. |
| `Uninstall-AutopilotOverlay.ps1` | SYSTEM | Win32 app uninstall | Removes the tasks, the Active Setup entry and every file except `state.json` and `completed.flag`, and then the marker key. If something cannot be removed, it keeps the marker key and exits with 1, so Intune does not report the app as removed. |

Files on the device, in `C:\ProgramData\AutopilotOverlay`:

| File | Meaning |
|---|---|
| `installed.flag` | The installer got this far. As long as the overlay has not completed, the watchdog only acts when it exists; after completion or recovery it no longer checks it. |
| `state.json` | The state of the overlay (see below). Stays after the cleanup and after an uninstall: [trigger-whfb](https://github.com/AdytaNL/trigger-whfb) reads `completedUtc` and `recoveredUtc`. |
| `completed.flag` | Not written by these scripts. When it exists, the overlay, the cleanup and trigger-whfb treat the device as completed. The cleanup and the uninstall keep it. |
| `state.corrupt-<date-time>.json` | Only if `state.json` was ever empty or unreadable. |

## overlay.ini

The example in [`src/overlay.ini`](src/overlay.ini) contains every setting. Replace every value in
`<angle brackets>`. Save the file as UTF-8.

### [Variables]

```ini
TenantId=<your-tenant-id>
```

Variables you can use in the checks as `$Name`. `$TenantId` is used in the Windows Hello check
below.

### [Client]

```ini
Name=<organization name>
```

Only used in the log.

### [Countdown]

```ini
TotalSeconds=1200
MinimumSeconds=120
MaximumSeconds=3600
```

| Setting | Meaning |
|---|---|
| `TotalSeconds` | Maximum duration of the overlay. Also when the checks never pass, the device restarts after this time, so nobody waits forever. Default when missing: 900. |
| `MinimumSeconds` | When all checks pass, the timer jumps to this value. Those last minutes give Intune time for what the checks do not see. Values below 120 are raised to 120. It is also the moment the webhooks are called when not all checks have passed. |
| `MaximumSeconds` | Optional upper bound for `TotalSeconds`, against typos such as an extra zero. Default when missing: 3600. |

Every value is a whole number of seconds. A value that is not (for example `20m`) is logged and
the default is used. When `TotalSeconds` equals `MinimumSeconds`, the webhooks are called when the
checks pass, or otherwise at 00:00, never at the start.

### [Webhook] and [StagingWebhook]

```ini
[Webhook]
Url=PASTE_WEBHOOK_URL_HERE

[StagingWebhook]
Url=PASTE_WEBHOOK_URL_HERE
```

Both are optional. An empty value or `PASTE_WEBHOOK_URL_HERE` skips the step. Both are called at
the same moment: when all checks pass, or when the timer reaches `MinimumSeconds`. The overlay
calls them in the background, so the countdown and the focus keep running; each call stops after
15 seconds. A call that did not succeed is sent by the watchdog after the restart (also after a
recovery), until it succeeds or the watchdog gives up (see [Watchdog]).

| Section | Body (JSON, POST) | Typical use |
|---|---|---|
| `[Webhook]` | `{"DeviceName": "...", "EntraDeviceId": "..."}` | Anything that should only start after the essential setup, for example an Azure Automation runbook that adds the device to a group with less urgent software. |
| `[StagingWebhook]` | `{"Action": "Clear", "DeviceName": "...", "EntraDeviceId": "..."}` | Clears the Intune device category `Staging`. Apps that may wait have an assignment filter on that category in Exclude mode, so they start at the next check-in after Clear. Clear is sent when all checks pass or at `MinimumSeconds`, before the restart. See [intune-staging-category](https://github.com/AdytaNL/intune-staging-category). |

`EntraDeviceId` is the `DeviceId` from `dsregcmd /status`. The staging call is tried three times.
A successful call is recorded in `state.json` (`webhookSentUtc`, `stagingClearedUtc`). For an Azure
Automation webhook, a successful call (HTTP 202) only means that Azure Automation has queued the
job ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)); whether
the category was cleared is in the job output. If the job fails, the scheduled sweep of
intune-staging-category runs the same clear step again once the device enrolled more than 8 hours
ago; that only fixes a temporary error.

**A webhook URL is a secret, and every signed-in user can read it.** The overlay runs as the user
and reads `overlay.ini`, so the folder gives Users read access. Until the cleanup removes the file
(after the restart, or later if a webhook is still open), every user who signs in to the device can
open it. Whoever has the URL can call the webhook from anywhere, as often as they like, with any
`DeviceName` and `EntraDeviceId` in the body: for example to put another device in the second-ring
group, or to clear the `Staging` category of a device that is still being set up. So let the runbook
behind the webhook only do what is harmless for any device, check the input there, and give the
webhook an expiry date (Azure Automation webhooks have one).

### [Watchdog]

```ini
[Watchdog]
MaxDays=7
```

Upper limit for a webhook URL that stays broken. The watchdog gives up when a webhook is still open
`MaxDays` days after the installation (`installedUtc`, otherwise the date of `installed.flag`). It
then logs an error that starts with "Giving up", writes `watchdogGaveUpUtc` to `state.json` and
removes its own task. At the next startup the cleanup sees `watchdogGaveUpUtc` and removes
everything, including `overlay.ini` with the URL. The webhook is then not sent: do that step by
hand for that device. Empty or not a positive whole number: 7.

### [Text]

```ini
Title=Your device is being set up
Subtitle=Security policies and settings are being applied.
RestartNotice=Your device restarts automatically when the setup is complete.
PowerNotice=Keep your device switched on. On a laptop: keep the lid open and the charger connected.
RestartMessage=Setup complete. Your device restarts now.
```

Optional. A missing line uses the English default above. The texts are shown exactly as typed,
also braces, `&` and `<`. `RestartMessage` is the message of the restart (`shutdown /c`, at most
512 characters): double quotes become single quotes and a longer text is cut at 500 characters.

### [Checks]

Format: `Name=type:parameter`. The name is free and appears in the log ("Passed" / "Still
waiting for").

| Type | Example | Passes when |
|---|---|---|
| `registry:` | `registry:HKLM\SOFTWARE\<YourCompany>\Scripts\Office365` | The value exists and is 1 |
| `registry:` with `\|` | `registry:HKLM\SOFTWARE\TriggerWHfB\Installed\|1` | The value equals what follows `\|` |
| `file:` | `file:C:\Program Files\Google\Chrome\Application\chrome.exe` | The file exists |
| `service:` | `service:<ServiceName1>,<ServiceName2>` | **One** of the services exists |
| `appx:` | `appx:Microsoft.AzureVpn` | The Store app is present for the user |
| `vpn:` | `vpn:<VPN profile name>` | The VPN profile exists (for the user or for all users); not whether it connects |

The registry path may start with `HKLM\`, `HKLM:\`, `HKEY_LOCAL_MACHINE\`, `HKCU\`, `HKCU:\` or
`HKEY_CURRENT_USER\`; the last part is the value name. `HKCU` is the signed-in user, because the
overlay runs as that user. The path is read literally (no wildcards).

**An invalid line or an unknown type counts as "waiting" (fail-closed).** The log says which line
and why ("Invalid check definition ..." or "Unknown check type ..."), and the check stays in "Still
waiting for". The overlay then runs the full countdown: the timer stays the safety net, so a typo
costs time but never blocks the device. Without any checks, the first check round (after about 30
seconds) passes and the timer jumps to `MinimumSeconds`.

**Check on markers, not on Intune app IDs.** The checks work best with a registry value that your
install script writes at the very end, only after a verified successful installation (for example
`HKLM\SOFTWARE\<YourCompany>\Scripts\<AppName> = 1`). App IDs change with every new app version;
a marker keeps its name.

**Do not put apps that wait for the overlay in the checks.** If an app has the `Staging` filter
(Exclude), it only arrives after the overlay. A check on that app would never pass, and every
device would wait for the full countdown.

**Windows Hello for Business.**

```ini
WHfBSuppressed=registry:HKLM\SOFTWARE\Microsoft\Policies\PassportForWork\$TenantId\Device\Policies\DisablePostLogonProvisioning|1
```

The PassportForWork CSP setting `DisablePostLogonProvisioning` ("Don't start Windows Hello
provisioning after sign-in") is a device-scope setting under
`./Device/Vendor/MSFT/PassportForWork/{TenantId}/Policies`
([Microsoft Learn](https://learn.microsoft.com/windows/client-management/mdm/passportforwork-csp)).
The registry path in the check is where Windows was seen to store this setting once the policy
had arrived; Microsoft does not document that path. Check it on a test device first.
When you switch it on and start Windows Hello yourself after the restart (for example with
[trigger-whfb](https://github.com/AdytaNL/trigger-whfb)), this check makes sure the policy has
actually arrived on the device before the overlay restarts it. That is why `$TenantId` is
needed: the path contains the tenant ID.

## state.json

```json
{
  "installedUtc":      "2026-01-01T10:00:00Z",
  "completedUtc":      null,
  "recoveredUtc":      null,
  "webhookSentUtc":    null,
  "webhookSource":     null,
  "recoveryReason":    null,
  "lastError":         null,
  "stagingClearedUtc": null,
  "watchdogGaveUpUtc": null
}
```

| Field | Set by | Meaning |
|---|---|---|
| `installedUtc` | Installer | Start of the watchdog's recovery window. When it is empty, unreadable or in the future, the watchdog logs it and sets it to the current time. |
| `completedUtc` | Overlay | Completed normally. **Once set, never overwritten.** |
| `recoveredUtc` | Watchdog | Recovery performed. **Once set, never overwritten.** |
| `webhookSentUtc` / `webhookSource` | Overlay or watchdog | Whether and by whom `[Webhook]` was called (`overlay` or `watchdog`). Prevents a second call, as long as it could be written: if the call succeeds but writing the field fails, the watchdog calls the webhook again at the next startup. The same holds for `stagingClearedUtc`. |
| `recoveryReason` | Watchdog | Always `OverlayNotCompletedWithinWindow`. |
| `lastError` | Overlay | Last fatal error. |
| `stagingClearedUtc` | Overlay or watchdog | When `[StagingWebhook]` succeeded. |
| `watchdogGaveUpUtc` | Watchdog | The watchdog gave up on an open webhook (see [Watchdog]). The cleanup then removes everything. |

**Permissions.** The installer gives `C:\ProgramData\AutopilotOverlay` its own permissions, by SID
because group names are translated in localized Windows: inheritance off; SYSTEM (`S-1-5-18`) and
Administrators (`S-1-5-32-544`) full control; Users (`S-1-5-32-545`) read and execute; owner
Administrators. If the folder already existed, the installer first removes everything in it except
the state of an earlier run (`state.json`, `state.corrupt-*.json`, `installed.flag`,
`completed.flag`, and only when SYSTEM or Administrators own them), so also files that a user put
there; the scripts are copied again. A link in the folder is removed itself, never what it points
to. `state.json` has one extra permission: Write for Users, because the overlay runs as the user and
writes `completedUtc` there. Users can change the content of `state.json`; they cannot create,
rename or delete files in the folder. A user can therefore set `completedUtc` in `state.json`
themselves: the overlay then exits at its next start, and trigger-whfb starts Windows Hello
earlier. That is acceptable because the overlay is not a security boundary: it only keeps the user
waiting until the setup is done, and the apps and policies arrive through Intune either way. Every write to `state.json` by SYSTEM restores that Write
permission when it is missing, for example after the watchdog rebuilt the file.

An empty `state.json` or one with invalid JSON is rebuilt. When SYSTEM finds it, the old file is
first renamed to `state.corrupt-<date-time>.json`; the overlay (as the user) cannot rename it and
rebuilds it in place. A `state.json` that cannot be read at all (locked, no permission) is left as
it is and never stops a script: the overlay starts and runs on its timer (`completed.flag` is the
fallback), the watchdog logs it and tries again at the next startup, and the cleanup does nothing
until it can read the file, unless `completed.flag` exists. In that case the cleanup runs on the flag
and, because it cannot see open webhooks, removes the watchdog and its files as well.

## Watchdog and cleanup

**Watchdog** (SYSTEM, at every startup, with a delay of 2 minutes after startup):

1. Not completed and less than 2 hours since `installedUtc`: does nothing.
2. Not completed after 2 hours: recovery. It writes `recoveredUtc` first, so from then on the
   overlay does not start any more.
3. Completed (`completedUtc`) or recovered: it looks for open webhooks, a URL in `overlay.ini`
   without the matching field in `state.json` (`webhookSentUtc`, `stagingClearedUtc`). So also
   after a normal completion it sends `Clear` when the overlay could not.
4. Before a call it waits until the webhook host resolves in DNS, at most 3 minutes.
5. It removes its own task when no webhook is open any more: all calls succeeded, or there is
   no URL. Otherwise it stays and tries again at the next startup.
6. It gives up when a webhook is still open `[Watchdog] MaxDays` days (default 7) after the
   installation: "Giving up" in its log, `watchdogGaveUpUtc` in `state.json`, and it removes its
   own task.

The watchdog runs at startup only, not when the device wakes from sleep.

**Cleanup** (SYSTEM, at every startup): when `completedUtc` or `recoveredUtc` is set, or
`completed.flag` exists, it removes the Active Setup key. Then it uses the same rule as the
watchdog: while a webhook is open, it keeps the watchdog task and the files the watchdog needs
(`AutopilotOverlayWatchdog.ps1`, `OverlayState.ps1`, `overlay.ini`, the cleanup script) and runs
again at the next startup. When no webhook is open, or the watchdog gave up (`watchdogGaveUpUtc`),
it removes the watchdog task and every file
except `state*`, `installed.flag` and `completed.flag`, and then its own task. That includes
`overlay.ini` with the webhook URLs.

| Situation | Result |
|---|---|
| Normal run | Overlay -> restart -> cleanup. |
| Hard reset or killed process during the overlay | Next sign-in: the overlay starts again from the full countdown. |
| A check never passes | The timer runs out, the webhooks are called as fallback, restart. The app arrives later through Intune. |
| A check line has a typo or an unknown type | Counts as waiting (see [Checks]); the full countdown, then restart. |
| A webhook fails or hangs | The countdown continues; at 00:00 the overlay waits for the running call, then restarts. After the restart the watchdog sends what is still open. |
| `completedUtc` cannot be written | No restart: the overlay closes, logs the error as a fatal error and comes back at the next sign-in. |
| A webhook URL stays broken | The watchdog tries at every startup and gives up after `[Watchdog] MaxDays` days; then the cleanup removes the overlay. |
| Fatal error in the overlay | Logged and stored in `lastError`. The overlay waits up to 60 seconds for its HKCU Active Setup key and removes it, so it starts again at the next sign-in. |
| Overlay never completed, device restarts after 2+ hours | Watchdog recovery. The overlay does not start again. |
| New user on a device that is already set up | No overlay: the cleanup removed the HKLM Active Setup key. If that key is still there, the overlay starts and exits at once because `completedUtc` is set. |

## Design choices

**Active Setup to start the overlay.** The installer creates
`HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}` with a `StubPath`
and a `Version`. At sign-in, Windows compares this key with the same key under HKCU; when the HKCU
key is missing, it runs the `StubPath` once for that user and creates the HKCU key. Explorer
processes Active Setup before the desktop appears, and the launcher does not hold up the sign-in, so
the overlay covers the desktop a few seconds after it appears.

**A VBScript launcher.** `wscript.exe` starts PowerShell with a hidden window and returns at once,
so no console window flashes and sign-in does not wait for the script.

**It comes back after a crash.** Because Active Setup runs once per user, an overlay that stops
halfway (hard reset, killed process, fatal error) would never return, and the device would stay
half set up without a restart. So the overlay removes its own HKCU Active Setup key at its first
check round, about 30 seconds after the start. Not earlier: the HKCU key is written after the
launcher has finished. After a normal completion it does not come back: the overlay exits at start
when `completedUtc` is set, and the cleanup removes the HKLM key.

**Sleep is blocked.** The text tells users the device restarts by itself, so they walk away. If
the device sleeps, the countdown pauses (it counts ticks, not clock time), an installation can
lose its network, and the user returns to a lock screen. The overlay calls
`SetThreadExecutionState` with `ES_CONTINUOUS`, `ES_SYSTEM_REQUIRED` and `ES_DISPLAY_REQUIRED`:
this works without administrator rights and does not change the power settings. It cannot stop a
user from putting the device to sleep: closing the lid or pressing the power button still works
([Microsoft Learn](https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-setthreadexecutionstate)).
Hence the text line about the lid and the charger.

**A timer and checks.** Checks alone could mean the overlay never ends, for example when an app
fails. The timer is the safety net; the checks make it faster when everything is in time.

**A sync at the start.** The overlay starts the Intune Management Extension sync
(`intunemanagementextension://synccompliance`) and an MDM session
(`Windows.Management.MdmSessionManager`), once, from user context.

**Focus.** Windows protects itself against windows that steal the focus, so a plain `Activate()`
is not enough. Every second the overlay checks whether it is the foreground window; if not, it uses
`AttachThreadInput`, `SetWindowPos(HWND_TOPMOST)`, `BringWindowToTop` and `SetForegroundWindow`.
The installer sets `StartShownOnUpgrade = 1` (under
`Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced`) in the default user profile. With
that value the Start menu was seen not to open by itself at the first sign-in; Microsoft does not
document this value, so treat it as observed behavior. The window cancels its own `Closing` event while the
timer runs.

**Explicit window size.** The window is transparent (`AllowsTransparency=True`) and gets the exact
size of the screen instead of `WindowState=Maximized`.

**Webhooks only at the end, in the background.** Less urgent software that arrives before the
restart competes with the essential installations. So the webhooks fire when the checks pass, or as
a fallback at `MinimumSeconds`, never at the start. They run in a separate PowerShell runspace with
a timeout of 15 seconds per call, so a slow webhook never stops the countdown, the checks or the
focus.

**SIDs instead of group names.** The folder permissions and the write permission on `state.json`
use `S-1-5-18`, `S-1-5-32-544` and `S-1-5-32-545`, because group names are translated in localized
Windows.

**ASCII only in the scripts.** The scripts run in Windows PowerShell 5.1, which reads a script
file without a byte order mark in the system code page. Keep the scripts ASCII; put non-English
texts in `overlay.ini` (UTF-8).

**64-bit.** The installer, uninstaller and watchdog restart themselves in 64-bit PowerShell when
they are started in a 32-bit host, so registry paths are not redirected.

## Installation

See [docs/SETUP.md](docs/SETUP.md): package, Intune app, device preparation policy, Windows Hello
setting, optional staging, and testing.

## Logs

| Log | Location |
|---|---|
| Installer | `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Install-AutopilotOverlay.log` |
| Overlay | `%LOCALAPPDATA%\Microsoft\IntuneManagementExtension\Logs\AutopilotOverlay.log` (the user's) |
| Watchdog | `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AutopilotOverlayWatchdog.log` |
| Cleanup | `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AutopilotOverlayCleanup.log` |
| Uninstaller | `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Uninstall-AutopilotOverlay.log` |
| State | `C:\ProgramData\AutopilotOverlay\state.json` |

| Symptom | Look at |
|---|---|
| Overlay does not appear | Does `installed.flag` exist? Does the HKLM Active Setup key exist? Is `completedUtc` or `recoveredUtc` already set? Does the overlay log contain "Script started"? |
| Overlay always runs the full countdown, log shows "Invalid check definition" or "Unknown check type" | A typo in `[Checks]`; it counts as waiting. |
| No restart at the end | Overlay log: "completedUtc is not in state.json" or "shutdown.exe failed with exit code". |
| Overlay always runs the full countdown | Overlay log: "Still waiting for (...)" shows which check stays red. Often an app that is assigned to another group, or an app that waits for the overlay itself. |
| Software after the overlay does not arrive | `webhookSentUtc` / `stagingClearedUtc` in `state.json`; "Webhook called" / "Staging webhook called" in the overlay log; "Still open", "No network" or "Giving up" in the watchdog log; the job history of the runbook. |
| Device still goes to sleep | Run `powercfg /requests` as administrator during the overlay: `powershell.exe` should be listed under DISPLAY and SYSTEM. |

## Limitations

- **VBScript is deprecated.** Microsoft plans to make it a feature on demand before removing it
  from Windows ([Microsoft Learn](https://learn.microsoft.com/windows/whats-new/deprecated-features)).
  When VBScript is no longer available, the launcher has to be replaced.
- **Lid and power button.** The overlay cannot block them (see above).
- **The VPN check** only checks that the profile exists, not that it connects.
- **The watchdog** only runs at startup.
- **One user.** A second user who signs in before the overlay has completed would get the overlay
  too, because the HKLM key is still there. In practice the overlay blocks the device until the
  restart.

## Related repositories

The overlay is one part of a zero-touch Autopilot device preparation setup:

| Repository | Role |
|---|---|
| [autopilot-corporate-identifier-registration](https://github.com/AdytaNL/autopilot-corporate-identifier-registration) | Devices add themselves as corporate identifiers. |
| [intune-naming-authority](https://github.com/AdytaNL/intune-naming-authority) | Unique computer names; the new name is active after the overlay's restart. |
| [intune-staging-category](https://github.com/AdytaNL/intune-staging-category) | Sets the category `Staging` during setup; the overlay clears it through `[StagingWebhook]`. |
| [trigger-whfb](https://github.com/AdytaNL/trigger-whfb) | Starts Windows Hello for Business after the restart. Reads `completedUtc` and `recoveredUtc` from the overlay's `state.json`, and `completed.flag` as fallback. Writes the marker `HKLM\SOFTWARE\TriggerWHfB` `Installed` = 1 that the example check uses. |
| [Powershell-Generic-MSI-Install-Intune](https://github.com/AdytaNL/Powershell-Generic-MSI-Install-Intune) | Generic install and uninstall script for an MSI in an Intune Win32 app. It verifies the installation through the MSI product code; it does not write a marker of its own. For a check on such an app, use a registry value of the MSI, for example under `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{ProductCode}`. |

## Tests

`tests\Run-AllTests.ps1` runs every test in the PowerShell that starts it; run it in Windows
PowerShell 5.1 and in PowerShell 7. The tests work on copies of the scripts in a temporary folder,
with mocks for the webhooks, the scheduled tasks and the restart. They do not touch the registry,
the task scheduler or `C:\ProgramData`. `t4-overlay-flow.ps1` shows the real overlay as a small
window outside the visible screen area, not topmost, for about two minutes.

## License

MIT. See [LICENSE](LICENSE).
