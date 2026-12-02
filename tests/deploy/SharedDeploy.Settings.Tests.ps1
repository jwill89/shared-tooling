#Requires -Version 7.4
# Resolve-DeploySetting, the SSH client and host key pin Resolve-DeployConnection chooses and
# reads, and opening and closing the held connection, with the SSH client never run.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Function Get-TestConnection -Force
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Function Save-Environment, Restore-Environment, Write-EnvironmentVariable -Force
    Mock -ModuleName SharedDeploy Write-Host { }

    # A throwaway host's keys, with their fingerprints as ssh-keygen -l printed them.
    $edBlob = 'AAAAC3NzaC1lZDI1NTE5AAAAICYWAbaOnT2nCv2XUcC4yUG5+BUnm668JSz+yj91Orra'
    $edKey = "ssh-ed25519 $edBlob host.example.com"
    $edFingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'
    $ecKey = 'ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBBwM2v0ebZ100rQOezZW9dunWUA01DDZI3CKL5aMmap6nFG2yXm39UMjHRmYuNYWIo4+nVlmVV+af8hUa3dK+eWyk91zSttcIQKH/884yATQPXBpuidLQpW1BDDQNMvInw== host.example.com'
    $ecFingerprint = 'SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'
    $md5 = 'MD5:5a:4c:1e:9b:7f:33:21:aa:0b:9d:e2:41:6c:8f:10:77'

    $script:DeployVariable = 'DEPLOY_VPS_HOST', 'DEPLOY_VPS_USER', 'DEPLOY_KEY_PATH', 'DEPLOY_WEB_ROOT', 'DEPLOY_REMOTE_OPT_DIR',
    'DEPLOY_SITE_URL', 'DEPLOY_APP_PORT', 'DEPLOY_TRANSPORT', 'DEPLOY_HOST_KEY'
    function Save-DeployEnvironment {
        # Keeps each DEPLOY_ variable the tests touch and clears it.
        $script:SavedEnvironment = Save-Environment -Name $script:DeployVariable
        foreach ($name in $script:DeployVariable) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
    }
    function Restore-DeployEnvironment {
        Restore-Environment -Saved $script:SavedEnvironment
    }
    function Clear-DefaultConnection {
        & (Get-Module SharedDeploy) { $script:DefaultConnection = $null }
    }
    function Get-DefaultConnection {
        & (Get-Module SharedDeploy) { $script:DefaultConnection }
    }

    $ppk = Join-Path $TestDrive 'deploy.ppk'
    Set-Content -LiteralPath $ppk -Value 'PuTTY-User-Key-File-3: ssh-ed25519', 'Encryption: none'
    $openKey = Join-Path $TestDrive 'deploy-key'
    Set-Content -LiteralPath $openKey -Value '-----BEGIN OPENSSH PRIVATE KEY-----', 'made up', '-----END OPENSSH PRIVATE KEY-----'
}

