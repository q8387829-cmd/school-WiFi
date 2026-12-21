Set-StrictMode -Version 2.0

. (Join-Path $PSScriptRoot 'CampusNetwork.Diagnostics.ps1')

function Read-CampusCredential([string]$Path) {
    try {
        $credential = Import-Clixml -LiteralPath $Path -ErrorAction Stop
        if ($credential -isnot [pscredential] -or [string]::IsNullOrWhiteSpace($credential.UserName) -or
            $credential.Password.Length -eq 0) { throw 'Invalid credential record' }
        return $credential
    } catch {
        throw '账号记录缺失、无效或无法解密，请用当前 Windows 用户重新运行首次配置。'
    }
}

function Save-CampusCredential([string]$Path, [pscredential]$Credential) {
    if ([string]::IsNullOrWhiteSpace($Credential.UserName) -or $Credential.Password.Length -eq 0) {
        throw '账号和密码不能为空。'
    }
    $temporaryPath = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $Credential | Export-Clixml -LiteralPath $temporaryPath -Encoding UTF8 -ErrorAction Stop
        $verifiedCredential = Read-CampusCredential $temporaryPath
        $verifiedCredential.Password.Dispose()
        if (Test-Path -LiteralPath $Path) {
            [IO.File]::Replace($temporaryPath, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temporaryPath, $Path)
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }
    }
}

function New-CampusHttpClient {
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(10)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('CampusReconnect/2.0')
    return $client
}

function Get-CampusField($Object, [string]$Name, $Default = '') {
    if ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name]) {
        return $Object.$Name
    }
    return $Default
}

function ConvertFrom-CampusJsonp([string]$Text) {
    # Parse data only. Never execute JavaScript returned by the portal.
    $match = [regex]::Match($Text, '^\s*campusCallback\s*\(\s*(\{[\s\S]*\})\s*\)\s*;?\s*$')
    if (-not $match.Success) { throw '认证接口返回格式异常。' }
    return ($match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop)
}

function ConvertTo-CampusQuery([System.Collections.IDictionary]$Data) {
    $parts = foreach ($key in $Data.Keys) {
        [uri]::EscapeDataString([string]$key) + '=' + [uri]::EscapeDataString([string]$Data[$key])
    }
    return ($parts -join '&')
}

function Invoke-CampusJsonp($Client, [string]$Endpoint, [System.Collections.IDictionary]$Data) {
    $allowed = @(
        'http://10.10.102.50/drcom/chkstatus',
        'http://10.10.102.50:801/eportal/portal/page/loadConfig',
        'http://10.10.102.50:801/eportal/portal/online_list',
        'http://10.10.102.50:801/eportal/portal/login'
    )
    if ($Endpoint -notin $allowed) { Throw-CampusFault 'EndpointNotAllowed' 'Request' }
    $stage = switch ($Endpoint) {
        'http://10.10.102.50/drcom/chkstatus' { 'KernelStatus' }
        'http://10.10.102.50:801/eportal/portal/page/loadConfig' { 'PortalConfig' }
        'http://10.10.102.50:801/eportal/portal/online_list' { 'SessionList' }
        default { 'Login' }
    }
    $params = [ordered]@{ callback = 'campusCallback'; jsVersion = '4.X' }
    foreach ($key in $Data.Keys) { $params[$key] = $Data[$key] }
    $response = $null
    try {
        $uri = $Endpoint + '?' + (ConvertTo-CampusQuery $params)
        $requestTimer = [Diagnostics.Stopwatch]::StartNew()
        try { $response = $Client.GetAsync($uri).GetAwaiter().GetResult() }
        catch {
            if ($requestTimer.Elapsed.TotalSeconds -gt 15) { Throw-CampusFault 'ResumeDetected' $stage }
            throw
        }
        if (-not $response.IsSuccessStatusCode) {
            $status = [int]$response.StatusCode
            $code = if ($status -ge 300 -and $status -lt 400) { 'UnexpectedRedirect' }
                elseif ($status -in @(401, 403)) { 'HttpAccessDenied' }
                elseif ($status -eq 407) { 'ProxyRequired' }
                elseif ($status -eq 429) { 'RateLimited' }
                elseif ($status -ge 500) { 'ServerError' }
                elseif ($status -eq 404) { 'EndpointNotFound' }
                else { 'HttpError' }
            $retryAfter = 60
            if ($status -eq 429 -and $null -ne $response.Headers.RetryAfter) {
                if ($null -ne $response.Headers.RetryAfter.Delta) { $retryAfter = [int][Math]::Ceiling($response.Headers.RetryAfter.Delta.TotalSeconds) }
                elseif ($null -ne $response.Headers.RetryAfter.Date) { $retryAfter = [int][Math]::Ceiling(($response.Headers.RetryAfter.Date - [datetimeoffset]::UtcNow).TotalSeconds) }
            }
            Throw-CampusFault $code $stage $status -RetryAfterSeconds ([Math]::Max(60, $retryAfter))
        }
        if ($requestTimer.Elapsed.TotalSeconds -gt 15) { Throw-CampusFault 'ResumeDetected' $stage }
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        try { return ConvertFrom-CampusJsonp ([Text.Encoding]::UTF8.GetString($bytes)) }
        catch { Throw-CampusFault 'InvalidResponse' $stage }
    } catch {
        # Exception messages from HTTP libraries may include a password-bearing URL.
        $fault = Get-CampusFault $_
        Throw-CampusFault $fault.Code $stage $fault.HttpStatus -RetryAfterSeconds $fault.RetryAfterSeconds
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $uri = $null
    }
}

