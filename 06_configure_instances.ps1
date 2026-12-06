[CmdletBinding()]
param (
    [string[]]$SqlInstances = @('FCI01', 'FCI02\SQL2022', 'SQL03\SQL2025', 'SQL03\SQL2022', 'SQL03\SQL2019', 'SQL04\SQL2025', 'SQL04\SQL2022', 'SQL04\SQL2019'),
    # SQL04\SQL2022 is the Hadr instance of TestConfig_remote_set04.ps1 since 2026-09-19.
    [string[]]$HadrInstances = @('SQL03\SQL2025', 'SQL04\SQL2025', 'SQL04\SQL2022'),
    # The first one gets the AG certificate, every other one a copy of it. A single instance is fine.
    # SQL04\SQL2025 is Hadr enabled but has no AG certificate since 2026-09-20: it is the InstanceSingle of
    # TestConfig_remote_set04.ps1, and a second certificate in master broke every test there that creates a
    # database encryption key or an encrypted backup without naming a certificate.
    # TestConfig_remote_instances.ps1 lists the same instances as AgCertificateInstances.
    [string[]]$AgCertificateInstances = @('SQL03\SQL2025', 'SQL04\SQL2022'),
    # Instances whose service configuration the RESTART tests change need a static port, so that
    # Set-DbaTcpPort.Tests.ps1 can put it back. TestConfig_remote_instances.ps1 lists the same ports.
    [hashtable]$StaticPorts = @{ 'SQL03\SQL2022' = 14333; 'SQL04\SQL2019' = 14334 },
    # Hosts whose local account lockout threshold is verified after the policy has been applied.
    # The policy itself is linked to the OU, so every host in it gets the threshold either way.
    # SQL01 and SQL02 are the nodes of FCI01, the InstanceSingle of TestConfig_remote_setFCI.ps1, on which
    # Set-DbaLogin.Tests.ps1 locks out a login.
    [string[]]$LockoutComputers = @("SQL01", "SQL02", "SQL03", "SQL04")
)

$ErrorActionPreference = 'Stop'

Import-Module -Name PSFramework
Import-Module -Name ActiveDirectory
Import-Module -Name dbatools

Write-PSFMessage -Level Host -Message 'Enabling remote DAC'
$null = Set-DbaSpConfigure -SqlInstance $SqlInstances -Name RemoteDacConnectionsEnabled -Value $true

Write-PSFMessage -Level Host -Message "Setting max server memory"
# SQL03 and SQL04 have 4 GB for three instances each, SQL01 and SQL02 2.5 GB for one failover cluster instance each
# (two while the other node is down), so no instance may take all of it. An instance also takes 70 to 170 MB outside
# this setting and its agent about 55 MB, so three instances with 640 MB use about 2.5 GB and leave Windows 1.5 GB.
# With 768 MB on 3 GB, SQL03 had a median of 410 MB available during a full run (2026-12-05), and the low memory
# notifications pushed the target of SQL03\SQL2022 down to 144 MB. The installation leaves the setting unlimited;
# TestEnvironment.Tests.ps1 checks the value.
$null = Set-DbaMaxMemory -SqlInstance $SqlInstances -Max 640

Write-PSFMessage -Level Host -Message 'Creating master key'
Invoke-DbaQuery -SqlInstance $SqlInstances -Query "CREATE MASTER KEY ENCRYPTION BY PASSWORD = '<StrongPassword>'"

Write-PSFMessage -Level Host -Message 'Configuration for advanced encryption tests'
$null = Set-DbaSpConfigure -SqlInstance $SqlInstances -Name ExtensibleKeyManagementEnabled -Value $true
Invoke-DbaQuery -SqlInstance $SqlInstances -Query "CREATE CRYPTOGRAPHIC PROVIDER dbatoolsci_AKV FROM FILE = '\\fs\appveyor-lab\keytests\ekm\Microsoft.AzureKeyVaultService.EKM.dll'"

if ($HadrInstances) {
    Write-PSFMessage -Level Host -Message 'Configuration for Availability Group tests'
    $null = Enable-DbaAgHadr -SqlInstance $HadrInstances -Force
}

if ($AgCertificateInstances) {
    Write-PSFMessage -Level Host -Message 'Creating the AG certificate'
    $null = New-DbaDbCertificate -SqlInstance $AgCertificateInstances[0] -Name dbatoolsci_AGCert -Subject 'AG Certificate'
    foreach ($agCertificateReplica in ($AgCertificateInstances | Select-Object -Skip 1)) {
        $null = Copy-DbaDbCertificate -Source $AgCertificateInstances[0] -Destination $agCertificateReplica -Certificate dbatoolsci_AGCert -SharedPath \\fs\Temp -Confirm:$false
    }
}

if ($StaticPorts.Count -gt 0) {
    Write-PSFMessage -Level Host -Message 'Configuration for service configuration tests'
    foreach ($staticPortInstance in $StaticPorts.Keys) {
        $null = Set-DbaNetworkConfiguration -SqlInstance $staticPortInstance -StaticPortForIPAll $StaticPorts[$staticPortInstance] -RestartService -Confirm:$false
    }
}

Write-PSFMessage -Level Host -Message "Configuration for login lockout tests"
# A SQL login can only be locked out when the host running the instance has an account lockout
# threshold, and SQL Server reads that from the local policy of the host. Set-DbaLogin.Tests.ps1
# fails five logons on purpose, so the threshold has to be 5 or lower.
#
# This used to be "net accounts /lockoutthreshold:5" on SQL03 and SQL04, which does not survive:
# the Default Domain Policy sets LockoutBadCount = 0, and security policy is re-applied to the
# local account database of every member server at boot and every 16 hours. On 2026-08-08 a reboot
# put the threshold back to Never and the unlock test failed in the lab.
#
# So the threshold is defined as policy instead. Account policy in a GPO linked to an OU applies to
# the local account database of the computers in that OU and leaves domain accounts alone, which is
# exactly the scope we want - a domain-wide threshold could lock out ORDIX\Admin or the gMSA.
$lockoutGpoName = "SQL Lab - Account Lockout"
$lockoutOu      = "OU=SqlComputer,DC=ordix,DC=local"

