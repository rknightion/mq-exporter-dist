#requires -Version 5.1
param([string]$Installer, [string]$Exporter)
$ErrorActionPreference = 'Stop'

$help = Get-Help $Installer -Detailed
if (@($help.Examples.Example | Where-Object { $_.Code }).Count -lt 2) {
    throw 'Packaged installer Get-Help is missing usage examples'
}
if ([string]::IsNullOrWhiteSpace($help.Synopsis)) {
    throw 'Packaged installer Get-Help is missing a synopsis'
}

$parameters = (Get-Command $Installer).ScriptBlock.Ast.ParamBlock.Parameters
foreach ($declaration in $parameters) {
    $name = $declaration.Name.VariablePath.UserPath
    $parameter = $help.Parameters.Parameter | Where-Object { $_.Name -eq $name }
    if ([string]::IsNullOrWhiteSpace(($parameter.Description.Text -join ' '))) {
        throw ('Packaged installer Get-Help is missing a description for -' + $name)
    }
}
$exporterParameter = $parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Exporter' }
if ($exporterParameter.DefaultValue.Value -cne $Exporter) {
    throw ('Packaged installer uses the wrong exporter default: expected ' + $Exporter)
}