function ConvertTo-CampusIpNumber([string]$Ip) {
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Ip, [ref]$parsed) -or
        $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw '无法识别本机 IPv4 地址。'
    }
    $b = $parsed.GetAddressBytes()
    return ([uint64]$b[0] * 16777216 + [uint64]$b[1] * 65536 + [uint64]$b[2] * 256 + $b[3])
}

function Get-CampusTerminal($CoreStatus, $Network = $null) {
    $ip = ''
    foreach ($name in @('v4ip', 'v46ip', 'ss5')) {
        $candidate = [string](Get-CampusField $CoreStatus $name)
        if ($candidate -match '^10\.\d{1,3}\.\d{1,3}\.\d{1,3}$') { $ip = $candidate; break }
    }
    if (-not $ip) { Throw-CampusFault 'PortalAddressMissing' 'LocalNetwork' }
    if ($null -eq $Network) { $Network = Get-CampusNetworkContext }
    foreach ($adapter in $Network.Adapters) {
        if (-not $adapter.IsUp -or -not $adapter.IsLocal -or $ip -notin $adapter.Ipv4 -or $adapter.Mac -notmatch '^[0-9A-Fa-f]{12}$') { continue }
        $v6 = [string](Get-CampusField $CoreStatus 'myv6ip')
        if ($v6 -eq '::') { $v6 = '' }
        return [pscustomobject]@{ Ip = $ip; Mac = $adapter.Mac; Ipv6 = $v6 }
    }
    Throw-CampusFault 'LocalAddressChanged' 'LocalNetwork'
}

function Get-CampusConfig($Client, $Terminal) {
    $encodedIp = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Terminal.Ip))
    $reply = Invoke-CampusJsonp $Client 'http://10.10.102.50:801/eportal/portal/page/loadConfig' @{
        program_index = ''; wlan_vlan_id = 0; wlan_user_ip = $encodedIp
        wlan_user_ipv6 = ''; wlan_user_ssid = ''; wlan_user_areaid = ''
        wlan_ac_ip = ''; wlan_ap_mac = ''; gw_id = '000000000000'
    }
    $config = Get-CampusField $reply 'data' $null
    if ((Get-CampusField $reply 'code' 0) -ne 1 -or $null -eq $config) {
        Throw-CampusFault 'ConfigUnavailable' 'PortalConfig'
    }
    return $config
}

function Test-CampusOfflineMessage($Reply, [string]$SessionMessage = '') {
    foreach ($name in @('msg', 'msga')) {
        $field = $Reply.PSObject.Properties[$name]
        if ($null -eq $field -or $null -eq $field.Value) { continue }
        if ($field.Value -isnot [string]) { return $false }
        $message = $field.Value.Trim()
        if ($message -in @('', 'ok', 'success', '查询成功', '未登录', '用户未登录', '用户不在线', 'offline', 'not online')) { continue }
        if (-not $SessionMessage -or $message.TrimEnd([char[]]'！!。') -cne $SessionMessage) { return $false }
    }
    return $true
}

