#Requires -Version 7.4
# Invoke-SmokeCheck, with Invoke-WebRequest answering as the site would: what each request
# carries, what passes and fails, the attempts, and the rollback a failure runs.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Mock -ModuleName SharedDeploy Write-Host { }
    Mock -ModuleName SharedDeploy Start-Sleep { }
    Mock -ModuleName SharedDeploy Invoke-WebRequest {
        $script:Requests.Add([pscustomobject]@{
                Uri                = "$Uri"
                Method             = "$Method"
                MaximumRedirection = $MaximumRedirection
                SkipHttpErrorCheck = [bool]$SkipHttpErrorCheck
                # -TimeoutSec is an alias of -ConnectionTimeoutSeconds from PowerShell 7.4.
                TimeoutSec         = $ConnectionTimeoutSeconds
                Body               = $Body
                ContentType        = $ContentType
            })
        $answer = $script:Answers.Dequeue()
        if ($answer -is [System.Exception]) { throw $answer }
        $answer
    }

    function Get-Answer {
        # A response as Invoke-WebRequest returns it.
        param([int]$Status = 200, [object]$Content = '')
        [pscustomobject]@{ StatusCode = $Status; Content = $Content }
    }
    function Add-Answer {
        param([object[]]$Answer)
        foreach ($item in $Answer) { $script:Answers.Enqueue($item) }
    }
}

