#Requires -Version 5.1
<#
.SYNOPSIS
    Guards for the bootstrap block that loads Common\ in every Install-* /
    Uninstall-* script.

.DESCRIPTION
    When Common\ cannot be loaded there is no Write-ODTLog, and before this
    block a script died with PowerShell's exit code 1 and wrote no log at all:
    a device Intune reports as failed, with nothing on disk to say why. The
    block writes one CMTrace line instead and exits 60008.

    The block is copied into eight scripts because it has to work without the
    modules it is loading, so it cannot live in a module itself. Two groups of
    tests make that copy safe:

    1. Static - the block is byte-identical everywhere, uses built-in
       commands only, is the only place Common\ is imported, and its exit
       code is documented in the ODTInvoke exit-code table.

    2. Runtime - each script is copied somewhere Common\ cannot be found (and
       once next to a Common\ holding a broken module) and run for real under
       Windows PowerShell 5.1, which is what Intune runs it with. Nothing
       reaches setup.exe: the scripts stop at the bootstrap.

    Run with:
        Invoke-Pester -Path .\Tests\Pester\BootstrapFallback.Tests.ps1
#>

BeforeDiscovery {
    $repoRoot = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')
    $script:EntryScripts = foreach ($product in 'M365Apps', 'Visio', 'Project', 'LanguagePacks') {
        Get-ChildItem -LiteralPath (Join-Path $repoRoot $product) -File |
            Where-Object { $_.Name -like 'Install-*.ps1' -or $_.Name -like 'Uninstall-*.ps1' } |
            ForEach-Object {
                @{
                    Name    = $_.Name
                    Product = $product
                    Path    = $_.FullName
                    # Language packs need a language; everything else runs on defaults.
                    Extra   = if ($product -eq 'LanguagePacks') { @('-LanguageID', 'nb-no') } else { @() }
                }
            }
    }
}

BeforeAll {
    $script:RepoRoot   = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')
    $script:CommonPath = Join-Path $script:RepoRoot 'Common'
    $script:PS51       = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

    # Any one script will do for checks on the region text, which the
    # 'is identical in every entry script' test proves is the same everywhere.
    $script:AnyEntryScript = Join-Path $script:RepoRoot 'M365Apps\Install-M365Apps.ps1'

    $script:BeginMarker = '#region Bootstrap - identical in every Install-* / Uninstall-* script'
    $script:EndMarker   = '#endregion Bootstrap'

    # Text of the bootstrap region, line endings normalised, markers included.
    function Get-BootstrapRegion {
        param([string] $Path)
        $text  = (Get-Content -LiteralPath $Path -Raw) -replace "`r`n", "`n"
        $start = $text.IndexOf($script:BeginMarker)
        $end   = $text.IndexOf($script:EndMarker)
        if ($start -lt 0 -or $end -lt $start) { return $null }
        return $text.Substring($start, $end + $script:EndMarker.Length - $start)
    }

    # Runs a script copy in a fresh Windows PowerShell 5.1 process and returns
    # its exit code. -LogPath is passed explicitly so nothing lands in
    # C:\ProgramData during a test run.
    function Invoke-ScriptCopy {
        param([string] $Path, [string] $LogPath, [string[]] $Extra = @())
        $null = & $script:PS51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Path -LogPath $LogPath @Extra 2>&1
        return $LASTEXITCODE
    }
}

Describe 'Bootstrap block: static guards' {

    It '<Name> has exactly one bootstrap region' -ForEach $script:EntryScripts {
        $text = Get-Content -LiteralPath $Path -Raw
        ([regex]::Matches($text, [regex]::Escape($script:BeginMarker))).Count | Should -Be 1
        ([regex]::Matches($text, [regex]::Escape($script:EndMarker))).Count   | Should -Be 1
    }

    It 'is identical in every entry script' {
        $paths = @(foreach ($product in 'M365Apps', 'Visio', 'Project', 'LanguagePacks') {
            Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot $product) -File |
                Where-Object { $_.Name -like 'Install-*.ps1' -or $_.Name -like 'Uninstall-*.ps1' } |
                ForEach-Object { $_.FullName }
        })
        $paths.Count | Should -Be 8

        $reference = Get-BootstrapRegion -Path $paths[0]
        $reference | Should -Not -BeNullOrEmpty
        foreach ($path in $paths) {
            Get-BootstrapRegion -Path $path | Should -BeExactly $reference -Because "$(Split-Path $path -Leaf) must carry the same bootstrap"
        }
    }

    It '<Name> imports Common\ only inside the bootstrap region' -ForEach $script:EntryScripts {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $text = $ast.Extent.Text
        $regionStart = $text.IndexOf($script:BeginMarker)
        $regionEnd   = $text.IndexOf($script:EndMarker)

        $imports = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Import-Module'
        }, $true))
        $imports.Count | Should -Be 1
        $imports[0].Extent.StartOffset | Should -BeGreaterThan $regionStart
        $imports[0].Extent.EndOffset   | Should -BeLessThan $regionEnd
    }

    It '<Name> declares $RequiredModules before the region, naming modules that exist' -ForEach $script:EntryScripts {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $assignment = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$RequiredModules'
        }, $true))
        $assignment.Count | Should -Be 1
        $assignment[0].Extent.StartOffset | Should -BeLessThan $ast.Extent.Text.IndexOf($script:BeginMarker)

        $modules = @($assignment[0].Right.FindAll({
            param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
        }, $true) | ForEach-Object { $_.Value })
        $modules | Should -Contain 'ODTLogging'
        foreach ($module in $modules) {
            Test-Path -LiteralPath (Join-Path $script:CommonPath "$module.psm1") -PathType Leaf |
                Should -BeTrue -Because "$Name lists $module"
        }
    }

    It 'uses built-in commands only, never a toolkit function' {
        $region = Get-BootstrapRegion -Path $script:AnyEntryScript
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($region, [ref]$null, [ref]$null)
        $commands = @($ast.FindAll({
            param($node) $node -is [System.Management.Automation.Language.CommandAst]
        }, $true) | ForEach-Object { $_.GetCommandName() } | Sort-Object -Unique)

        $allowed = 'Add-Content', 'ForEach-Object', 'Get-ChildItem', 'Get-Date', 'Import-Module',
                   'Join-Path', 'New-Item', 'Split-Path', 'Test-Path', 'Write-Warning'
        foreach ($command in $commands) { $command | Should -BeIn $allowed }
    }

    It 'exits with 60008, which the ODTInvoke exit-code table documents' {
        $region = Get-BootstrapRegion -Path $script:AnyEntryScript
        $region | Should -Match '(?m)^\s+exit 60008$'

        Import-Module (Join-Path $script:CommonPath 'ODTInvoke.psm1') -Force
        try {
            $table = & (Get-Module ODTInvoke) { $script:ODTExitCodes }
            $table.ContainsKey(60008) | Should -BeTrue
            (Get-ODTExitCodeResult -ExitCode 60008).Description | Should -Be 'Failed (toolkit could not load).'
        }
        finally { Remove-Module ODTInvoke -ErrorAction SilentlyContinue }
    }
}

