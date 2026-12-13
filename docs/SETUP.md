# Setup

This guide assumes Intune and Windows Autopilot device preparation (Autopilot V2) with a
user-driven policy and a device group. No Azure resources are needed for the overlay itself; the
webhooks are optional.

**The overlay is meant for new devices only:** devices that go through device preparation. Assign
it to the device group of your device preparation policy and to nothing else (see step 3).

## 1. Copy src to a build folder and fill in overlay.ini

Copy the files in `src/` to a build folder of your own, outside the clone of this repository, and
fill in `overlay.ini` there. The webhook URLs are secrets; this way they never end up in a commit.

```powershell
$build = 'C:\Build\AutopilotOverlay'   # any folder outside the repository
New-Item -ItemType Directory -Path $build -Force | Out-Null
Copy-Item -Path .\src\* -Destination $build
```

Edit `overlay.ini` in the build folder (the README describes every setting):

- `TenantId`: your Microsoft Entra tenant ID (only needed for the Windows Hello check).
- `Name`: any name; it only appears in the log.
- `[Countdown]`: keep `TotalSeconds=1200` and `MinimumSeconds=120` to start with.
- `[Webhook]` / `[StagingWebhook]`: leave `PASTE_WEBHOOK_URL_HERE` if you do not use them.
- `[Text]`: translate the texts if your users do not read English. Save the file as UTF-8.
- `[Checks]`: one line per app or setting that must be on the device before the restart. Remove
  the example lines you do not need. Every remaining `<placeholder>` makes its check fail, and the
  overlay would then always run the full countdown.

## 2. Build the package

Download `IntuneWinAppUtil.exe` from the Microsoft Win32 Content Prep Tool repository,
[microsoft/Microsoft-Win32-Content-Prep-Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool),
and run it in the same PowerShell session as step 1 (or replace `$build` with the path):

```powershell
.\IntuneWinAppUtil.exe -c $build -s Install-AutopilotOverlay.ps1 -o C:\Build\out -q
```

`-c` is the build folder, `-s` the setup file in that folder, `-o` the output folder and `-q` quiet
mode. The result is `C:\Build\out\Install-AutopilotOverlay.intunewin`.

The build folder must contain exactly these files: `Install-AutopilotOverlay.ps1`,
`Uninstall-AutopilotOverlay.ps1`, `AutopilotOverlay.ps1`, `AutopilotOverlayWatchdog.ps1`,
`OverlayState.ps1`, `overlay.ini` and `AutopilotOverlayLauncher.vbs`.

## 3. Create the Win32 app

In the Intune admin center, go to **Apps** > **All Apps** > **Create**, select the platform
**Windows** and **Windows app (Win32)**, and upload the `.intunewin` file
([Microsoft Learn](https://learn.microsoft.com/intune/app-management/deployment/add-win32)). Set:

| Setting | Value |
|---|---|
| Install command | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-AutopilotOverlay.ps1` |
| Uninstall command | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Uninstall-AutopilotOverlay.ps1` |
| Install behavior | System |
| Operating system architecture | x64 and ARM64 (the installer and the uninstaller restart themselves in 64-bit PowerShell) |
| Minimum operating system | Windows 11 22H2, the oldest version that device preparation supports ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)) |
| Detection rule | Registry: key path `HKEY_LOCAL_MACHINE\SOFTWARE\AutopilotOverlay`, value name `Version`, detection method String comparison, operator Equals, value `1.0`, Associated with a 32-bit app on 64-bit clients **No** |
| Return codes | Keep the defaults. The installer and the uninstaller exit with 0 on success and 1 on failure |
| Assignment | Required, only to the device group of your device preparation policy |

**Do not assign the app to groups with devices that are already in use.** On a device that never had
the overlay, it appears at the next sign-in, blocks the screen for the full countdown and restarts
the device. Device preparation adds each new device to its device group; Intune requires the apps
of the policy to be assigned to that group
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-assign-apps-scripts)).
Devices stay members of that group afterwards unless you remove them, so keep the group for
device preparation only.

