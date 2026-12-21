# Single-threaded monitor: events and local network changes invalidate snapshots before login.
function Invoke-CampusMonitorLoop($Stop, $Check, $Watcher, [string]$CredentialPath, $State = $null) {
    if ($null -eq $State) { $State = Read-CampusMonitorState $CredentialPath }
    [void](Request-CampusRecovery $state 'Startup' ([datetime]::UtcNow))
    $client = New-CampusHttpClient
    $credential = $null
    $pending = ''
    $previousNetwork = $null
    $lastStatus = ''
    $verificationPending = $false
    $verifyAfter = [datetime]::MinValue
    $wakeDelaySeconds = 4
    try {
        while (-not $Stop.WaitOne(0)) {
            $reason = Get-CampusPendingReason $Stop $Watcher $Check $pending
            $pending = ''
            if ($reason -eq 'Stop') { break }
            if ($reason -in @('Resumed', 'ClockGap')) {
                Write-CampusLog ('[Wake/' + $reason + '] 检测到唤醒或时间断层，等待 ' + $wakeDelaySeconds + ' 秒后重新检查网络与认证状态。')
                # Only stop may interrupt this wait. Coalesce duplicate wake, network and
                # check signals, then sample the current route before any portal request.
                if ($Stop.WaitOne($wakeDelaySeconds * 1000)) { break }
                if ((Get-CampusPendingReason $Stop $Watcher $Check) -eq 'Stop') { break }
            }
            $now = [datetime]::UtcNow
            $network = Get-CampusNetworkContext -IncludeRoute
            $reason = Resolve-CampusNetworkEvent $previousNetwork $network $reason
            $localChanged = Update-CampusRecoveryNetwork $state $network $now
            if ($reason -in @('Resumed', 'ClockGap')) {
                [void](Request-CampusRecovery $state 'Resumed' $now)
            } elseif ($reason -eq 'ManualCheck') {
                [void](Request-CampusRecovery $state 'ManualCheck' $now)
                Write-CampusLog '[Check/ManualCheck] 收到立即检查请求；保留账号暂停和服务器冷却限制。'
            }
            if ($localChanged) { Write-CampusLog '[Wake/LocalNetworkChanged] 本地网络地址已变化，立即复查认证。' }
            if ($reason -in @('Resumed', 'ClockGap', 'NetworkChanged')) {
                $client.Dispose()
                $client = New-CampusHttpClient
            }
            $previousNetwork = $network
            # A 429 from any endpoint suppresses ALL authentication HTTP until expiry.
            if ($state.RateLimitUntil -gt $now) {
                $limited = New-CampusSnapshot 'Unknown' 'RateLimited' $network
                Publish-CampusStatus 'RetryWaiting' $limited $state
                $pending = Wait-CampusNextCheck $Stop $Watcher $network.Fingerprint -DelayMilliseconds 1000 -CheckSignal $Check
                continue
            }
            if ($verificationPending -and $now -lt $verifyAfter) {
                $remaining = [int][Math]::Max(100, [Math]::Ceiling(($verifyAfter - $now).TotalMilliseconds))
                $pending = Wait-CampusNextCheck $Stop $Watcher $network.Fingerprint -DelayMilliseconds $remaining -CheckSignal $Check
                continue
            }
            $snapshot = Get-CampusSnapshot $client -Network $network -StopSignal $Stop
            if ($null -eq $snapshot) { break }
            if ($snapshot.ReasonCode -eq 'RateLimited') {
                $delay = Set-CampusRateLimit $state ([datetime]::UtcNow) $snapshot.RetryAfterSeconds
                Sync-CampusRetryProtection $state
                Write-CampusLog ('[Retry/RateLimited] 所有认证请求暂停 ' + $delay + ' 秒。')
            }
            if ($Stop.WaitOne(0)) { break }
            # A single request has a 10s timeout. A >15s gap is treated as stale,
            # not an ordinary 30s three-request snapshot or a wall-clock adjustment.
            if ($snapshot.ReasonCode -eq 'ResumeDetected') { $pending = 'ClockGap'; continue }
            $currentNetwork = Get-CampusNetworkContext -IncludeRoute
            $pending = Get-CampusPendingReason $Stop $Watcher $Check
            if ($pending -eq 'Stop') { break }
            $pending = Resolve-CampusNetworkEvent $network $currentNetwork $pending
            if ($pending -in @('Resumed', 'NetworkChanged', 'ClockGap')) { continue }
            $previousNetwork = $currentNetwork
            if ($pending -eq 'ManualCheck') {
                [void](Request-CampusRecovery $state 'ManualCheck' ([datetime]::UtcNow))
                Write-CampusLog '[Check/ManualCheck] 收到立即检查请求；当前认证检查已完成。'
                $pending = ''
            }
            $now = [datetime]::UtcNow
            if ($verificationPending -and $snapshot.ReasonCode -ne 'RateLimited') {
                $verificationPending = $false
                if ($snapshot.State -eq 'Online') {
                    $script:monitorStatus.LastLoginAt = $now.ToString('o')
                    $script:monitorStatus.LastError = ''
                    Write-CampusLog '重新登录成功，认证状态已复核。'
                } elseif ($snapshot.ReasonCode -ne 'RateLimited') {
                    $delay = Set-CampusFailure $state $now
                    $script:monitorStatus.LastError = '登录提交完成，但尚未确认恢复。'
                    Write-CampusLog ('[Retry/Verification] 登录提交完成但尚未确认恢复；' + $delay + ' 秒后再试。')
                }
            }
            $previousHold = $state.HoldReason
            $revision = Get-CampusCredentialRevision $CredentialPath
            $action = Get-CampusAction $state $snapshot.State $now $revision
            Sync-CampusRetryProtection $state
            if ($previousHold -and -not $state.HoldReason) {
                if ($snapshot.State -eq 'Online') { Write-CampusLog '[HoldReleased/Online] 已检测到在线，解除自动提交暂停。' }
                else { Write-CampusLog '[HoldReleased/NewCredential] 本机账号记录已更新，解除自动提交暂停。' }
            }
            $statusKey = $snapshot.State + '|' + $snapshot.ReasonCode + '|' + $snapshot.Stage + '|' + $snapshot.HttpStatus + '|' + $snapshot.VpnActive
            if ($statusKey -ne $lastStatus) {
                if ($state.HoldReason) { Write-CampusLog ('[' + $snapshot.ReasonCode + '] 正在复查在线状态，自动提交仍暂停。') }
                else { Write-CampusLog (Format-CampusDiagnostic $snapshot) }
                $lastStatus = $statusKey
            }
            $phase = if ($state.HoldReason) { 'Error' }
                elseif ($state.NextAttempt -gt $now -and $snapshot.State -ne 'Online') { 'RetryWaiting' }
                elseif ($state.RecoveryUntil -gt $now -and $snapshot.State -ne 'Online') { 'Recovering' }
                else { 'Running' }
            Publish-CampusStatus $phase $snapshot $state
            if ($action -eq 'Login') {
                # Read and revision-check the account at the point of use.
                $beforeRead = Get-CampusCredentialRevision $CredentialPath
                $newCredential = $null
                if ($beforeRead) {
                    try { $newCredential = Read-CampusCredential $CredentialPath } catch { $newCredential = $null }
                }
                $afterRead = Get-CampusCredentialRevision $CredentialPath
                if (-not $beforeRead -or $null -eq $newCredential -or $beforeRead -ne $afterRead) {
                    if ($null -ne $newCredential) { $newCredential.Password.Dispose() }
                    $action = 'Wait'
                    Write-CampusLog '账号记录正在更新或不可读取，等待下一次检查后读取最新配置。'
                } else {
                    if ($null -ne $credential) { $credential.Password.Dispose() }
                    $credential = $newCredential
                    $action = Get-CampusAction $state $snapshot.State ([datetime]::UtcNow) $beforeRead
                    if ($beforeRead -ne $revision) { Sync-CampusRetryProtection $state }
                }
            }
            if ($action -eq 'Login' -and -not $Stop.WaitOne(0)) {
                $currentNetwork = Get-CampusNetworkContext -IncludeRoute
                $pending = Get-CampusPendingReason $Stop $Watcher $Check
                if ($pending -eq 'Stop') { break }
                $pending = Resolve-CampusNetworkEvent $network $currentNetwork $pending
                if ($pending -in @('Resumed', 'NetworkChanged', 'ClockGap')) { continue }
                $previousNetwork = $currentNetwork
                Write-CampusLog '检测到认证已失效，使用最新保存的账号记录登录。'
                Publish-CampusStatus 'LoggingIn' $snapshot $state
                $state.LastAttempt = [datetime]::UtcNow
                $login = Invoke-CampusLogin $client $snapshot $credential -Network $currentNetwork -StopSignal $Stop
                if ($null -eq $login) { break }
                $replyCodes = Get-CampusField $login 'ReplyCodes' ''
                if ($login.Accepted) {
                    $verificationPending = $true
                    $verifyAfter = [datetime]::UtcNow.AddSeconds(3)
                    $state.NextAttempt = $verifyAfter
                    Write-CampusLog ('[LoginAccepted/Login] 认证端已受理登录，等待复核在线状态。' + $replyCodes)
                } else {
                    $delay = Set-CampusLoginRejection $state $login ([datetime]::UtcNow)
                    Sync-CampusRetryProtection $state
                    if ($Stop.WaitOne(0)) { break }
                    if ($state.HoldReason) {
                        Write-CampusLog ($state.HoldReason + $replyCodes)
                        Publish-CampusStatus 'Error' $snapshot $state
                    } else {
                        $kind = [string](Get-CampusField $login 'Kind' 'Transient')
                        $submitted = [bool](Get-CampusField $login 'Submitted' $false)
                        Write-CampusLog ('[Retry/' + $kind + '] Submitted=' + $submitted + '; FastRetries=' + $state.FastRetries + '/3; Delay=' + $delay + 's. ' + $login.Reason + $replyCodes)
                        $script:monitorStatus.LastError = $login.Reason
                        if ((Get-CampusField $login 'Code') -eq 'ResumeDetected') { $pending = 'ClockGap' }
                        Publish-CampusStatus 'RetryWaiting' $snapshot $state
                    }
                }
            }
            if (-not $pending) {
                $wait = Get-CampusNextDelay $state ([datetime]::UtcNow)
                if ($verificationPending) { $wait = 3000 }
                $pending = Wait-CampusNextCheck $Stop $Watcher $previousNetwork.Fingerprint -DelayMilliseconds $wait -CheckSignal $Check
            }
        }
    } finally {
        if ($null -ne $credential) { $credential.Password.Dispose() }
        $client.Dispose()
    }
}
