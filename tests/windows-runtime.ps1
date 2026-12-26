#requires -Version 5.1
param([Parameter(Mandatory=$true)][string]$Output, [Parameter(Mandatory=$true)][string]$MQPath, [ValidateSet('prometheus','otel')][string]$Exporter = 'prometheus')
$ErrorActionPreference = 'Stop'
$utf8 = New-Object Text.UTF8Encoding($false)
$oldPath = $env:PATH
$env:PATH = (Join-Path $MQPath 'bin64') + ';' + (Join-Path $env:SystemRoot 'System32')
$helper = Join-Path $Output 'mq-dist.exe'
$config = Join-Path $Output 'unicode-config.json'
try {
    $passwordPath = Join-Path $Output ('credential-' + [char]0x03B1 + '.txt')
    [IO.File]::WriteAllText($passwordPath, 'synthetic-test-value', $utf8)
    $extra = @()
    if ($Exporter -eq 'otel') { $extra = @('--exporter','otel','--otlp-endpoint','https://otel.example.com:4318') }
    $json = & $helper config @extra --qmgr QM1 --queues 'APP.*,!SYSTEM.*' --mode client --channel APP.SVRCONN --conn-name 'mq.example.com(1414)' --user monitor --password-file $passwordPath
    if ($LASTEXITCODE -ne 0) { throw 'generator failed' }
    [IO.File]::WriteAllText($config, ($json -join "`n"), $utf8)
    $parsed = Get-Content -Raw -Encoding UTF8 -LiteralPath $config | ConvertFrom-Json
    if ($parsed.connection.connName -ne 'mq.example.com(1414)' -or $parsed.objects.queues[1] -ne '!SYSTEM.*') { throw 'serialization mismatch' }
    if ($parsed.connection.passwordFile -ne $passwordPath) { throw 'Unicode path mismatch' }
    & (Join-Path $Output 'mq-config-check.exe') -f $config
    if ($LASTEXITCODE -ne 0) { throw 'upstream reader failed' }
    $name = 'mq-dist-test-' + [Guid]::NewGuid().ToString('N')
    $child = Join-Path $Output 'service-child.exe'
    $wrapper = Join-Path $Output 'mq-service.exe'
    $logs = Join-Path $Output $name
    $log = Join-Path $logs 'exporter.log'
    $command = '"' + $wrapper + '" -name "' + $name + '" -binary "' + $child + '" -config "' + $config + '" -mq "' + $MQPath + '" -logs "' + $logs + '"'
    $created = $false
    $null = New-Item -ItemType Directory -Path $logs
    try {
        # Seed a full log and retention history from an earlier service run.
        $stream = [IO.File]::Create($log)
        try {
            $stream.SetLength(10MB)
            $stream.Position = 10MB - 1
            $stream.WriteByte(10)
        } finally { $stream.Dispose() }
        $fullHash = (Get-FileHash -LiteralPath $log).Hash
        foreach ($slot in 1..3) { [IO.File]::WriteAllText("$log.$slot", "previous-$slot", $utf8) }
        $null = New-Service -Name $name -BinaryPathName $command
        $created = $true
        Start-Service $name
        $deadline = (Get-Date).AddSeconds(30)
        do {
            Start-Sleep -Seconds 1
            $size = (Get-Item -LiteralPath $log -ErrorAction SilentlyContinue).Length
            if ($size -gt 10MB) { throw 'Service log exceeded 10 MiB' }
            # Do not hold a read handle open on the full log while it rotates.
            $starts = @()
            $errors = @()
            if ($size -lt 10MB) {
                $starts = @(Select-String -LiteralPath $log -Pattern '^synthetic child started$' -ErrorAction SilentlyContinue)
                $errors = @(Select-String -LiteralPath $log -Pattern '^synthetic child stderr$' -ErrorAction SilentlyContinue)
            }
        } while (($starts.Count -lt 2 -or $errors.Count -lt 2) -and (Get-Date) -lt $deadline)
        if ((Get-Service $name).Status -ne 'Running') { throw 'SCM adapter stopped unexpectedly' }
        if ($starts.Count -ne 2) { throw 'child restart was not observed in the current log' }
        if ($errors.Count -ne 2) { throw 'Current log lost child stderr writes' }
        Stop-Service $name
        (Get-Service $name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
        if (Get-Process -Name service-child -ErrorAction SilentlyContinue) { throw 'child survived service stop' }
        # Avoid Win32 -Filter 'exporter.log.*' because DOS wildcard rules also match 'exporter.log'.
        $backups = @(Get-ChildItem -LiteralPath $logs -File | Where-Object { $_.Name -like 'exporter.log.*' })
        if ($backups.Count -ne 3 -or (Get-FileHash -LiteralPath "$log.1").Hash -ne $fullHash -or
            [IO.File]::ReadAllText("$log.2") -ne 'previous-1' -or [IO.File]::ReadAllText("$log.3") -ne 'previous-2') { throw 'Service log retention did not keep the three newest backups' }
        Write-Output 'SCM start, synthetic child restart, bounded stdout/stderr rotation and stop: PASS on this build host only'
    } finally {
        if ($created) { Stop-Service $name -ErrorAction SilentlyContinue; & (Join-Path $env:SystemRoot 'System32\sc.exe') delete $name | Out-Null }
        Remove-Item -LiteralPath $logs -Recurse -Force
    }
} finally { $env:PATH = $oldPath }
