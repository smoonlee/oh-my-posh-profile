BeforeAll {
  $modules = foreach ($name in 'PwshProfile.NetworkCidr', 'PwshProfile.PublicIP', 'PwshProfile.EndOfLife') {
    Import-Module "$PSScriptRoot\..\src\modules\$name\$name.psd1" -Force -PassThru -ErrorAction Stop
  }
}

AfterAll {
  $modules | Remove-Module
}

Describe 'Get-NetworkCidr' {
  It 'normalizes a host in /0 without overflowing the IPv4 address count' {
    $result = Get-NetworkCidr '203.0.113.42/0'
    $result.Cidr | Should -Be '0.0.0.0/0'
    $result.SubnetMask | Should -Be '0.0.0.0'
    $result.BroadcastAddress | Should -Be '255.255.255.255'
    $result.TotalAddressCount | Should -Be 4294967296
    $result.UsableAddressCount | Should -Be 4294967294
  }

  It 'treats every address in <Cidr> as usable without a broadcast address' -ForEach @(
    @{ Cidr = '255.255.255.255/31'; First = '255.255.255.254'; Count = 2 }
    @{ Cidr = '255.255.255.255/32'; First = '255.255.255.255'; Count = 1 }
  ) {
    $result = Get-NetworkCidr $Cidr
    $result.FirstUsableIP | Should -Be $First
    $result.LastUsableIP | Should -Be '255.255.255.255'
    $result.UsableAddressCount | Should -Be $Count
    $result.BroadcastAddress | Should -BeNullOrEmpty
  }

  It 'applies <Provider> reservations at its longest supported prefix' -ForEach @(
    @{ Provider = 'Azure'; Prefix = 29; First = '10.0.0.4'; Last = '10.0.0.6'; Usable = 3 }
    @{ Provider = 'AWS';   Prefix = 28; First = '10.0.0.4'; Last = '10.0.0.14'; Usable = 11 }
    @{ Provider = 'GCP';   Prefix = 29; First = '10.0.0.2'; Last = '10.0.0.5'; Usable = 4 }
  ) {
    $result = Get-NetworkCidr "10.0.0.1/$Prefix" -Provider $Provider
    $result.ProviderPrefixSupported | Should -BeTrue
    $result.FirstUsableIP | Should -Be $First
    $result.LastUsableIP | Should -Be $Last
    $result.UsableAddressCount | Should -Be $Usable
    (Get-NetworkCidr "10.0.0.1/$($Prefix + 1)" -Provider $Provider).ProviderPrefixSupported | Should -BeFalse
  }

  It 'rounds the requested subnet count up and enforces the resulting bounds' {
    $children = Get-NetworkCidr '192.0.2.7/24' -SubnetCount 3 -MaxSubnets 4
    $children | Should -HaveCount 4
    $children[3].Cidr | Should -Be '192.0.2.192/26'
    { Get-NetworkCidr '192.0.2.7/24' -SubnetCount 3 -MaxSubnets 3 } | Should -Throw '*exceeding MaxSubnets 3*'
    { Get-NetworkCidr '192.0.2.7/24' -SubnetCount 3 -SubnetIndex 4 } | Should -Throw '*outside the valid range 0 through 3*'
  }

  It 'selects the last child without enumerating the full IPv4 space' {
    $child = Get-NetworkCidr '0.0.0.0/0' -SplitPrefix 32 -SubnetIndex 4294967295
    $child.Cidr | Should -Be '255.255.255.255/32'
    $child.SubnetCount | Should -Be 4294967296
  }

  It 'rejects <Value> instead of calculating a different network' -ForEach @(
    @{ Value = '10/8' }
    @{ Value = '10.1/16' }
    @{ Value = '010.0.0.1/8' }
    @{ Value = '0x0A.0.0.0/8' }
    @{ Value = '256.0.0.1/8' }
  ) {
    { Get-NetworkCidr $Value } | Should -Throw '*valid IPv4 address*'
  }

  It 'rejects invalid IPv4 addresses and prefixes' {
    { Get-NetworkCidr '::1/32' } | Should -Throw '*valid IPv4 address*'
    { Get-NetworkCidr '192.0.2.1/33' } | Should -Throw '*invalid IPv4 prefix length*'
  }
}

Describe 'Get-PublicIP' {
  It 'maps ipinfo fields and uses the default five-second timeout' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.PublicIP {
      [pscustomobject]@{
        ip = '203.0.113.7'
        hostname = 'host.example'
        org = 'AS64500 Example'
        city = 'London'
        region = 'England'
        country = 'GB'
      }
    }

    $result = Get-PublicIP
    $result.'Public IP' | Should -Be '203.0.113.7'
    $result.'Host Name' | Should -Be 'host.example'
    $result.ISP | Should -Be 'AS64500 Example'
    $result.City | Should -Be 'London'
    $result.Region | Should -Be 'England'
    $result.Country | Should -Be 'GB'
    Should -Invoke Invoke-RestMethod -ModuleName PwshProfile.PublicIP -Exactly -Times 1 -ParameterFilter {
      $Uri -eq 'https://ipinfo.io' -and ($ConnectionTimeoutSeconds -eq 5 -or $TimeoutSec -eq 5)
    }
  }

  It 'rejects a malformed provider address' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.PublicIP { @{ ip = 'not-an-ip' } }
    { Get-PublicIP } | Should -Throw 'ipinfo.io returned an invalid IP address.'
  }

  It 'reports rate limiting separately from transport failures' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.PublicIP {
      $response = [System.Net.Http.HttpResponseMessage]::new(429)
      throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Too Many Requests', $response)
    }
    { Get-PublicIP } | Should -Throw 'ipinfo.io rate-limited this request (HTTP 429).*'
  }

  It 'forwards a custom timeout and preserves the transport error' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.PublicIP { throw [TimeoutException]::new('Request timed out') }
    { Get-PublicIP -TimeoutSec 1 } | Should -Throw 'Unable to retrieve public IP information from ipinfo.io. Request timed out'
    Should -Invoke Invoke-RestMethod -ModuleName PwshProfile.PublicIP -Exactly -Times 1 -ParameterFilter {
      $ConnectionTimeoutSeconds -eq 1 -or $TimeoutSec -eq 1
    }
  }

  It 'rejects out-of-range timeouts before making a request' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.PublicIP {}
    { Get-PublicIP -TimeoutSec 0 } | Should -Throw '*TimeoutSec*'
    { Get-PublicIP -TimeoutSec 61 } | Should -Throw '*TimeoutSec*'
    Should -Invoke Invoke-RestMethod -ModuleName PwshProfile.PublicIP -Times 0 -Exactly
  }
}

Describe 'Get-EolInfo' {
  It 'identifies the product and preserves the HTTP error on failure' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.EndOfLife {
      $response = [System.Net.Http.HttpResponseMessage]::new(503)
      throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Service Unavailable', $response)
    }
    { Get-EolInfo powershell } | Should -Throw "Unable to retrieve end-of-life information for 'powershell'. Service Unavailable"
    Should -Invoke Invoke-RestMethod -ModuleName PwshProfile.EndOfLife -Exactly -Times 1 -ParameterFilter {
      $Uri -eq 'https://endoflife.date/api/powershell.json'
    }
  }

  It 'reports HTTP 429 as a rate limit' {
    Mock Invoke-RestMethod -ModuleName PwshProfile.EndOfLife {
      $response = [System.Net.Http.HttpResponseMessage]::new(429)
      throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Too Many Requests', $response)
    }
    { Get-EolInfo powershell } | Should -Throw 'endoflife.date rate-limited this request (HTTP 429).*'
  }
}
