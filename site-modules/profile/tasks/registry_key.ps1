[CmdletBinding()]
Param(
  [Parameter(Mandatory = $true)]
  [String] $key,
  [String] $value_name,
  [String] $value,
  [ValidateSet('String', 'ExpandString', 'DWord', 'QWord', 'MultiString', 'Binary')]
  [String] $type = 'String',
  [ValidateSet('present', 'absent')]
  [String] $ensure = 'present',
  [Boolean] $_noop = $false
)

$ErrorActionPreference = 'Stop'

function Write-Result([String] $status, [Boolean] $changed, [String] $message, $current = $null) {
  [ordered]@{
    status     = $status
    changed    = $changed
    noop       = $_noop
    key        = $key
    value_name = $value_name
    type       = $type
    ensure     = $ensure
    value      = $current
    message    = $message
  } | ConvertTo-Json -Depth 5 -Compress
}

function Fail([String] $message) {
  [ordered]@{
    _error = [ordered]@{
      msg     = $message
      kind    = 'profile/registry_key-error'
      details = @{ key = $key; value_name = $value_name }
    }
  } | ConvertTo-Json -Depth 5 -Compress
  exit 1
}

# Normalise the key into a Registry:: provider path so every hive works,
# not just the HKLM:/HKCU: drives PowerShell maps by default.
$hives = @{
  'HKLM' = 'HKEY_LOCAL_MACHINE'; 'HKEY_LOCAL_MACHINE' = 'HKEY_LOCAL_MACHINE'
  'HKCU' = 'HKEY_CURRENT_USER';  'HKEY_CURRENT_USER'  = 'HKEY_CURRENT_USER'
  'HKCR' = 'HKEY_CLASSES_ROOT';  'HKEY_CLASSES_ROOT'  = 'HKEY_CLASSES_ROOT'
  'HKU'  = 'HKEY_USERS';         'HKEY_USERS'         = 'HKEY_USERS'
  'HKCC' = 'HKEY_CURRENT_CONFIG'; 'HKEY_CURRENT_CONFIG' = 'HKEY_CURRENT_CONFIG'
}

$normalised = ($key -replace '^Registry::', '' -replace '/', '\').Trim('\')
$hive, $subkey = $normalised -split '\\', 2
$hive = $hive.TrimEnd(':').ToUpper()
if (-not $hives.ContainsKey($hive)) {
  Fail "Unknown registry hive '$hive' in key '$key'. Use HKLM, HKCU, HKCR, HKU or HKCC."
}
$path = "Registry::$($hives[$hive])"
if ($subkey) { $path = "$path\$subkey" }

$name = if ($value_name -eq '(default)') { '' } else { $value_name }

function Convert-Data([String] $data, [String] $kind) {
  switch ($kind) {
    'DWord' {
      $n = if ($data -match '^0x') { [Convert]::ToUInt32($data.Substring(2), 16) } else { [UInt32]::Parse($data) }
      return [BitConverter]::ToInt32([BitConverter]::GetBytes($n), 0)
    }
    'QWord' {
      $n = if ($data -match '^0x') { [Convert]::ToUInt64($data.Substring(2), 16) } else { [UInt64]::Parse($data) }
      return [BitConverter]::ToInt64([BitConverter]::GetBytes($n), 0)
    }
    'MultiString' { return [String[]]($data -split ';') }
    'Binary' {
      $hex = $data -replace '[,\s]', '' -replace '^0x', ''
      if ($hex.Length % 2 -ne 0 -or $hex -notmatch '^[0-9a-fA-F]*$') { throw "Invalid hex data '$data'" }
      if ($hex.Length -eq 0) { return [Byte[]]@() }
      return [Byte[]](0..($hex.Length / 2 - 1) | ForEach-Object { [Convert]::ToByte($hex.Substring($_ * 2, 2), 16) })
    }
    default { return $data }
  }
}

function Get-Current {
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  $item = Get-Item -LiteralPath $path
  if ($item.GetValueNames() -notcontains $name) { return $null }
  return $item.GetValue($name, $null, 'DoNotExpandEnvironmentNames')
}

function Format-Data($data) {
  if ($null -eq $data) { return $null }
  if ($data -is [Byte[]]) { return (($data | ForEach-Object { $_.ToString('x2') }) -join ',') }
  if ($data -is [Array]) { return ($data -join ';') }
  return "$data"
}

try {
  if ($ensure -eq 'absent') {
    if ([String]::IsNullOrEmpty($value_name)) {
      if (-not (Test-Path -LiteralPath $path)) { Write-Result 'success' $false 'Key already absent.'; exit 0 }
      if ((Get-ChildItem -LiteralPath $path).Count -gt 0) { Fail "Key '$key' has subkeys; refusing to delete recursively." }
      if (-not $_noop) { Remove-Item -LiteralPath $path }
      Write-Result 'success' $true "Key removed."
      exit 0
    }

    if ($null -eq (Get-Current)) { Write-Result 'success' $false 'Value already absent.'; exit 0 }
    if (-not $_noop) { Remove-ItemProperty -LiteralPath $path -Name $name }
    Write-Result 'success' $true 'Value removed.'
    exit 0
  }

  # ensure = present
  if (-not $PSBoundParameters.ContainsKey('value_name') -or $value_name -eq '') { Fail "Parameter 'value_name' is required when ensure=present (use '(default)' for the default value)." }
  if (-not $PSBoundParameters.ContainsKey('value')) { Fail "Parameter 'value' is required when ensure=present." }

  try { $desired = Convert-Data $value $type } catch { Fail "Cannot convert '$value' to $type : $($_.Exception.Message)" }

  $keyExists = Test-Path -LiteralPath $path
  $current = Get-Current
  $currentKind = if ($null -ne $current) { (Get-Item -LiteralPath $path).GetValueKind($name).ToString() } else { $null }

  if ($null -ne $current -and $currentKind -eq $type -and (Format-Data $current) -eq (Format-Data $desired)) {
    Write-Result 'success' $false 'Value already in desired state.' (Format-Data $current)
    exit 0
  }

  if (-not $_noop) {
    if (-not $keyExists) { New-Item -Path $path -Force | Out-Null }
    New-ItemProperty -LiteralPath $path -Name $name -Value $desired -PropertyType $type -Force | Out-Null
  }

  $before = Format-Data $current
  $msg = if ($null -eq $current) { 'Value created.' } else { "Value updated (was '$before' [$currentKind])." }
  Write-Result 'success' $true $msg (Format-Data $desired)
}
catch {
  Fail $_.Exception.Message
}
