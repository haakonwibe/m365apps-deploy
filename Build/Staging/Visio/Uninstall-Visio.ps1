#Requires -Version 5.1
<#
.SYNOPSIS
    Uninstall Visio (VisioProRetail) without affecting Office or Project.

.DESCRIPTION
    Uses visio-remove.xml with a scoped <Remove All="FALSE"> block so that
    M365 Apps and Project remain installed.

.PARAMETER ConfigurationFile
    Path to a local removal XML. Defaults to visio-remove.xml.

.PARAMETER ConfigurationURL
    HTTPS URL to a removal XML. Overrides -ConfigurationFile.

.PARAMETER SetupExePath
    Path to setup.exe. Defaults to bundled Tools\setup.exe.

.PARAMETER UseEvergreenSetup
    Download a fresh ODT from Microsoft instead of using the bundled setup.exe.

.PARAMETER LogPath
    Root directory for logs.

.PARAMETER SkipPrerequisiteChecks
    Bypass prerequisite checks.

.NOTES
    Script  : Uninstall-Visio.ps1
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

    [switch] $SkipPrerequisiteChecks
)

$ErrorActionPreference = 'Stop'

$ScriptName    = 'Uninstall-Visio'
$LogFile       = 'Visio-Uninstall.log'
$ProductId     = 'VisioProRetail'

# Body-time $PSScriptRoot is reliable; param-default-time is not under
# Intune Management Extension or PsExec -s with -File. See
# docs/architecture.md rule #2.
if ([string]::IsNullOrEmpty($SetupExePath)) {
    $SetupExePath = Join-Path -Path $PSScriptRoot -ChildPath 'Tools\setup.exe'
}

if (-not $PSBoundParameters.ContainsKey('ConfigurationFile') -and [string]::IsNullOrWhiteSpace($ConfigurationURL)) {
    $ConfigurationFile = Join-Path -Path $PSScriptRoot -ChildPath 'Configurations\visio-remove.xml'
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
$summary = 'Uninstall succeeded.'

try {
    if (-not $SkipPrerequisiteChecks) {
        $prereq = Invoke-ODTPrerequisiteChecks
        foreach ($r in $prereq.Results) {
            Write-ODTLog -Message ("Prerequisite {0}: {1} - {2}" -f $r.CheckName, $r.Status, $r.Details) -Severity $r.Severity -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
        }
        if (-not $prereq.AllPassed) { throw $prereq.Summary }
    }

    if (-not (Test-ProductInstalled -ProductId $ProductId)) {
        Write-ODTLog -Message ("{0} not installed; uninstall is a no-op." -f $ProductId) -Severity 2 -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
        $summary = 'Uninstall skipped: product not installed.'
        return
    }

    $configPath = Resolve-ODTConfigurationPath -ConfigurationFile $ConfigurationFile -ConfigurationURL $ConfigurationURL

    $setupPath = Resolve-ODTSetupPath -SetupExePath $SetupExePath -UseEvergreen:$UseEvergreenSetup

    Write-ODTLog -Message 'Starting setup.exe /configure (removal).' -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
    $result = Invoke-ODTSetup -SetupExePath $setupPath -ConfigurationPath $configPath `
                              -ProgressCallback $progressCallback

    $severity = if ($result.Success) { 1 } else { 3 }
    Write-ODTLog -Message ("setup.exe exit: {0} ({1}s). {2}" -f $result.ExitCode, $result.DurationSeconds, $result.Message) -Severity $severity -Component $ScriptName -LogFile $LogFile -LogPath $LogPath

    if (-not $result.Success) {
        $exit = $result.ExitCode
        $summary = ("Uninstall failed: {0}" -f $result.Message)
        throw $summary
    }

    # Post-uninstall verification (silent-failure catch). Test-ProductInstalled
    # uses Registry64 helpers — see rule #3 in docs/architecture.md.
    if (Test-ProductInstalled -ProductId $ProductId) {
        $exit = 17002
        $summary = "setup.exe returned 0 but $ProductId is still registered. Treating as silent failure."
        Write-ODTLog -Message $summary -Severity 3 -Component $ScriptName -LogFile $LogFile -LogPath $LogPath
        throw $summary
    }

    if ($result.ExitCode -in 3010, 1641) { $summary = 'Uninstall succeeded. Reboot required.' }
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
