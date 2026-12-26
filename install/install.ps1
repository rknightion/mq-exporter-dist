#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidatePattern('\Av(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[1-9][0-9]*)?(-rc\.[1-9][0-9]*)?\z', Options='None')][string]$Version,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-z][a-z0-9-]{0,39}$')][string]$Instance,
    [Parameter(Mandatory=$true)][string]$QueueManager,
    [Parameter(Mandatory=$true)][string]$ServiceAccount,
    [string]$Archive, [string]$Checksums,
    [string]$MQPath = 'C:\Program Files\IBM\MQ',
    [string]$InstallRoot = 'C:\Program Files\mq-exporter',
    [ValidateRange(1,65535)][int]$Port = 9157,
    [ValidateSet('prometheus','otel')][string]$Exporter = 'prometheus',
    [string]$OTLPEndpoint = '', [switch]$OTLPInsecure,
    [string]$Queues = 'APP.*,!SYSTEM.*,!AMQ.*', [string]$Channels = '*',
    [ValidateSet('bindings','client')][string]$Mode = 'bindings',
    [string]$Channel = '', [string]$ConnectionName = '', [string]$CCDT = '',
    [string]$MQUser = '', [string]$PasswordFile = '',
    [switch]$ReplaceConfig, [switch]$Repoint, [switch]$NoStart,
    [System.Management.Automation.PSCredential]$ServiceCredential
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$exporterBinary = 'mq_' + $Exporter + '.exe'
$prefix = 'mq-exporter-dist'
$identityPort = $Port
if ($Exporter -eq 'otel') {
    if (-not $OTLPEndpoint) { throw 'OTLP endpoint required' }
    $prefix = 'mq-otel-dist'
    $identityPort = 0
} elseif ($OTLPEndpoint -or $OTLPInsecure) { throw 'OTLP settings require otel exporter' }
function Invoke-Native([string]$File, [string[]]$Arguments) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw ('Native command failed, exit ' + $LASTEXITCODE) }
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $utf8) }
function Stop-InstalledService([string]$Name) {
    $service = Get-Service -Name $Name
    if ($service.Status -ne 'Stopped') {
        Stop-Service -Name $Name
        $service.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(30))
    }
}
function Set-InstalledServicePath([string]$Name, [string]$Path) {
    $service = Get-CimInstance Win32_Service -Filter ("Name='" + $Name + "'")
    $change = Invoke-CimMethod -InputObject $service -MethodName Change -Arguments @{PathName=$Path}
    if ($change.ReturnValue -ne 0) { throw ('SCM path update failed, code ' + $change.ReturnValue) }
}
function Protect-Directory([string]$Path, [string]$Sid) {
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($entry in @(@('S-1-5-18','FullControl'), @('S-1-5-32-544','FullControl'), @($Sid,'ReadAndExecute'))) {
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
Assert-SafePath $MQPath 'MQPath'
$sid = (New-Object Security.Principal.NTAccount($ServiceAccount)).Translate([Security.Principal.SecurityIdentifier]).Value
if ($sid -in @('S-1-5-18','S-1-5-19','S-1-5-20')) { throw 'Use a dedicated service account with MQ permissions' }
if ($PasswordFile) { Assert-PrivateFile $PasswordFile $sid }
$mqDll = Join-Path $MQPath 'bin64\mqm.dll'
if (-not (Test-Path -LiteralPath $mqDll)) { throw ('Existing MQ 64-bit runtime missing: ' + (Format-DiagnosticPath $mqDll)) }
$dest = Join-Path $InstallRoot $Instance
Assert-SafePath $dest 'instance directory'
Assert-TrustedParent $dest
$name = 'mq-exporter-' + $Instance
$identityPath = Join-Path $dest 'identity.json'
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
