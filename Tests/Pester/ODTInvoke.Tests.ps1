#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 tests for Common/ODTInvoke.psm1.

.DESCRIPTION
    Focuses on exit-code translation, XML logging-injection, and
    configuration-path resolution rules. Does not actually launch setup.exe.
#>

BeforeAll {
    $repoRoot = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')
    Import-Module (Join-Path $repoRoot 'Common\ODTInvoke.psm1') -Force

    $script:WorkDir = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("odtinvoke-tests-$([Guid]::NewGuid().ToString('N'))")
    $null = New-Item -Path $script:WorkDir -ItemType Directory -Force
}

AfterAll {
    if (Test-Path -LiteralPath $script:WorkDir) {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Remove-Module ODTInvoke -ErrorAction SilentlyContinue
}

Describe 'Get-ODTExitCodeMessage' {
    It 'maps well-known codes' {
        (Get-ODTExitCodeMessage -ExitCode 0)     | Should -Match 'Success'
        (Get-ODTExitCodeMessage -ExitCode 1603)  | Should -Match 'Fatal install failure'
        (Get-ODTExitCodeMessage -ExitCode 17002) | Should -Match 'ODT reported a failure'
        (Get-ODTExitCodeMessage -ExitCode 1618)  | Should -Match 'Another installation is already in progress'
    }

    It 'returns a placeholder for unknown codes' {
        (Get-ODTExitCodeMessage -ExitCode 424242) | Should -Match 'no known description'
    }

    # The 17xxx wording follows Microsoft's Office CSP status-code table. Up to
    # and including 1.0.10 the toolkit described 17003 as a CDN reachability
    # problem; it is Click-to-Run's "another scenario is running" code.
    It 'describes 17003 as another Click-to-Run operation running, not a network problem' {
        $text = Get-ODTExitCodeMessage -ExitCode 17003
        $text | Should -Match 'Another Click-to-Run operation is already running'
        $text | Should -Match 'ERROR_ANOTHER_RUNNING_SCENARIO'
        $text | Should -Not -Match 'CDN|network'
    }

    It 'describes 17004 as content or product not available, which is where CDN problems surface' {
        Get-ODTExitCodeMessage -ExitCode 17004 | Should -Match 'ERROR_COMPLETING_SCENARIO_NEED_CLEAN_UP'
        Get-ODTExitCodeMessage -ExitCode 17004 | Should -Match 'CDN'
    }

    It 'names the Click-to-Run error constant for every documented 17xxx code' {
        foreach ($code in 17000, 17001, 17002, 17003, 17004, 17005, 17006, 17007, 17100) {
            Get-ODTExitCodeMessage -ExitCode $code | Should -Match '\(ERROR_[A-Z_]+\)' -Because "$code is in the Office CSP table"
        }
    }
}

Describe 'Exit-code table' {
    BeforeAll {
        $script:Table = & (Get-Module ODTInvoke) { $script:ODTExitCodes }
    }

    It 'gives every row the same four fields' {
        foreach ($code in $script:Table.Keys) {
            ($script:Table[$code].Keys | Sort-Object) -join ',' |
                Should -Be 'Message,Retryable,Succeeded,Summary' -Because "row $code"
        }
    }

    It 'treats exactly 0, 1641 and 3010 as success' {
        $succeeded = @($script:Table.Keys | Where-Object { $script:Table[$_].Succeeded } | Sort-Object)
        ($succeeded -join ',') | Should -Be '0,1641,3010'
    }

    It 'retries exactly the two "another install holds the lock" codes' {
        $retryable = @($script:Table.Keys | Where-Object { $script:Table[$_].Retryable } | Sort-Object)
        ($retryable -join ',') | Should -Be '1618,17003'
    }
}

Describe 'Get-ODTExitCodeResult' {
    It 'classifies 0 as Success' {
        $r = Get-ODTExitCodeResult -ExitCode 0
        $r.ExitCode    | Should -Be 0
        $r.Succeeded   | Should -BeTrue
        $r.Description | Should -Be 'Success.'
    }

    It 'classifies 3010 as Success, reboot required' {
        $r = Get-ODTExitCodeResult -ExitCode 3010
        $r.Succeeded   | Should -BeTrue
        $r.Description | Should -Be 'Success, reboot required.'
    }

    It 'classifies 1641 as Success, reboot initiated' {
        $r = Get-ODTExitCodeResult -ExitCode 1641
        $r.Succeeded   | Should -BeTrue
        $r.Description | Should -Be 'Success, reboot initiated.'
    }

    It 'classifies 1603 as Failed (generic install failure)' {
        $r = Get-ODTExitCodeResult -ExitCode 1603
        $r.Succeeded   | Should -BeFalse
        $r.Description | Should -Be 'Failed (generic install failure).'
    }

    It 'classifies 1618 as Failed (another install in progress)' {
        $r = Get-ODTExitCodeResult -ExitCode 1618
        $r.Succeeded   | Should -BeFalse
        $r.Description | Should -Be 'Failed (another install in progress).'
    }

    It 'classifies 17002 as Failed (ODT reported failure)' {
        $r = Get-ODTExitCodeResult -ExitCode 17002
        $r.Succeeded   | Should -BeFalse
        $r.Description | Should -Be 'Failed (ODT reported failure).'
    }

    It 'classifies unknown non-zero exit codes with the numeric code' {
        $r = Get-ODTExitCodeResult -ExitCode 424242
        $r.Succeeded   | Should -BeFalse
        $r.Retryable   | Should -BeFalse
        $r.Description | Should -Be 'Failed (exit code 424242).'
    }

    It 'classifies 17003 as a retryable failure' {
        $r = Get-ODTExitCodeResult -ExitCode 17003
        $r.Succeeded   | Should -BeFalse
        $r.Retryable   | Should -BeTrue
        $r.Description | Should -Be 'Failed (another Click-to-Run operation in progress).'
    }

    It 'classifies 1618 as retryable and 1603 / 17002 as final' {
        (Get-ODTExitCodeResult -ExitCode 1618).Retryable  | Should -BeTrue
        (Get-ODTExitCodeResult -ExitCode 1603).Retryable  | Should -BeFalse
        (Get-ODTExitCodeResult -ExitCode 17002).Retryable | Should -BeFalse
    }

    It 'falls back to the generic description for a known code without a summary' {
        (Get-ODTExitCodeResult -ExitCode 17004).Description | Should -Be 'Failed (exit code 17004).'
    }
}

Describe 'Resolve-ODTConfigurationPath' {
    It 'throws when neither parameter is supplied' {
        { Resolve-ODTConfigurationPath -ConfigurationFile '' -ConfigurationURL '' } |
            Should -Throw -ExpectedMessage "*neither -ConfigurationFile nor -ConfigurationURL*"
    }

    It 'throws when a local file does not exist' {
        { Resolve-ODTConfigurationPath -ConfigurationFile 'C:\does\not\exist.xml' } |
            Should -Throw -ExpectedMessage "*not found*"
    }

    It 'returns an absolute path when a local file exists' {
        $file = Join-Path -Path $script:WorkDir -ChildPath 'present.xml'
        '<Configuration />' | Set-Content -LiteralPath $file -Encoding UTF8
        $result = Resolve-ODTConfigurationPath -ConfigurationFile $file
        Test-Path -LiteralPath $result | Should -BeTrue
    }

    It 'rejects non-HTTPS URLs' {
        { Resolve-ODTConfigurationPath -ConfigurationURL 'http://example.com/x.xml' } |
            Should -Throw -ExpectedMessage "*must be HTTPS*"
    }
}


Describe 'Every Invoke-ODTSetup call site passes -ProgressCallback' {
    # Retry notices reach the log only through the callback, so a call without
    # one would retry silently. Up to 1.0.10 only Install-M365Apps.ps1 passed
    # it, and the other seven call sites logged no progress either.

    BeforeDiscovery {
        $root = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')
        $script:CallSites = foreach ($product in 'M365Apps', 'Visio', 'Project', 'LanguagePacks') {
            foreach ($file in Get-ChildItem -LiteralPath (Join-Path $root $product) -Filter '*.ps1' -File) {
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
                $calls = $ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Invoke-ODTSetup'
                }, $true)
                foreach ($call in $calls) {
                    @{
                        Name       = '{0}:{1}' -f $file.Name, $call.Extent.StartLineNumber
                        Parameters = @($call.CommandElements |
                            Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
                            ForEach-Object { $_.ParameterName })
                    }
                }
            }
        }
    }

    # Discovery-phase variables are not visible when tests run, so the count is
    # handed over as test data.
    It 'finds the nine known call sites' -ForEach @{ Found = @($script:CallSites).Count } {
        $Found | Should -Be 9
    }

    It '<Name> passes -ProgressCallback' -ForEach $script:CallSites {
        $Parameters | Should -Contain 'ProgressCallback'
    }
}