No device group or device preparation policy yet? Create the device group as described in
[FULL-CHAIN-SETUP.md](FULL-CHAIN-SETUP.md#1-groups) step 1 and the policy as in
[step 12](FULL-CHAIN-SETUP.md#12-device-preparation-policy) there, then assign the app (step 3) and
select it (step 4).

## 4. Select it in the device preparation policy

Only the apps and scripts selected in the device preparation policy are installed during OOBE;
other apps assigned to the device group install after the deployment
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). The
overlay has to be on the device before the first sign-in, so select the AutopilotOverlay app in
the policy's **Apps** list.

The apps you check in `[Checks]` do not have to be in that list: the overlay waits for them.
They do have to reach the device, so assign them to the same device group (or to the users).

## 5. Windows Hello for Business (optional)

Only if you start Windows Hello yourself after the restart (for example with
[trigger-whfb](https://github.com/AdytaNL/trigger-whfb)): switch off provisioning after sign-in
with a custom configuration profile, assigned to the same device group.

| Setting | Value |
|---|---|
| OMA-URI | `./Device/Vendor/MSFT/PassportForWork/<your-tenant-id>/Policies/DisablePostLogonProvisioning` |
| Data type | Boolean |
| Value | True |

Reference: [PassportForWork CSP](https://learn.microsoft.com/windows/client-management/mdm/passportforwork-csp).
Keep the `WHfBSuppressed` check in `overlay.ini`; it makes the overlay wait until this setting is on
the device. If you do not use this, remove the check.

## 6. Webhooks and the Staging category (optional)

- `[Webhook]`: the URL of a webhook (for example of an Azure Automation runbook) that receives
  `{"DeviceName","EntraDeviceId"}` once the essential setup is done.
- `[StagingWebhook]`: the webhook of the runbook from
  [intune-staging-category](https://github.com/AdytaNL/intune-staging-category). It receives
  `{"Action":"Clear","DeviceName","EntraDeviceId"}`. Give every app that may wait an assignment
  filter with the rule `(device.deviceCategory -eq "Staging")` in **Exclude** mode
  ([filter properties](https://learn.microsoft.com/intune/fundamentals/filters/ref-device-properties)).
  Do not give that filter to the apps in `[Checks]`.

Treat both URLs as secrets. They are on the device in `overlay.ini` until the cleanup removes it.

## 7. Test

Use a test device and a test device group before you assign the app to production.

1. Reset the test device and go through device preparation.
2. Sign in. Expected: the overlay, with the countdown from `TotalSeconds` and your texts.
3. After about a minute, end the `powershell.exe` process in Task Manager, or do a hard reset.
4. Sign in again. Expected: the overlay comes back and starts from the full countdown.
5. Let it run out, or let the checks pass. Expected: restart; after the next sign-in, no overlay.

   ![The overlay with 11 seconds left on the countdown](images/overlay-countdown-end.png)

   *The last seconds of the countdown. At 00:00 the overlay restarts the device.*

   ![The Windows "Restarting" screen](images/overlay-restarting.png)

   *The one restart. After it, the overlay does not come back.*

6. Optional: leave the device on battery for 10 minutes without input during the overlay; it
   should not go to sleep. `powercfg /requests` (as administrator) shows `powershell.exe` under
   DISPLAY and SYSTEM.
7. Check the logs (see the README). The overlay log should contain
   "Sleep and display-off blocked while the overlay runs" and "HKCU Active Setup entry removed".

## Updating

Intune detects the app on `HKLM\SOFTWARE\AutopilotOverlay` `Version` (a string). The public
version starts at `1.0`.

1. Change the scripts or `overlay.ini` in your build folder, and raise `$MarkerVersion` in
   `Install-AutopilotOverlay.ps1` there (for example to `1.1`).
2. Build the package again (step 2).
3. In the same Intune app, upload the new package and change the detection rule value to the new
   version. Or create a new app and set supersedence on the old one with **Uninstall previous
   version: No**.
4. Every device in the device group whose `Version` differs gets the new version, also devices
   that finished their setup long ago. That is safe: the installer keeps `state.json`, so on a
   finished device the overlay starts at the next sign-in, sees `completedUtc` and exits at once
   (nothing is shown); the cleanup removes the files again at the next startup.
   One exception: if the new `overlay.ini` has a webhook URL that a finished device never called,
   the watchdog calls it on that device at the next startup.

**Do not use supersedence with "Uninstall previous version: Yes" on devices that already have the
overlay.** The uninstall removes the Active Setup entry and both scheduled tasks. On a device that is
still in the middle of its setup, that takes away the watchdog, the cleanup and the overlay's start
at the next sign-in, and a webhook that is still open is never sent.

The uninstall keeps `state.json` and `completed.flag`, because trigger-whfb reads them to know that
the device has finished its setup.