Describe 'Invoke-SmokeCheck' {
    BeforeEach {
        $script:Requests = [System.Collections.Generic.List[object]]::new()
        $script:Answers = [System.Collections.Generic.Queue[object]]::new()
        $script:RolledBack = 0
        $rollback = { $script:RolledBack++ }
    }

    It 'fetches each URL once with a deploy token of its own, never following a redirect' {
        Add-Answer (Get-Answer -Content 'ok'), (Get-Answer -Content 'ok')
        Invoke-SmokeCheck -Url 'https://example.com/', 'https://example.com/about?lang=en#team' -DeployId 'test' -Rollback $rollback
        $script:Requests.Uri | Should -Be @('https://example.com/?deploy=test-1', 'https://example.com/about?lang=en&deploy=test-1#team')
        $script:Requests[0].Method | Should -Be 'GET'
        $script:Requests[0].MaximumRedirection | Should -Be 0
        $script:Requests[0].SkipHttpErrorCheck | Should -BeTrue
        $script:Requests[0].TimeoutSec | Should -Be 20
        $script:RolledBack | Should -Be 0
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -eq '    GET https://example.com/ -> 200' }
    }

    It 'stamps each request with the time and a random part when no deploy id is given' {
        Add-Answer (Get-Answer)
        Invoke-SmokeCheck -Url 'https://example.com/' -NoRollback
        $script:Requests[0].Uri | Should -Match '^https://example\.com/\?deploy=\d{14}-[0-9a-f]{8}-1$'
    }

    It 'sends a check with CacheBust off as written' {
        Add-Answer (Get-Answer)
        Invoke-SmokeCheck -Check @{ Url = 'https://example.com/signed?sig=abc'; CacheBust = $false } -NoRollback
        $script:Requests[0].Uri | Should -Be 'https://example.com/signed?sig=abc'
    }

    It 'passes a redirect a check expects, as the answer itself' {
        Add-Answer (Get-Answer -Status 301)
        $results = Invoke-SmokeCheck -Check @{ Url = 'http://example.com/'; Status = 301 } -DeployId 'test' -NoRollback -PassThru
        $results.Ok | Should -BeTrue
        $results.Status | Should -Be 301
    }

    It 'rolls back and throws when a URL redirects where 200 was expected' {
        Add-Answer (Get-Answer -Status 302)
        { Invoke-SmokeCheck -Url 'https://example.com/' -DeployId 'test' -Rollback $rollback } |
            Should -Throw "Smoke check failed:`n  - GET https://example.com/ answered 302, expected 200`nIt was rolled back."
        $script:RolledBack | Should -Be 1
    }

    It 'takes any of the statuses a check lists' {
        Add-Answer (Get-Answer -Status 204), (Get-Answer -Status 500)
        $results = @(Invoke-SmokeCheck -Check @{ Url = 'https://example.com/a'; Status = 200, 204 }, @{ Url = 'https://example.com/b'; Status = 200, 204 } -NoRollback -PassThru)
        $results[0].Ok | Should -BeTrue
        $results[1].Ok | Should -BeFalse
        $results[1].Reason | Should -Be 'answered 500, expected 200 or 204'
    }

    It 'checks the body holds the text, as case-sensitive as grep' {
        Add-Answer (Get-Answer -Content '<script src="/assets/index-B2x9kQ1c.js">'), (Get-Answer -Content '<SCRIPT SRC="/ASSETS/INDEX-B2X9KQ1C.JS">')
        $results = @(Invoke-SmokeCheck -Check @{ Url = 'https://example.com/'; Contains = '/assets/index-B2x9kQ1c.js' }, @{ Url = 'https://example.com/'; Contains = '/assets/index-B2x9kQ1c.js' } -NoRollback -PassThru)
        $results[0].Ok | Should -BeTrue
        $results[1].Reason | Should -Be "answered 200 but does not contain '/assets/index-B2x9kQ1c.js'"
    }

    It 'reads a body that came as bytes as UTF-8' {
        Add-Answer (Get-Answer -Content ([System.Text.Encoding]::UTF8.GetBytes("caf$([char]0x00E9) v1.2.0")))
        (Invoke-SmokeCheck -Check @{ Url = 'https://example.com/'; Contains = "caf$([char]0x00E9)" } -NoRollback -PassThru).Ok | Should -BeTrue
    }

    It 'checks <SiteUrl>/healthz reports the version: <Body> is <Expected>' -TestCases @(
        @{ SiteUrl = 'https://example.com'; Body = '{"status":"ok","version":"v1.2.0"}'; Expected = $true; Reason = $null }
        @{ SiteUrl = 'https://example.com/'; Body = '{"version":"1.2.0"}'; Expected = $true; Reason = $null }
        @{ SiteUrl = 'https://example.com'; Body = '{"version":"1.1.9"}'; Expected = $false; Reason = 'answered 200 but reports version 1.1.9, not v1.2.0' }
        @{ SiteUrl = 'https://example.com'; Body = 'example v1.2.0 (built today)'; Expected = $true; Reason = $null }
        @{ SiteUrl = 'https://example.com'; Body = 'example 1.2.0-rc1'; Expected = $false; Reason = 'answered 200 but does not report v1.2.0' }
        @{ SiteUrl = 'https://example.com'; Body = 'example 11.2.0'; Expected = $false; Reason = 'answered 200 but does not report v1.2.0' }
        @{ SiteUrl = 'https://example.com'; Body = '["v1.2.0"]'; Expected = $true; Reason = $null }
    ) {
        Add-Answer (Get-Answer -Content $Body)
        $result = Invoke-SmokeCheck -SiteUrl $SiteUrl -Version 'v1.2.0' -DeployId 'test' -NoRollback -PassThru
        $script:Requests[0].Uri | Should -Be 'https://example.com/healthz?deploy=test-1'
        $result.Ok | Should -Be $Expected
        $result.Reason | Should -Be $Reason
    }

    It 'checks <SiteUrl>/ names the build''s entry script' {
        Add-Answer (Get-Answer -Content '{"version":"v1.2.0"}'), (Get-Answer -Content '<script type="module" src="/assets/index-B2x9kQ1c.js">')
        $results = @(Invoke-SmokeCheck -SiteUrl 'https://example.com' -Version 'v1.2.0' -EntryScript '/assets/index-B2x9kQ1c.js' -DeployId 'test' -NoRollback -PassThru)
        $script:Requests.Uri | Should -Be @('https://example.com/healthz?deploy=test-1', 'https://example.com/?deploy=test-1')
        $results.Ok | Should -Be @($true, $true)
    }

    It 'tries a check up to -Attempts times, -DelaySeconds apart, with a token for each attempt' {
        Add-Answer (Get-Answer -Status 503), (Get-Answer -Status 502), (Get-Answer)
        Invoke-SmokeCheck -Url 'https://example.com/' -Attempts 5 -DelaySeconds 3 -DeployId 'test' -Rollback $rollback
        $script:Requests.Uri | Should -Be @('https://example.com/?deploy=test-1', 'https://example.com/?deploy=test-2', 'https://example.com/?deploy=test-3')
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 2 -Exactly -ParameterFilter { $Seconds -eq 3 }
        $script:RolledBack | Should -Be 0
    }

    It 'rolls back once, after every check has had its attempts, and lists what failed' {
        $unknown = [System.Net.Http.HttpRequestException]::new('No such host is known.')
        Add-Answer (Get-Answer -Status 500), (Get-Answer -Status 500), (Get-Answer), $unknown, $unknown
        $thrown = {
            Invoke-SmokeCheck -Check @{ Url = 'https://example.com/api' }, @{ Url = 'https://example.com/' }, @{ Url = 'https://example.org/' } -Attempts 2 -DeployId 'test' -Rollback $rollback
        } | Should -Throw -PassThru
        $script:RolledBack | Should -Be 1
        $thrown.Exception.Message | Should -BeExactly ("Smoke check failed:`n  - GET https://example.com/api answered 500, expected 200`n" +
            "  - GET https://example.org/ could not be fetched: No such host is known.`nIt was rolled back.")
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -eq '    FAILED: GET https://example.com/api answered 500, expected 200' }
    }

    It 'tries a URL that could not be fetched again' {
        Add-Answer ([System.Net.Http.HttpRequestException]::new('The operation was canceled.')), (Get-Answer)
        (Invoke-SmokeCheck -Url 'https://example.com/' -Attempts 2 -NoRollback -PassThru).Ok | Should -BeTrue
    }

    It 'sends a check''s method, body and content type' {
        Add-Answer (Get-Answer -Status 405)
        Invoke-SmokeCheck -Check @{ Url = 'https://example.com/contact.php'; Method = 'POST'; Body = 'name=x'; ContentType = 'application/x-www-form-urlencoded'; Status = 405 } -NoRollback
        $script:Requests[0].Method | Should -Be 'POST'
        $script:Requests[0].Body | Should -Be 'name=x'
        $script:Requests[0].ContentType | Should -Be 'application/x-www-form-urlencoded'
    }

    It 'returns each result with -PassThru instead of throwing, after the rollback' {
        Add-Answer (Get-Answer -Status 500)
        $result = Invoke-SmokeCheck -Url 'https://example.com/' -DeployId 'test' -Rollback $rollback -PassThru
        $result.Ok | Should -BeFalse
        $result.Url | Should -Be 'https://example.com/'
        $result.Method | Should -Be 'GET'
        $result.Status | Should -Be 500
        $script:RolledBack | Should -Be 1
    }

    It 'throws saying nothing was rolled back with -NoRollback' {
        Add-Answer (Get-Answer -Status 500)
        { Invoke-SmokeCheck -Url 'https://example.com/' -NoRollback } | Should -Throw '*Nothing was rolled back (-NoRollback).'
    }

    It 'refuses <Name>, fetching nothing' -TestCases @(
        @{ Name = 'a rollback and -NoRollback'; Call = { Invoke-SmokeCheck -Url 'https://example.com/' -Rollback { 'x' } -NoRollback }; Message = 'Pass -Rollback or -NoRollback, not both.' }
        @{ Name = 'neither a rollback nor -NoRollback'; Call = { Invoke-SmokeCheck -Url 'https://example.com/' }; Message = 'A failed smoke check rolls back: pass -Rollback*' }
        @{ Name = 'a version with no site'; Call = { Invoke-SmokeCheck -Version 'v1.2.0' -NoRollback }; Message = '-Version and -EntryScript check the site at -SiteUrl: pass it too.' }
        @{ Name = 'nothing to check'; Call = { Invoke-SmokeCheck -SiteUrl 'https://example.com' -NoRollback }; Message = 'Nothing to check: pass -Url, -Check, or -SiteUrl with -Version or -EntryScript.' }
        @{ Name = 'a check with no URL'; Call = { Invoke-SmokeCheck -Check @{ Status = 200 } -NoRollback }; Message = 'Every smoke check needs a Url.' }
        @{ Name = 'a deploy id that is not a plain token'; Call = { Invoke-SmokeCheck -Url 'https://example.com/' -DeployId 'a b' -NoRollback }; Message = '*DeployId*' }
    ) {
        $Call | Should -Throw $Message
        $script:Requests.Count | Should -Be 0
    }
}