Describe 'Resolve-DeploySetting' {
    BeforeAll {
        $config = Join-Path $TestDrive 'deploy.config.ps1'
        Set-Content -LiteralPath $config -Value @'
$DeployVpsHost = 'config.example.com'
$DeployWebRoot = '/var/www/example.com'
$DeployExtra = 'never asked for'
$helperValue = 'stays in the file'
'@
    }
    BeforeEach { Save-DeployEnvironment }
    AfterEach { Restore-DeployEnvironment }

    It 'takes the parameter first, then the environment, then the config file, then the default' {
        $env:DEPLOY_VPS_HOST = 'env.example.com'
        $env:DEPLOY_WEB_ROOT = '/srv/env'
        $settings = Resolve-DeploySetting -ConfigPath $config -Value @{ VpsHost = 'param.example.com'; WebRoot = ''; SiteUrl = '' } `
            -Default @{ RemoteOptDir = '/opt/example'; WebRoot = '/srv/default' }
        $settings.VpsHost | Should -Be 'param.example.com'
        $settings.WebRoot | Should -Be '/srv/env'
        $settings.RemoteOptDir | Should -Be '/opt/example'
        $settings.SiteUrl | Should -BeNullOrEmpty
    }

    It 'reads the config file when neither the parameter nor the environment sets a value' {
        $settings = Resolve-DeploySetting -ConfigPath $config -Value @{ VpsHost = ''; WebRoot = $null } -Required VpsHost, WebRoot
        $settings.VpsHost | Should -Be 'config.example.com'
        $settings.WebRoot | Should -Be '/var/www/example.com'
    }

    It 'names the environment variable after the setting, a _ before each capital' {
        $env:DEPLOY_REMOTE_OPT_DIR = '/opt/from-env'
        $env:DEPLOY_APP_PORT = '8080'
        $settings = Resolve-DeploySetting -ConfigPath '' -Value @{ RemoteOptDir = ''; AppPort = '' }
        $settings.RemoteOptDir | Should -Be '/opt/from-env'
        $settings.AppPort | Should -Be '8080'
    }

    It 'returns one property for each setting asked for, and none for what else the config file holds' {
        $settings = Resolve-DeploySetting -ConfigPath $config -Value @{ WebRoot = '' } -Required VpsHost -Default @{ AppPort = '8080' }
        @($settings.PSObject.Properties.Name | Sort-Object) | Should -Be @('AppPort', 'VpsHost', 'WebRoot')
        Get-Variable -Name 'helperValue' -Scope Global -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'lists every missing setting in one error, with the three places each can be set' {
        $missing = Join-Path $TestDrive 'site.config.ps1'
        $thrown = { Resolve-DeploySetting -ConfigPath $missing -Value @{ VpsHost = '' } -Required VpsHost, KeyPath, WebRoot } | Should -Throw -PassThru
        $message = $thrown.Exception.Message
        $message | Should -Match ([regex]::Escape('VpsHost (-VpsHost / $env:DEPLOY_VPS_HOST / $DeployVpsHost)'))
        $message | Should -Match ([regex]::Escape('KeyPath (-KeyPath / $env:DEPLOY_KEY_PATH / $DeployKeyPath)'))
        $message | Should -Match ([regex]::Escape('WebRoot (-WebRoot / $env:DEPLOY_WEB_ROOT / $DeployWebRoot)'))
        $message | Should -Match ([regex]::Escape('site.config.ps1 (copy site.config.example.ps1)'))
    }

    It 'requires the SSH user whenever it is asked for, even when not listed as required' {
        $thrown = { Resolve-DeploySetting -ConfigPath '' -Value @{ VpsHost = 'host.example.com'; VpsUser = '' } } | Should -Throw -PassThru
        $thrown.Exception.Message | Should -Match ([regex]::Escape('VpsUser (-VpsUser / $env:DEPLOY_VPS_USER / $DeployVpsUser)'))
    }

    It 'takes the SSH user from the environment' {
        $env:DEPLOY_VPS_USER = 'deploy'
        (Resolve-DeploySetting -ConfigPath '' -Value @{ VpsUser = '' }).VpsUser | Should -Be 'deploy'
    }

    It 'refuses a default for the SSH user' {
        { Resolve-DeploySetting -ConfigPath '' -Value @{} -Default @{ VpsUser = 'root' } } | Should -Throw '*VpsUser has no default*'
    }
}

Describe 'Resolve-DeployConnection' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Resolve-PuttyTool { 'plink' }
    }
    BeforeEach {
        Save-DeployEnvironment
        Clear-DefaultConnection
    }
    AfterEach { Restore-DeployEnvironment }

    Context 'on either client' {
        BeforeAll {
            Mock -ModuleName SharedDeploy Resolve-OpenSshClient { '/usr/bin/ssh' }
            Mock -ModuleName SharedDeploy Assert-OpenSshKey { }
        }

        It 'builds user@host and stores the connection as the default, not yet opened' {
            $connection = Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -Transport Plink
            $connection.Target | Should -Be 'deploy@host.example.com'
            $connection.Transport | Should -Be 'Plink'
            $connection.Client | Should -Be 'plink'
            $connection.Opened | Should -BeFalse
            $connection.HostKeyPin | Should -BeNullOrEmpty
            @($connection.HostKeyArgs).Count | Should -Be 0
            $connection.PSObject.TypeNames | Should -Contain 'SharedDeploy.Connection'
            [object]::ReferenceEquals((Get-DefaultConnection), $connection) | Should -BeTrue
        }

        It 'leaves the default connection alone with -NoDefault' {
            $null = Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -Transport Plink -NoDefault
            Get-DefaultConnection | Should -BeNullOrEmpty
        }

        It 'refuses a key file that is not there' {
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath (Join-Path $TestDrive 'missing.ppk') -Transport Plink } |
                Should -Throw '*SSH key not found*'
        }

        It 'refuses the user <User>, which is not a plain user name' -TestCases @(
            @{ User = '-oProxyCommand=id' }
            @{ User = 'de ploy' }
            @{ User = '.hidden' }
        ) {
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser $User -KeyPath $ppk -Transport Plink } | Should -Throw "*VpsUser '$User' is not a user name*"
        }

        It 'refuses the host <Address>, which could read as an option or a second word, or is no name or address' -TestCases @(
            @{ Address = '-oProxyCommand=id' }
            @{ Address = 'host.example.com;id' }
            @{ Address = 'host example.com' }
            @{ Address = 'host[1].example.com' }
            @{ Address = '[host.example.com]' }
        ) {
            { Resolve-DeployConnection -VpsHost $Address -VpsUser 'deploy' -KeyPath $ppk -Transport Plink } | Should -Throw '*is not a host name or address*'
        }

        It 'takes the host <Address>' -TestCases @(
            @{ Address = 'host_1.example.com' }
            @{ Address = '203.0.113.5' }
            @{ Address = '[2001:db8::1]' }
            @{ Address = '2001:db8::1' }
        ) {
            (Resolve-DeployConnection -VpsHost $Address -VpsUser 'deploy' -KeyPath $ppk -Transport Plink).Target | Should -Be "deploy@$Address"
        }

        It 'hands OpenSSH an IPv6 address without its brackets, which ssh cannot resolve: <Address>' -TestCases @(
            @{ Address = '[2001:db8::1]' }
            @{ Address = '2001:db8::1' }
        ) {
            $connection = Resolve-DeployConnection -VpsHost $Address -VpsUser 'deploy' -KeyPath $openKey -Transport OpenSSH
            $connection.Target | Should -Be 'deploy@2001:db8::1'
            $connection.VpsHost | Should -Be $Address
        }

        It 'notes which OpenSSH the connection runs' {
            Mock -ModuleName SharedDeploy Get-OpenSshVersion { [version]'9.6' }
            (Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $openKey -Transport OpenSSH).SshVersion | Should -Be ([version]'9.6')
        }

        It 'chooses <Expected> from -Transport <Given> and DEPLOY_TRANSPORT <FromEnvironment>' -TestCases @(
            @{ Given = 'OpenSSH'; FromEnvironment = 'Plink'; Expected = 'OpenSSH' }
            @{ Given = ''; FromEnvironment = 'Plink'; Expected = 'Plink' }
            @{ Given = ''; FromEnvironment = 'OpenSSH'; Expected = 'OpenSSH' }
            @{ Given = 'plink'; FromEnvironment = ''; Expected = 'Plink' }
        ) {
            $env:DEPLOY_TRANSPORT = $FromEnvironment
            $key = if ($Expected -eq 'Plink') { $ppk } else { $openKey }
            (Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key -Transport $Given).Transport | Should -Be $Expected
        }

        It 'chooses plink on Windows and OpenSSH elsewhere when nothing names a client' {
            $expected = if ($IsWindows) { 'Plink' } else { 'OpenSSH' }
            $key = if ($IsWindows) { $ppk } else { $openKey }
            (Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key).Transport | Should -Be $expected
        }

        It 'refuses a client it does not have' {
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -Transport 'Telnet' } |
                Should -Throw "*Transport 'Telnet' is not one this module has*"
        }

        It 'binds the settings Resolve-DeploySetting returns from the pipeline, the client and pin among them' {
            $settings = [pscustomobject]@{ VpsHost = 'host.example.com'; VpsUser = 'deploy'; KeyPath = $ppk; HostKey = $edFingerprint; Transport = 'Plink'; WebRoot = '/var/www/example.com' }
            $connection = $settings | Resolve-DeployConnection
            $connection.Transport | Should -Be 'Plink'
            $connection.HostKeyArgs | Should -Be @('-hostkey', $edFingerprint)
        }

        It 'hands plink the pin <Name> as -hostkey <Expected>' -TestCases @(
            @{ Name = 'fingerprint'; Pin = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Expected = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8' }
            @{ Name = 'as PuTTY prints it'; Pin = 'ssh-ed25519 255 SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Expected = 'ssh-ed25519 255 SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8' }
            @{ Name = 'the key itself'; Pin = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICYWAbaOnT2nCv2XUcC4yUG5+BUnm668JSz+yj91Orra host.example.com'; Expected = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8' }
            @{ Name = 'MD5'; Pin = 'MD5:5a:4c:1e:9b:7f:33:21:aa:0b:9d:e2:41:6c:8f:10:77'; Expected = 'MD5:5a:4c:1e:9b:7f:33:21:aa:0b:9d:e2:41:6c:8f:10:77' }
        ) {
            $connection = Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -HostKey $Pin -Transport Plink
            $connection.HostKeyArgs | Should -Be @('-hostkey', $Expected)
        }

        It 'checks a fingerprint pin on OpenSSH with a client that can (KnownHostsCommand)' {
            $connection = Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $openKey -HostKey $edFingerprint -Transport OpenSSH
            $connection.HostKeyPin.Fingerprint | Should -Be $edFingerprint
            $connection.HostKeyPin.Key | Should -BeNullOrEmpty
            @($connection.HostKeyArgs).Count | Should -Be 0
            $connection.Client | Should -Be '/usr/bin/ssh'
            Should -Invoke Resolve-OpenSshClient -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $KnownHostsCommand }
        }

        It 'needs no KnownHostsCommand on OpenSSH for a pin that is the key itself' {
            $connection = Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $openKey -HostKey $edKey -Transport OpenSSH
            $connection.HostKeyPin.Key | Should -Be "ssh-ed25519 $edBlob"
            Should -Invoke Resolve-OpenSshClient -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { -not $KnownHostsCommand }
        }

        It 'refuses on OpenSSH a pin it cannot check, before finding the client' {
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $openKey -HostKey $md5 -Transport OpenSSH } |
                Should -Throw '*is not a form ssh can check*'
            Should -Invoke Resolve-OpenSshClient -ModuleName SharedDeploy -Times 0
        }

        It 'makes an OpenSSH key path absolute' {
            Push-Location -LiteralPath $TestDrive
            try {
                $connection = Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath 'deploy-key' -Transport OpenSSH
            } finally {
                Pop-Location
            }
            $connection.KeyPath | Should -Be $openKey
        }
    }

    Context 'with the key itself checked' {
        BeforeAll {
            Mock -ModuleName SharedDeploy Resolve-OpenSshClient { '/usr/bin/ssh' }
        }

        It 'refuses a PuTTY key for OpenSSH, saying how to convert it' {
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -Transport OpenSSH } | Should -Throw '*is a PuTTY key*puttygen*'
        }

        It 'refuses an OpenSSH key others can read' -Skip:$IsWindows {
            $shared = Join-Path $TestDrive 'shared-key'
            Copy-Item -LiteralPath $openKey -Destination $shared
            [System.IO.File]::SetUnixFileMode($shared, [System.IO.UnixFileMode]'UserRead, UserWrite, GroupRead, OtherRead')
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $shared -Transport OpenSSH } | Should -Throw '*chmod 600*'
        }

        It 'takes an OpenSSH key its owner alone can read' -Skip:$IsWindows {
            $private = Join-Path $TestDrive 'private-key'
            Copy-Item -LiteralPath $openKey -Destination $private
            [System.IO.File]::SetUnixFileMode($private, [System.IO.UnixFileMode]'UserRead, UserWrite')
            (Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $private -Transport OpenSSH).Transport | Should -Be 'OpenSSH'
        }
    }

    Context 'finding the OpenSSH client' {
        It 'refuses OpenSSH on Windows, whose ssh cannot share a connection' -Skip:(-not $IsWindows) {
            { Resolve-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $openKey -Transport OpenSSH } |
                Should -Throw '*ControlMaster*On Windows use plink*'
        }

        Context 'off Windows' -Skip:$IsWindows {
            BeforeAll {
                $bin = Join-Path $TestDrive 'bin'
                $null = New-Item -ItemType Directory -Path $bin -Force
                function Write-FakeSsh {
                    # An ssh on PATH that only says which OpenSSH it is.
                    param([string]$Version)
                    $path = Join-Path $bin 'ssh'
                    [System.IO.File]::WriteAllText($path, "#!/bin/sh`necho 'OpenSSH_$Version, OpenSSL 3.0.13 30 Jan 2024' >&2`n")
                    [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
                    $path
                }
            }
            BeforeEach { $script:SavedPath = $env:PATH }
            AfterEach { $env:PATH = $script:SavedPath }

            It 'refuses a fingerprint pin with an OpenSSH older than 8.5' {
                $null = Write-FakeSsh -Version '8.4p1'
                $env:PATH = $bin
                { InModuleScope SharedDeploy { Resolve-OpenSshClient -KnownHostsCommand } } | Should -Throw '*came in OpenSSH 8.5*'
            }

            It 'takes an OpenSSH of 8.5 or later for a fingerprint pin, by its full path' {
                $ssh = Write-FakeSsh -Version '9.6p1'
                $env:PATH = $bin
                InModuleScope SharedDeploy { Resolve-OpenSshClient -KnownHostsCommand } | Should -Be $ssh
            }

            It 'says to install the client when ssh is not on PATH' {
                $env:PATH = Join-Path $TestDrive 'empty'
                { InModuleScope SharedDeploy { Resolve-OpenSshClient } } | Should -Throw '*ssh not found on PATH*'
            }
        }
    }
}

Describe 'ConvertFrom-HostKeyPin' {
    It 'reads <Name>' -TestCases @(
        @{ Name = 'a bare fingerprint'; Pin = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Fingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Algorithms = '' }
        @{ Name = 'a fingerprint with its padding'; Pin = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8='; Fingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Algorithms = '' }
        @{ Name = 'an ed25519 fingerprint as PuTTY prints it'; Pin = 'ssh-ed25519 255 SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Fingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Algorithms = 'ssh-ed25519' }
        @{ Name = 'an RSA fingerprint as PuTTY prints it'; Pin = 'ssh-rsa 3072 SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Fingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Algorithms = 'rsa-sha2-512,rsa-sha2-256' }
        @{ Name = 'an ed25519 fingerprint as ssh-keygen -l prints it'; Pin = '256 SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8 host.example.com (ED25519)'; Fingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Algorithms = 'ssh-ed25519' }
        @{ Name = 'an RSA fingerprint as ssh-keygen -l prints it'; Pin = '3072 SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8 (RSA)'; Fingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'; Algorithms = 'rsa-sha2-512,rsa-sha2-256' }
        @{ Name = 'an ECDSA fingerprint as ssh-keygen -l prints it'; Pin = '384 SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg host.example.com (ECDSA)'; Fingerprint = 'SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'; Algorithms = 'ecdsa-sha2-nistp384' }
        @{ Name = 'an ECDSA fingerprint as PuTTY prints it'; Pin = 'ecdsa-sha2-nistp256 256 SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'; Fingerprint = 'SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'; Algorithms = 'ecdsa-sha2-nistp256' }
        @{ Name = 'a P-521 fingerprint as ssh-keygen -l prints it'; Pin = '521 SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg (ECDSA)'; Fingerprint = 'SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'; Algorithms = 'ecdsa-sha2-nistp521' }
        @{ Name = 'a fingerprint of a type it names no algorithms for'; Pin = 'ssh-dss 1024 SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'; Fingerprint = 'SHA256:FTkDeaeMSOoiv1OCIGDeCWIsJI5bxQYIIKvJn4KzvBg'; Algorithms = '' }
    ) {
        $read = InModuleScope SharedDeploy -Parameters @{ Pin = $Pin } { param($Pin) ConvertFrom-HostKeyPin -Pin $Pin }
        $read.Fingerprint | Should -BeExactly $Fingerprint
        $read.Key | Should -BeNullOrEmpty
        $read.Algorithms | Should -Be $Algorithms
    }

    It 'reads the key itself, as the line of its .pub file or its blob alone, with the fingerprint ssh-keygen gives' {
        foreach ($pin in $edKey, $edBlob, "  $edKey  ") {
            $read = InModuleScope SharedDeploy -Parameters @{ Pin = $pin } { param($Pin) ConvertFrom-HostKeyPin -Pin $Pin }
            $read.Fingerprint | Should -BeExactly $edFingerprint
            $read.Key | Should -BeExactly "ssh-ed25519 $edBlob"
            $read.Algorithms | Should -Be 'ssh-ed25519'
        }
    }

    It 'reads an ECDSA key itself, with the fingerprint ssh-keygen gives' {
        $read = InModuleScope SharedDeploy -Parameters @{ Pin = $ecKey } { param($Pin) ConvertFrom-HostKeyPin -Pin $Pin }
        $read.Fingerprint | Should -BeExactly $ecFingerprint
        $read.Algorithms | Should -Be 'ecdsa-sha2-nistp384'
    }

    It 'gives nothing for <Name>' -TestCases @(
        @{ Name = 'an empty pin'; Bytes = $null; Pin = '   ' }
        @{ Name = 'an MD5 fingerprint'; Bytes = $null; Pin = 'MD5:5a:4c:1e:9b:7f:33:21:aa:0b:9d:e2:41:6c:8f:10:77' }
        @{ Name = 'a fingerprint cut short'; Bytes = $null; Pin = 'SHA256:sHncjr94ObbnO1Bn' }
        @{ Name = 'a key whose stated type is not its own'; Bytes = $null; Pin = 'ssh-rsa AAAAC3NzaC1lZDI1NTE5AAAAICYWAbaOnT2nCv2XUcC4yUG5+BUnm668JSz+yj91Orra' }
        @{ Name = 'a blob that is not base64'; Bytes = $null; Pin = 'AAAAB' }
        @{ Name = 'a blob too short to hold a type'; Bytes = [byte[]](0, 0, 0, 0); Pin = '' }
        @{ Name = 'a blob whose type is empty'; Bytes = [byte[]](0, 0, 0, 0, 97, 97); Pin = '' }
        @{ Name = 'a blob whose type is too long'; Bytes = [byte[]](0, 0, 0, 65, 97, 97); Pin = '' }
        @{ Name = 'a blob whose type runs past its end'; Bytes = [byte[]](0, 0, 0, 10, 97, 97); Pin = '' }
        @{ Name = 'a blob whose type is not a key type'; Bytes = [byte[]](0, 0, 0, 2, 65, 66); Pin = '' }
    ) {
        $value = if ($Bytes) { [System.Convert]::ToBase64String($Bytes) } else { $Pin }
        InModuleScope SharedDeploy -Parameters @{ Pin = $value } { param($Pin) ConvertFrom-HostKeyPin -Pin $Pin } | Should -BeNullOrEmpty
    }
}

Describe 'Open-DeployConnection' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Resolve-PuttyTool { 'plink' }
        Mock -ModuleName SharedDeploy Resolve-OpenSshClient { '/usr/bin/ssh' }
        Mock -ModuleName SharedDeploy Assert-OpenSshKey { }
        Mock -ModuleName SharedDeploy Remove-SshFolder { }
    }
    BeforeEach { Clear-DefaultConnection }

    It 'opens the connection it resolved, with the time it may take, and returns it' {
        Mock -ModuleName SharedDeploy Connect-SharedUpstream { $Connection.Opened = $true }
        $connection = Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -Transport Plink -TimeoutSeconds 45
        $connection.Opened | Should -BeTrue
        $connection.OpenTimeoutSeconds | Should -Be 45
        [object]::ReferenceEquals((Get-DefaultConnection), $connection) | Should -BeTrue
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Connection.OpenTimeoutSeconds -eq 45 -and -not $Reconnect }
    }

    It 'removes an OpenSSH connection''s folder when it cannot open, and throws' {
        Mock -ModuleName SharedDeploy Connect-SharedUpstream { throw 'Could not open the SSH connection.' }
        { Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $openKey -Transport OpenSSH } | Should -Throw '*Could not open*'
        Should -Invoke Remove-SshFolder -ModuleName SharedDeploy -Times 1 -Exactly
    }

    It 'leaves no folder to remove for plink when it cannot open' {
        Mock -ModuleName SharedDeploy Connect-SharedUpstream { throw 'Could not open the SSH connection.' }
        { Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $ppk -Transport Plink } | Should -Throw '*Could not open*'
        Should -Invoke Remove-SshFolder -ModuleName SharedDeploy -Times 0
    }
}

Describe 'Close-DeployConnection' {
    BeforeEach { Clear-DefaultConnection }

    It 'does nothing when no connection was opened' {
        { Close-DeployConnection } | Should -Not -Throw
    }

    It 'removes an OpenSSH connection''s folder and forgets its socket' {
        $connection = Get-TestConnection
        $folder = Join-Path $TestDrive 'ssh-folder'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'known_hosts') -Value "* $edKey"
        $connection.SshFolder = $folder
        $connection.ControlPath = Join-Path $folder 'master'
        $connection.Opened = $true
        & (Get-Module SharedDeploy) { param($Connection) $script:SshConnections.Add($Connection) } $connection
        Close-DeployConnection -Connection $connection
        Test-Path -LiteralPath $folder | Should -BeFalse
        $connection.SshFolder | Should -BeNullOrEmpty
        $connection.ControlPath | Should -BeNullOrEmpty
        $connection.Opened | Should -BeFalse
        & (Get-Module SharedDeploy) { param($Connection) $script:SshConnections.Contains($Connection) } $connection | Should -BeFalse
    }

    It 'ends the default plink connection''s holder and removes its log files' {
        $connection = Get-TestConnection
        $connection.Transport = 'Plink'
        $logs = foreach ($leaf in 'holder-err.log', 'holder-out.log') {
            $log = Join-Path $TestDrive $leaf
            Set-Content -LiteralPath $log -Value 'made up'
            $log
        }
        $start = [System.Diagnostics.ProcessStartInfo]::new([System.Environment]::ProcessPath)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 60') { $start.ArgumentList.Add($argument) }
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $holder = [System.Diagnostics.Process]::Start($start)
        try {
            $connection.Holder = $holder
            $connection.HolderLog = $logs
            $connection.Opened = $true
            & (Get-Module SharedDeploy) { param($Connection) $script:Holders.Add($Connection.Holder); $script:DefaultConnection = $Connection } $connection
            Close-DeployConnection
            $holder.HasExited | Should -BeTrue
            $connection.Holder | Should -BeNullOrEmpty
            $connection.Opened | Should -BeFalse
            foreach ($log in $logs) { Test-Path -LiteralPath $log | Should -BeFalse }
            & (Get-Module SharedDeploy) { $script:Holders.Count } | Should -Be 0
        } finally {
            if (-not $holder.HasExited) { $holder.Kill() }
            $holder.Dispose()
        }
    }
}

Describe 'Stop-AllHolder' {
    It 'ends every holder and removes every OpenSSH connection''s folder, as when PowerShell exits' {
        $start = [System.Diagnostics.ProcessStartInfo]::new([System.Environment]::ProcessPath)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 60') { $start.ArgumentList.Add($argument) }
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $holder = [System.Diagnostics.Process]::Start($start)
        try {
            $connection = Get-TestConnection
            $connection.SshFolder = Join-Path $TestDrive 'left-open'
            $null = New-Item -ItemType Directory -Path $connection.SshFolder -Force
            & (Get-Module SharedDeploy) {
                param($Holder, $Connection)
                $script:Holders.Add($Holder)
                $script:SshConnections.Add($Connection)
                Stop-AllHolder -Confirm:$false
            } $holder $connection
            $holder.WaitForExit(5000) | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $TestDrive 'left-open') | Should -BeFalse
            & (Get-Module SharedDeploy) { $script:Holders.Count + $script:SshConnections.Count } | Should -Be 0
        } finally {
            if (-not $holder.HasExited) { $holder.Kill() }
            $holder.Dispose()
        }
    }
}

Describe 'Test-SharedUpstream' {
    It 'answers <Expected> for a plink connection whose holder <Name>' -TestCases @(
        @{ Name = 'still runs'; Holder = [pscustomobject]@{ HasExited = $false }; Expected = $true }
        @{ Name = 'has exited'; Holder = [pscustomobject]@{ HasExited = $true }; Expected = $false }
        @{ Name = 'was never started'; Holder = $null; Expected = $false }
    ) {
        $connection = Get-TestConnection
        $connection.Transport = 'Plink'
        $connection.Holder = $Holder
        InModuleScope SharedDeploy -Parameters @{ Connection = $connection } { param($Connection) Test-SharedUpstream -Connection $Connection } | Should -Be $Expected
    }

    It 'answers false for an OpenSSH connection with no master socket, running no ssh' {
        $connection = Get-TestConnection
        $connection.ControlPath = Join-Path $TestDrive 'no-socket'
        InModuleScope SharedDeploy -Parameters @{ Connection = $connection } { param($Connection) Test-SharedUpstream -Connection $Connection } | Should -BeFalse
    }
}
