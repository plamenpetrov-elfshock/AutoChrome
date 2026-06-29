<#
.SYNOPSIS
    Chrome Auto-Launcher - opens Chrome to a configured URL at Windows
    startup (boot) or at logon, configurable from an interactive console.

.DESCRIPTION
    Dual-mode script:
      * With -Launch  : headless mode used by the scheduled task. Reads the
                        saved config, opens Chrome at the configured URL, and
                        then opens a new terminal window running this script
                        interactively so the config menu is shown.
      * Without args  : interactive console.
                          - First run (not yet configured) -> setup wizard.
                          - Later runs                     -> menu state.

    When the trigger mode or URL is changed, a test case runs: Chrome is
    launched for real at the URL and the user confirms it looks right before
    the config is saved and the auto-start task is (re)registered.

.NOTES
    Mechanism : Windows Task Scheduler (task name 'ChromeAutoLauncher').
    Trigger   : Startup = at boot ;
                Wakeup  = resume-from-sleep + workstation unlock + logon.
#>

param(
    [switch]$Launch,                                       # set by the scheduled task - opens Chrome and exits
    [ValidateSet('Startup', 'Logon')][string]$RegisterMode, # internal: elevated re-launch to register the task
    [switch]$UnregisterOnly                                 # internal: elevated re-launch to remove the task
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants / paths
# ---------------------------------------------------------------------------
$ScriptPath = $MyInvocation.MyCommand.Path
$ScriptDir  = Split-Path -Parent $ScriptPath
$ConfigPath = Join-Path $ScriptDir 'chrome-launcher.config.json'
$TaskName   = 'ChromeAutoLauncher'

# ---------------------------------------------------------------------------
# Chrome discovery
# ---------------------------------------------------------------------------
function Get-ChromePath {
    # 1) App Paths registry entry (authoritative install location)
    $regKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe'
    try {
        $regVal = (Get-ItemProperty -Path $regKey -ErrorAction Stop).'(default)'
        if ($regVal -and (Test-Path $regVal)) { return $regVal }
    } catch { }

    # 2) Common filesystem locations
    $candidates = @(
        (Join-Path $env:ProgramFiles        'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA        'Google\Chrome\Application\chrome.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Config load / save
# ---------------------------------------------------------------------------
function Get-Config {
    $defaults = [ordered]@{
        TriggerMode = 'Logon'          # 'Startup' | 'Logon'
        Url         = ''
        ChromePath  = (Get-ChromePath)
    }
    if (Test-Path $ConfigPath) {
        try {
            $loaded = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
            foreach ($key in @('TriggerMode', 'Url', 'ChromePath')) {
                if ($null -ne $loaded.$key -and $loaded.$key -ne '') {
                    $defaults[$key] = $loaded.$key
                }
            }
        } catch {
            Write-Warning "Config file was unreadable; using defaults. ($_)"
        }
    }
    # Always make sure we have a Chrome path if one can be found.
    if (-not $defaults['ChromePath']) { $defaults['ChromePath'] = (Get-ChromePath) }
    return [pscustomobject]$defaults
}

function Save-Config {
    param([Parameter(Mandatory)] $Config)
    $Config | ConvertTo-Json -Depth 4 | Set-Content -Path $ConfigPath -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------
function Test-Url {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    $uri = $null
    if (-not [uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$uri)) {
        return $false
    }
    return @('http', 'https', 'chrome') -contains $uri.Scheme
}

# ---------------------------------------------------------------------------
# Launch
# ---------------------------------------------------------------------------
function Open-Chrome {
    # Opens Chrome at the given URL. Returns the process object (or $null).
    param(
        [Parameter(Mandatory)][string]$ChromePath,
        [Parameter(Mandatory)][string]$Url
    )
    if (-not (Test-Path $ChromePath)) {
        throw "Chrome executable not found at: $ChromePath"
    }
    return Start-Process -FilePath $ChromePath -ArgumentList $Url -PassThru
}

function Open-ConfigTerminal {
    # Opens a NEW, visible PowerShell window running this script interactively
    # (without -Launch), so the configuration menu is shown to the user.
    # Used at startup/logon right after Chrome is opened.
    Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$ScriptPath`""
    ) | Out-Null
}

function Invoke-LaunchTest {
    # The test case. Launches Chrome for real and asks the user to confirm.
    param(
        [Parameter(Mandatory)][string]$ChromePath,
        [Parameter(Mandatory)][string]$Url
    )
    Write-Host ""
    Write-Host "Running launch test -> opening Chrome at: $Url" -ForegroundColor Cyan
    try {
        $proc = Open-Chrome -ChromePath $ChromePath -Url $Url
    } catch {
        Write-Host "  Launch FAILED: $_" -ForegroundColor Red
        return $false
    }

    Start-Sleep -Seconds 2

    # Chrome's launcher process usually hands the URL to an existing/background
    # browser process and then exits within a moment, so $proc.HasExited is NOT
    # a reliable "did it work" signal. Confirm instead that *some* chrome
    # process is running, then let the user be the final judge.
    if ($proc -and -not $proc.HasExited) {
        Write-Host "  Chrome launched (PID $($proc.Id))." -ForegroundColor Green
    } elseif (Get-Process -Name 'chrome' -ErrorAction SilentlyContinue) {
        Write-Host "  Chrome is running." -ForegroundColor Green
    } else {
        Write-Host "  Could not detect a running Chrome process (it may still have opened)." -ForegroundColor Yellow
    }

    $answer = Read-Host "  Did Chrome open to '$Url' correctly? (Y/N)"
    return ($answer -match '^(y|yes)$')
}

# ---------------------------------------------------------------------------
# Scheduled task (auto-start) management
# ---------------------------------------------------------------------------
function Test-IsElevated {
    $id  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr  = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-WakeupTriggerSet {
    # Builds the 'Wakeup' trigger set so Chrome opens whenever you come back to
    # the PC. New-ScheduledTaskTrigger can only express logon, so the resume and
    # unlock triggers are built as raw CIM instances.
    #   1) Logon                  - a fresh sign-in.
    #   2) Workstation unlock     - you unlock the lock screen (already signed in).
    #   3) Resume from sleep      - PC wakes from real sleep/hibernate
    #                               (System log, Power-Troubleshooter, EventID 1).
    $ns = 'ROOT\Microsoft\Windows\TaskScheduler'
    $triggers = @()

    # 1) Logon
    $triggers += New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME

    # 2) Workstation unlock (session state change; SessionUnlock = 8)
    $sscClass = Get-CimClass -Namespace $ns -ClassName MSFT_TaskSessionStateChangeTrigger
    $triggers += New-CimInstance -CimClass $sscClass -ClientOnly -Property @{
        Enabled     = $true
        StateChange = [uint32]8
        Delay       = 'PT3S'
        UserId      = "$env:USERDOMAIN\$env:USERNAME"
    }

    # 3) Resume from sleep / hibernate (Power-Troubleshooter event ID 1)
    $evtClass = Get-CimClass -Namespace $ns -ClassName MSFT_TaskEventTrigger
    $sub = "<QueryList><Query Id='0' Path='System'><Select Path='System'>" +
           "*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and (EventID=1)]]" +
           "</Select></Query></QueryList>"
    $triggers += New-CimInstance -CimClass $evtClass -ClientOnly -Property @{
        Enabled      = $true
        Delay        = 'PT5S'
        Subscription = $sub
    }

    return $triggers
}

function Register-Autostart {
    param(
        [Parameter(Mandatory)][ValidateSet('Startup', 'Logon')][string]$TriggerMode
    )

    # Task registration may require elevation; re-launch elevated just for this.
    if (-not (Test-IsElevated)) {
        Write-Host "Registering the scheduled task requires administrator rights." -ForegroundColor Yellow
        Write-Host "Re-launching elevated to register '$TaskName'..." -ForegroundColor Yellow
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$ScriptPath`"",
            '-RegisterMode', $TriggerMode
        ) | Out-Null
        Write-Host "Auto-start registered (mode = $TriggerMode)." -ForegroundColor Green
        return
    }

    $psArgs = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`" -Launch"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $psArgs

    if ($TriggerMode -eq 'Startup') {
        $trigger = New-ScheduledTaskTrigger -AtStartup
    } else {
        $trigger = New-WakeupTriggerSet   # logon + unlock + resume-from-sleep
    }

    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME `
        -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -StartWhenAvailable

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null

    Write-Host "Auto-start registered (mode = $TriggerMode)." -ForegroundColor Green
}

function Unregister-Autostart {
    if (Get-ScheduledTaskSafe) {
        if (-not (Test-IsElevated)) {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$ScriptPath`"",
                '-UnregisterOnly'
            ) | Out-Null
            return
        }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Auto-start disabled." -ForegroundColor Green
    } else {
        Write-Host "No auto-start task was registered." -ForegroundColor Yellow
    }
}

function Get-ScheduledTaskSafe {
    try { return Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop }
    catch { return $null }
}

# ---------------------------------------------------------------------------
# Configured-state detection
# ---------------------------------------------------------------------------
function Test-IsConfigured {
    param([Parameter(Mandatory)] $Config)
    return ((Test-Url $Config.Url) -and ($null -ne (Get-ScheduledTaskSafe)))
}

# ---------------------------------------------------------------------------
# Interactive prompts
# ---------------------------------------------------------------------------
function Read-TriggerMode {
    param([string]$Current)
    Write-Host ""
    Write-Host "Choose trigger mode:"
    Write-Host "  1) Startup  - run at boot (window becomes visible only after you log on)"
    Write-Host "  2) Wakeup   - run on resume-from-sleep, unlock, AND logon  (recommended)"
    while ($true) {
        $sel = Read-Host "Selection [current: $Current]"
        switch ($sel) {
            '1'     { return 'Startup' }
            '2'     { return 'Logon' }
            ''      { return $Current }   # keep current
            default { Write-Host "  Enter 1 or 2." -ForegroundColor Yellow }
        }
    }
}

function Read-ChromeUrl {
    param([string]$Current)
    while ($true) {
        $prompt = if ($Current) { "Enter Chrome URL [current: $Current]" } else { "Enter Chrome URL" }
        $url = Read-Host $prompt
        if ([string]::IsNullOrWhiteSpace($url) -and $Current) { return $Current }
        if (Test-Url $url) { return $url }
        Write-Host "  Invalid URL. Use http://, https://, or chrome:// ." -ForegroundColor Yellow
    }
}

# Friendly label for the trigger mode in the UI.
function Get-ModeLabel { param([string]$Mode) if ($Mode -eq 'Logon') { 'Wakeup (resume / unlock / logon)' } else { 'Startup (boot)' } }

# ---------------------------------------------------------------------------
# Apply-change helper: test -> on confirm save + (re)register
# ---------------------------------------------------------------------------
function Save-AndApply {
    param(
        [Parameter(Mandatory)] $Config,
        [switch]$SkipRegister   # used by wizard which registers once at the end
    )
    if (-not $Config.ChromePath -or -not (Test-Path $Config.ChromePath)) {
        Write-Host "Chrome was not found on this PC. Cannot run the test." -ForegroundColor Red
        return $false
    }
    if (-not (Invoke-LaunchTest -ChromePath $Config.ChromePath -Url $Config.Url)) {
        Write-Host "Test not confirmed - change discarded." -ForegroundColor Yellow
        return $false
    }
    Save-Config -Config $Config
    if (-not $SkipRegister) { Register-Autostart -TriggerMode $Config.TriggerMode }
    Write-Host "Saved." -ForegroundColor Green
    return $true
}

# ---------------------------------------------------------------------------
# First-run setup wizard
# ---------------------------------------------------------------------------
function Invoke-SetupWizard {
    param([Parameter(Mandatory)] $Config)
    Write-Host ""
    Write-Host "=== Chrome Auto-Launcher : first-time setup ===" -ForegroundColor Cyan
    if (-not $Config.ChromePath) {
        Write-Host "WARNING: Chrome was not detected. Install Chrome, then re-run." -ForegroundColor Red
        return $Config
    }
    Write-Host "Chrome found at: $($Config.ChromePath)"

    $Config.TriggerMode = Read-TriggerMode -Current $Config.TriggerMode
    $Config.Url         = Read-ChromeUrl   -Current $Config.Url

    if (Save-AndApply -Config $Config) {
        Write-Host ""
        Write-Host "Setup complete. Chrome will open at logon/startup as configured." -ForegroundColor Green
        Write-Host "Run this script again any time to change the URL or mode." -ForegroundColor Green
    } else {
        Write-Host "Setup not completed. Re-run to try again." -ForegroundColor Yellow
    }
    return $Config
}

# ---------------------------------------------------------------------------
# Returning-run menu
# ---------------------------------------------------------------------------
function Show-Status {
    param([Parameter(Mandatory)] $Config)
    $task = Get-ScheduledTaskSafe
    $enabled = if ($task) { 'ENABLED' } else { 'disabled' }
    Write-Host ""
    Write-Host "=== Chrome Auto-Launcher ===" -ForegroundColor Cyan
    Write-Host (" Mode      : {0}" -f (Get-ModeLabel $Config.TriggerMode))
    Write-Host (" URL       : {0}" -f $(if ($Config.Url) { $Config.Url } else { '(not set)' }))
    Write-Host (" Auto-start: {0}" -f $enabled)
    Write-Host (" Chrome    : {0}" -f $(if ($Config.ChromePath) { $Config.ChromePath } else { '(not found)' }))
}

function Invoke-Menu {
    param([Parameter(Mandatory)] $Config)
    while ($true) {
        Show-Status -Config $Config
        Write-Host ""
        Write-Host " 1) Set trigger mode (Startup / Wakeup)"
        Write-Host " 2) Set Chrome URL"
        Write-Host " 3) Run launch test now"
        Write-Host " 4) Enable / Disable auto-start"
        Write-Host " 5) Refresh status"
        Write-Host " 6) Exit"
        $choice = Read-Host "Choose"

        switch ($choice) {
            '1' {
                # Always re-apply (re-register the task) so selecting a mode -
                # even the current one - refreshes the registered triggers.
                $newMode = Read-TriggerMode -Current $Config.TriggerMode
                $candidate = $Config.PSObject.Copy()
                $candidate.TriggerMode = $newMode
                if (Save-AndApply -Config $candidate) { $Config = $candidate }
            }
            '2' {
                $newUrl = Read-ChromeUrl -Current $Config.Url
                $candidate = $Config.PSObject.Copy()
                $candidate.Url = $newUrl
                if (Save-AndApply -Config $candidate) { $Config = $candidate }
            }
            '3' {
                if (Test-Url $Config.Url) {
                    [void](Invoke-LaunchTest -ChromePath $Config.ChromePath -Url $Config.Url)
                } else {
                    Write-Host "Set a valid URL first (option 2)." -ForegroundColor Yellow
                }
            }
            '4' {
                if (Get-ScheduledTaskSafe) {
                    Unregister-Autostart
                } else {
                    if (Test-Url $Config.Url) { Register-Autostart -TriggerMode $Config.TriggerMode }
                    else { Write-Host "Set a valid URL first (option 2)." -ForegroundColor Yellow }
                }
            }
            '5' { }  # loop re-shows status
            '6' { return }
            default { Write-Host "Enter 1-6." -ForegroundColor Yellow }
        }
    }
}

# ===========================================================================
# Entry point
# ===========================================================================

# --- Internal elevated modes (invoked by Register/Unregister-Autostart) ----
if ($RegisterMode) {
    Register-Autostart -TriggerMode $RegisterMode
    return
}
if ($UnregisterOnly) {
    if (Get-ScheduledTaskSafe) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    return
}

# --- Headless launch mode (invoked by the scheduled task) ------------------
if ($Launch) {
    $cfg = Get-Config
    if ((Test-Url $cfg.Url) -and $cfg.ChromePath) {
        try { Open-Chrome -ChromePath $cfg.ChromePath -Url $cfg.Url | Out-Null }
        catch { }   # nothing to report to in headless mode
    }
    # After Chrome is opened, pop a visible terminal showing the config menu.
    try { Open-ConfigTerminal } catch { }
    return
}

# --- Interactive mode ------------------------------------------------------
$config = Get-Config

if (Test-IsConfigured -Config $config) {
    Invoke-Menu -Config $config        # returning run -> menu state
} else {
    $config = Invoke-SetupWizard -Config $config   # first run -> wizard
}