function Get-CampusSessionState($Reply, [string]$TerminalIp) {
    $result = [string](Get-CampusField $Reply 'result' '')
    if ($result -notin @('0', '1') -or $Reply.result -is [array]) { Throw-CampusFault 'InvalidResponse' 'SessionList' }
    $list = $Reply.PSObject.Properties['list']
    $acknowledgement = '获取用户在线信息成功'
    if ($result -eq '0') {
        $msg = $Reply.PSObject.Properties['msg']
        if ($null -eq $msg -or $msg.Value -isnot [string]) { Throw-CampusFault 'InvalidResponse' 'SessionList' }
        if ($msg.Value -match '维护|服务器异常|系统繁忙|查询失败|数据库|超时|服务不可用|maintenance|internal|timeout|busy|unavailable') {
            Throw-CampusFault 'ServerError' 'SessionList'
        }
        # Dr.COM also returns a distinct no-session reply with no list at all.
        $acknowledgement = '获取用户在线信息数据为空'
        if ($msg.Value.Trim().TrimEnd([char[]]'！!。') -cne $acknowledgement -or
            @($Reply.PSObject.Properties.Name | Where-Object { $_ -notin @('result', 'msg', 'msga', 'list', 'total') }).Count -gt 0) {
            Throw-CampusFault 'InvalidResponse' 'SessionList'
        }
    } elseif ($null -eq $list) { Throw-CampusFault 'InvalidResponse' 'SessionList' }

    if ($null -ne $list) {
        if ($list.Value -isnot [array]) { Throw-CampusFault 'InvalidResponse' 'SessionList' }
        if ($list.Value.Length -gt 0) {
            if ($result -eq '0') { Throw-CampusFault 'InvalidResponse' 'SessionList' }
            foreach ($session in $list.Value) {
                if ((Get-CampusField $session 'online_ip') -eq $TerminalIp) { return 'Online' }
            }
            Throw-CampusFault 'SessionMismatch' 'SessionList'
        }
    }
    $total = $Reply.PSObject.Properties['total']
    if (($null -ne $total -and ($total.Value -is [array] -or [string]$total.Value -ne '0')) -or
        -not (Test-CampusOfflineMessage $Reply $acknowledgement)) { Throw-CampusFault 'InvalidResponse' 'SessionList' }
    return 'Offline'
}

