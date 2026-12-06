param(
    [int]$NumberOfTestsToTest = 1000,
    [int]$NumberOfTestsToSkip = 0,
    [string]$CommandToStartWith,
    [switch]$ContinueOnFailure,
    [switch]$SkipEnvironmentTest,
    [switch]$TestForWarnings,
    [string]$StatusUrl = $Env:MyStatusUrl,
    # The default comes from the machine environment variable that the lab setup writes,
    # so that a lab with another primary configuration only has to set it in one place.
    [string]$ConfigFilename = $(if ($Env:MyConfigFilename) { $Env:MyConfigFilename } else { 'TestConfig_remote_instances.ps1' }),
    # These have to be keys of $TestsRunGroups in dbatools\tests\pester.groups.ps1
    [ValidateSet('SINGLE', 'MULTI', 'COPY', 'HADR', 'RESTART', '2008R2SP2Express')]
    [string]$Scenario,
    # Runs everything except this scenario group. Lets a second set run beside one whose Hadr instance is in the
    # same cluster: the rest of the suite in parallel, the HADR group alone afterwards.
    [ValidateSet('SINGLE', 'MULTI', 'COPY', 'HADR', 'RESTART', '2008R2SP2Express')]
    [string]$ExcludeScenario,
    # Processes the test files from Z to A. Two runs started together stay in lockstep for the whole day, so they
    # hit the shared surfaces (ADMIN01, the Azure SQL Database) in the same file at the same moment; started in
    # opposite directions they cross once.
    [switch]$ReverseOrder,
    [hashtable]$Config,
    [switch]$CheckSleepingConnections,
    # Hands the test files to a new PowerShell process every this many files. The process that runs the tests grows by
    # 4 to 8 MB of unmanaged memory per file and never gives it back, so a full run in one process peaked at about
    # 5.8 GB on ADMIN01 (2026-11-25). With a new process per chunk the peak is what one chunk takes, and every chunk
    # starts with fresh connection pools. This process then only hands out the chunks and writes the first and the
    # last line of the result file. 0 runs every file in this process, as before.
    [int]$RecycleAfter = 100,
    # Set by the run itself for the processes it starts, see RecycleAfter: the file with the chunk of test files and
    # the settings of the run. Not meant to be passed by hand.
    [string]$WorkerStateFile
)

$ErrorActionPreference = 'Stop'

$githubBase   = 'C:\GitHub'

$dbatoolsBase = "$githubBase\dbatools"
$testingBase = "$githubBase\testing-dbatools"

# A process started for one chunk of a recycled run takes the settings of the run that started it.
$workerState = $null
if ($WorkerStateFile) {
    $workerState = Import-Clixml -Path $WorkerStateFile
    $ConfigFilename = $workerState.ConfigFilename
    $Config = $workerState.Config
    $StatusUrl = $workerState.StatusUrl
    $ContinueOnFailure = [switch]$workerState.ContinueOnFailure
    $SkipEnvironmentTest = [switch]$workerState.SkipEnvironmentTest
    $TestForWarnings = [switch]$workerState.TestForWarnings
    $CheckSleepingConnections = [switch]$workerState.CheckSleepingConnections
}

$configFile = "$testingBase\$ConfigFilename"
$logPath    = "$testingBase\logs"

# One stamp per run: the result file and every warnings file of this run carry it, so two runs started
# side by side (say set03 and set04) never write to the same file, and a kept warnings file can be
# attributed to its run afterwards.
$runStamp = [datetime]::Now.ToString("yyyyMMdd_HHmmss")
# The scenario part of the file name says what was filtered: "HADR", "notHADR" or nothing.
$scenarioTag = "$Scenario$(if ($ExcludeScenario) { "not$ExcludeScenario" })"
$resultsFileName = "$logPath\results_$($scenarioTag)_$runStamp.txt"
# The processes of a recycled run all write into the result file of the run, and their warnings files carry its stamp.
if ($workerState) {
    $runStamp = $workerState.RunStamp
    $resultsFileName = $workerState.ResultsFileName
}

