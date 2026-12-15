# Full chain setup

This guide sets up the whole zero-touch chain for Windows Autopilot device preparation, step by step.
It is written for an Intune administrator who knows device preparation (user-driven, Microsoft Entra
join), but not this code. Each step points to the setup of the repository that has the details:

| Part | Repository | What it adds |
|---|---|---|
| Registration | [autopilot-corporate-identifier-registration](https://github.com/AdytaNL/autopilot-corporate-identifier-registration) | The device adds itself as a corporate identifier |
| Naming authority | [intune-naming-authority](https://github.com/AdytaNL/intune-naming-authority) | A unique computer name, active after the restart |
| Staging category | [intune-staging-category](https://github.com/AdytaNL/intune-staging-category) | Apps that can wait are held back until the end of the deployment |
| TriggerWHfB | [trigger-whfb](https://github.com/AdytaNL/trigger-whfb) | Windows Hello for Business starts after the restart |
| AutopilotOverlay | [autopilot-overlay](https://github.com/AdytaNL/autopilot-overlay) | A full-screen status screen straight after OOBE, without a second sign-in; one restart at the end |

What runs in which phase is in the section "The full chain" of each README. In short: the three
platform scripts, the overlay and the apps that must be there before the first sign-in are
**selected** in the device preparation policy and run during OOBE. The apps the overlay waits for
are only **assigned** to the device group and arrive during the overlay. Apps that can wait get the
`Staging` filter and arrive after the overlay.

The examples use two apps besides the chain itself: Microsoft 365 Apps (Win32, ODT-based), selected
in the policy, and a browser such as Chrome Enterprise (MSI), which the overlay waits for. Replace
them with your own apps.

## Before you start

- **Licenses.** Every user who enrolls a device needs a license that includes Intune. Microsoft
  Learn: "When you use a Microsoft 365 subscription, you still need to assign licenses to users so
  they can enroll devices in Intune."
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/requirements))
- **Roles and tools.** Each setup lists what it needs under "Before you start": an Azure
  subscription, Owner (or Contributor + User Access Administrator), Privileged Role Administrator
  or Global Administrator for the Graph permissions, Intune Administrator, PowerShell 7, the Azure
  CLI and the module `Microsoft.Graph.Authentication`.
- **Packaging.** The Microsoft Win32 Content Prep Tool (`IntuneWinAppUtil.exe`) for every Win32
  app: [microsoft/Microsoft-Win32-Content-Prep-Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool).
- **Secrets.** Copy every script or file in which you fill in a URL, key or secret to a folder
  outside the clone of the repositories, and fill it in there. The function keys, the shared secret
  and the webhook URL never belong in source control.

## Order

The setups of the parts end with "assign it to the device group" and "select it in the device
preparation policy". This guide creates the groups first (step 1) and the policy last (step 12).
Assigning is done in step 9 and selecting in step 12, so you can skip these steps of the separate
setups until then:

| Part | Steps to leave for later |
|---|---|
| Registration | [SETUP 9](https://github.com/AdytaNL/autopilot-corporate-identifier-registration/blob/main/docs/SETUP.md#9-client-script-in-intune), items 3 and 4 |
| Naming authority | [SETUP 10](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md#10-client-script-in-intune), items 3 and 4 |
| Staging category | [SETUP 10](https://github.com/AdytaNL/intune-staging-category/blob/main/docs/SETUP.md#10-platform-script-in-intune), items 3 and 4 |
| AutopilotOverlay | [SETUP 3](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/SETUP.md#3-create-the-win32-app), the row Assignment, and [SETUP 4](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/SETUP.md#4-select-it-in-the-device-preparation-policy) |
| TriggerWHfB | [README, Install](https://github.com/AdytaNL/trigger-whfb/blob/main/README.md#install), items 2 and 3 |

The Azure parts come before the scripts, because the scripts need their URLs and keys. The overlay
comes after staging and TriggerWHfB, because `overlay.ini` needs the `Staging` webhook URL and the
marker of TriggerWHfB.

## 1. Groups

Microsoft Learn: [create the device group](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-device-group).

- **Device group.** Group type Security, membership type Assigned, "Microsoft Entra roles can be
  assigned to the group" No. Owner: the service principal **Intune Provisioning Client**, AppId
  `f1346770-5b25-470b-88bd-d5744ab7952c` (in some tenants it is shown as **Intune Autopilot
  ConfidentialClient**). If it is not in the list of owners, add it as described in the section
  "Adding the Intune Provisioning Client service principal" on the same Learn page
  (`New-MgServicePrincipal -AppID f1346770-5b25-470b-88bd-d5744ab7952c`; a 409 answer means it
  already exists). Keep this group for device preparation only: devices stay members afterwards,
  and the overlay must not reach devices that are already in use
  ([overlay SETUP 3](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/SETUP.md#3-create-the-win32-app)).
- **User group** with the users who enroll devices. Each of them needs a license with Intune (see
  [Before you start](#before-you-start)).

## 2. Registration (Azure)

[Registration SETUP](https://github.com/AdytaNL/autopilot-corporate-identifier-registration/blob/main/docs/SETUP.md):

- **Option A**, the deploy script, with `-AssignToGroupName '<device group>'`: it creates or reuses
  the Azure resources, checks that the function rejects a wrongly signed request, uploads the
  filled-in client script to Intune and assigns it to the device group. Running it again is safe;
  without `-RotateSecret` it keeps the current secret. Without `-AssignToGroupName` it leaves the filled-in client script in
  `%USERPROFILE%\AutopilotRegistration` for you to upload in step 8.
- **Option B**, by hand: steps 1 to 8.

Result: the function passes its test (SETUP step 8; after Option A, SETUP shows how to read the key
and the secret back for it), and you have the function URL, the function key and the shared secret,
or a platform script in Intune that already contains them.

## 3. Naming authority (Azure)

[Naming SETUP](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md):

- **Option A**, the deploy script `deploy/Deploy-NamingAuthority.ps1`, with `-Organization <code>`
  and `-AssignToGroupName '<device group>'`: it does the steps of SETUP 1 to 9, tests the function
  (a request with an invalid organization code must return 400, a request for an unknown device 503
  `DeviceNotInIntune`), uploads the filled-in client script to Intune and assigns it to the device
  group. Running it again is safe. Without `-AssignToGroupName` it leaves the filled-in client
  script in `%USERPROFILE%\NamingAuthority` for you to upload in step 8.
- **Option B**, by hand: steps 1 to 9.

In a tenant without an enrolled device, the test in
[step 9](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md#9-test-without-a-device)
answers HTTP 503 `DeviceNotInIntune`. That is the expected answer: the function has read its register
and listed the devices in Intune, and has written nothing.

Result: the function URL and the function key for `Set-ComputerName.ps1`, or a platform script in
Intune that already contains them.

## 4. Staging category (Azure and Intune)

[Staging SETUP](https://github.com/AdytaNL/intune-staging-category/blob/main/docs/SETUP.md), steps 1 to 9:
the resource provider, the device category `Staging`, the assignment filter, the Automation account,
its Graph permission, the runtime environment with Az 15.4.0 and the runbook, the webhook and the
schedule.

- **Option A**, the deploy script `deploy/Deploy-StagingCategory.ps1`, with
  `-AssignToGroupName '<device group>'`: it does these steps except step 4, starts the runbook once
  as a test, uploads the filled-in client script to Intune and assigns it to the device group. It
  writes `overlay-StagingWebhook.ini` with the `[StagingWebhook]` section for step 7 to
  `%USERPROFILE%\StagingCategory`. The webhook URL cannot be read back from Azure later
  ([Microsoft Learn](https://learn.microsoft.com/azure/automation/automation-webhooks)), so keep that
  file, outside source control; a second run needs the URL with `-WebhookUrl`, or makes a new
  webhook with `-RotateWebhook`. Without `-AssignToGroupName` the filled-in client script stays in
  the same folder for you to upload in step 8.
- **Option B**, by hand: steps 1 to 9.

[Step 4](https://github.com/AdytaNL/intune-staging-category/blob/main/docs/SETUP.md#4-use-the-filter-on-the-apps-that-can-wait)
(the filter on the apps that can wait) only applies to apps that may arrive after the overlay. In
this guide no app gets the filter: Microsoft 365 Apps is selected in the policy, and the overlay
waits for the browser and TriggerWHfB. Add the filter later to apps that can wait.

Result: the webhook URL, for `Invoke-SetStaging.ps1` (step 8) and for `[StagingWebhook]` in
`overlay.ini` (step 7).

## 5. Apps for the deployment

**Why the apps selected in the policy are Win32 apps.** The policy can select line-of-business
(LOB), Win32, Microsoft Store, Microsoft 365 and Enterprise App Catalog apps. Microsoft Learn: "While
we always recommend Win32 applications, mixing applications in Windows Autopilot deployments might
result in errors."
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/faq)). The overlay is a
Win32 app, so the other apps selected in the policy are Win32 apps as well. LOB and Microsoft 365
apps selected in the policy are installed before the scripts, Win32 apps after them
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
An app that is only assigned, not selected, installs after the deployment, so it can be any app
type.

Apps selected in the policy install while no user is signed in. Microsoft Learn: they "should be
configured to install in the System context"
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-assign-apps-scripts)).

- **Microsoft 365 Apps (Win32, ODT-based).** A Win32 app whose install script downloads the Office
  Deployment Tool and installs with your configuration XML. Install behavior System. Let the script
  write a marker at the very end, only after a verified installation, for example
  `HKLM\SOFTWARE\<YourCompany>\Scripts\Office365` = 1 (DWORD), and use it as the detection rule:
  registry, key path `HKEY_LOCAL_MACHINE\SOFTWARE\<YourCompany>\Scripts`, value name `Office365`,
  Integer comparison, Equals, `1`, Associated with a 32-bit app on 64-bit clients **No**.
- **A browser such as Chrome Enterprise (MSI).** The overlay waits for it, so it is assigned and not
  selected. As a line-of-business app: Apps > All Apps > Create, platform Windows, Line-of-business
  app, and upload the MSI
  ([Microsoft Learn](https://learn.microsoft.com/intune/app-management/deployment/add-lob-windows)).
  When the app offers an install context, choose device context.

## 6. TriggerWHfB (Win32 app)

[trigger-whfb README, Install](https://github.com/AdytaNL/trigger-whfb/blob/main/README.md#install), item 1:
package the four files, install and uninstall commands, install behavior System, detection rule
`HKEY_LOCAL_MACHINE\SOFTWARE\TriggerWHfB`, value `Version`, String, Equals `1.0`, Associated with a
32-bit app on 64-bit clients No.

## 7. AutopilotOverlay (Win32 app)

[Overlay SETUP](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/SETUP.md), steps 1 to 3
(without the row Assignment). In your copy of `overlay.ini`:

- `[Variables]`: `TenantId=` your Microsoft Entra tenant ID. Without it, the check `WHfBSuppressed`
  never passes and the overlay always runs the full countdown.
- `[Client]`: `Name=` any name; it only appears in the log.
- `[Checks]`: the apps that arrive during the overlay, and the Windows Hello setting. Remove every
  other example line, because a line with a `<placeholder>` never passes:

```ini
TriggerWHfB=registry:HKLM\SOFTWARE\TriggerWHfB\Installed|1
Chrome=file:C:\Program Files\Google\Chrome\Application\chrome.exe
WHfBSuppressed=registry:HKLM\SOFTWARE\Microsoft\Policies\PassportForWork\$TenantId\Device\Policies\DisablePostLogonProvisioning|1
```

- `[StagingWebhook]`: `Url=` the webhook URL from step 4 (after Option A, the section in
  `overlay-StagingWebhook.ini`).
- `[Webhook]`: leave `PASTE_WEBHOOK_URL_HERE` if you do not use it.

## 8. The three platform scripts

Skip a script that a deploy script (Option A, with `-AssignToGroupName`) has already uploaded.
Copy each other script, fill in its Settings block and upload it: Intune admin center > **Devices** >
**Windows** > **Scripts and remediations** > **Platform scripts** > **Add** > **Windows 10 and later**.

| Script | Settings to fill in | Setup |
|---|---|---|
| `client/Register-CorporateIdentifier.ps1` | `$FunctionUrl`, `$FunctionKey`, `$SharedSecret` | [Registration SETUP 9](https://github.com/AdytaNL/autopilot-corporate-identifier-registration/blob/main/docs/SETUP.md#9-client-script-in-intune) |
| `client/Set-ComputerName.ps1` | `$Organization` (your organization code, for example `ABCD`), `$NamingAuthorityUrl`, `$FunctionKey` | [Naming SETUP 10](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md#10-client-script-in-intune) |
| `client/Invoke-SetStaging.ps1` | `$WebhookUrlStaging` | [Staging SETUP 10](https://github.com/AdytaNL/intune-staging-category/blob/main/docs/SETUP.md#10-platform-script-in-intune) |

Each script stops with an error while a placeholder is left. For all three:

- Run this script using the logged on credentials: **No** (runs as SYSTEM)
- Enforce script signature check: **No**
- Run script in 64-bit PowerShell host: **Yes**

## 9. Assign to the device group

For applications to install and scripts to run during the deployment, "they must be assigned to the
device group"
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-assign-apps-scripts)).

- **Apps**, Required, to the device group: Microsoft 365 Apps, AutopilotOverlay, the browser and
  TriggerWHfB. The browser and TriggerWHfB **without** the `Staging` filter: the overlay waits for
  them, and with the filter they would only arrive after `Clear`.
- **Platform scripts**: assign the three scripts to the device group. A deploy script run with
  `-AssignToGroupName` has already done this for its script. Platform scripts have no Required or
  Available intent.
- **Apps that can wait** (optional): Required, with the `Staging` filter in Exclude mode
  ([staging SETUP 4](https://github.com/AdytaNL/intune-staging-category/blob/main/docs/SETUP.md#4-use-the-filter-on-the-apps-that-can-wait)).

## 10. Windows Hello for Business

[Overlay SETUP 5](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/SETUP.md#5-windows-hello-for-business-optional)
and [trigger-whfb README, Requirements](https://github.com/AdytaNL/trigger-whfb/blob/main/README.md#requirements):

- A custom (OMA-URI) configuration profile, assigned to the device group:
  `./Device/Vendor/MSFT/PassportForWork/<your-tenant-id>/Policies/DisablePostLogonProvisioning`,
  Boolean, `True`.
- A policy that turns Windows Hello for Business on for the users, for example an Account
  Protection policy.
- Set the tenant-wide setting under **Devices** > **Enrollment** > **Windows** > **Windows Hello
  for Business** ("Configure Windows Hello for Business") to **Disabled**
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-security/identity-protection/configure-tenant-wide-policy)).
  With **Not configured**, Intune does not control Windows Hello during enrollment ("Any existing
  Windows Hello for Business settings on Windows devices don't change"), and Windows can start the
  Windows Hello setup at the first sign-in, before the setting above has arrived. With **Disabled**,
  the enrollment policy does not start it; the policy for the users and TriggerWHfB turn it on after
  the restart. Learn lists that policy as the way to manage Windows Hello "on discrete groups of
  devices" after enrollment.

Device preparation does not wait for policies: "The policies might be applied either during the
deployment or after the deployment finishes."
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). The check
`WHfBSuppressed` makes sure the setting is on the device before the overlay restarts it, not before
the first sign-in. If Windows Hello starts at the first sign-in on your test device, the setting had
not arrived yet at that moment; compare with the tenant-wide setting.

## 11. Allow enrollment and join

- **MDM user scope.** Microsoft Entra ID > Mobility (MDM and WIP) > Microsoft Intune > **MDM user
  scope**: **Some** with the user group, or **All**
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-automatic-enrollment)).
- **Join.** Microsoft Entra ID > Devices > Device settings > **Users may join devices to Microsoft
  Entra**: **All**, or **Selected** with the user group
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-allow-users-to-join)).
- **Local administrator settings** on the same Device settings page: see the known issue in step 12.
- **Personal device enrollment.** Intune > Devices > Enrollment > Device platform restriction, Windows:
  **Personally owned devices: Allow**. The registration script runs after enrollment, and "Windows
  corporate identifiers only apply at enrollment time"
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).
  With personal devices blocked, a device that isn't in the list yet can't enroll
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). To keep
  personal devices away from company data, use policies instead: a compliance policy and a
  Conditional Access policy that requires a compliant device, with a short grace period under
  actions for noncompliance
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-security/compliance/configure-noncompliance-actions)).
  To keep personal enrollment blocked, run the registration client before sign-in instead, from
  an answer file in the specialize pass of Windows Setup: see
  [When the identifier is used](https://github.com/AdytaNL/autopilot-corporate-identifier-registration#when-the-identifier-is-used).

## 12. Device preparation policy

Intune admin center > **Devices** > **Windows** > **Enrollment** > **Windows Autopilot device
preparation: Device preparation policies** > **Create** > **User Driven**
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-autopilot-policy)).

- **Device group:** the device group from step 1.
- **Deployment mode** User-driven, **Deployment type** Single user, **Join type** Microsoft Entra
  joined, **User account type** Administrator.
  With **Administrator**, the Microsoft Entra **Local administrator settings** can stay on **None**
  or **Selected**, for example when you manage local administrator passwords with Windows LAPS.
  Known issue: with **Standard User** and that Entra setting on **Selected** or **None**,
  "provisioning gets skipped"
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/known-issues)).
  Standard User only works with **All** in Microsoft Entra.
  With Administrator, take the local administrator rights away afterwards with separate policies,
  outside this chain. A setup that works in practice, all assigned to all devices:
  - a settings catalog profile **Local Policies Security Options**: *Accounts Enable Administrator
    Account Status* Enable, and *Accounts Rename Administrator Account* set to a name of your own;
  - a **Windows LAPS** profile: *Backup Directory* Microsoft Entra ID only, *Password Age Days* 7,
    *Password Complexity* large letters + small letters + numbers + special characters (improved
    readability), *Password Length* 14, *Post Authentication Reset Delay* 0;
  - a local group membership policy that removes the users from the local Administrators group.
- **Minutes allowed before showing installation error** (15 to 720) applies to the whole
  deployment. In the worst case the three platform scripts take about 46 minutes together: naming
  about 22 minutes
  ([naming SETUP 10](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md#10-client-script-in-intune)),
  registration about 22 minutes
  ([registration SETUP 9](https://github.com/AdytaNL/autopilot-corporate-identifier-registration/blob/main/docs/SETUP.md#9-client-script-in-intune))
  and staging 1.5 minutes. Add the time of the selected apps, Microsoft 365 Apps first of all; 120
  minutes leaves room for both.
- **Custom error message:** optional, for example who to call.
- **Allow users to skip setup after multiple attempts:** with **No** the failure page only offers
  **Retry**; with **Yes** it also offers **Continue anyway**, which lets the deployment fail, signs
  the user in and goes to the desktop. Without the overlay installed, that desktop has no overlay.
- **Show link to diagnostics:** your choice.
- **Allowed Applications** (up to 25): Microsoft 365 Apps and AutopilotOverlay.
- **Allowed Scripts** (up to 10): the registration, naming and staging scripts. Your own setup
  scripts can be added next to them; they are not part of the chain. Examples: a script that hides
  the privacy screens of the out-of-box experience (registry values under
  `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE`, such as `DisablePrivacyExperience`), or a
  script that removes preinstalled apps. Assign them to the device group from step 1, like the
  chain scripts.
- **Assignments:** the user group from step 1.

Do not select the browser and TriggerWHfB: the overlay waits for them during the first sign-in.

A failed selected script fails the whole deployment: "If a PowerShell script fails, then the
deployment fails at this point."
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
The registration and naming scripts exit with 1 when their function cannot be reached; the staging
script continues without `Staging` when its webhook cannot be reached. Test each Azure part (steps 2
to 4) before you select its script.

## 13. Test device

- **Windows:** Windows 11 Pro, Pro Education, Pro for Workstations, Enterprise, Education or
  Enterprise LTSC; version 24H2 or later, or 22H2/23H2 with KB5035942 or later
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/requirements)).
- **Not registered as a Windows Autopilot device.** "If the device isn't associated with the
  tenant, the Windows Autopilot profile takes precedence."
  ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). Deregister
  a test device that is registered.
- **A virtual machine works:** for example Hyper-V Generation 2 with Secure Boot and a virtual TPM,
  which Windows 11 requires.

## 14. What you should see

| Phase | Expected | Where to check |
|---|---|---|
| **1. OOBE** | The device preparation progress page; the deployment succeeds within the minutes allowed | Registration: the device under Devices > Enrollment > Corporate device identifiers ([check](https://github.com/AdytaNL/autopilot-corporate-identifier-registration/blob/main/docs/SETUP.md#check-that-it-works)). Naming: `Set-ComputerName.log`, a claim in `DeviceNameClaims` ([step 11](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md#11-on-a-device)). Staging: category `Staging` on the Intune device ([check](https://github.com/AdytaNL/intune-staging-category/blob/main/docs/SETUP.md#check-that-it-works)). Logs in `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs` |
| **2. First sign-in** | The overlay covers the screen with the countdown; the browser and TriggerWHfB arrive and their checks pass. Windows Hello does not start yet | The overlay log `%LOCALAPPDATA%\Microsoft\IntuneManagementExtension\Logs\AutopilotOverlay.log` ("Still waiting for", "Passed") |
| **3. All checks green** (or, as a fallback, the countdown reaches `MinimumSeconds`) | The overlay sends `Clear`, the category `Staging` is empty again, and the device restarts once | `C:\ProgramData\AutopilotOverlay\state.json` (`completedUtc`, `stagingClearedUtc`), the runbook job output, the Intune device |
| **4. After the restart** | The new computer name is active; TriggerWHfB starts the Windows Hello setup once the user has a PRT (or after at most 60 seconds); the overlay has removed itself | `TriggerWHfB.log`, the overlay folder without scripts, no overlay scheduled tasks |

To see a failure the way a user sees it, stop the naming Function App and deploy again: the naming
script exits with 1, and the deployment fails with the failure page described in
[naming SETUP 10](https://github.com/AdytaNL/intune-naming-authority/blob/main/docs/SETUP.md#10-client-script-in-intune).
A device that is deployed again keeps its name: the naming authority finds its claim under the serial
number.
