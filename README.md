# Chrome Auto-Launcher

A single PowerShell script (`Start-ChromeLauncher.ps1`) that automatically opens
Google Chrome at a web address you choose, every time Windows starts or you sign in.
You configure everything — the address and *when* it opens — from a simple console
menu. No editing of files or Task Scheduler by hand.

---

## How to start it

From PowerShell, in the script's folder:

```powershell
cd C:\Users\Devision-Codery\PowerShell_Scripts
.\Start-ChromeLauncher.ps1
```

- **First run** → a short **setup wizard** asks you for the trigger mode and the URL,
  runs a test, and registers the auto-start.
- **Every run after that** → the script opens straight into the **menu**, where you can
  change the URL, switch the trigger mode, re-test, or turn auto-start on/off.

> If you get an execution-policy error, start it with:
> `powershell -ExecutionPolicy Bypass -File .\Start-ChromeLauncher.ps1`
>
> Registering (or removing) the scheduled task needs administrator rights — the script
> will automatically prompt for elevation **only** for that step.

---

## What it does (in detail)

The script lets you set up Chrome to open by itself at a fixed web page, and keeps that
setting changeable forever after. It has two faces:

1. **An interactive console** you run yourself to configure things.
2. **A silent background launcher** that Windows runs for you at the chosen moment.

### Trigger modes

You choose *when* Chrome opens:

| Mode | When it fires | Notes |
|------|---------------|-------|
| **Startup** | At machine boot | The task runs early, before an interactive desktop exists, so the Chrome *window* only becomes visible after you log on. |
| **Wakeup**  | Resume from sleep, **and** workstation unlock, **and** logon | Recommended. Covers every "I'm back at my PC" scenario, not just a fresh sign-in. |

> **Important — "Wakeup" is not the same as a screen timeout.** It fires on a genuine
> resume from sleep/hibernate, on unlocking the lock screen, or on a fresh logon. If the
> PC merely turned its **monitor** off (display timeout) without sleeping, Windows emits
> no wake event, so nothing fires. Wakeup is built from three Task Scheduler triggers:
> a logon trigger, a session-unlock trigger (`SessionUnlock`), and an event trigger on
> `Microsoft-Windows-Power-Troubleshooter` event ID 1 (system resumed from sleep).

### The configuration UI

- **First-time setup wizard** — runs only when the script has never been configured.
  It detects Chrome, asks for the mode and the URL, tests the launch, and registers
  auto-start.
- **Menu** — runs on every subsequent launch. Options:
  1. Set trigger mode (Startup / Wakeup)
  2. Set Chrome URL
  3. Run a launch test now
  4. Enable / Disable auto-start
  5. Refresh status
  6. Exit

### The test case

Whenever you change the mode or the URL, the script **actually opens Chrome** at the new
address, checks that a Chrome process is running, and then asks you to confirm it looks
right. **Your Y/N answer is the final authority** — the change is **only saved and
applied if you confirm**, otherwise it is discarded. This guarantees you never register
a broken configuration.

> **Note on the process check:** when Chrome is already running, the new `chrome.exe`
> you launch simply hands the URL to the existing browser and exits within a moment, so
> the launched process itself is not a reliable "did it work" signal. The script
> therefore also looks for *any* running Chrome process, and falls back entirely to your
> visual confirmation if it can't detect one (Chrome may still have opened the tab).

### What gets created

- **`chrome-launcher.config.json`** — sits next to the script, stores your settings
  (`TriggerMode`, `Url`, `ChromePath`).
- **A Windows Scheduled Task named `ChromeAutoLauncher`** — this is what Windows runs at
  the chosen trigger. Its action is the same script invoked with `-Launch`, which opens
  Chrome at the saved URL and then pops open a terminal window with the config menu, so
  you can immediately change settings if you want.

---

## The logic / how it works internally

### Dual-mode entry point

The script decides what to do from its parameters:

| Invocation | Behavior |
|------------|----------|
| `-Launch` | **Headless mode** used by the scheduled task. Reads the config, opens Chrome at the saved URL, then opens a new terminal window running this script interactively (so the config menu pops up), then exits. |
| `-RegisterMode <Startup\|Logon>` / `-UnregisterOnly` | **Internal helper modes** — the script re-launches *itself* elevated with these flags to (un)register the scheduled task, because that step needs admin rights while the menu does not. |
| *(no arguments)* | **Interactive mode** — see below. |

