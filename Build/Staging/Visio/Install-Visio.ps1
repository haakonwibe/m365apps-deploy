#Requires -Version 5.1
<#
.SYNOPSIS
    Install Visio (VisioProRetail) on top of an existing M365 Apps install.

.DESCRIPTION
    Visio is an add-on: the base M365 Apps install must already be present,
    and the Visio channel / architecture must match it. This script enforces
    that check before launching setup.exe.

.PARAMETER ConfigurationFile
    Path to a local ODT configuration XML. Defaults to visio-base.xml.

.PARAMETER ConfigurationURL
    HTTPS URL to a configuration XML. Overrides -ConfigurationFile when set.

.PARAMETER SetupExePath
    Path to setup.exe. Defaults to bundled Tools\setup.exe.

.PARAMETER UseEvergreenSetup
    Download a fresh ODT from Microsoft instead of using the bundled setup.exe.

.PARAMETER LogPath
    Root directory for logs. Defaults to C:\ProgramData\M365AppsDeploy\Logs.

.PARAMETER SkipPrerequisiteChecks
    Bypass prerequisite checks. Use only for lab troubleshooting.

.PARAMETER SkipBaseInstallCheck
    Skip the "M365 Apps must be present first" guardrail. Advanced use only;
    installing Visio on a machine without Office is technically valid but is
    rarely what admins want.

.NOTES
    Script  : Install-Visio.ps1
    Project : m365apps-deploy
    Version : <see Common/ODTVersion.psm1>
#>
[CmdletBinding()]
param(
    [string] $ConfigurationFile,

    [string] $ConfigurationURL,

    [string] $SetupExePath,

    [switch] $UseEvergreenSetup,

    [string] $LogPath = 'C:\ProgramData\M365AppsDeploy\Logs',

    [switch] $SkipPrerequisiteChecks,

    [switch] $SkipBaseInstallCheck
)

$ErrorActionPreference = 'Stop'

$ScriptName    = 'Install-Visio'
$LogFile       = 'Visio-Install.log'
$ProductId     = 'VisioProRetail'

# Body-time $PSScriptRoot is reliable; param-default-time is not under
# Intune Management Extension or PsExec -s with -File. See
# docs/architecture.md rule #2.
if ([string]::IsNullOrEmpty($SetupExePath)) {
    $SetupExePath = Join-Path -Path $PSScriptRoot -ChildPath 'Tools\setup.exe'
}

if (-not $PSBoundParameters.ContainsKey('ConfigurationFile') -and [string]::IsNullOrWhiteSpace($ConfigurationURL)) {
    $ConfigurationFile = Join-Path -Path $PSScriptRoot -ChildPath 'Configurations\visio-base.xml'
}

# Common\ modules this script needs, in load order. The only part of the
# bootstrap that differs between scripts, so it sits outside the shared
# block below.
$RequiredModules = @(
    'ODTLogging'
    'ODTVersion'
    'ODTPrerequisites'
    'ODTOfficeState'
    'ODTInvoke'
)