Describe 'Bootstrap block: runtime under Windows PowerShell 5.1' -Skip:(-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'))) {

    It '<Name> exits 60008 and logs why when Common\ is missing' -ForEach $script:EntryScripts {
        # <case>\<Product>\<script>.ps1 with no Common\ beside it or above it.
        $caseDir    = Join-Path $TestDrive ("missing-" + [IO.Path]::GetFileNameWithoutExtension($Name))
        $productDir = Join-Path $caseDir $Product
        $logDir     = Join-Path $caseDir 'logs'
        $null = New-Item -Path $productDir -ItemType Directory -Force
        Copy-Item -LiteralPath $Path -Destination $productDir

        $exit = Invoke-ScriptCopy -Path (Join-Path $productDir $Name) -LogPath $logDir -Extra $Extra
        $exit | Should -Be 60008

        $logs = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File)
        $logs.Count | Should -Be 1
        $lines = @(Get-Content -LiteralPath $logs[0].FullName)
        $lines.Count | Should -Be 1

        $line = $lines[0]
        $line | Should -Match '^<!\[LOG\[Toolkit failed to load; exiting 60008\. '
        $line | Should -Match "Could not import 'ODTLogging'"
        $line | Should -Match 'Modules present there: <none>'
        $line | Should -Match 'PowerShell 5\.1\.\d+\.\d+, FullLanguage language mode\.\]LOG\]!>'
        $line | Should -Match ('component="{0}"' -f [IO.Path]::GetFileNameWithoutExtension($Name))
        $line | Should -Match 'type="3"'
        $line | Should -Match ('file="{0}"' -f [regex]::Escape($Name))
        $line | Should -Match '<time="\d{2}:\d{2}:\d{2}\.\d{3}[+-]\d+" date="\d{2}-\d{2}-\d{4}"'
    }

    It 'names the module that failed when one module in Common\ is broken' {
        $caseDir    = Join-Path $TestDrive 'broken-module'
        $productDir = Join-Path $caseDir 'M365Apps'
        $commonDir  = Join-Path $productDir 'Common'
        $logDir     = Join-Path $caseDir 'logs'
        $null = New-Item -Path $commonDir -ItemType Directory -Force
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'M365Apps\Install-M365Apps.ps1') -Destination $productDir
        Copy-Item -Path (Join-Path $script:CommonPath '*.psm1') -Destination $commonDir
        Set-Content -LiteralPath (Join-Path $commonDir 'ODTInvoke.psm1') -Value 'function Broken {' -Encoding UTF8

        $exit = Invoke-ScriptCopy -Path (Join-Path $productDir 'Install-M365Apps.ps1') -LogPath $logDir
        $exit | Should -Be 60008

        $line = Get-Content -LiteralPath (Join-Path $logDir 'M365Apps-Install.log') | Select-Object -Last 1
        $line | Should -Match "Could not import 'ODTInvoke'"
        $line | Should -Match 'Modules present there: .*ODTInvoke\.psm1'
        $line | Should -Match 'Modules present there: .*ODTLogging\.psm1'
    }

    It 'falls back to %TEMP% when the log folder cannot be created' {
        $caseDir    = Join-Path $TestDrive 'unwritable-log'
        $productDir = Join-Path $caseDir 'Visio'
        $tempDir    = Join-Path $caseDir 'temp'
        $null = New-Item -Path $productDir -ItemType Directory -Force
        $null = New-Item -Path $tempDir -ItemType Directory -Force
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Visio\Install-Visio.ps1') -Destination $productDir

        # A path below an existing *file* can never be created as a folder.
        $blocker = Join-Path $caseDir 'not-a-folder'
        Set-Content -LiteralPath $blocker -Value 'x'

        $savedTemp = $env:TEMP
        try {
            $env:TEMP = $tempDir
            $exit = Invoke-ScriptCopy -Path (Join-Path $productDir 'Install-Visio.ps1') -LogPath (Join-Path $blocker 'logs')
        }
        finally { $env:TEMP = $savedTemp }

        $exit | Should -Be 60008
        $fallback = Join-Path $tempDir 'Visio-Install.log'
        Test-Path -LiteralPath $fallback | Should -BeTrue
        Get-Content -LiteralPath $fallback -Raw | Should -Match 'Toolkit failed to load; exiting 60008\.'
    }
}
