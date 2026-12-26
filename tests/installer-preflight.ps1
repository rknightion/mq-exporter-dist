#requires -Version 5.1
# Force rejection at OS preflight: no accounts, services or files can be changed.
$ErrorActionPreference = 'Stop'
function Get-CimInstance {
    param([string]$ClassName)
    if ($ClassName -ne 'Win32_OperatingSystem') { throw 'Unexpected CIM query' }
    [pscustomobject]@{BuildNumber='0';ProductType=3}
}
$installer = Join-Path $PSScriptRoot '../install/install.ps1'
$common = @{Version='v0.1.0-rc.9';Instance='qm1';QueueManager='QM1';ServiceAccount='mqmon';NoStart=$true}
foreach ($exporter in @('prometheus','otel')) {
    $options = @{Exporter=$exporter}
    if ($exporter -eq 'otel') { $options.OTLPEndpoint = 'https://otel.example.com:4318' }
    $message = ''
    try { & $installer @common @options } catch { $message = $_.Exception.Message }
    if ($message -notlike 'Initial Windows target is Windows Server 2019*') { throw ('Exporter preflight did not reach the safe OS guard: ' + $message) }
}
Write-Output 'Installer exporter selection reaches OS preflight; no installation changes attempted.'

# S1 grammar: native revisioned/candidate forms reach the OS preflight guard;
# a custom-track version never gets that far, rejected at parameter binding.
foreach ($version in @('v6.0.0','v6.0.0-1','v6.0.0-1-rc.2','v6.0.0-rc.1')) {
    $message = ''
    try { & $installer -Version $version -Instance 'qm1' -QueueManager 'QM1' -ServiceAccount 'mqmon' -NoStart } catch { $message = $_.Exception.Message }
    if ($message -notlike 'Initial Windows target is Windows Server 2019*') { throw ('Native version ' + $version + ' did not reach the safe OS guard: ' + $message) }
}
foreach ($version in @('v6.0.0-custom-1','v6.0.0-custom-1-rc.1','V6.0.0',"v6.0.0-1`n")) {
    $message = ''
    try { & $installer -Version $version -Instance 'qm1' -QueueManager 'QM1' -ServiceAccount 'mqmon' -NoStart } catch { $message = $_.Exception.Message }
    if ($message -notlike '*does not match*' -and $message -notlike '*Cannot validate argument*') { throw ('Rejected version ' + $version + ' did not fail parameter validation: ' + $message) }
}
Write-Output 'Installer version grammar accepts native forms and rejects custom/invalid forms at parameter binding.'

# Uninstall parameter set binds without install-only mandatory arguments and rejects mixed sets.
foreach ($uninstallArgs in @(
    @{Uninstall=$true;Instance='qm1'},
    @{Uninstall=$true;Instance='qm1';Purge=$true;WhatIf=$true},
    @{Uninstall=$true;Instance='qm1';InstallRoot='D:\mq-exporter'}
)) {
    $message = ''
    try { & $installer @uninstallArgs } catch { $message = $_.Exception.Message }
    if ($message -notlike 'Initial Windows target is Windows Server 2019*') { throw ('Uninstall preflight did not reach the safe OS guard: ' + $message) }
}
foreach ($badArgs in @(
    @{Uninstall=$true},
    @{Uninstall=$true;Instance='QM1'},
    @{Uninstall=$true;Instance="qm1`n"},
    @{Purge=$true;Instance='qm1'},
    @{Uninstall=$true;Instance='qm1';Version='v6.0.0'},
    @{Uninstall=$true;Instance='qm1';QueueManager='QM1'},
    @{Uninstall=$true;Instance='qm1';ServiceAccount='mqmon'},
    @{Uninstall=$true;Instance='qm1';Port=9157},
    @{Uninstall=$true;Instance='qm1';Exporter='otel'}
)) {
    $caught = $null
    try { & $installer @badArgs } catch { $caught = $_.Exception }
    if (-not ($caught -is [System.Management.Automation.ParameterBindingException])) {
        $detail = if ($caught) { $caught.Message } else { 'no error' }
        throw ('Invalid uninstall parameter combination did not fail parameter binding: ' + $detail)
    }
}
$whatIfMessage = ''
try { & $installer @common -WhatIf } catch { $whatIfMessage = $_.Exception.Message }
if ($whatIfMessage -ne 'WhatIf is only supported with Uninstall') { throw ('Install -WhatIf was not rejected: ' + $whatIfMessage) }

# OTel-packaged install.ps1 default ($Exporter = 'otel') must still allow -Uninstall without -OTLPEndpoint.
$otelCopy = Join-Path ([IO.Path]::GetTempPath()) ('install-otel-preflight-' + [Guid]::NewGuid().ToString('N') + '.ps1')
try {
    $raw = [IO.File]::ReadAllText($installer)
    $replaced = $raw.Replace("[string]`$Exporter = 'prometheus'", "[string]`$Exporter = 'otel'")
    if ($replaced -eq $raw) { throw 'Expected Exporter default pattern not found in install.ps1' }
    [IO.File]::WriteAllText($otelCopy, $replaced, (New-Object System.Text.UTF8Encoding($false)))
    $message = ''
    try { & $otelCopy -Uninstall -Instance 'qm1' } catch { $message = $_.Exception.Message }
    if ($message -notlike 'Initial Windows target is Windows Server 2019*') { throw ('OTel-default Uninstall did not reach the safe OS guard: ' + $message) }
} finally {
    if (Test-Path -LiteralPath $otelCopy) { Remove-Item -LiteralPath $otelCopy -Force }
}
Write-Output 'Installer uninstall parameter set validation passed; no installation changes attempted.'