function Get-CampusSnapshot($Client, $Network = $null, $StopSignal = $null) {
    if ($null -ne $StopSignal -and $StopSignal.WaitOne(0)) { return $null }
    if ($null -eq $Network) { $Network = Get-CampusNetworkContext }
    if (-not $Network.Known) { return New-CampusSnapshot 'Unknown' 'LocalInfoUnavailable' $Network -Stage 'LocalNetwork' }
    if (-not $Network.HasLink) { return New-CampusSnapshot 'Unknown' 'NoLocalLink' $Network -Stage 'LocalNetwork' }
    if (-not $Network.HasIpv4) { return New-CampusSnapshot 'Unknown' 'NoIpv4' $Network -Stage 'LocalNetwork' }
    if ($null -ne $StopSignal -and $StopSignal.WaitOne(0)) { return $null }
    try {
        $core = Invoke-CampusJsonp $Client 'http://10.10.102.50/drcom/chkstatus' @{}
        if ($null -ne $StopSignal -and $StopSignal.WaitOne(0)) { return $null }
        $terminal = Get-CampusTerminal $core $Network
        $config = Get-CampusConfig $Client $terminal
        if ($null -ne $StopSignal -and $StopSignal.WaitOne(0)) { return $null }
        if ((Get-CampusField $config 'login_method' -1) -notin @(1, 9) -or
            (Get-CampusField $config 'en_md5' 0) -ne 0 -or (Get-CampusField $config 'password_cut' 0) -ne 0) {
            Throw-CampusFault 'UnsupportedProtocol' 'PortalConfig'
        }
        $onlineMethod = [string](Get-CampusField $config 'check_online_method' -1)
        if ($onlineMethod -notin @('0', '1')) { Throw-CampusFault 'UnsupportedProtocol' 'PortalConfig' }
        if ($onlineMethod -eq '1') {
            # This portal checks the RADIUS session list, rather than the Wi-Fi icon.
            $ipNumber = ConvertTo-CampusIpNumber $terminal.Ip
            $reply = Invoke-CampusJsonp $Client 'http://10.10.102.50:801/eportal/portal/online_list' @{
                user_account = ''; user_password = ''; wlan_user_mac = $terminal.Mac
                wlan_user_ip = $ipNumber; curr_user_ip = $ipNumber
            }
            $state = Get-CampusSessionState $reply $terminal.Ip
        } else {
            $result = [string](Get-CampusField $core 'result' '-1')
            if ($null -eq $core.PSObject.Properties['result'] -or $core.result -is [array]) {
                Throw-CampusFault 'InvalidResponse' 'KernelStatus'
            }
            if ($result -eq '1') { $state = 'Online' }
            elseif ($result -eq '0' -and (Test-CampusOfflineMessage $core)) { $state = 'Offline' }
            else { Throw-CampusFault 'InvalidResponse' 'KernelStatus' }
        }
        $code = if ($state -eq 'Online') { 'Authenticated' } else { 'NotAuthenticated' }
        return New-CampusSnapshot $state $code $Network $terminal $config
    } catch {
        $fault = Get-CampusFault $_
        return New-CampusSnapshot 'Unknown' $fault.Code $Network -Stage $fault.Stage -HttpStatus $fault.HttpStatus -RetryAfterSeconds $fault.RetryAfterSeconds
    }
}

. (Join-Path $PSScriptRoot 'CampusNetwork.Retry.ps1')

function Get-CampusLoginReplyCode($Reply, [string]$Name) {
    # Only scalar, short protocol codes may cross the logging boundary. In
    # particular, don't stringify arrays, identifiers, URLs or multi-line data.
    if ($null -eq $Reply) { return '-' }
    $field = $Reply.PSObject.Properties[$Name]
    if ($null -eq $field) { return '-' }
    $value = $field.Value
    if ($value -isnot [string] -and $value -isnot [int] -and $value -isnot [long]) { return '-' }
    if ($Name -eq 'result' -and [string]$value -eq 'ok') { return 'ok' }
    if ([string]$value -cmatch '\A-?[0-9]{1,4}\z') { return [string]$value }
    return '-'
}