$start = Get-Date

# Defined this early on purpose: the trap below is active for the whole script, so a run that dies
# before the tests even start - a config that does not load, a module that does not import - has to
# find this function already. Functions only exist once their definition has run.
# The last line of the result file says how the run ended. Without it a short result file cannot be
# told apart from a run that is still going. The trap below covers a run that dies with an error.
$runEndWritten = $false

# Every line of the result file is appended with the file opened for a moment. Anything else that has the file
# open without sharing writes at that very moment - an antivirus scan, a reader looking at the running run -
# makes Add-Content fail with "being used by another process". On 2026-09-19 a single such miss killed a full
# run after 63 files, so retry a few times before giving up on the run.
function Add-ResultLine {
    param([string]$Line)
    $attempt = 0
    while ($true) {
        try {
            Add-Content -Path $resultsFileName -Value $Line -ErrorAction Stop
            return
        } catch [System.IO.IOException] {
            $attempt++
            if ($attempt -ge 10) {
                throw
            }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Write-RunEnd {
    param([string]$Reason)
    if ($script:runEndWritten) {
        return
    }
    $script:runEndWritten = $true
    # A process of a recycled run reports to the run that started it, and that run writes the one RunEnd line.
    if ($WorkerStateFile) {
        # A process that dies before it has set its progress has completed nothing, not minus the files before its chunk.
        $workerResult = [PSCustomObject]@{
            CompletedCount = [Math]::Max(0, [int]$progressCompleted - [int]$workerState.ProgressOffset)
            StopReason     = $Reason
        }
        $workerResult | Export-Clixml -Path "$WorkerStateFile.result"
        return
    }
    $runEndInfo = [ordered]@{
        Type            = "RunEnd"
        EndTime         = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        DurationMinutes = [int]((Get-Date) - $start).TotalMinutes
        TestFileCount   = $(if ($null -eq $tests) { 0 } else { @($tests).Count })
        CompletedCount  = [int]$progressCompleted
        StoppedEarly    = ($null -eq $tests -or $progressCompleted -lt @($tests).Count)
        StopReason      = $Reason
    }
    Add-ResultLine -Line ($runEndInfo | ConvertTo-Json -Compress)
}

trap {
    # Say what happened before anything else. The trap fires for the whole script, and if the call
    # below failed its own error would replace the message of the error that got us here.
    Write-Host "The run died with an error: $($_.Exception.Message)"
    Write-Host $_.InvocationInfo.PositionMessage
    if (Get-Command -Name Write-RunEnd -ErrorAction SilentlyContinue) {
        Write-RunEnd -Reason "the run died with an error: $($_.Exception.Message)"
    }
    break
}



function Send-Status {
    Param([string]$Message)
    if ($StatusUrl) {
        $requestParams = @{
            Uri             = $StatusUrl
            Method          = 'Post'
            ContentType     = 'application/json'
            Body            = @{
                IP      = '127.0.0.1'
                Host    = 'localhost'
                Message = $Message
            } | ConvertTo-Json -Compress
            UseBasicParsing = $true
        }
        try {
            $null = Invoke-WebRequest @requestParams
        } catch {
            Write-Warning -Message "Failed to send status: $_"
        }
    }
}




Import-Module "$dbatoolsBase\dbatools.psm1" -Force

. "$testingBase\Get-TestFileResult.ps1"

$TestConfig = Get-TestConfig -LocalConfigPath $configFile
if ($Config) {
    foreach ($cfg in $Config.GetEnumerator()) {
        Add-Member -InputObject $TestConfig -MemberType NoteProperty -Name $cfg.Name -Value $cfg.Value -Force
    }
}

# Every set has its own temp folder below the shared one, see TestConfig_remote_instances.ps1. Create it on
# demand, so that a fresh lab or a new set does not fail its first environment test on a missing folder.
if ($TestConfig.Temp -and -not (Test-Path -Path $TestConfig.Temp)) {
    $null = New-Item -ItemType Directory -Path $TestConfig.Temp
}

$tests = Get-ChildItem -Path "$dbatoolsBase\tests\*.Tests.ps1" | Sort-Object -Property Name

# Filter tests based on script parameters

if ($Scenario) {
    . "$dbatoolsBase\tests\appveyor.common.ps1"
    . "$dbatoolsBase\tests\pester.groups.ps1"
    $tests = Get-TestsForScenario -Scenario $Scenario -AllTest $tests
}

if ($ExcludeScenario) {
    if (-not $Scenario) {
        . "$dbatoolsBase\tests\appveyor.common.ps1"
        . "$dbatoolsBase\tests\pester.groups.ps1"
    }
    $excludedTests = Get-TestsForScenario -Scenario $ExcludeScenario -AllTest $tests
    $tests = $tests | Where-Object { $_.Name -notin $excludedTests.Name }
}

if ($CommandToStartWith) {
    # We need @( ) here, because with only one test left, $tests.Name would be a string
    # and IndexOf would search for a character instead of a filename.
    $commandIndex = @($tests.Name).IndexOf("$CommandToStartWith.Tests.ps1")
    if ($commandIndex -ge 0) {
        # A reversed run goes from Z to A, so resuming it means everything from the command down to A.
        if ($ReverseOrder) {
            $tests = $tests[0..$commandIndex]
        } else {
            $tests = $tests[$commandIndex..($tests.Count - 1)]
        }
    } else {
        Write-Warning -Message "No test for [$CommandToStartWith] found"
        break
    }
}

# Reversed before the files to skip and to test are counted, so that both count from where the run starts. Counted
# first, a reversed run with -CommandToStartWith and -NumberOfTestsToTest ran the first files from the A end instead of
# the files from the command downwards.
if ($ReverseOrder) {
    $tests = @($tests)
    [array]::Reverse($tests)
}

$tests = $tests | Select-Object -First $NumberOfTestsToTest -Skip $NumberOfTestsToSkip

# The run that started this process has already selected and ordered the test files; this process runs its chunk.
if ($workerState) {
    $tests = $workerState.TestPaths | ForEach-Object { Get-Item -Path $PSItem }
}

#$ProgressPreference = 'SilentlyContinue'
#Get-Date
#Install-DbaSqlPackage
#Get-Date
#$ProgressPreference = 'Continue'

# dbatools moved to Pester 6, the CI pins 6.0.0 in tests\appveyor.prep.ps1.
Import-Module -Name Pester -MinimumVersion 6.0

# The first line of the result file describes the run itself. Without it a result file from last
# week cannot be attributed to a branch, a configuration or a lab any more.
$gitBranch = $null
$gitCommit = $null
$gitIsDirty = $null
try {
    $gitBranch  = & git -C $dbatoolsBase rev-parse --abbrev-ref HEAD 2>$null
    $gitCommit  = & git -C $dbatoolsBase rev-parse --short HEAD 2>$null
    $gitIsDirty = [bool](& git -C $dbatoolsBase status --porcelain 2>$null)
} catch {
    Write-Warning -Message "Could not read the git state of $dbatoolsBase : $_"
}

$configuredInstances = [ordered]@{ }
$TestConfig.PSObject.Properties |
    Where-Object { $_.Name -match "^Instance" -and $_.Value -is [string] -and $_.Value } |
    ForEach-Object { $configuredInstances[$_.Name] = $_.Value }

$runStartInfo = [ordered]@{
    Type            = "RunStart"
    StartTime       = $start.ToString("yyyy-MM-dd HH:mm:ss")
    ComputerName    = $Env:COMPUTERNAME
    # Several test files skip their integration tests on PowerShell 7, so the edition decides which
    # tests run at all. Without it in the header, two runs of the same suite cannot be compared.
    PSVersion       = $PSVersionTable.PSVersion.ToString()
    PSEdition       = "$($PSVersionTable.PSEdition)"
    DbatoolsPath    = (Get-Module -Name dbatools).Path
    DbatoolsBranch  = $gitBranch
    DbatoolsCommit  = $gitCommit
    DbatoolsIsDirty = $gitIsDirty
    PesterVersion   = (Get-Module -Name Pester).Version.ToString()
    ConfigFilename  = $ConfigFilename
    Scenario        = $Scenario
    ExcludeScenario = $ExcludeScenario
    TestFileCount   = @($tests).Count
    Instances       = $configuredInstances
    Parameters      = [ordered]@{
        NumberOfTestsToTest      = $NumberOfTestsToTest
        NumberOfTestsToSkip      = $NumberOfTestsToSkip
        CommandToStartWith       = $CommandToStartWith
        ContinueOnFailure        = [bool]$ContinueOnFailure
        SkipEnvironmentTest      = [bool]$SkipEnvironmentTest
        TestForWarnings          = [bool]$TestForWarnings
        ReverseOrder             = [bool]$ReverseOrder
        CheckSleepingConnections = [bool]$CheckSleepingConnections
        RecycleAfter             = $RecycleAfter
        Config                   = $Config
    }
}
# A process of a recycled run adds its test files to the result file of the run, which has this line already.
if (-not $workerState) {
    Add-ResultLine -Line ($runStartInfo | ConvertTo-Json -Compress -Depth 6)
}

Write-Host "Writing results to $resultsFileName"

$progressParameter = @{ Id = Get-Random ; Activity = 'Running tests' }
$progressTotal = $tests.Count
$progressCompleted = 0
$progressStart = Get-Date
# A process of a recycled run counts on from where the run stands, so the progress and the status cover the whole run.
if ($workerState) {
    $progressTotal = $workerState.ProgressTotal
    $progressCompleted = $workerState.ProgressOffset
    $progressStart = $workerState.ProgressStart
}
# Reported in the progress status before the first test has measured it.
$usedMemory = 0
$stopReason = $null

# A recycled run, see RecycleAfter: every chunk of test files runs in a new process of the same PowerShell edition,
# one after another. This process waits for each of them and stops where a chunk stopped.
$testsInThisProcess = $tests
if (-not $workerState -and $RecycleAfter -gt 0 -and @($tests).Count -gt $RecycleAfter) {
    $testsInThisProcess = @()
    $allTestPaths = @($tests.FullName)
    $workerExecutable = (Get-Process -Id $PID).Path
    $workerStateFileName = "$logPath\worker_$runStamp.clixml"
    for ($chunkStart = 0; $chunkStart -lt $allTestPaths.Count; $chunkStart += $RecycleAfter) {
        $chunkEnd = [Math]::Min($chunkStart + $RecycleAfter, $allTestPaths.Count) - 1
        $chunkState = [PSCustomObject]@{
            TestPaths                = $allTestPaths[$chunkStart..$chunkEnd]
            RunStamp                 = $runStamp
            ResultsFileName          = $resultsFileName
            ConfigFilename           = $ConfigFilename
            Config                   = $Config
            StatusUrl                = $StatusUrl
            ContinueOnFailure        = [bool]$ContinueOnFailure
            SkipEnvironmentTest      = [bool]$SkipEnvironmentTest
            TestForWarnings          = [bool]$TestForWarnings
            CheckSleepingConnections = [bool]$CheckSleepingConnections
            ProgressOffset           = $chunkStart
            ProgressTotal            = $allTestPaths.Count
            ProgressStart            = $progressStart
        }
        $chunkState | Export-Clixml -Path $workerStateFileName
        Write-Host "$((Get-Date).ToString("HH:mm:ss")) Starting a new process for the test files $($chunkStart + 1) to $($chunkEnd + 1) of $($allTestPaths.Count)"
        & $workerExecutable -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -WorkerStateFile $workerStateFileName
        $workerExitCode = $LASTEXITCODE
        $workerResultFileName = "$workerStateFileName.result"
        if (Test-Path -Path $workerResultFileName) {
            $chunkResult = Import-Clixml -Path $workerResultFileName
            Remove-Item -Path $workerResultFileName
        } else {
            $chunkResult = [PSCustomObject]@{
                CompletedCount = 0
                StopReason     = "the process for the test files $($chunkStart + 1) to $($chunkEnd + 1) ended without a result (exit code $workerExitCode)"
            }
        }
        $progressCompleted += $chunkResult.CompletedCount
        if ($chunkResult.StopReason) {
            $stopReason = $chunkResult.StopReason
            break
        }
    }
    Remove-Item -Path $workerStateFileName
}

foreach ($test in $testsInThisProcess) {
    # $test = $tests[0]

    $progressParameter.Status = "$progressCompleted of $progressTotal tests completed ($usedMemory MB used by the last test)"
    $progressParameter.CurrentOperation = "processing $($test.Name)"
    $progressParameter.PercentComplete = $progressCompleted * 100 / $progressTotal
    if ($progressParameter.PercentComplete -gt 0) {
        $progressParameter.SecondsRemaining = ((Get-Date) - $progressStart).TotalSeconds / $progressParameter.PercentComplete * (100 - $progressParameter.PercentComplete)
    }
    Write-Progress @progressParameter

    # We scan the test file for the configuration keys it uses, so that we know
    # which instances have to be checked for leftovers after the test has run.
    $content = Get-Content -Path $test.FullName
    $instanceNames = foreach ($line in $content) {
        $code = $line -replace '#.*$',''
        [regex]::Matches($code, '\$TestConfig\.Instance(\w+)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) | ForEach-Object { $_.Groups[1].Value }
    }
    $instanceNames = $instanceNames | Sort-Object -Unique
    $usedInstances = $instanceNames | ForEach-Object { $TestConfig."Instance$PSItem" } | Where-Object { $_ -is [string] -and $_ } | Sort-Object -Unique
    Write-Warning -Message "Using instances: $($usedInstances -join ', ')"
    Write-Warning -Message "Running $($test.FullName)"

    $failure = $false
    $warnings = $null
    $startMemory = [int]([System.GC]::GetTotalMemory($false)/1MB)
    $startPrivateMB = [int]((Get-Process -Id $PID).PrivateMemorySize64/1MB)

    $warningsFile = "$logPath\$($test.Name).warnings_$runStamp.txt"
    if ($TestForWarnings) {
        $resultTest = Invoke-Pester -Path $test.FullName -Output Detailed -PassThru 3> $warningsFile
        $warnings = Get-Content -Path $warningsFile
        if ($warnings) {
            $warnings | ForEach-Object { Write-Warning -Message $_ }
            $failure = $true
        } else {
            Remove-Item -Path $warningsFile
        }
    } else {
        $resultTest = Invoke-Pester -Path $test.FullName -Output Detailed -PassThru
    }
    # Not only FailedCount: a file that throws during discovery has no failed tests at all,
    # because it never got as far as having tests, so it would pass unnoticed here.
    if ($resultTest.FailedCount -gt 0 -or $resultTest.Result -eq "Failed") {
        $failure = $true
    }

    $usedMemory = [int]([System.GC]::GetTotalMemory($false)/1MB) - $startMemory

    # The managed heap that $usedMemory measures is only part of the picture: SMO, SqlClient and the
    # loaded assemblies live outside it. So we also record the private bytes of the whole runner,
    # which is the number that shows whether a long run grows without giving the memory back.
    $processPrivateMB = [int]((Get-Process -Id $PID).PrivateMemorySize64/1MB)
    $usedPrivateMB = $processPrivateMB - $startPrivateMB

    $resultEnvironment = $null
    if (-not $SkipEnvironmentTest) {
        $resultEnvironment = Invoke-Pester -Path "$testingBase\TestEnvironment.Tests.ps1" -Output None -PassThru
        if ($resultEnvironment.Result -ne 'Passed') {
            Write-Warning -Message "Environment test failed: $($resultEnvironment.Failed.ExpandedPath)"
            $failure = $true
        }
    }

    # On pwsh the connection pool of this process does not recover once the server has killed its pooled
    # sessions (a test that drops a database kills the sessions parked in it): every later connect to that
    # instance fails after 60 s with "obtaining a connection from the pool ... max pool size was reached",
    # for the rest of the run (2026-08-31, twice on 2026-09-19). Clearing the pools gives the next file a
    # fresh pool. The file that hit it stays failed, so the result file still shows where it happened.
    $poolMessages = @($resultTest.Failed, $resultTest.FailedBlocks, $resultEnvironment.Failed, $resultEnvironment.FailedBlocks) |
        ForEach-Object { $_.ErrorRecord.Exception.Message } |
        Where-Object { $_ -match "obtaining a connection from the pool" }
    if ($poolMessages) {
        Write-Warning -Message "Connection pool timeout seen in $($test.Name), clearing the connection pools of this process"
        Clear-DbaConnectionPool
    }

    if (Get-Module -Name dbatools | Where-Object { $_.Version.Major -gt 0 }) {
        Write-Warning -Message "dbatools was loaded"
        $failure = $true
    }

    # Connections that the test did not close are a common source of problems in later tests,
    # so we can count them - but only on request, as this costs a query per instance and test.
    $sleepingProcs = $null
    if ($CheckSleepingConnections -and $usedInstances) {
        $sleepingProcs = @(Get-DbaProcess -SqlInstance $usedInstances | Where-Object { $_.Program -match 'dbatools' -and $_.Status -eq 'sleeping' }).Count
    }

    $sleepingProcsInfo = if ($null -ne $sleepingProcs) { "$sleepingProcs sleeping / " } else { '' }
    Write-Host "`n$((Get-Date).ToString("HH:mm:ss")) ========= $sleepingProcsInfo$usedMemory MB used / $([int]([System.GC]::GetTotalMemory($false)/1MB)) MB total / $processPrivateMB MB private ==========`n"

    $splatTestFileResult = @{
        PesterResult      = $resultTest
        Path              = $test.FullName
        EnvironmentResult = $resultEnvironment
        Warning           = $warnings
        UsedMemoryMB      = $usedMemory
        UsedPrivateMB     = $usedPrivateMB
        ProcessPrivateMB  = $processPrivateMB
        UsedInstances     = $usedInstances
        SleepingProcs     = $sleepingProcs
    }
    $resultInfo = Get-TestFileResult @splatTestFileResult
    # Depth matters here: the default of 2 truncates every failure to "@{TargetObject=; Exception=}",
    # which turns a finished run into a log that says what failed but not why.
    Add-ResultLine -Line ($resultInfo | ConvertTo-Json -Compress -Depth 6)

    # A process that still has room is under no pressure to collect. On 2026-12-05 Set-DbaNetworkCertificate.Tests.ps1
    # left 1.35 GB of garbage on the managed heap of a fresh chunk process, and it stayed there for the remaining 46
    # files of the chunk (2.2 GB private after that file, 3.0 GB at the end of the chunk). A full collection after
    # every file gives that memory back before the next file starts. It runs after the result line, so no file's
    # duration includes it.
    [System.GC]::Collect()
    [System.GC]::WaitForPendingFinalizers()
    [System.GC]::Collect()

#    $null = Get-DbaConnectedInstance | Disconnect-DbaInstance
#    Clear-DbaConnectionPool
#    [System.GC]::Collect()

    $progressCompleted++

    if ($failure -and -not $ContinueOnFailure) {
        Send-Status -Message "TEST FAILED: $($test.Name)"
        $stopReason = "stopped at the first failure: $($test.Name)"
        break
    }
    Send-Status -Message "Test $progressCompleted of $progressTotal ok: $($test.Name)"
}
Write-Progress @progressParameter -Completed

Write-RunEnd -Reason $stopReason

if (-not $workerState) {
    Write-Host "Finished $progressCompleted tests in $([int]((Get-Date) - $start).TotalMinutes) minutes"
}
Write-Host "Results written to $resultsFileName"