$null = Invoke-Command -ComputerName DC -ArgumentList $lockoutGpoName, $lockoutOu -ScriptBlock {
    param($GpoName, $TargetOu)

    $ErrorActionPreference = "Stop"
    Import-Module GroupPolicy
    Import-Module ActiveDirectory

    $gpo = Get-GPO -Name $GpoName -ErrorAction SilentlyContinue
    if (-not $gpo) {
        $gpo = New-GPO -Name $GpoName -Comment "Local account lockout threshold for the SQL Server test lab, needed by Set-DbaLogin.Tests.ps1."
    }

    # The GroupPolicy module has no cmdlet for account policy, it lives in GptTmpl.inf in SYSVOL.
    # LockoutDuration must not be lower than ResetLockoutCount or the client rejects the template.
    $guid       = "{$($gpo.Id)}"
    $policyRoot = "\\ordix.local\SYSVOL\ordix.local\Policies\$guid"
    $secEditDir = Join-Path -Path $policyRoot -ChildPath "Machine\Microsoft\Windows NT\SecEdit"
    $null = New-Item -ItemType Directory -Path $secEditDir -Force

    $gptTmpl = @"
[Unicode]
Unicode=yes
[System Access]
LockoutBadCount = 5
ResetLockoutCount = 10
LockoutDuration = 10
[Version]
signature="`$CHICAGO`$"
Revision=1
"@
    Set-Content -Path (Join-Path -Path $secEditDir -ChildPath "GptTmpl.inf") -Value $gptTmpl -Encoding Unicode

    # Without the Security client side extension the clients never read GptTmpl.inf, and without a
    # higher version number they do not notice that it changed.
    $gpoDn       = "CN=$guid,CN=Policies,CN=System,DC=ordix,DC=local"
    $adGpo       = Get-ADObject -Identity $gpoDn -Properties versionNumber, gPCMachineExtensionNames
    $version     = [int]$adGpo.versionNumber + 1
    $securityCse = "[{827D319E-6EAC-11D2-A4EA-00C04F79F83A}{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}]"

    $splatSetGpo = @{
        Identity = $gpoDn
        Replace  = @{
            versionNumber            = $version
            gPCMachineExtensionNames = $securityCse
        }
    }
    Set-ADObject @splatSetGpo
    Set-Content -Path (Join-Path -Path $policyRoot -ChildPath "GPT.INI") -Value "[General]`r`nVersion=$version" -Encoding ASCII

    $existingLink = (Get-GPInheritance -Target $TargetOu).GpoLinks | Where-Object DisplayName -eq $GpoName
    if (-not $existingLink) {
        $null = New-GPLink -Name $GpoName -Target $TargetOu -LinkEnabled Yes
    }
}

# The policy only reaches the hosts on the next refresh, so pull it now and check it arrived.
$lockoutState = Invoke-Command -ComputerName $LockoutComputers -ScriptBlock {
    $null = gpupdate /target:computer /force
    [PSCustomObject]@{
        Computer  = $env:COMPUTERNAME
        Threshold = (net accounts | Select-String -Pattern "Lockout threshold").ToString().Split(":")[1].Trim()
    }
}
foreach ($state in $lockoutState) {
    if ($state.Threshold -eq "5") {
        Write-PSFMessage -Level Host -Message "Lockout threshold on $($state.Computer) is $($state.Threshold)"
    } else {
        Write-PSFMessage -Level Warning -Message "Lockout threshold on $($state.Computer) is $($state.Threshold), expected 5"
    }
}

Write-PSFMessage -Level Host -Message "Configuration for Kerberos double hop tests"
# A linked server between instances on different hosts is a Kerberos double hop: the first
# instance must forward the identity of the caller to the second one. Without delegation rights
# on the service account the forwarded context degrades to anonymous and the target instance
# fails the login as NT AUTHORITY\ANONYMOUS LOGON. Instances on the same host never hit this,
# which is why only instance sets that pair two hosts as InstanceMulti1 and InstanceMulti2
# notice it, through Test-DbaLinkedServerConnection.Tests.ps1.
#
# Every instance runs under the same gMSA, so resource based constrained delegation from the
# account to itself covers every pair of instances in both directions, including instances and
# FCIs that do not exist yet. Unlike msDS-AllowedToDelegateTo this needs no SPN list, which
# would go stale whenever an instance with a dynamic port registers a new port at startup.
$sqlServiceAccount = "gMSA-SQLServer"
$serviceAccount = Get-ADServiceAccount -Identity $sqlServiceAccount -Properties PrincipalsAllowedToDelegateToAccount
if ($serviceAccount.PrincipalsAllowedToDelegateToAccount -contains $serviceAccount.DistinguishedName) {
    Write-PSFMessage -Level Host -Message "Resource based constrained delegation for $sqlServiceAccount is already configured"
} else {
    $delegationPrincipals = @($serviceAccount.PrincipalsAllowedToDelegateToAccount | Where-Object { $PSItem }) + $serviceAccount.DistinguishedName
    Set-ADServiceAccount -Identity $sqlServiceAccount -PrincipalsAllowedToDelegateToAccount $delegationPrincipals
    Write-PSFMessage -Level Host -Message "Resource based constrained delegation for $sqlServiceAccount is now configured"
}

Write-PSFMessage -Level Host -Message 'Finished'
