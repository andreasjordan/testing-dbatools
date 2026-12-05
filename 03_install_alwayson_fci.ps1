[CmdletBinding()]
param (
    [string]$ClusterName = 'CLUSTER01',
    [string[]]$ClusterNodes = @('SQL01', 'SQL02'),
    [string]$SqlNetworkName = 'FCI01',
    [string]$SqlInstance = 'MSSQLSERVER',
    [string]$SqlIP = '192.168.3.71',
    [string]$SqlIPSubnet = '255.255.255.0',
    [string]$SqlVersion = 2025,
    # The first node runs the instance, the second takes it on failover. FCI02 prefers the other node.
    [string[]]$PreferredOwners = @("SQL01", "SQL02")
)

$ErrorActionPreference = 'Stop'

Import-Module -Name PSFramework
Import-Module -Name ActiveDirectory
Import-Module -Name dbatools

$installCredential = [PSCredential]::new("ORDIX\Admin", (ConvertTo-SecureString -String 'P@ssw0rd' -AsPlainText -Force))
$sqlServiceCredential = [PSCredential]::new("ORDIX\gMSA-SQLServer$", [SecureString]::new())

Write-PSFMessage -Level Verbose -Message "Getting owner node for available disks"
$ownerNode = (Get-ClusterGroup -Cluster $ClusterName -Name 'Available Storage').OwnerNode.Name
if ($ownerNode -ne $ClusterNodes[0]) {
    Write-PSFMessage -Level Verbose -Message "Moving available disks to first node"
    $null = Move-ClusterGroup -Cluster $ClusterName -Name 'Available Storage' -Node $ClusterNodes[0]
}

Write-PSFMessage -Level Verbose -Message "Getting drive letter for $SqlInstance"
$cimSession = New-CimSession -ComputerName $ClusterNodes[0]
$driveLetter = (Get-Volume -CimSession $cimSession -FileSystemLabel $SqlInstance).DriveLetter
Write-PSFMessage -Level Verbose -Message "Using drive letter $driveLetter"
$cimSession | Remove-CimSession

$paramsInstallFailoverCluster = @{
    ComputerName       = $ClusterNodes[0]
    InstanceName       = $SqlInstance
    Version            = $SqlVersion

    Configuration      = @{
        ACTION                     = 'InstallFailoverCluster'
        FAILOVERCLUSTERNETWORKNAME = $SqlNetworkName
        FAILOVERCLUSTERDISKS       = "Cluster Disk $SqlInstance"
        FAILOVERCLUSTERGROUP       = "SQL Server ($SqlInstance)"
        FAILOVERCLUSTERIPADDRESSES = "IPv4;$SqlIP;Cluster Network Public;$SqlIPSubnet"
        INSTALLSQLDATADIR          = "$($driveLetter):\$SqlInstance"
    }

    Feature            = 'Engine'
    AuthenticationMode = 'Mixed'
    AdminAccount       = $installCredential.UserName

    EngineCredential   = $sqlServiceCredential
    AgentCredential    = $sqlServiceCredential
    Path               = '\\fs\Software\SQLServer\ISO'
    UpdateSourcePath   = '\\fs\Software\SQLServer\CU'
    Restart            = $true
    Credential         = $installCredential
    Confirm            = $false
}

$paramsAddNode = @{
    ComputerName       = $ClusterNodes[1]
    InstanceName       = $SqlInstance
    Version            = $SqlVersion

    Configuration      = @{ ACTION = 'AddNode' }

    EngineCredential   = $sqlServiceCredential
    AgentCredential    = $sqlServiceCredential
    Path               = '\\fs\Software\SQLServer\ISO'
    UpdateSourcePath   = '\\fs\Software\SQLServer\CU'
    Restart            = $true
    Credential         = $installCredential
    Confirm            = $false
}

Write-PSFMessage -Level Host -Message "Installing first node"

$result = Install-DbaInstance @paramsInstallFailoverCluster
if (-not $result.Successful) {
    throw "Failed to install SQL Server on $($paramsInstallFailoverCluster.ComputerName)"
}
$null = Connect-DbaInstance -SqlInstance "$SqlNetworkName\$SqlInstance" -TrustServerCertificate

Write-PSFMessage -Level Host -Message "Installing second node"

$result = Install-DbaInstance @paramsAddNode
if (-not $result.Successful) {
    throw "Failed to install SQL Server on $($paramsAddNode.ComputerName)"
}

Write-PSFMessage -Level Host -Message "Disabling the CEIP telemetry service"
# Setup installs a telemetry service for the instance on both nodes and makes it a resource of the clustered role. It
# takes 40 to 80 MB on every node, also on the one where the instance does not run, and no test needs it (2026-12-05).
# With the service disabled that resource fails and the whole role shows as failed, so the resource goes first.
# Nothing depends on it.
$ceipResourceName = "SQL Server CEIP ($SqlInstance)"
$ceipServiceName = if ($SqlInstance -eq "MSSQLSERVER") { "SQLTELEMETRY" } else { "SQLTELEMETRY`$$SqlInstance" }
if (Get-ClusterResource -Cluster $ClusterName -Name $ceipResourceName -ErrorAction SilentlyContinue) {
    $null = Stop-ClusterResource -Cluster $ClusterName -Name $ceipResourceName
    Remove-ClusterResource -Cluster $ClusterName -Name $ceipResourceName -Force
}
Invoke-Command -ComputerName $ClusterNodes -ArgumentList $ceipServiceName -ScriptBlock {
    param($ServiceName)
    $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($service) {
        $service | Stop-Service -Force
        $service | Set-Service -StartupType Disabled
    }
}

Write-PSFMessage -Level Host -Message "Setting the preferred owners"
# FCI01 runs on SQL01 and FCI02 on SQL02, so that each node carries one instance. On 2026-12-05 both ran on SQL01,
# which had 0.9 GB available, while SQL02 ran none. With immediate failback a role goes back to its node when that
# node comes up after the other one, as it may at every start of the lab.
$clusterGroupName = "SQL Server ($SqlInstance)"
$null = Set-ClusterOwnerNode -Cluster $ClusterName -Group $clusterGroupName -Owners $PreferredOwners
$clusterGroup = Get-ClusterGroup -Cluster $ClusterName -Name $clusterGroupName
$clusterGroup.AutoFailbackType = 1
if ($clusterGroup.OwnerNode.Name -ne $PreferredOwners[0]) {
    $null = Move-ClusterGroup -Cluster $ClusterName -Name $clusterGroupName -Node $PreferredOwners[0]
}

Write-PSFMessage -Level Host -Message 'Finished'