### First-run vs returning-run detection

In interactive mode the script calls `Test-IsConfigured`, which is `true` only when
**both**:

- the config file holds a **valid URL** (`Test-Url`), and
- the **`ChromeAutoLauncher` scheduled task exists** (`Get-ScheduledTaskSafe`).

- Not configured → `Invoke-SetupWizard` (the first-time flow).
- Configured → `Invoke-Menu` (the changeable, "as usual" state).

This is what makes the requirement *"run once to set up, then later runs open a menu"*
work — the presence of a complete config + registered task is the signal that setup is
already done.

### Chrome discovery (`Get-ChromePath`)

Finds `chrome.exe` without hard-coding a path, by probing in order:

1. The `App Paths\chrome.exe` registry key (the authoritative install location).
2. `%ProgramFiles%`, `%ProgramFiles(x86)%`, and `%LOCALAPPDATA%` Chrome locations.

The first one that exists is cached into the config.

### URL validation (`Test-Url`)

Uses `[uri]::TryCreate` and only accepts absolute URLs with an `http`, `https`, or
`chrome` scheme. Junk strings, relative paths, and other protocols are rejected before
anything is launched.

### Apply-change pipeline (`Save-AndApply`)

Every configuration change funnels through one helper so the behavior is consistent:

```
change requested
      │
      ▼
 Invoke-LaunchTest   ── opens Chrome, waits, checks a chrome process exists, asks Y/N
      │
   confirmed? ──no──▶ discard the change, keep the old config
      │ yes
      ▼
 Save-Config  ──▶  Register-Autostart   (write JSON, then create/update the task)
```

### Scheduled task management

- `Register-Autostart` builds the task with `New-ScheduledTaskAction` (running
  `powershell.exe ... -File <script> -Launch`), an interactive principal at `Limited`
  run level, and registers it with `-Force` so re-configuring simply overwrites the old
  task. The trigger depends on the mode:
  - **Startup** → `New-ScheduledTaskTrigger -AtStartup`.
  - **Wakeup** → `New-WakeupTriggerSet`, an array of three triggers: a logon trigger
    (`New-ScheduledTaskTrigger -AtLogOn`), plus two that `New-ScheduledTaskTrigger`
    can't express and are therefore built as raw CIM instances —
    `MSFT_TaskSessionStateChangeTrigger` (`StateChange = 8`, workstation unlock) and
    `MSFT_TaskEventTrigger` subscribed to `Power-Troubleshooter` event ID 1 (resume from
    sleep). The unlock/resume triggers carry a short `Delay` so networking is up before
    Chrome launches.
- If the current session is not elevated, it transparently re-launches the script with
  `-Verb RunAs` and the `-RegisterMode` flag to do just the registration.
- `Unregister-Autostart` removes the task the same way (elevating with `-UnregisterOnly`
  if needed).

### Safety / robustness

- `Get-ScheduledTaskSafe` wraps `Get-ScheduledTask` so a missing task returns `null`
  instead of throwing.
- An unreadable config file falls back to sane defaults with a warning.
- Headless `-Launch` mode swallows errors silently (there is no console to report to)
  and does nothing if the URL or Chrome path is invalid.

---

## Checking status / is it running?

**Easiest:** run the script and choose menu option **5) Refresh status** — it shows the
mode, URL, and whether auto-start is `ENABLED` or `disabled`.

Or check directly from PowerShell:

**Is the scheduled task registered (auto-start set up)?**
```powershell
Get-ScheduledTask -TaskName 'ChromeAutoLauncher'
```
Shows the task and its `State` if it exists, or an error if it was never registered.

**What trigger is it using (Startup vs Logon)?**
```powershell
(Get-ScheduledTask -TaskName 'ChromeAutoLauncher').Triggers
```

**When did it last run, and did it succeed?**
```powershell
Get-ScheduledTaskInfo -TaskName 'ChromeAutoLauncher'
```

**Is Chrome itself currently running?**
```powershell
Get-Process -Name chrome -ErrorAction SilentlyContinue
```
Returns the Chrome processes if any are running, nothing if not. (This is the same check
the launch test uses internally.)

---

## Files

| File | Purpose |
|------|---------|
| `Start-ChromeLauncher.ps1` | The program (config console + headless launcher). |
| `chrome-launcher.config.json` | Auto-created settings file. Safe to delete — doing so resets the script to first-run setup. |
| `README.md` | This document. |
