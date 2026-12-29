<#
.SYNOPSIS
    Install, update or remove an IBM MQ exporter Windows service.

.DESCRIPTION
    Run from an elevated 64-bit Windows PowerShell 5.1 session on Windows Server
    2019. Installation requires an existing 64-bit IBM MQ runtime and verifies
    the ZIP checksum before extraction. Uninstallation does not remove IBM MQ
    or the service account. Use -WhatIf to preview an uninstall, not an install.

.PARAMETER Version
    Exact Windows release version, such as v6.0.0. For an offline install, use
    the version of the supplied archive.

.PARAMETER Instance
    Label for the service and its installation directory. Use up to 40 lowercase
    letters, digits or hyphens, starting with a letter. Use the same label when
    updating or removing that instance.

.PARAMETER QueueManager
    Name of the IBM MQ queue manager to monitor.

.PARAMETER ServiceAccount
    Dedicated Windows account for the service. Grant it IBM MQ permissions
    and the Log on as a service right before installing.

.PARAMETER Archive
    Path to a local Windows ZIP for offline installation. Supply -Checksums
    with it. Omit both arguments to download the matching release files.

.PARAMETER Checksums
    Path to the trusted SHA256SUMS file for the supplied -Archive.

.PARAMETER MQPath
    Root of the existing 64-bit IBM MQ installation. The default is
    C:\Program Files\IBM\MQ. Required runtime libraries are used in both modes.

.PARAMETER InstallRoot
    Parent directory for exporter instances. The default is
    C:\Program Files\mq-exporter. Use the same root when updating or removing
    an instance.

.PARAMETER Port
    Local Prometheus scrape port. The default is 9157. Use a distinct port for
    each Prometheus instance. OTel does not open a scrape listener.

.PARAMETER Exporter
    Exporter to install: prometheus or otel. A released ZIP defaults to its
    own exporter; the repository script defaults to prometheus.

.PARAMETER OTLPEndpoint
    OTLP receiver endpoint. Required for the otel exporter and not used with
    prometheus. Use an HTTPS URL for OTLP/HTTP or host:port for OTLP/gRPC.
    Do not include credentials in the endpoint.

.PARAMETER OTLPInsecure
    Disable transport TLS for OTel. Use only with an intentionally plaintext
    receiver, such as a local collector. Do not use with an HTTPS URL.

.PARAMETER Queues
    Comma-separated queue name patterns. Prefix a pattern with ! to exclude it.
    The default is APP.*,!SYSTEM.*,!AMQ.*.

.PARAMETER Channels
    Comma-separated channel name patterns. Prefix a pattern with ! to exclude it.
    The default is *.

.PARAMETER Mode
    MQ connection mode: bindings for a local queue manager (the default), or
    client for a network connection.

.PARAMETER Channel
    MQ server-connection channel for client mode. Supply -ConnectionName as
    well, and do not combine either argument with -CCDT.

.PARAMETER ConnectionName
    MQ network address in host(port) form. Use with -Channel in client mode.

.PARAMETER CCDT
    Client Channel Definition Table URL for client mode. Use instead of
    -Channel and -ConnectionName.

.PARAMETER MQUser
    MQ user name for connection authentication. Supply -PasswordFile as well.
    This is separate from the Windows service account.

.PARAMETER PasswordFile
    Absolute path to a file containing the MQ password. Use with -MQUser.
    Restrict file access to the service account, SYSTEM and Administrators.

.PARAMETER ReplaceConfig
    Replace the instance configuration during an update. By default the
    installer keeps the existing configuration.

.PARAMETER Repoint
    Allow a change to the installed instance identity, such as its queue manager.
    Use with -ReplaceConfig. Changing the Windows service account still requires
    a separate administrator action.

.PARAMETER NoStart
    Leave the service stopped at the end of installation or update. This does
    not change its Windows startup type.

.PARAMETER ServiceCredential
    Credential for -ServiceAccount, required when creating a service. Use
    Get-Credential to prompt for it. Updates retain existing service credentials.

.PARAMETER Uninstall
    Remove the managed service, binaries and identity record for -Instance.
    Configuration, backups and logs are kept unless you also use -Purge.

