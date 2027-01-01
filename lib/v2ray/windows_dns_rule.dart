/// Keeps Windows' name lookups inside the tunnel, for the PowerShell helpers
/// that run Tunnel mode there.
///
/// Windows sends each lookup to the DNS servers of every network, not only to
/// the tunnel's, and the tunnel's filters drop what would leave beside it
/// (XrayConfigBuilder.windowsLeakFilters). An app that asks for IPv4 and IPv6
/// addresses at once (most do) gets "no IPv6" from the tunnel, so Windows
/// waits for the other networks' servers as well, and after 11 s the whole
/// lookup fails: the VPN is connected and sites don't load.
///
/// So while a tunnel is up, a rule in Windows' Name Resolution Policy Table
/// sends every lookup to the tunnel's DNS servers only. More specific rules,
/// like another program's for its own domain, still win.
class WindowsDnsRule {
  WindowsDnsRule._();

  /// Where Windows keeps the rules that don't come from a group policy.
  static const registryPath = r'SYSTEM\CurrentControlSet\Services\Dnscache\Parameters\DnsPolicyConfig';

  /// Functions for both helpers:
  /// - `Test-CoreStarted <log>`: the core is up, and its routes with it.
  /// - `Set-TunnelDns <config>`: adds the rule, for the DNS servers of the
  ///   config's TUN. Returns what went wrong, if anything: the tunnel runs on
  ///   without it.
  /// - `Clear-TunnelDns <which>`: removes the rule of this helper (`Own`),
  ///   those of helpers that are gone (`Stale`), or every one (`All`).
  ///
  /// The rule's key is volatile, so it doesn't outlive a restart of Windows,
  /// and names its helper, so that one which was killed can be cleaned up
  /// after. Two tunnels that overlap each have their own.
  static const functions = r'''
$dnsHive = [Microsoft.Win32.Registry]::LocalMachine
$dnsRules = '''
      "'$registryPath'"
      r'''

$dnsOwner = 'IRNet tunnel, helper '

function Update-DnsClient {
  & sc.exe control dnscache paramchange | Out-Null
  Clear-DnsClientCache -ErrorAction SilentlyContinue
}

function Test-CoreStarted([string]$log) {
  return [bool](Select-String -LiteralPath $log -Pattern 'core: Xray \S+ started' -Quiet -ErrorAction SilentlyContinue)
}

function Set-TunnelDns([string]$json) {
  try {
    $tun = @(($json | ConvertFrom-Json).inbounds) | Where-Object { $_.protocol -eq 'tun' } | Select-Object -First 1
    $servers = @($tun.settings.dns | Where-Object { $_ -as [Net.IPAddress] })
    if ($servers.Count -eq 0) { return '' }
    $rules = $dnsHive.CreateSubKey($dnsRules)
    $rule = $rules.CreateSubKey([guid]::NewGuid().ToString('B').ToUpperInvariant(),
      [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [Microsoft.Win32.RegistryOptions]::Volatile)
    $rule.SetValue('Version', 2, 'DWord')
    $rule.SetValue('Comment', "$dnsOwner$PID", 'String')
    $rule.SetValue('ConfigOptions', 8, 'DWord')
    $rule.SetValue('GenericDNSServers', ($servers -join ';'), 'String')
    $rule.SetValue('Name', [string[]]@('.'), 'MultiString')
    $rule.Close()
    $rules.Close()
    Update-DnsClient
    return ''
  } catch { return $_.Exception.Message }
}

function Clear-TunnelDns([string]$which) {
  try {
    $rules = $dnsHive.OpenSubKey($dnsRules, $true)
    if (-not $rules) { return }
    $removed = $false
    foreach ($name in $rules.GetSubKeyNames()) {
      $rule = $rules.OpenSubKey($name)
      if (-not $rule) { continue }
      $owner = [string]$rule.GetValue('Comment')
      $rule.Close()
      if (-not $owner.StartsWith($dnsOwner)) { continue }
      $id = 0
      [void][int]::TryParse($owner.Substring($dnsOwner.Length), [ref]$id)
      $gone = -not (Get-Process -Id $id -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'powershell' })
      if ($which -eq 'All' -or ($which -eq 'Own' -and $id -eq $PID) -or ($which -eq 'Stale' -and $gone)) {
        $rules.DeleteSubKeyTree($name, $false)
        $removed = $true
      }
    }
    $rules.Close()
    if ($removed) { Update-DnsClient }
  } catch { }
}
''';
}