function ConvertFrom-CampusLoginReply($Reply) {
    $result = Get-CampusLoginReplyCode $Reply 'result'
    $codes = ' result=' + $result + ' ret_code=' + (Get-CampusLoginReplyCode $Reply 'ret_code')
    if ($result -in @('1', 'ok')) {
        return [pscustomobject]@{ Accepted = $true; Stop = $false; Kind = 'Accepted'; Reason = ''; ReplyCodes = $codes }
    }

    # Neither ret_code=1 nor isolated keywords establish a credential error.
    # Inspect both messages locally. Only fixed descriptions leave this function.
    $message = [string](Get-CampusField $Reply 'msg') + ' ' + [string](Get-CampusField $Reply 'msga')
    $account = '(?:[账帐][号户]|用户(?:名)?)'
    $invalid = '\s*(?:输入\s*)?(?:有误|错误|不正确|无效|不存在|不对|不匹配|为空|校验失败)'
    $englishAccount = '(?:user(?:\s*name)?|account)'
    $badPrefix = '\b(?:invalid|incorrect|wrong|bad|unknown)\s+(?:login\s+)?'
    $badSuffix = '\s+(?:(?:is|are)\s+)?(?:incorrect|wrong|invalid|not found|does not exist|error)\b'
    $notFound = $message -match ($account + '\s*(?:不存在|未找到)|\bunknown\s+' + $englishAccount + '\b|\b' + $englishAccount + '\s+(?:is\s+)?(?:not found|does not exist)\b')
    $invalidAccount = $message -match ($account + $invalid + '|' + $badPrefix + $englishAccount + '\b|\b' + $englishAccount + $badSuffix)
    $invalidPassword = $message -match ('(?:密码|口令)' + $invalid + '|' + $badPrefix + 'password\b|\bpassword' + $badSuffix)
    $invalidPair = $message -match ($badPrefix + 'credentials?\b|\bcredentials?' + $badSuffix)
    $temporary = $message -match '繁忙|超时|稍后(?:再|重)?试|正在认证|认证中(?!心)|已经?在线|服务(?:器)?(?:暂时)?(?:不可用|异常)|系统忙|维护中' -or
        $message -match '数据库(?:连接|服务)?(?:异常|失败|错误|故障|不可用)|\b(?:busy|timeout|unavailable|already online|try again later|retry later|timed out|internal server error|server error|database (?:error|failure))\b'

    # A challenge or lockout must still prevent submission even if another
    # field suggests retrying. Mixed validation/service errors are rate-bounded.
    if ($message -match '(?:输入|提供|需要|缺少|请填写).{0,6}(?:验证码|校验码)|(?:验证码|校验码)\s*(?:有误|错误|不正确|无效|过期|为空|校验失败)|\b(?:invalid|incorrect|wrong|expired|missing|required)\s+captcha\b|\bcaptcha\s+(?:(?:is|has)\s+)?(?:required|invalid|incorrect|wrong|expired|missing)\b') {
        $kind = 'Challenge'; $code = 'LoginChallenge'; $detail = '认证端要求处理验证码，已暂停提交，请在网页登录。'
    } elseif ($message -match ($account + '(?:已被|已|被)?(?:暂时)?(?:锁定|禁用|冻结|停用|欠费|过期)|(?:错误|失败)次数(?:过多|超限|已达上限)') -or
              $message -match '\baccount\s+(?:(?:is|was)\s+)?(?:temporarily\s+)?(?:locked|disabled|expired)\b|\btoo many (?:failed )?(?:login )?attempts\b') {
        $kind = 'Account'; $code = 'AccountRestricted'; $detail = '认证端提示账号受限，已暂停提交，请检查账号状态。'
    } elseif ($temporary -and ($notFound -or $invalidAccount -or $invalidPassword -or $invalidPair)) {
        $kind = 'Transient'; $code = 'CredentialCheckTemporary'; $detail = '账号校验未通过，认证端同时提示临时异常。将复查在线状态并按间隔重试。'
    } elseif ($temporary) {
        $kind = 'Transient'; $code = 'LoginTemporary'; $detail = '认证端暂未完成登录，将复查状态并按间隔重试。'
    } elseif ($notFound) {
        $kind = 'Credential'; $code = 'AccountNotFound'; $detail = '认证端未找到该账号，已暂停提交，请核对账号和运营商。'
    } elseif ($invalidPair -or ($invalidPassword -and $message -match ($account + '|\b' + $englishAccount + '\b')) -or
              ($invalidAccount -and $message -match '密码|口令|\bpassword\b')) {
        $kind = 'Credential'; $code = 'CredentialRejected'; $detail = '认证端未通过账号或密码校验，已暂停提交，请核对登录信息。'
    } elseif ($invalidAccount) {
        $kind = 'Credential'; $code = 'AccountInvalid'; $detail = '认证端提示账号无效，已暂停提交，请核对账号和运营商。'
    } elseif ($invalidPassword) {
        $kind = 'Credential'; $code = 'PasswordRejected'; $detail = '认证端未通过密码校验，已暂停提交，请核对保存的密码。'
    } elseif ($message -match '验证码|校验码|\bcaptcha\b') {
        $kind = 'Challenge'; $code = 'LoginChallenge'; $detail = '认证端提示验证码问题，已暂停提交，请在网页登录。'
    } else {
        $kind = 'Unclassified'; $code = 'LoginUnclassified'; $detail = '认证端未说明可识别的拒绝原因。'
    }
    return [pscustomobject]@{
        Accepted = $false; Stop = $kind -in @('Credential', 'Challenge', 'Account')
        Kind = $kind; Code = $code; Reason = ('[' + $code + '/Login] ' + $detail); ReplyCodes = $codes
    }
}

