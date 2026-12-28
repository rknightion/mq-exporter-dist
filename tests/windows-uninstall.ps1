#requires -Version 5.1
param([string]$Installer)
# Exercise uninstall -Purge with a real service and real ACLs, without IBM MQ.
# Creates a service and files under Program Files: disposable Windows hosts only.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:MQ_DIST_DISPOSABLE_TEST -ne '1') { throw 'Disposable Windows fixture required' }
if ($PSVersionTable.PSVersion.Major -ne 5) { throw 'Windows PowerShell 5.1 required' }
function Assert-True($Value,[string]$Message) { if (-not $Value) { throw $Message } }
function Invoke-Tool([string]$File,[string[]]$Arguments) {
    $output = & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw ($File + ' failed, exit ' + $LASTEXITCODE + ': ' + ($output -join ' ')) }
}
# Only the product check is replaced; every other query reaches the real system.
function Get-CimInstance {
    [CmdletBinding()]
    param([Parameter(Position=0)][string]$ClassName,[string]$Filter)
    if ($ClassName -eq 'Win32_OperatingSystem') { return [pscustomobject]@{BuildNumber='17763';ProductType=3} }
    CimCmdlets\Get-CimInstance @PSBoundParameters
}
if (-not $Installer) { $Installer = Join-Path $PSScriptRoot '../install/install.ps1' }
$suffix = [Guid]::NewGuid().ToString('N').Substring(0,8)
$instanceName = 'purge' + $suffix
$serviceName = 'mq-exporter-' + $instanceName
$fixtureRoot = Join-Path $env:ProgramFiles ('MQ Uninstall Test ' + $suffix)
$fixtureDest = Join-Path $fixtureRoot $instanceName
$fixtureLogs = Join-Path $fixtureDest 'logs'
$outside = Join-Path $fixtureRoot 'outside'
$outsideFile = Join-Path $outside 'keep.txt'
$link = Join-Path $fixtureLogs 'linked'
Write-Output ('Windows build ' + [Environment]::OSVersion.Version.Build + ', PowerShell ' + $PSVersionTable.PSVersion)
try {
    $null = New-Item -ItemType Directory -Path $fixtureRoot
    Invoke-Tool icacls.exe @($fixtureRoot,'/inheritance:r','/grant:r','*S-1-5-18:(OI)(CI)F','*S-1-5-32-544:(OI)(CI)F','*S-1-5-19:(OI)(CI)RX')
    $null = New-Item -ItemType Directory -Path $outside
    [IO.File]::WriteAllText($outsideFile,'keep')

    # Recursive removal must unlink a directory link, not descend into it.
    $tree = Join-Path $fixtureRoot 'tree'
    $null = New-Item -ItemType Directory -Path $tree
    $null = New-Item -ItemType Junction -Path (Join-Path $tree 'linked') -Target $outside
    Remove-Item -LiteralPath $tree -Recurse -Force -Confirm:$false
    Assert-True (-not (Test-Path -LiteralPath $tree)) 'Recursive removal left the tree behind'
    Assert-True (Test-Path -LiteralPath $outsideFile -PathType Leaf) 'Recursive removal reached a link target'
    Write-Output 'PASS: Remove-Item removed a directory link and kept its target'

    # LocalService stands in for the dedicated account and holds its log open.
    $null = New-Item -ItemType Directory -Path $fixtureLogs
    Invoke-Tool icacls.exe @($fixtureLogs,'/grant','*S-1-5-19:(OI)(CI)M')
    $serviceBinary = Join-Path $fixtureDest 'mq-service.exe'
    Add-Type -OutputAssembly $serviceBinary -OutputType ConsoleApplication -ReferencedAssemblies 'System.ServiceProcess' -TypeDefinition @'
using System.IO;
using System.ServiceProcess;
public class TestLogService : ServiceBase {
    readonly string path;
    StreamWriter log;
    TestLogService(string path) { this.path = path; }
    protected override void OnStart(string[] args) {
        log = new StreamWriter(new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read));
        log.WriteLine("started");
        log.Flush();
    }
    protected override void OnStop() { log.Dispose(); }
    public static void Main(string[] args) { ServiceBase.Run(new TestLogService(args[0])); }
}
'@
    [IO.File]::WriteAllText((Join-Path $fixtureDest 'identity.json'),'{"qmgr":"QM1","account":"NT AUTHORITY\\LocalService"}')
    [IO.File]::WriteAllText((Join-Path $fixtureDest 'config.json'),'{}')
    $command = '"' + $serviceBinary + '" "' + (Join-Path $fixtureLogs 'exporter.log') + '"'
    $null = New-Service -Name $serviceName -BinaryPathName $command -StartupType Manual
    Invoke-Tool sc.exe @('config',$serviceName,'obj=','NT AUTHORITY\LocalService')
    Start-Service -Name $serviceName
    Assert-True (Test-Path -LiteralPath (Join-Path $fixtureLogs 'exporter.log')) 'Fixture service wrote no log'

    # A link that is already there is refused before anything changes.
    $null = New-Item -ItemType Junction -Path $link -Target $outside
    $message = ''
    try { & $Installer -Uninstall -Purge -Instance $instanceName -InstallRoot $fixtureRoot } catch { $message = $_.Exception.Message }
    Assert-True ($message -like 'Reparse points are not allowed in logs directory*') ('Expected the link to be refused; got: ' + $message)
    Assert-True ((Get-Service $serviceName).Status -eq 'Running') 'Refused purge stopped the service'
    Assert-True (Test-Path -LiteralPath (Join-Path $fixtureDest 'identity.json')) 'Refused purge removed the identity record'
    Assert-True (Test-Path -LiteralPath $outsideFile -PathType Leaf) 'Refused purge removed a file outside the instance'
    [IO.Directory]::Delete($link)
    Write-Output 'PASS: purge refused a link in logs and changed nothing'

    $checks = [Collections.Generic.List[object]]::new()
    & {
        # Record the state in which the installer lists the logs tree.
        function Get-ChildItem {
            [CmdletBinding()]
            param([string]$LiteralPath,[string]$Filter,[switch]$Recurse,[switch]$Force)
            if ($Recurse -and $LiteralPath -eq $fixtureLogs) {
                $current = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                $rules = (Get-Acl -LiteralPath $LiteralPath).GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
                $checks.Add([pscustomobject]@{
                    Stopped = ($null -eq $current -or $current.Status -eq 'Stopped')
                    Access = (@($rules | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) -join ',')
                })
            }
            Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
        }
        & $Installer -Uninstall -Purge -Instance $instanceName -InstallRoot $fixtureRoot
    }
    Assert-True ($checks.Count -gt 0) 'Purge did not check the logs directory'
    $last = $checks[$checks.Count - 1]
    Assert-True $last.Stopped 'Final logs check ran before the service stopped'
    Assert-True ($last.Access -eq 'S-1-5-18,S-1-5-32-544') ('Unexpected logs access at the final check: ' + $last.Access)
    Assert-True (-not (Get-Service $serviceName -ErrorAction SilentlyContinue)) 'Service still registered after purge'
    Assert-True (-not (Test-Path -LiteralPath $fixtureDest)) 'Instance directory survived purge'
    Assert-True (Test-Path -LiteralPath $outsideFile -PathType Leaf) 'Purge removed a file outside the instance'
    Write-Output 'PASS: purge stopped the service, restricted logs, then checked and removed them'
} finally {
    if (Get-Service $serviceName -ErrorAction SilentlyContinue) {
        Stop-Service $serviceName -ErrorAction Continue
        & sc.exe delete $serviceName | Out-Null
    }
    if (Test-Path -LiteralPath $link) { [IO.Directory]::Delete($link) }
    if (Test-Path -LiteralPath $fixtureRoot) { Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction Continue }
}