#region Bootstrap - identical in every Install-* / Uninstall-* script
# Locate Common\: $PSScriptRoot\Common when deployed by Intune or run from a
# staged test folder (Build\Staging\<Product>\). Otherwise fall back to the
# sibling ..\Common next to the product folder in the repo.
#
# If a module will not load there is no Write-ODTLog yet, and the script would
# die with PowerShell's own exit code 1 and no log at all. Instead it appends
# one CMTrace line saying why to its usual log (or to %TEMP% when that cannot
# be written) and exits 60008. Built-in cmdlets only: nothing in here may
# depend on the modules it is loading.
#
# Tests\Pester\BootstrapFallback.Tests.ps1 keeps this block identical in every
# script and runs it for real under Windows PowerShell 5.1.
$commonPath = if (Test-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Common')) {
    Join-Path -Path $PSScriptRoot -ChildPath 'Common'
} else {
    Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'Common'
}
$bootstrapModule = $null
try {
    foreach ($bootstrapModule in $RequiredModules) {
        Import-Module (Join-Path -Path $commonPath -ChildPath "$bootstrapModule.psm1") -Force -ErrorAction Stop
    }
}
catch {
    $bootstrapError = $_
    # Nothing in here may stop the script reaching 'exit 60008'.
    try {
        $bootstrapPresent = @(Get-ChildItem -LiteralPath $commonPath -Filter '*.psm1' -File -ErrorAction SilentlyContinue |
            ForEach-Object { $_.Name })
        $bootstrapPresentText = if ($bootstrapPresent.Count -gt 0) { $bootstrapPresent -join ', ' } else { '<none>' }
        $bootstrapMessage = ("Toolkit failed to load; exiting 60008. Could not import '{0}' from '{1}': {2} " +
            "| Modules present there: {3} | PowerShell {4}, {5} language mode.") -f
            $bootstrapModule, $commonPath, ($bootstrapError.Exception.Message -replace '\s*[\r\n]+\s*', ' '),
            $bootstrapPresentText, $PSVersionTable.PSVersion, $ExecutionContext.SessionState.LanguageMode

        $bootstrapNow  = Get-Date
        $bootstrapBias = [int]($bootstrapNow - $bootstrapNow.ToUniversalTime()).TotalMinutes
        $bootstrapFile = if ($PSCommandPath) { Split-Path -Path $PSCommandPath -Leaf } else { 'unknown' }
        $bootstrapLine = '<![LOG[{0}]LOG]!><time="{1}{2}" date="{3}" component="{4}" context="{5}" type="3" thread="{6}" file="{7}">' -f
            $bootstrapMessage, $bootstrapNow.ToString('HH:mm:ss.fff'), ('{0:+#;-#;+0}' -f $bootstrapBias),
            $bootstrapNow.ToString('MM-dd-yyyy'), $ScriptName, ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME), $PID, $bootstrapFile

        foreach ($bootstrapDir in @($LogPath, $env:TEMP)) {
            if ([string]::IsNullOrWhiteSpace($bootstrapDir)) { continue }
            try {
                $null = New-Item -Path $bootstrapDir -ItemType Directory -Force -ErrorAction Stop
                Add-Content -LiteralPath (Join-Path -Path $bootstrapDir -ChildPath $LogFile) -Value $bootstrapLine -Encoding UTF8 -ErrorAction Stop
                break
            }
            catch { }
        }
        Write-Warning $bootstrapMessage
    }
    catch { }
    exit 60008
}
#endregion Bootstrap

$ScriptVersion = Get-ToolkitVersion

$sessionParams = @{
    ConfigurationFile      = $ConfigurationFile
    ConfigurationURL       = $ConfigurationURL
    SetupExePath           = $SetupExePath
    UseEvergreenSetup      = [bool]$UseEvergreenSetup
    LogPath                = $LogPath
    SkipPrerequisiteChecks = [bool]$SkipPrerequisiteChecks
    SkipBaseInstallCheck   = [bool]$SkipBaseInstallCheck
}

Start-ODTLogSession -ScriptName $ScriptName -ScriptVersion $ScriptVersion -Parameters $sessionParams -LogFile $LogFile -LogPath $LogPath

# Surface invocation context so empty $PSScriptRoot is visible in the
# log header (would otherwise show as a downstream "file not found"
# further into the script).
Write-ODTLog -Message ("Invocation context: PSScriptRoot='{0}' PSCommandPath='{1}' Resolved SetupExePath='{2}'" -f $PSScriptRoot, $PSCommandPath, $SetupExePath) -Component $ScriptName -LogFile $LogFile -LogPath $LogPath

# setup.exe progress lines and retry notices arrive through this callback.
# Authored here, not inside ODTInvoke: a scriptblock runs in the session state
# it was defined in, so this one can see Write-ODTLog while the module stays
# free of any dependency on ODTLogging.
$progressCallback = {
    param($line, $severity)
    Write-ODTLog -Message $line -Severity $severity -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
}

$exit    = 0
$summary = 'Install succeeded.'