function Invoke-CampusLogin($Client, $Snapshot, [pscredential]$Credential, $Network = $null, $StopSignal = $null) {
    if ($null -ne $StopSignal -and $StopSignal.WaitOne(0)) { return $null }
    if ((Get-CampusField $Snapshot 'State' 'Unknown') -ne 'Offline') {
        $diagnostic = New-CampusSnapshot 'Unknown' 'AuthenticationUnconfirmed' (Get-CampusField $Snapshot 'Network' $null) -Stage 'Login'
        return [pscustomobject]@{ Accepted = $false; Stop = $false; Kind = 'LocalNetwork'; Code = 'AuthenticationUnconfirmed'; Submitted = $false; Reason = (Format-CampusDiagnostic $diagnostic) }
    }
    $config = $Snapshot.Config
    # Support only the observed portal protocol, and reject changes requiring MD5/captcha flows.
    if ((Get-CampusField $config 'login_method' -1) -notin @(1, 9) -or
        (Get-CampusField $config 'en_md5' 0) -ne 0 -or
        (Get-CampusField $config 'password_cut' 0) -ne 0) {
        return [pscustomobject]@{ Accepted = $false; Stop = $true; Reason = '认证配置已变化，请使用网页登录并重新检查工具。' }
    }
    $prefix = ''
    if ((Get-CampusField $config 'account_prefix' 0) -eq 1) {
        $prefix = if ((Get-CampusField $config 'custom_perceive' 0) -eq 1) { ',b,' } else { ',0,' }
    }
    $plainPassword = $null
    $data = $null
    $submitted = $false
    try {
        # A status request can take several seconds. Recheck the local interface
        # immediately before using the saved password after a DHCP/VPN change.
        if ($null -eq $Network) { $Network = Get-CampusNetworkContext }
        if (-not $Network.Known) { Throw-CampusFault 'LocalInfoUnavailable' 'LocalNetwork' }
        if (-not $Network.HasLink) { Throw-CampusFault 'NoLocalLink' 'LocalNetwork' }
        if (-not $Network.HasIpv4) { Throw-CampusFault 'NoIpv4' 'LocalNetwork' }
        $currentTerminal = Get-CampusTerminal ([pscustomobject]@{ v4ip = $Snapshot.Terminal.Ip }) $Network
        if ($currentTerminal.Mac -ne $Snapshot.Terminal.Mac) { Throw-CampusFault 'LocalAddressChanged' 'LocalNetwork' }
        if ($null -ne $StopSignal -and $StopSignal.WaitOne(0)) { return $null }
        $plainPassword = $Credential.GetNetworkCredential().Password
        $data = @{
            login_method = (Get-CampusField $config 'login_method'); user_account = $prefix + $Credential.UserName
            user_password = $plainPassword; wlan_user_ip = $Snapshot.Terminal.Ip
            wlan_user_ipv6 = $Snapshot.Terminal.Ipv6; wlan_user_mac = $Snapshot.Terminal.Mac
            wlan_ac_ip = ''; wlan_ac_name = ''; terminal_type = 1; lang = 'zh-cn'
        }
        $submitted = $true
        $reply = Invoke-CampusJsonp $Client 'http://10.10.102.50:801/eportal/portal/login' $data
        $result = ConvertFrom-CampusLoginReply $reply
        $result | Add-Member NoteProperty Submitted $true
        return $result
    } catch {
        $fault = Get-CampusFault $_
        $diagnostic = New-CampusSnapshot 'Unknown' $fault.Code (Get-CampusField $Snapshot 'Network' $null) -Stage $fault.Stage -HttpStatus $fault.HttpStatus
        return [pscustomobject]@{
            Accepted = $false; Stop = $false; Kind = 'Transient'; Code = $fault.Code; Stage = $fault.Stage
            HttpStatus = $fault.HttpStatus; RetryAfterSeconds = $fault.RetryAfterSeconds
            Submitted = $submitted; Reason = (Format-CampusDiagnostic $diagnostic)
        }
    } finally {
        if ($null -ne $data) { $data['user_password'] = '' }
        $plainPassword = $null
    }
}
