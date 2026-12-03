#Requires -Version 5.1
<#
.SYNOPSIS
    Pester 5 tests for Common/ODTPrerequisites.psm1.

.DESCRIPTION
    Uses InModuleScope mocks so the individual check functions do not
    actually talk to the real registry, disk, or process table.
#>

BeforeAll {
    $repoRoot = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')
    Import-Module (Join-Path $repoRoot 'Common\ODTPrerequisites.psm1') -Force
}

AfterAll {
    Remove-Module ODTPrerequisites -ErrorAction SilentlyContinue
}

Describe 'Test-PendingReboot' {
    It 'returns Passed=$true when no indicator keys are present' {
        InModuleScope ODTPrerequisites {
            Mock Test-Registry64KeyExists { $false }
            $r = Test-PendingReboot
            $r.Passed | Should -BeTrue
            $r.Details | Should -Match 'No pending reboot'
        }
    }

    It 'returns Passed=$false when the CBS reboot key is present' {
        InModuleScope ODTPrerequisites {
            Mock Test-Registry64KeyExists { $true }  -ParameterFilter { $Path -like '*RebootPending*' }
            Mock Test-Registry64KeyExists { $false }
            $r = Test-PendingReboot
            $r.Passed  | Should -BeFalse
            $r.Details | Should -Match 'CBS RebootPending'
        }
    }

    It 'returns Passed=$false when the Windows Update RebootRequired key is present' {
        InModuleScope ODTPrerequisites {
            Mock Test-Registry64KeyExists { $true }  -ParameterFilter { $Path -like '*WindowsUpdate\Auto Update\RebootRequired' }
            Mock Test-Registry64KeyExists { $false }
            $r = Test-PendingReboot
            $r.Passed  | Should -BeFalse
            $r.Details | Should -Match 'Windows Update RebootRequired'
        }
    }

    It 'ignores PendingFileRenameOperations (Windows queues file renames there as normal operation, not a reboot signal)' {
        # PendingFileRenameOperations is populated by Windows Update / Defender /
        # C2R and many other components as a normal queue for "files to rename
        # on next convenient reboot". It is NOT a reboot-required signal -
        # treating it as one would produce constant false FAILs on essentially
        # any running system. Test-PendingReboot deliberately does not probe
        # this value; the check depends only on the two CBS / WU registry keys.
        InModuleScope ODTPrerequisites {
            Mock Test-Registry64KeyExists { $false }

            # Sabotage: if Test-PendingReboot regresses and reads this value,
            # the mock would fire and we would assert against it below. Since
            # the implementation must not probe Session Manager at all, the
            # mock should never be invoked.
            Mock Test-Registry64KeyExists { $true } -ParameterFilter { $Path -like '*Session Manager*' }

            $r = Test-PendingReboot
            $r.Passed  | Should -BeTrue
            $r.Details | Should -Not -Match 'PendingFileRenameOperations'
            Should -Invoke -CommandName Test-Registry64KeyExists -ModuleName ODTPrerequisites -Times 0 -ParameterFilter { $Path -like '*Session Manager*' }
        }
    }
}

Describe 'Test-FreeDiskSpace' {
    It 'passes when free space meets the threshold' {
        InModuleScope ODTPrerequisites {
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'C'; Free = 20GB } }
            $r = Test-FreeDiskSpace -MinimumFreeGB 5
            $r.Passed | Should -BeTrue
        }
    }

    It 'fails when free space is below the threshold' {
        InModuleScope ODTPrerequisites {
            Mock Get-PSDrive { [pscustomobject]@{ Name = 'C'; Free = 1GB } }
            $r = Test-FreeDiskSpace -MinimumFreeGB 5
            $r.Passed | Should -BeFalse
            $r.Details | Should -Match '1 GB free'
        }
    }
}