try {
    if (-not $SkipPrerequisiteChecks) {
        $prereq = Invoke-ODTPrerequisiteChecks
        foreach ($r in $prereq.Results) {
            Write-ODTLog -Message ("Prerequisite {0}: {1} - {2}" -f $r.CheckName, $r.Status, $r.Details) -Severity $r.Severity -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
        }
        if (-not $prereq.AllPassed) { throw $prereq.Summary }
    }

    $existing = Get-OfficeConfiguration
    if (-not $SkipBaseInstallCheck) {
        if ($null -eq $existing -or -not (Test-ProductInstalled -ProductId 'O365ProPlusRetail')) {
            throw "Visio is an add-on; M365 Apps (O365ProPlusRetail) must be installed first. Deploy Install-M365Apps.ps1 as a prerequisite in Intune, or pass -SkipBaseInstallCheck to override."
        }
        $installedChannelName = Get-OfficeChannelName -UpdateChannel $existing.UpdateChannel
        $channelDisplay = if ($installedChannelName) { $installedChannelName } else { "<unknown: $($existing.UpdateChannel)>" }
        Write-ODTLog -Message ("Base Office install detected: platform={0} channel={1}. Visio install will match." -f $existing.Platform, $channelDisplay) -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
    }

    $configPath = Resolve-ODTConfigurationPath -ConfigurationFile $ConfigurationFile -ConfigurationURL $ConfigurationURL

    # Reconcile XML with installed Office:
    #   - Channel: if XML specifies a channel that differs from the installed
    #     channel (compared on canonical names, not the registry's GUID URL),
    #     rewrite the XML Channel attribute to match. ODT refuses cross-channel
    #     installs; rewriting is more robust than asking admins to maintain a
    #     per-channel XML variant.
    #   - Architecture: if mismatched, ODT will refuse outright. We log it at
    #     severity 3 and let ODT surface the error - 32-bit Visio on 64-bit
    #     Office is never a safe auto-fix.
    if ($null -ne $existing) {
        try {
            [xml]$doc = Get-Content -LiteralPath $configPath -Raw
            $addNode = $doc.DocumentElement.SelectSingleNode('Add')
            if ($null -ne $addNode) {
                $channelAttr = $addNode.GetAttribute('Channel')
                $installedChannelName = Get-OfficeChannelName -UpdateChannel $existing.UpdateChannel
                if ($channelAttr -and $installedChannelName -and ($channelAttr -ine $installedChannelName)) {
                    Write-ODTLog -Message ("Channel in XML ('{0}') differs from installed channel ('{1}'); rewriting XML Channel attribute to match installed." -f $channelAttr, $installedChannelName) -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
                    $addNode.SetAttribute('Channel', $installedChannelName)
                    $rewrittenPath = Join-Path -Path $env:TEMP -ChildPath ("visio-channel-rewrite-$(Get-Random).xml")
                    $doc.Save($rewrittenPath)
                    $configPath = $rewrittenPath
                }

                $archAttr = $addNode.GetAttribute('OfficeClientEdition')
                $existingArch = if ($existing.Platform -eq 'x64') { '64' } elseif ($existing.Platform -eq 'x86') { '32' } else { $null }
                if ($archAttr -and $existingArch -and $archAttr -ne $existingArch) {
                    Write-ODTLog -Message ("Architecture mismatch: existing Office is {0}-bit, Visio XML requests {1}-bit. ODT will refuse the install." -f $existingArch, $archAttr) -Severity 3 -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
                }
            }
        }
        catch {
            Write-ODTLog -Message ("Channel/arch reconciliation skipped: {0}" -f $_.Exception.Message) -Severity 2 -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
        }
    }

    $setupPath = Resolve-ODTSetupPath -SetupExePath $SetupExePath -UseEvergreen:$UseEvergreenSetup

    Write-ODTLog -Message 'Starting setup.exe /configure.' -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
    $result = Invoke-ODTSetup -SetupExePath $setupPath -ConfigurationPath $configPath `
                              -ProgressCallback $progressCallback

    $severity = if ($result.Success) { 1 } else { 3 }
    Write-ODTLog -Message ("setup.exe exit: {0} ({1}s). {2}" -f $result.ExitCode, $result.DurationSeconds, $result.Message) -Severity $severity -Component $ScriptName -LogFile $LogFile -LogPath $LogPath

    if (-not $result.Success) {
        $exit = $result.ExitCode
        $summary = ("Install failed: {0}" -f $result.Message)
        throw $summary
    }

    # Post-install verification (silent-failure catch). Test-ProductInstalled
    # uses Registry64 helpers — see rule #3 in docs/architecture.md.
    if (-not (Test-ProductInstalled -ProductId $ProductId)) {
        $exit = 17002
        $summary = "setup.exe returned 0 but $ProductId is not present. Treating as silent failure."
        Write-ODTLog -Message $summary -Severity 3 -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
        throw $summary
    }

    if ($result.ExitCode -in 3010, 1641) { $summary = 'Install succeeded. Reboot required.' }
}
catch {
    if ($exit -eq 0) { $exit = 1603 }
    $summary = $_.Exception.Message
    Write-ODTLog -Message ("Unhandled error: {0}`nLine: {1}" -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber) -Severity 3 -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
}
finally {
    Stop-ODTLogSession -ScriptName $ScriptName -ExitCode $exit -Message $summary -LogFile $LogFile -LogPath $LogPath
}

exit $exit