.PARAMETER Purge
    With -Uninstall, also remove the configuration, backups and logs, and
    remove the instance directory if it is empty.

.EXAMPLE
    $credential = Get-Credential 'EXAMPLE\mqmon'
    .\install.ps1 -Version v6.0.0 -Exporter prometheus -Instance qm1 -QueueManager QM1 `
        -ServiceAccount 'EXAMPLE\mqmon' -ServiceCredential $credential

    Install the Prometheus exporter for a local queue manager using bindings mode.

.EXAMPLE
    $credential = Get-Credential 'EXAMPLE\mqmon'
    .\install.ps1 -Version v6.0.0 -Exporter prometheus -Instance qm2 -QueueManager QM2 `
        -ServiceAccount 'EXAMPLE\mqmon' -ServiceCredential $credential -Port 9158 `
        -Mode client -Channel APP.SVRCONN -ConnectionName 'mq.example.com(1414)'

    Install a second Prometheus service that connects to a remote queue manager.

.EXAMPLE
    $credential = Get-Credential 'EXAMPLE\mqmon'
    .\install.ps1 -Version v6.0.0 -Exporter otel -Instance qm1-otel -QueueManager QM1 `
        -ServiceAccount 'EXAMPLE\mqmon' -ServiceCredential $credential `
        -OTLPEndpoint 'https://otel.example.com:4318'

    Install the OTel exporter and send metrics to an OTLP/HTTP receiver.

.EXAMPLE
    .\install.ps1 -Uninstall -Instance qm1 -WhatIf

    Preview removal of the service and its managed binaries without making changes.
#>

#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Install', SupportsShouldProcess=$true)]
param(
    [Parameter(ParameterSetName='Install', Mandatory=$true)][ValidatePattern('\Av(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[1-9][0-9]*)?(-rc\.[1-9][0-9]*)?\z', Options='None')][string]$Version,
    [Parameter(Mandatory=$true)][ValidatePattern('\A[a-z][a-z0-9-]{0,39}\z', Options='None')][string]$Instance,
    [Parameter(ParameterSetName='Install', Mandatory=$true)][string]$QueueManager,
    [Parameter(ParameterSetName='Install', Mandatory=$true)][string]$ServiceAccount,
    [Parameter(ParameterSetName='Install')][string]$Archive,
    [Parameter(ParameterSetName='Install')][string]$Checksums,
    [Parameter(ParameterSetName='Install')][string]$MQPath = 'C:\Program Files\IBM\MQ',
    [string]$InstallRoot = 'C:\Program Files\mq-exporter',
    [Parameter(ParameterSetName='Install')][ValidateRange(1,65535)][int]$Port = 9157,
    [Parameter(ParameterSetName='Install')][ValidateSet('prometheus','otel')][string]$Exporter = 'prometheus',
    [Parameter(ParameterSetName='Install')][string]$OTLPEndpoint = '',
    [Parameter(ParameterSetName='Install')][switch]$OTLPInsecure,
    [Parameter(ParameterSetName='Install')][string]$Queues = 'APP.*,!SYSTEM.*,!AMQ.*',
    [Parameter(ParameterSetName='Install')][string]$Channels = '*',
    [Parameter(ParameterSetName='Install')][ValidateSet('bindings','client')][string]$Mode = 'bindings',
    [Parameter(ParameterSetName='Install')][string]$Channel = '',
    [Parameter(ParameterSetName='Install')][string]$ConnectionName = '',
    [Parameter(ParameterSetName='Install')][string]$CCDT = '',
    [Parameter(ParameterSetName='Install')][string]$MQUser = '',
    [Parameter(ParameterSetName='Install')][string]$PasswordFile = '',
    [Parameter(ParameterSetName='Install')][switch]$ReplaceConfig,
    [Parameter(ParameterSetName='Install')][switch]$Repoint,
    [Parameter(ParameterSetName='Install')][switch]$NoStart,
    [Parameter(ParameterSetName='Install')][System.Management.Automation.PSCredential]$ServiceCredential,
    [Parameter(ParameterSetName='Uninstall', Mandatory=$true)][switch]$Uninstall,
    [Parameter(ParameterSetName='Uninstall')][switch]$Purge
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($PSCmdlet.ParameterSetName -eq 'Install' -and $WhatIfPreference) { throw 'WhatIf is only supported with Uninstall' }
$utf8 = New-Object System.Text.UTF8Encoding($false)
$exporterBinary = 'mq_' + $Exporter + '.exe'
$prefix = 'mq-exporter-dist'
$identityPort = $Port
if ($PSCmdlet.ParameterSetName -eq 'Install') {
    if ($Exporter -eq 'otel') {
        if (-not $OTLPEndpoint) { throw 'OTLP endpoint required' }
        $prefix = 'mq-otel-dist'
        $identityPort = 0
    } elseif ($OTLPEndpoint -or $OTLPInsecure) { throw 'OTLP settings require otel exporter' }
}
function Invoke-Native([string]$File, [string[]]$Arguments) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw ('Native command failed, exit ' + $LASTEXITCODE) }
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $utf8) }
function Stop-InstalledService([string]$Name) {
    $service = Get-Service -Name $Name
    try {
        if ($service.Status -ne 'Stopped') {
            Stop-Service -Name $Name
            $service.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(30))
        }
    } finally {
        $service.Dispose()
    }
}
function Set-InstalledServicePath([string]$Name, [string]$Path) {
    $service = Get-CimInstance Win32_Service -Filter ("Name='" + $Name + "'")
    $change = Invoke-CimMethod -InputObject $service -MethodName Change -Arguments @{PathName=$Path}
    if ($change.ReturnValue -ne 0) { throw ('SCM path update failed, code ' + $change.ReturnValue) }
}
function Protect-Directory([string]$Path, [string]$Sid) {
    $entries = @(@('S-1-5-18','FullControl'), @('S-1-5-32-544','FullControl'))
    if ($Sid) { $entries += ,@($Sid,'ReadAndExecute') }
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($entry in $entries) {
        $id = New-Object Security.Principal.SecurityIdentifier($entry[0])
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($id, $entry[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}
function Format-DiagnosticPath([string]$Path) { $Path -replace '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', '?' }
function Assert-SafePath([string]$Path, [string]$Role) {
    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path -match '["\r\n%]' -or $Path.Contains('..')) { throw ('Absolute local paths without quotes, percent signs or traversal required: ' + $Role) }
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            if ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $detail = if ($Role -eq 'PasswordFile') { $Role } else { Format-DiagnosticPath $current }
                throw ('Reparse points are not allowed in install paths: ' + $detail)
            }
        }
        $current = [IO.Path]::GetDirectoryName($current)
    }
}
function Assert-TrustedParent([string]$Path) {
    $parent = $Path
    while (-not (Test-Path -LiteralPath $parent)) { $parent = [IO.Path]::GetDirectoryName($parent) }
    $acl = Get-Acl -LiteralPath $parent
    $admin = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    # Request SIDs directly: Server 2019 may not resolve application-package names.
    foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        $identity = $ace.IdentityReference.Value
        $writeMask = [Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::Delete -bor [Security.AccessControl.FileSystemRights]::ChangePermissions -bor [Security.AccessControl.FileSystemRights]::TakeOwnership -bor 0x50000000 # GENERIC_WRITE | GENERIC_ALL
        if ($ace.AccessControlType -eq 'Allow' -and ($ace.FileSystemRights -band $writeMask) -and $identity -notin @($admin,'S-1-5-18','S-1-5-32-544','S-1-3-0','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')) { throw ('Installation parent is writable by an untrusted identity: ' + (Format-DiagnosticPath $parent)) }
    }
}
function Assert-PrivateFile([string]$Path, [string]$Sid) {
    Assert-SafePath $Path 'PasswordFile'
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'Password file missing' }
    $acl = Get-Acl -LiteralPath $Path
    foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        $identity = $ace.IdentityReference.Value
        if ($ace.AccessControlType -eq 'Allow' -and $identity -notin @($Sid,'S-1-5-18','S-1-5-32-544')) { throw 'Password file must be restricted to the service account, SYSTEM and Administrators' }
    }
}
function Get-IdentityChanges([string]$InstalledText, [Collections.IDictionary]$Requested) {
    try {
        $installed = ConvertFrom-Json -InputObject $InstalledText
        foreach ($field in @('qmgr','port','account','mq','mode','channel','connName','ccdt','exporter','endpoint','insecure')) {
            $previous = $installed.PSObject.Properties[$field]
            if (($null -ne $previous) -ne $Requested.Contains($field) -or
                ($null -ne $previous -and $Requested[$field] -cne $previous.Value)) { $field }
        }
    } catch { 'record format' }
}
if (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess) { throw '64-bit Windows and PowerShell required' }
$os = Get-CimInstance Win32_OperatingSystem
if ($os.BuildNumber -ne '17763' -or $os.ProductType -eq 1) {
    $build = if ($os.BuildNumber -match '\A[0-9]{1,10}\z') { $os.BuildNumber } else { 'unknown' }
    throw ('Initial Windows target is Windows Server 2019 (build 17763); detected build: ' + $build)
}
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run elevated' }
Assert-SafePath $InstallRoot 'InstallRoot'
Assert-TrustedParent $InstallRoot
$dest = Join-Path $InstallRoot $Instance
Assert-SafePath $dest 'instance directory'
Assert-TrustedParent $dest
$name = 'mq-exporter-' + $Instance
$identityPath = Join-Path $dest 'identity.json'
if ($PSCmdlet.ParameterSetName -eq 'Uninstall') {
    $mutex = New-Object Threading.Mutex($false, 'Global\mq-exporter-dist-install')
    if (-not $mutex.WaitOne(0)) { $mutex.Dispose(); throw 'Another installer is active' }
    try {
        if ((Test-Path -LiteralPath $dest) -and -not (Test-Path -LiteralPath $dest -PathType Container)) {
            throw ('Expected instance directory: ' + (Format-DiagnosticPath $dest))
        }
        $existing = Get-Service -Name $name -ErrorAction SilentlyContinue
        $serviceExists = $null -ne $existing
        if ($existing) { $existing.Dispose() }
        if ($serviceExists -and -not (Test-Path -LiteralPath $identityPath)) {
            throw ('Existing service is not managed by this installer: ' + $name)
        }
        if (-not (Test-Path -LiteralPath $identityPath)) {
            throw ('Instance is not managed or not installed: ' + $name)
        }
        Assert-SafePath $identityPath 'identity record'
        if (-not (Test-Path -LiteralPath $identityPath -PathType Leaf)) {
            throw ('Expected identity file: ' + (Format-DiagnosticPath $identityPath))
        }
        try {
            $idObj = [IO.File]::ReadAllText($identityPath) | ConvertFrom-Json
            if (-not $idObj -or $null -eq $idObj.PSObject.Properties['qmgr'] -or $null -eq $idObj.PSObject.Properties['account']) {
                throw 'Missing identity fields'
            }
        } catch {
            throw ('Invalid identity record: ' + (Format-DiagnosticPath $identityPath))
        }
        if ($serviceExists) {
            $serviceCim = Get-CimInstance Win32_Service -Filter ("Name='" + $name + "'")
            if (-not $serviceCim -or -not $serviceCim.PathName) {
                throw ('Could not read SCM path for service: ' + $name)
            }
            $expectedPrefix = '"' + (Join-Path $dest 'mq-service.exe') + '" '
            if (-not $serviceCim.PathName.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw ('Existing service binary path does not match managed instance directory: ' + $name)
            }
        }
        $filesToRemove = [Collections.Generic.List[string]]::new()
        foreach ($item in @('mq_prometheus.exe','mq_otel.exe','mq-config-check.exe','mq-dist.exe','mq-service.exe','identity.json')) {
            $target = Join-Path $dest $item
            if (Test-Path -LiteralPath $target) {
                Assert-SafePath $target 'installed file'
                if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                    throw ('Expected a file: ' + (Format-DiagnosticPath $target))
                }
                $filesToRemove.Add($target)
            }
        }
        $logsDir = Join-Path $dest 'logs'
        $logsExists = $false
        if ($Purge) {
            $configPath = Join-Path $dest 'config.json'
            if (Test-Path -LiteralPath $configPath) {
                Assert-SafePath $configPath 'configuration file'
                if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
                    throw ('Expected a file: ' + (Format-DiagnosticPath $configPath))
                }
                $filesToRemove.Add($configPath)
            }
            foreach ($bak in @(Get-ChildItem -LiteralPath $dest -Filter '*.bak-*' -Force -ErrorAction SilentlyContinue)) {
                Assert-SafePath $bak.FullName 'backup file'
                if ($bak.PSIsContainer) {
                    throw ('Expected a file: ' + (Format-DiagnosticPath $bak.FullName))
                }
                $filesToRemove.Add($bak.FullName)
            }
            if (Test-Path -LiteralPath $logsDir) {
                Assert-SafePath $logsDir 'logs directory'
                if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) {
                    throw ('Expected logs directory: ' + (Format-DiagnosticPath $logsDir))
                }
                foreach ($child in @(Get-ChildItem -LiteralPath $logsDir -Recurse -Force -ErrorAction SilentlyContinue)) {
                    if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                        throw ('Reparse points are not allowed in logs directory: ' + (Format-DiagnosticPath $child.FullName))
                    }
                }
                $logsExists = $true
            }
        }
        if ($serviceExists) {
            if ($PSCmdlet.ShouldProcess($name, 'Stop and delete Windows service')) {
                Stop-InstalledService $name
                & sc.exe delete $name | Out-Null
                if ($LASTEXITCODE -ne 0) { throw ('Service deletion failed, exit ' + $LASTEXITCODE) }
            }
        }
        # Remove logs before identity.json, so that a failed purge can be run again.
        if ($logsExists -and $PSCmdlet.ShouldProcess($logsDir, 'Remove logs directory')) {
            Assert-SafePath $logsDir 'logs directory'
            Protect-Directory $logsDir
            Assert-SafePath $logsDir 'logs directory'
            foreach ($child in @(Get-ChildItem -LiteralPath $logsDir -Recurse -Force)) {
                if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw ('Reparse points are not allowed in logs directory: ' + (Format-DiagnosticPath $child.FullName))
                }
            }
            Remove-Item -LiteralPath $logsDir -Recurse -Force -Confirm:$false
        }
        foreach ($target in $filesToRemove) {
            if ($PSCmdlet.ShouldProcess($target, 'Remove file')) {
                Remove-Item -LiteralPath $target -Force -Confirm:$false
            }
        }
        if ($Purge) {
            if (-not $WhatIfPreference) {
                if ((Test-Path -LiteralPath $dest) -and @(Get-ChildItem -LiteralPath $dest -Force).Count -eq 0) {
                    if ($PSCmdlet.ShouldProcess($dest, 'Remove empty instance directory')) {
                        Remove-Item -LiteralPath $dest -Force -Confirm:$false
                    }
                } elseif (Test-Path -LiteralPath $dest) {
                    Write-Warning -WarningAction Continue ('Preserved non-empty directory (unexpected files remain): ' + (Format-DiagnosticPath $dest))
                }
            } else {
                $remaining = @(Get-ChildItem -LiteralPath $dest -Force | Where-Object {
                    $_.FullName -notin $filesToRemove -and (-not $logsExists -or $_.FullName -ne $logsDir)
                })
                if ($remaining.Count -eq 0) {
                    $null = $PSCmdlet.ShouldProcess($dest, 'Remove empty instance directory')
                }
            }
        }
        if (-not $WhatIfPreference) {
            if ($Purge) { Write-Output ('Uninstalled and purged instance ' + $Instance + '.') }
            else { Write-Output ('Uninstalled instance ' + $Instance + ' (configuration and logs preserved in ' + (Format-DiagnosticPath $dest) + ').') }
        }
    } finally {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
    return
}
Assert-SafePath $MQPath 'MQPath'
$sid = (New-Object Security.Principal.NTAccount($ServiceAccount)).Translate([Security.Principal.SecurityIdentifier]).Value
if ($sid -in @('S-1-5-18','S-1-5-19','S-1-5-20')) { throw 'Use a dedicated service account with MQ permissions' }
if ($PasswordFile) { Assert-PrivateFile $PasswordFile $sid }
$mqDll = Join-Path $MQPath 'bin64\mqm.dll'
if (-not (Test-Path -LiteralPath $mqDll)) { throw ('Existing MQ 64-bit runtime missing: ' + (Format-DiagnosticPath $mqDll)) }
$identity = [ordered]@{qmgr=$QueueManager;port=$identityPort;account=$ServiceAccount;mq=$MQPath;mode=$Mode;channel=$Channel;connName=$ConnectionName;ccdt=$CCDT}
if ($Exporter -eq 'otel') { $identity.exporter = 'otel'; $identity.endpoint = $OTLPEndpoint; $identity.insecure = [bool]$OTLPInsecure }
$identityText = $identity | ConvertTo-Json -Compress
$mutex = New-Object Threading.Mutex($false, 'Global\mq-exporter-dist-install')
if (-not $mutex.WaitOne(0)) { $mutex.Dispose(); throw 'Another installer is active' }
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('mq-exporter-' + [Guid]::NewGuid().ToString('N'))
$scratchCreated = $false
$oldPath = $env:PATH
$oldTLS = [Net.ServicePointManager]::SecurityProtocol
$restore = $false
$keepScratch = $false
$pathAttempted = $false
$attempted = [Collections.Generic.List[string]]::new()
try {
    # Read shared service and reservation state under the installer lock.
    $existing = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($existing -and -not (Test-Path -LiteralPath $identityPath)) { throw ('Existing service is not managed by this installer: ' + $name) }
    if (-not $existing -and (-not $ServiceCredential -or $ServiceCredential.UserName -ne $ServiceAccount)) { throw 'Supply ServiceCredential for the specified dedicated account; grant Log on as a service beforehand' }
    if (Test-Path -LiteralPath $identityPath) {
        $installedIdentity = [IO.File]::ReadAllText($identityPath)
        if ($installedIdentity -ne $identityText -and -not ($Repoint -and $ReplaceConfig)) {
            $changes = @(Get-IdentityChanges $installedIdentity $identity) -join ', '
            if (-not $changes) { $changes = 'record format' }
            throw ('Instance identity differs; use explicit Repoint and ReplaceConfig; differing fields: ' + $changes)
        }
        if (($installedIdentity | ConvertFrom-Json).account -ne $ServiceAccount) { throw 'Changing an existing SCM service account requires a separate administrator action' }
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $InstallRoot -Filter identity.json -Recurse -ErrorAction SilentlyContinue)) {
        if ($Exporter -eq 'prometheus' -and $file.DirectoryName -ne $dest -and (Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json).port -eq $Port) {
            $owner = if ($file.Directory.Name -match '\A[a-z][a-z0-9-]{0,39}\z') { $file.Directory.Name } else { 'unknown' }
            throw ('Port reserved by another instance: ' + $owner)
        }
    }
    if ($Archive -and -not $Checksums) { throw 'Archive requires Checksums' }
    # New-Item without Force refuses an existing path; cleanup needs ownership.
    $null = New-Item -ItemType Directory -Path $scratch
    $scratchCreated = $true
    Protect-Directory $scratch $sid
    $asset = $prefix + '-' + $Version + '-windows-amd64.zip'
    if (-not $Archive) {
        if ($Checksums) { throw 'Checksums requires Archive' }
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $base = 'https://github.com/rknightion/mq-exporter-dist/releases/download/' + $Version
        $Archive = Join-Path $scratch $asset
        $Checksums = Join-Path $scratch 'SHA256SUMS'
        Invoke-WebRequest -UseBasicParsing -Uri ($base + '/' + $asset) -OutFile $Archive
        Invoke-WebRequest -UseBasicParsing -Uri ($base + '/SHA256SUMS') -OutFile $Checksums
    }
    $lines = @(Get-Content -LiteralPath $Checksums | Where-Object { $_ -match ('^[a-fA-F0-9]{64}  ' + [regex]::Escape($asset) + '$') })
    if ($lines.Count -ne 1) { throw 'Missing or duplicate archive checksum' }
    if ($Archive -ne (Join-Path $scratch $asset)) {
        Copy-Item -LiteralPath $Archive -Destination (Join-Path $scratch $asset)
        $Archive = Join-Path $scratch $asset
    }
    if ((Get-FileHash -LiteralPath $Archive -Algorithm SHA256).Hash -ne $lines[0].Substring(0,64)) { throw 'Archive checksum mismatch' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $allowed = @($exporterBinary,'mq-config-check.exe','mq-dist.exe','mq-service.exe','install.ps1','diagnose.ps1','LICENSE','THIRD-PARTY-NOTICES.txt','build-metadata.json','sbom.cdx.json')
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    $payload = Join-Path $scratch 'payload'
    $null = New-Item -ItemType Directory -Path $payload
    try {
        if ($zip.Entries.Count -ne $allowed.Count) { throw 'Unexpected archive entry count' }
        $seen = @{}
        foreach ($entry in $zip.Entries) {
            $unixType = ($entry.ExternalAttributes -shr 16) -band 61440
            if ($entry.FullName -cnotin $allowed -or $seen.ContainsKey($entry.FullName) -or $unixType -notin @(0,32768) -or $entry.Length -gt 268435456) { throw 'Unsafe archive member' }
            $seen[$entry.FullName] = $true
        }
        foreach ($entry in $zip.Entries) { [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $payload $entry.FullName), $false) }
    } finally { $zip.Dispose() }
    $metadata = Get-Content -LiteralPath (Join-Path $payload 'build-metadata.json') -Raw | ConvertFrom-Json
    if ($metadata.distribution_version -ne $Version -or $metadata.platform -ne 'windows-amd64') { throw 'Release metadata mismatch' }
    $helper = Join-Path $payload 'mq-dist.exe'
    Invoke-Native $helper @('inspect','--platform','windows',(Join-Path $payload $exporterBinary))
    $argsConfig = @('config','--qmgr',$QueueManager,'--port',"$Port",'--queues',$Queues,'--channels',$Channels,'--mode',$Mode)
    if ($Exporter -eq 'otel') { $argsConfig += @('--exporter','otel','--otlp-endpoint',$OTLPEndpoint,('--otlp-insecure=' + ([bool]$OTLPInsecure).ToString().ToLowerInvariant())) }
    foreach ($pair in @(@('--channel',$Channel),@('--conn-name',$ConnectionName),@('--ccdt',$CCDT),@('--user',$MQUser),@('--password-file',$PasswordFile))) {
        if ($pair[1]) { $argsConfig += $pair }
    }
    $text = & $helper @argsConfig
    if ($LASTEXITCODE -ne 0) { throw 'Configuration generation failed' }
    $candidateConfig = Join-Path $scratch 'config.json'
    Write-Utf8 $candidateConfig ($text -join "`n")
    $config = Join-Path $dest 'config.json'
    $checkConfig = $candidateConfig
    if ((Test-Path -LiteralPath $config) -and -not $ReplaceConfig) { $checkConfig = $config }
    Invoke-Native $helper @('same-identity',$candidateConfig,$checkConfig)
    $env:PATH = (Join-Path $MQPath 'bin64') + ';' + (Join-Path $env:SystemRoot 'System32')
    Invoke-Native $helper @('smoke','--binary',(Join-Path $payload $exporterBinary))
    Invoke-Native $helper @('smoke','--binary',(Join-Path $payload 'mq-config-check.exe'),'--config',$checkConfig)
    $null = New-Item -ItemType Directory -Path $dest -Force
    Protect-Directory $dest $sid
    $logs = Join-Path $dest 'logs'
    $null = New-Item -ItemType Directory -Path $logs -Force
    $acl = Get-Acl -LiteralPath $logs
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($ServiceAccount,'Modify','ContainerInherit,ObjectInherit','None','Allow')))
    Set-Acl -LiteralPath $logs -AclObject $acl
    $sources = [ordered]@{}
    foreach ($binary in @($exporterBinary,'mq-config-check.exe','mq-dist.exe','mq-service.exe')) { $sources[$binary] = Join-Path $payload $binary }
    if (-not (Test-Path -LiteralPath $config) -or $ReplaceConfig) { $sources['config.json'] = $candidateConfig }
    $sources['identity.json'] = Join-Path $scratch 'identity.json'
    Write-Utf8 $sources['identity.json'] $identityText
    if ($existing) {
        $rollback = Join-Path $scratch 'rollback'
        $null = New-Item -ItemType Directory -Path $rollback
        foreach ($file in $sources.Keys) {
            $target = Join-Path $dest $file
            Assert-SafePath $target 'installed payload'
            if (Test-Path -LiteralPath $target -PathType Leaf) { [IO.File]::Copy($target,(Join-Path $rollback $file)) }
            elseif (Test-Path -LiteralPath $target) { throw ('Expected a file: ' + $file) }
        }
        $previousPath = (Get-CimInstance Win32_Service -Filter ("Name='" + $name + "'")).PathName
        if (-not $previousPath) { throw 'Could not read the previous SCM path' }
        $existing.Refresh()
        $wasRunning = $existing.Status -eq 'Running'
        $restore = $true
        Stop-InstalledService $name
    }
    foreach ($file in $sources.Keys) {
        $attempted.Add($file)
        Invoke-Native $helper @('replace',$sources[$file],(Join-Path $dest $file))
    }
    $command = '"' + (Join-Path $dest 'mq-service.exe') + '" -name "' + $name + '" -binary "' + (Join-Path $dest $exporterBinary) + '" -config "' + $config + '" -mq "' + $MQPath + '" -logs "' + $logs + '"'
    if (-not $existing) { $null = New-Service -Name $name -BinaryPathName $command -Credential $ServiceCredential -StartupType Automatic }
    else {
        $pathAttempted = $true
        Set-InstalledServicePath $name $command
    }
    if (-not $NoStart) { Start-Service -Name $name }
    Write-Output 'Installed. MQ connection and queue coverage are not yet verified.'
    if ($Exporter -eq 'prometheus') { Write-Output ('Check: & "' + (Join-Path $dest 'mq-dist.exe') + '" health --qmgr "' + $QueueManager + '" --url "http://127.0.0.1:' + $Port + '/metrics"') }
    else { Write-Output 'Verify queue-manager attributes and queue metrics at your OTLP receiver; no HTTP health listener is provided.' }
} catch {
    if ($restore) {
        $rollbackErrors = [Collections.Generic.List[string]]::new()
        if ($attempted.Count -gt 0 -or $pathAttempted) {
            try { Stop-InstalledService $name }
            catch { $rollbackErrors.Add('could not stop service: ' + $_.Exception.Message) }
            if ($rollbackErrors.Count -eq 0) {
                foreach ($file in $attempted) {
                    try {
                        $saved = Join-Path $rollback $file
                        $target = Join-Path $dest $file
                        if (Test-Path -LiteralPath $saved) { $null = Invoke-Native $helper @('replace',$saved,$target) }
                        elseif (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
                    } catch { $rollbackErrors.Add(('could not restore {0}: {1}' -f $file,$_.Exception.Message)) }
                }
                if ($pathAttempted) {
                    try { Set-InstalledServicePath $name $previousPath }
                    catch { $rollbackErrors.Add('could not restore SCM path: ' + $_.Exception.Message) }
                }
            }
        }
        if ($rollbackErrors.Count -eq 0 -and $wasRunning) {
            try {
                $service = Get-Service -Name $name
                if ($service.Status -eq 'StopPending') { $service.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(30)) }
                if ($service.Status -ne 'Running') { Start-Service -Name $name }
                $service.WaitForStatus('Running',[TimeSpan]::FromSeconds(30))
            } catch { $rollbackErrors.Add('could not restart previous service: ' + $_.Exception.Message) }
        }
        if ($rollbackErrors.Count -gt 0) {
            $keepScratch = $true
            Write-Warning -WarningAction Continue ('Upgrade rollback failed: ' + ($rollbackErrors -join '; ') + '. Previous files retained in ' + $rollback)
        } else { Write-Warning -WarningAction Continue 'The previous installation was restored.' }
    }
    throw
} finally {
    $env:PATH = $oldPath
    [Net.ServicePointManager]::SecurityProtocol = $oldTLS
    # Keep the private snapshot if manual recovery is needed.
    try {
        if ($scratchCreated -and -not $keepScratch -and (Test-Path -LiteralPath $scratch)) { Remove-Item -LiteralPath $scratch -Recurse -Force }
    } finally {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}