Describe 'Invoke-ODTPrerequisiteChecks' {
    It 'aggregates individual check results' {
        InModuleScope ODTPrerequisites {
            Mock Test-RunningAsElevated { [pscustomobject]@{ CheckName='Elevation'; Passed=$true;  Details='ok' } }
            Mock Test-PendingReboot     { [pscustomobject]@{ CheckName='PendingReboot'; Passed=$true;  Details='ok' } }
            Mock Test-FreeDiskSpace     { [pscustomobject]@{ CheckName='DiskSpace'; Passed=$false; Details='too small' } } -ParameterFilter { $MinimumFreeGB -eq 5 }

            $agg = Invoke-ODTPrerequisiteChecks -MinimumFreeGB 5
            $agg.AllPassed | Should -BeFalse
            $agg.Summary   | Should -Match 'DiskSpace'
            ($agg.Results | Where-Object { -not $_.Passed }).CheckName | Should -Be 'DiskSpace'
        }
    }

    It 'skips the elevation check when -SkipElevation is set' {
        InModuleScope ODTPrerequisites {
            Mock Test-RunningAsElevated { [pscustomobject]@{ CheckName='Elevation'; Passed=$false; Details='not elevated' } }
            Mock Test-PendingReboot     { [pscustomobject]@{ CheckName='PendingReboot'; Passed=$true;  Details='ok' } }
            Mock Test-FreeDiskSpace     { [pscustomobject]@{ CheckName='DiskSpace'; Passed=$true; Details='ok' } }

            $agg = Invoke-ODTPrerequisiteChecks -SkipElevation
            $agg.AllPassed | Should -BeTrue
            $agg.Results.CheckName | Should -Not -Contain 'Elevation'
        }
    }

    It 'reports a pending reboot as WARN at severity 2 and does not block' {
        InModuleScope ODTPrerequisites {
            Mock Test-RunningAsElevated { [pscustomobject]@{ CheckName='Elevation'; Passed=$true; Details='ok' } }
            Mock Test-PendingReboot     { [pscustomobject]@{ CheckName='PendingReboot'; Passed=$false; Details='Pending reboot indicators: CBS RebootPending' } }
            Mock Test-FreeDiskSpace     { [pscustomobject]@{ CheckName='DiskSpace'; Passed=$true; Details='ok' } }

            $agg = Invoke-ODTPrerequisiteChecks
            $agg.AllPassed | Should -BeTrue
            $agg.Warnings  | Should -Be @('PendingReboot')
            $agg.Summary   | Should -Be 'Prerequisite checks passed with warnings: PendingReboot'

            $reboot = $agg.Results | Where-Object CheckName -eq 'PendingReboot'
            $reboot.Status   | Should -Be 'WARN'
            $reboot.Severity | Should -Be 2
            $reboot.Details  | Should -Be 'Pending reboot indicators: CBS RebootPending. Advisory only, not blocking.'
        }
    }

    It 'still blocks on a failed blocking check when a reboot is also pending, and names only the blocker' {
        InModuleScope ODTPrerequisites {
            Mock Test-RunningAsElevated { [pscustomobject]@{ CheckName='Elevation'; Passed=$true; Details='ok' } }
            Mock Test-PendingReboot     { [pscustomobject]@{ CheckName='PendingReboot'; Passed=$false; Details='Pending reboot indicators: CBS RebootPending' } }
            Mock Test-FreeDiskSpace     { [pscustomobject]@{ CheckName='DiskSpace'; Passed=$false; Details='too small' } }

            $agg = Invoke-ODTPrerequisiteChecks
            $agg.AllPassed | Should -BeFalse
            $agg.Summary   | Should -Be 'Prerequisite checks failed: DiskSpace'
            ($agg.Results | Where-Object CheckName -eq 'DiskSpace').Status   | Should -Be 'FAIL'
            ($agg.Results | Where-Object CheckName -eq 'DiskSpace').Severity | Should -Be 3
        }
    }

    It 'gives every result a Status and Severity the scripts can log directly' {
        InModuleScope ODTPrerequisites {
            Mock Test-RunningAsElevated { [pscustomobject]@{ CheckName='Elevation'; Passed=$true; Details='ok' } }
            Mock Test-PendingReboot     { [pscustomobject]@{ CheckName='PendingReboot'; Passed=$true; Details='ok' } }
            Mock Test-FreeDiskSpace     { [pscustomobject]@{ CheckName='DiskSpace'; Passed=$true; Details='ok' } }

            $agg = Invoke-ODTPrerequisiteChecks
            $agg.Summary | Should -Be 'All prerequisite checks passed.'
            @($agg.Warnings).Count | Should -Be 0
            foreach ($r in $agg.Results) {
                $r.Status   | Should -Be 'PASS'
                $r.Severity | Should -Be 1
            }
        }
    }

    It 'treats only PendingReboot as advisory' {
        InModuleScope ODTPrerequisites {
            $script:AdvisoryChecks | Should -Be @('PendingReboot')
        }
    }

    It 'does not include a NoRunningSetup check (concurrency is delegated to ODT via exit codes)' {
        InModuleScope ODTPrerequisites {
            Mock Test-RunningAsElevated { [pscustomobject]@{ CheckName='Elevation'; Passed=$true; Details='ok' } }
            Mock Test-PendingReboot     { [pscustomobject]@{ CheckName='PendingReboot'; Passed=$true; Details='ok' } }
            Mock Test-FreeDiskSpace     { [pscustomobject]@{ CheckName='DiskSpace'; Passed=$true; Details='ok' } }

            $agg = Invoke-ODTPrerequisiteChecks
            $agg.Results.CheckName | Should -Not -Contain 'NoRunningSetup'
            ($agg.Results).Count   | Should -Be 3
        }
    }
}

Describe 'Entry scripts log prerequisites with the Status and Severity the module assigns' {
    # A script that derived PASS / FAIL from .Passed itself would log a pending
    # reboot as a severity-3 FAIL and then carry on, which reads like a bug.

    BeforeDiscovery {
        $root = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')
        $script:EntryScripts = foreach ($product in 'M365Apps', 'Visio', 'Project', 'LanguagePacks') {
            Get-ChildItem -LiteralPath (Join-Path $root $product) -File |
                Where-Object { $_.Name -like 'Install-*.ps1' -or $_.Name -like 'Uninstall-*.ps1' } |
                ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
        }
    }

    It '<Name> logs $r.Status at $r.Severity' -ForEach $script:EntryScripts {
        $text = Get-Content -LiteralPath $Path -Raw
        $text | Should -Match ([regex]::Escape('-f $r.CheckName, $r.Status, $r.Details) -Severity $r.Severity'))
        $text | Should -Not -Match "else \{ 'FAIL' \}"
    }
}
