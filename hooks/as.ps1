# agent-services hook script for Windows PowerShell 5.1 (Antigravity, Cursor). Same behaviour as as.sh.
#   as.ps1 <harness> <event>         hook mode: prints the server's answer or the neutral answer, always exit 0
#   as.ps1 mcp <harness>             stdio MCP bridge to POST /mcp
#   as.ps1 login|logout|status <harness>
# The access token goes only into the Authorization header of an in-process request: never on a command line, in a
# URL, in output or in a log. The base URL is a constant on purpose (no environment or argument override).
# Keep this file ASCII-only: Windows PowerShell 5.1 reads a UTF-8 file without BOM as the ANSI code page.

if ([Environment]::OSVersion.Platform -ne 'Win32NT') { exit 1 }
$ErrorActionPreference = 'Stop'

$BASE = 'https://svc.yzcanadianholdings.com'
$CLIENTS = @{ 'antigravity' = 'agent-services-agy'; 'cursor' = 'agent-services-cursor' }
$VALUE_RX = '^[0-9A-Za-z._:-]{1,128}$'
$TOKEN_RX = '^[0-9A-Za-z._~-]{1,512}$'
$URL_RX = '^https?://[0-9A-Za-z._~:/?&=%#+-]{1,512}$'
$STDIN_CAP = 1048576
$BODY_CAP = 65536
$MCP_CAP = 4194304
$HOOK_MS = 3000
$HOOK_BUDGET_MS = 4000   # hook mode: every request starts and ends within this time from process start (hooks.json: 5 s)
$script:Deadline = $null  # hook mode: the UTC time after which nothing more is sent
$MCP_MS = 30000
$LOCK_STALE = 10
$AUTO_START_EVERY = 43200
$script:LastStart = $null       # the last answer of /oauth/device_authorization (login says why it failed)
$script:LastPollError = $null   # the error code of the last device poll

function Open-Browser([string]$u) { Start-Process -FilePath $u }

# Neutral answer per harness and event. antigravity: {} everywhere except PreToolUse/PostToolUse, where agy 1.5.16
# treats {} as a deny (live probe 2026-11-29), so nothing is printed there. cursor: {} everywhere, pending the C0 probe.
function Get-Neutral([string]$h, [string]$e) {
    if ($h -eq 'antigravity' -and ($e -ceq 'PreToolUse' -or $e -ceq 'PostToolUse')) { return '' }
    return '{}'
}

# Events where the harness accepts context for the model and a sign-in may start.
function Test-StartEvent([string]$h, [string]$e) {
    if ($h -eq 'antigravity') { return ($e -ceq 'SessionStart' -or $e -ceq 'PreInvocation') }
    if ($h -eq 'cursor') { return ($e -ceq 'sessionStart') }
    return $false
}

function Get-Now { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Get-Prop($o, [string]$name) {
    if ($null -eq $o -or -not ($o -is [Management.Automation.PSCustomObject])) { return $null }
    foreach ($p in $o.PSObject.Properties) { if ($p.Name -ceq $name) { return $p.Value } }
    return $null
}

# A whitelisted value: a string or a non-negative integer that matches VALUE_RX, else $null.
function Get-Value($v) {
    if ($v -is [string]) { $s = $v }
    elseif (($v -is [int] -or $v -is [long]) -and $v -ge 0) { $s = [string]$v }
    else { return $null }
    if ($s -cmatch $VALUE_RX) { return $s }
    return $null
}

function Get-Int($v, [long]$default) {
    if ($v -is [int] -or $v -is [long]) { return [long]$v }
    return $default
}

# ---- protected store (DPAPI, current user) ----

$script:Dir = $null
function Get-StoreDir([string]$h) {
    if (-not $env:LOCALAPPDATA) { throw 'no LOCALAPPDATA' }
    $d = Join-Path (Join-Path $env:LOCALAPPDATA 'agent-services') $h
    if (-not (Test-Path -LiteralPath $d)) { [void][IO.Directory]::CreateDirectory($d) }
    return $d
}

function Read-Store([string]$name) {
    $p = Join-Path $script:Dir "$name.dat"
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try {
        $enc = [IO.File]::ReadAllText($p).Trim()
        $ss = ConvertTo-SecureString -String $enc
        $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
        try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
        return ($plain | ConvertFrom-Json)
    } catch { return $null }
}

function Write-Store([string]$name, [string]$json) {
    $p = Join-Path $script:Dir "$name.dat"
    $tmp = "$p.$PID.tmp"
    $enc = ConvertTo-SecureString -String $json -AsPlainText -Force | ConvertFrom-SecureString
    [IO.File]::WriteAllText($tmp, $enc)
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Remove-Store([string]$name) {
    $p = Join-Path $script:Dir "$name.dat"
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
}

function Get-Grant {
    $g = Read-Store 'grant'
    $a = Get-Prop $g 'access'; $r = Get-Prop $g 'refresh'
    if (-not ($a -is [string] -and $a -cmatch $TOKEN_RX -and $r -is [string] -and $r -cmatch $TOKEN_RX)) { return $null }
    return @{ access = $a; refresh = $r; expires = (Get-Int (Get-Prop $g 'expires') 0) }
}

function Save-Grant($g) {
    Write-Store 'grant' ('{"access":"' + $g.access + '","refresh":"' + $g.refresh + '","expires":' + $g.expires + '}')
}

# ---- HTTP (in process; the bearer only in the Authorization header) ----

[Net.ServicePointManager]::Expect100Continue = $false
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# POST; $content is @{ type; data }. Returns @{ status; body (byte[]) } or $null on any error (connect, timeout over
# the whole exchange, cut body, body over the cap). Redirects are not followed.
function Invoke-Svc([string]$path, $content, [string]$token, [int]$ms, [int]$cap) {
    if ($null -ne $script:Deadline) {
        $left = ($script:Deadline - [DateTime]::UtcNow).TotalMilliseconds
        if ($left -lt 100) { return $null }
        if ($left -lt $ms) { $ms = [int]$left }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    try {
        $req = [Net.HttpWebRequest][Net.WebRequest]::Create($BASE + $path)
        $req.Method = 'POST'
        $req.AllowAutoRedirect = $false
        $req.KeepAlive = $false
        $req.Timeout = $ms
        $req.ReadWriteTimeout = $ms
        $req.ContentType = $content.type
        if ($token) { $req.Headers['Authorization'] = 'Bearer ' + $token }
        $data = $content.data
        $req.ContentLength = $data.Length
        $rs = $req.GetRequestStream()
        $rs.Write($data, 0, $data.Length)
        $rs.Close()
        try { $resp = $req.GetResponse() } catch {
            $ex = $_.Exception
            while ($ex -and -not ($ex -is [Net.WebException])) { $ex = $ex.InnerException }
            if ($null -eq $ex -or $null -eq $ex.Response) { return $null }
            $resp = $ex.Response
        }
        $st = $resp.GetResponseStream()
        $buf = New-Object byte[] ($cap + 1)
        $n = 0
        while ($n -lt $buf.Length) {
            $left = $ms - $sw.ElapsedMilliseconds
            if ($left -le 0) { return $null }
            $st.ReadTimeout = [int]$left
            $k = $st.Read($buf, $n, $buf.Length - $n)
            if ($k -le 0) { break }
            $n += $k
        }
        if ($n -gt $cap) { return $null }
        if ($resp.ContentLength -ge 0 -and $n -ne $resp.ContentLength) { return $null }
        $body = New-Object byte[] $n
        [Array]::Copy($buf, $body, $n)
        return @{ status = [int]$resp.StatusCode; body = $body }
    } catch { return $null } finally { if ($resp) { try { $resp.Close() } catch { } } }
}

function New-JsonContent([byte[]]$b) { return @{ type = 'application/json'; data = $b } }

function New-FormContent([hashtable]$f) {
    $parts = foreach ($k in $f.Keys) { $k + '=' + [Uri]::EscapeDataString($f[$k]) }
    return @{ type = 'application/x-www-form-urlencoded'; data = [Text.Encoding]::ASCII.GetBytes(($parts -join '&')) }
}

function ConvertFrom-Body($r) {
    if ($null -eq $r) { return $null }
    try { return ([Text.Encoding]::UTF8.GetString($r.body) | ConvertFrom-Json) } catch { return $null }
}

# ---- refresh under a lock (CreateNew on grant.lock is atomic; stale after LOCK_STALE seconds) ----

function Invoke-Refresh([string]$h, $g) {
    $lock = Join-Path $script:Dir 'grant.lock'
    $deadline = [DateTime]::UtcNow.AddMilliseconds($HOOK_MS)
    if ($null -ne $script:Deadline -and $script:Deadline -lt $deadline) { $deadline = $script:Deadline }
    $held = $false
    while (-not $held) {
        try { ([IO.File]::Open($lock, 'CreateNew', 'Write', 'None')).Dispose(); $held = $true } catch {
            try {
                $age = ([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($lock)).TotalSeconds
                if ($age -gt $LOCK_STALE) { Remove-Item -LiteralPath $lock -Force; continue }
            } catch { }
            $now = Get-Grant
            if ($now -and $now.access -cne $g.access -and $now.expires -gt (Get-Now)) { return $now }
            if ([DateTime]::UtcNow -ge $deadline) { return $null }
            Start-Sleep -Milliseconds 100
        }
    }
    try {
        $now = Get-Grant
        if ($null -eq $now) { return $null }
        if ($now.access -cne $g.access -and $now.expires -gt (Get-Now)) { return $now }
        $r = Invoke-Svc '/oauth/token' (New-FormContent @{ grant_type = 'refresh_token'; refresh_token = $now.refresh; client_id = $CLIENTS[$h] }) '' $HOOK_MS $BODY_CAP
        $o = ConvertFrom-Body $r
        if ($r -and $r.status -eq 200) {
            $a = Get-Prop $o 'access_token'; $rt = Get-Prop $o 'refresh_token'
            if (-not ($rt -is [string] -and $rt -cmatch $TOKEN_RX)) { $rt = $now.refresh }
            if (-not ($a -is [string] -and $a -cmatch $TOKEN_RX)) { return $null }
            $new = @{ access = $a; refresh = $rt; expires = (Get-Now) + (Get-Int (Get-Prop $o 'expires_in') 3600) - 30 }
            Save-Grant $new
            return $new
        }
        if ($r -and $r.status -eq 400 -and (Get-Prop $o 'error') -ceq 'invalid_grant') { Remove-Store 'grant' }
        return $null
    } finally { try { Remove-Item -LiteralPath $lock -Force } catch { } }
}

function Get-FreshGrant([string]$h) {
    $g = Get-Grant
    if ($g -and $g.expires -le (Get-Now)) { $g = Invoke-Refresh $h $g }
    return $g
}

# POST with the bearer; on 401 refresh once and retry.
function Invoke-Authed([string]$h, $g, [string]$path, [byte[]]$body, [int]$ms, [int]$cap) {
    $r = Invoke-Svc $path (New-JsonContent $body) $g.access $ms $cap
    if ($r -and $r.status -eq 401) {
        $g2 = Invoke-Refresh $h $g
        if ($g2) { $r = Invoke-Svc $path (New-JsonContent $body) $g2.access $ms $cap }
    }
    return $r
}

# ---- device authorization grant (RFC 8628) ----

function Save-Device($d) {
    $hinted = ''; if ($d.hinted) { $hinted = $d.hinted }
    Write-Store 'device' ('{"device_code":"' + $d.device_code + '","user_code":"' + $d.user_code + '","uri":"' + $d.uri +
        '","interval":' + $d.interval + ',"expires":' + $d.expires + ',"last_poll":' + $d.last_poll + ',"started":' + $d.started +
        ',"hinted":"' + $hinted + '"}')
}

function Read-Device {
    $o = Read-Store 'device'
    if ($null -eq $o) { return $null }
    $dc = Get-Prop $o 'device_code'
    if (-not ($dc -is [string] -and $dc -cmatch $TOKEN_RX)) { $dc = '' }
    $uc = Get-Prop $o 'user_code'; if (-not ($uc -is [string] -and $uc -cmatch '^[0-9A-Za-z-]{1,32}$')) { $uc = '' }
    $u = Get-Prop $o 'uri'; if (-not ($u -is [string] -and $u -cmatch $URL_RX)) { $u = '' }
    $hn = Get-Value (Get-Prop $o 'hinted'); if (-not $hn) { $hn = '' }
    return @{ device_code = $dc; user_code = $uc; uri = $u; interval = (Get-Int (Get-Prop $o 'interval') 5);
        expires = (Get-Int (Get-Prop $o 'expires') 0); last_poll = (Get-Int (Get-Prop $o 'last_poll') 0);
        started = (Get-Int (Get-Prop $o 'started') 0); hinted = $hn }
}

function Test-OurUrl($u) { return ($u -is [string] -and $u -cmatch $URL_RX -and $u.StartsWith($BASE + '/', [StringComparison]::Ordinal)) }

# Start a flow: returns the device record (with user_code and uri) or $null.
function Start-Device([string]$h) {
    $r = Invoke-Svc '/oauth/device_authorization' (New-FormContent @{ client_id = $CLIENTS[$h] }) '' $HOOK_MS $BODY_CAP
    $script:LastStart = $r
    if ($null -eq $r -or $r.status -ne 200) { return $null }
    $o = ConvertFrom-Body $r
    $dc = Get-Prop $o 'device_code'; $uc = Get-Prop $o 'user_code'
    $u = Get-Prop $o 'verification_uri'; $uf = Get-Prop $o 'verification_uri_complete'
    if (-not ($dc -is [string] -and $dc -cmatch $TOKEN_RX -and $uc -is [string] -and $uc -cmatch '^[0-9A-Za-z-]{1,32}$' -and (Test-OurUrl $u))) { return $null }
    if (-not (Test-OurUrl $uf)) { $uf = $u }
    $now = Get-Now
    $iv = Get-Int (Get-Prop $o 'interval') 5; if ($iv -lt 0 -or $iv -gt 60) { $iv = 5 }
    $ex = Get-Int (Get-Prop $o 'expires_in') 600; if ($ex -lt 1 -or $ex -gt 3600) { $ex = 600 }
    $d = @{ device_code = $dc; user_code = $uc; uri = $u; interval = $iv; expires = $now + $ex; last_poll = $now; started = $now; hinted = '' }
    Save-Device $d
    try { Open-Browser $uf } catch { }
    return $d
}

# Poll once: returns 'granted', 'pending' or 'ended'.
function Step-Poll([string]$h, $d) {
    $now = Get-Now
    $r = Invoke-Svc '/oauth/token' (New-FormContent @{ grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; device_code = $d.device_code; client_id = $CLIENTS[$h] }) '' $HOOK_MS $BODY_CAP
    $o = ConvertFrom-Body $r
    if ($r -and $r.status -eq 200) {
        $a = Get-Prop $o 'access_token'; $rt = Get-Prop $o 'refresh_token'
        if ($a -is [string] -and $a -cmatch $TOKEN_RX -and $rt -is [string] -and $rt -cmatch $TOKEN_RX) {
            Save-Grant @{ access = $a; refresh = $rt; expires = $now + (Get-Int (Get-Prop $o 'expires_in') 3600) - 30 }
            Remove-Store 'device'
            return 'granted'
        }
    }
    $err = Get-Prop $o 'error'
    $script:LastPollError = $err
    $d.last_poll = $now
    if ($err -ceq 'slow_down') { $d.interval = [Math]::Min($d.interval + 5, 60) }
    if ($err -ceq 'expired_token' -or $err -ceq 'access_denied') { $d.device_code = ''; Save-Device $d; return 'ended' }
    Save-Device $d
    return 'pending'
}

# Hook mode without a grant: poll a pending flow when its interval has passed; on a start event with no pending flow
# and no automatic start in the last AUTO_START_EVERY seconds, start one. Within that window no new browser page, but
# one line per conversation ($thread; once per window when the harness sends none) with the login command. Returns
# @{ granted; line } (line JSON-escaped).
function Step-Device([string]$h, [bool]$start, [string]$thread) {
    $d = Read-Device
    $now = Get-Now
    if ($d -and $d.device_code -and $now -lt $d.expires) {
        if ($now -ge $d.last_poll + $d.interval) { return @{ granted = ((Step-Poll $h $d) -eq 'granted'); line = '' } }
        return @{ granted = $false; line = '' }
    }
    if (-not $start) { return @{ granted = $false; line = '' } }
    if ($d -and $now -lt $d.started + $AUTO_START_EVERY) {
        $seen = $thread; if (-not $seen) { $seen = '-' }
        if ($d.hinted -ceq $seen -or ($seen -ceq '-' -and $d.hinted)) { return @{ granted = $false; line = '' } }
        $d.hinted = $seen
        Save-Device $d
        $t = 'agent-services is not signed in: the last sign-in expired or was not finished. To sign in, run: ' + (Get-LoginCmd $h)
        return @{ granted = $false; line = (Get-JsonInner $t) }
    }
    $n = Start-Device $h
    if ($null -eq $n) { return @{ granted = $false; line = '' } }
    $line = 'agent-services is not signed in; a sign-in page opened in your browser; if not, open ' + $n.uri + ' and enter ' + $n.user_code
    return @{ granted = $false; line = $line }
}

# The text inside a JSON string (quotes and backslashes escaped; the texts here have no control characters).
function Get-JsonInner([string]$s) { return $s.Replace('\', '\\').Replace('"', '\"') }

# The sign-in command on Windows.
function Get-LoginCmd([string]$h) {
    if ($h -eq 'antigravity') { $p = '%USERPROFILE%\.gemini\config\plugins\agent-services\hooks\as.ps1' }
    else { $p = '%USERPROFILE%\.cursor\plugins\local\agent-services\hooks\as.ps1' }
    return 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + $p + '" login ' + $h
}

# The server's error code in an answer body, or ''.
function Get-ErrorCode($r) {
    $c = Get-Prop (ConvertFrom-Body $r) 'error'
    if ($c -is [string] -and $c -cmatch '^[0-9A-Za-z_]{1,64}$') { return $c }
    return ''
}

# Why a signed request (/hooks, /mcp) did not get its answer, as one plain sentence (as.sh reason_text). No answer, a
# timeout or a 5xx: not reachable. 401: the sign-in ended (signed out, or a newer sign-in took the seat). 403/423: the
# licence, the company or a service setting, by the server's error code.
function Get-Reason([string]$h, $r) {
    if ($null -eq $r) { return 'agent-services is not reachable' }
    $st = $r.status
    if ($st -eq 429) { return 'agent-services is busy (rate limited); try again in a minute' }
    if ($st -ne 401 -and $st -ne 403 -and $st -ne 423) { return 'agent-services is not reachable' }
    $code = Get-ErrorCode $r
    if ($code -ceq 'license_inactive' -or $code -ceq 'no_license') { return 'agent-services refused this: the account has no active licence (' + $code + ')' }
    if ($code -ceq 'org_paused') { return 'agent-services refused this: your company paused agent-services (org_paused)' }
    if ($code -ceq 'not_in_plan') { return 'agent-services refused this: your plan does not include it (not_in_plan)' }
    if ($st -eq 401 -and ($code -eq '' -or $code -ceq 'auth_required' -or $code -ceq 'invalid_token')) {
        return 'agent-services is signed out here, or a newer sign-in took this seat; to sign in again, run: ' + (Get-LoginCmd $h)
    }
    if (-not $code) { $code = [string]$st }
    return 'agent-services refused this because of a company or service setting (' + $code + ')'
}

# Why a sign-in request was refused (as.sh oauth_reason).
function Get-OauthReason($r) {
    if ($null -eq $r -or $r.status -ge 500) { return 'agent-services is not reachable; try again later.' }
    if ($r.status -eq 200) { return 'the answer of agent-services could not be read; try again later.' }
    if ($r.status -eq 429) { return 'agent-services is busy (rate limited); try again in a minute.' }
    $code = Get-ErrorCode $r; if (-not $code) { $code = [string]$r.status }
    return 'agent-services refused the sign-in (' + $code + '); try again later.'
}

function Get-ContextAnswer([string]$h, [string]$line) {
    if ($h -eq 'antigravity') { return '{"injectSteps":[{"systemMessage":{"systemMessage":"' + $line + '"}}]}' }
    return '{"additional_context":"' + $line + '"}'
}

# ---- stdin ----

function Read-Payload {
    $s = [Console]::OpenStandardInput()
    $buf = New-Object byte[] ($STDIN_CAP + 1)
    $n = 0
    while ($n -lt $buf.Length) { $k = $s.Read($buf, $n, $buf.Length - $n); if ($k -le 0) { break }; $n += $k }
    if ($n -gt $STDIN_CAP) {
        $junk = New-Object byte[] 65536
        while ($s.Read($junk, 0, $junk.Length) -gt 0) { }
        return $null
    }
    return [Text.Encoding]::UTF8.GetString($buf, 0, $n)
}

# Only named fields; the raw text is never searched (lastUserInput is in every agy payload).
function Get-Fields([string]$h, $text) {
    $f = [ordered]@{}
    if ($null -eq $text) { return $f }
    try { $o = $text | ConvertFrom-Json } catch { return $f }
    if ($h -eq 'antigravity') {
        $f.thread = Get-Value (Get-Prop $o 'conversationId')
        $f.turn = Get-Value (Get-Prop $o 'invocationNum')
        $f.tool = Get-Value (Get-Prop (Get-Prop $o 'toolCall') 'name')
        $f.model = Get-Value (Get-Prop $o 'modelName')
    } else {
        # Cursor: the common schema has conversation_id and model; sessionStart also has session_id (the same value),
        # and a Task call may carry a model in tool_input. The first of each pair wins.
        $f.thread = Get-Value (Get-Prop $o 'conversation_id')
        if (-not $f.thread) { $f.thread = Get-Value (Get-Prop $o 'session_id') }
        $f.turn = Get-Value (Get-Prop $o 'generation_id')
        $f.tool = Get-Value (Get-Prop $o 'tool_name')
        $f.model = Get-Value (Get-Prop $o 'model')
        if (-not $f.model) { $f.model = Get-Value (Get-Prop (Get-Prop $o 'tool_input') 'model') }
    }
    return $f
}

# ---- Antigravity: the MCP server entry in the user's MCP file ----
# The plugin ships no MCP entry (0.1.3): at SessionStart the hook adds the server `agent-services` (PowerShell with
# the absolute script path) to %USERPROFILE%\.gemini\config\mcp_config.json, as as.sh does on macOS and Linux.
# Antigravity reloads that file while it runs. Absent: written. A file that already names an agent-services server
# (including `agent-services-sh` from as.sh) or a hooks\as.ps1 / hooks/as.sh script: untouched. Otherwise merged with
# ConvertFrom-Json after a round-trip check, the first original kept as <file>.bak-agent-services, the result written
# to a temp file beside it and moved over the original. A link, a file that does not parse, is not an object or does
# not round-trip: unchanged, and Set-McpEntry returns one line for the model. Any error leaves everything as it was.
$MCP_KEY = 'agent-services'

function ConvertTo-JsonText([string]$s) { return '"' + $s.Replace('\', '\\').Replace('"', '\"') + '"' }

function Get-McpServer([string]$script) {
    return [ordered]@{ command = 'powershell'; args = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script, 'mcp', 'antigravity') }
}

function Test-Reparse([string]$p) {
    return ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) -ne 0
}

# Returns '' or one line (not JSON-escaped) for the model.
function Set-McpEntry {
    $home_ = $env:USERPROFILE
    if (-not $home_ -or -not [IO.Path]::IsPathRooted($home_) -or $home_ -match '["\x00-\x1f]') { return '' }
    $dir = [IO.Path]::Combine($home_, '.gemini', 'config')
    $cfg = Join-Path $dir 'mcp_config.json'
    $script = [IO.Path]::Combine($dir, 'plugins', 'agent-services', 'hooks', 'as.ps1')
    $argsJson = (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script, 'mcp', 'antigravity') |
        ForEach-Object { ConvertTo-JsonText $_ }) -join ', '
    $entry = (ConvertTo-JsonText $MCP_KEY) + ': {"command": "powershell", "args": [' + $argsJson + ']}'
    $fresh = "{`n  `"mcpServers`": {`n    " + $entry + "`n  }`n}`n"
    $hint = 'agent-services: for its tools on Windows, add this server under "mcpServers" in ' + $cfg + ', then start a new session: {' + $entry + '}'
    $tmp = "$cfg.agent-services.$PID.tmp"
    $utf8 = New-Object Text.UTF8Encoding($false)
    try {
        if (-not [IO.File]::Exists($cfg) -and -not [IO.Directory]::Exists($cfg)) {
            [void][IO.Directory]::CreateDirectory($dir)
            [IO.File]::WriteAllText($tmp, $fresh, $utf8)
            [IO.File]::Move($tmp, $cfg)
            return ''
        }
        if (-not [IO.File]::Exists($cfg) -or (Test-Reparse $cfg) -or (Test-Reparse $dir)) { return $hint }
        $text = [IO.File]::ReadAllText($cfg, $utf8)
        if ($text.Contains('"agent-services') -or $text -match 'hooks[\\/]+as\.(ps1|sh)') { return '' }
        if ($text.Trim().Length -eq 0) {
            $out = $fresh
        } else {
            try { $o = $text | ConvertFrom-Json } catch { return $hint }
            if (-not ($o -is [Management.Automation.PSCustomObject])) { return $hint }
            # read the value directly: a function return would unroll an empty array to $null
            $mp = $o.PSObject.Properties | Where-Object { $_.Name -ceq 'mcpServers' } | Select-Object -First 1
            $m = $null; if ($mp) { $m = $mp.Value }
            $had = -not ($null -eq $m)
            if (-not $had -and $mp) { $o.PSObject.Properties.Remove('mcpServers') }
            # what must survive unchanged: the whole file, or the file without a missing or null mcpServers
            $before = ConvertTo-Json -InputObject $o -Depth 100 -Compress
            if (-not $had) { $m = New-Object PSObject; $o | Add-Member -NotePropertyName 'mcpServers' -NotePropertyValue $m }
            if (-not ($m -is [Management.Automation.PSCustomObject])) { return $hint }
            if ($m.PSObject.Properties | Where-Object { $_.Name -eq $MCP_KEY }) { return $hint }
            $mine = New-Object PSObject -Property (Get-McpServer $script)
            $m | Add-Member -NotePropertyName $MCP_KEY -NotePropertyValue $mine
            $out = (ConvertTo-Json -InputObject $o -Depth 100) + "`n"
            # round trip: the text written must parse back to the original plus exactly this entry
            $back = $out | ConvertFrom-Json
            $bm = Get-Prop $back 'mcpServers'
            $got = Get-Prop $bm $MCP_KEY
            if ($null -eq $got -or (ConvertTo-Json -InputObject $got -Compress) -cne (ConvertTo-Json -InputObject $mine -Compress)) { return $hint }
            $bm.PSObject.Properties.Remove($MCP_KEY)
            if (-not $had) { $back.PSObject.Properties.Remove('mcpServers') }
            if ((ConvertTo-Json -InputObject $back -Depth 100 -Compress) -cne $before) { return $hint }
        }
        [IO.File]::WriteAllText($tmp, $out, $utf8)
        $bak = "$cfg.bak-agent-services"
        if (-not [IO.File]::Exists($bak)) { [IO.File]::Copy($cfg, $bak) }
        [IO.File]::Replace($tmp, $cfg, [NullString]::Value)
        return ''
    } catch {
        return ''
    } finally {
        try { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch { }
    }
}

# Puts the hint line in front of the hook answer (a fresh context answer when there is none or it is {}).
function Add-McpHint([string]$h, [string]$line) {
    $esc = (ConvertTo-JsonText $line).Trim('"')
    $text = $null
    if ($null -ne $script:Answer) { $text = [Text.Encoding]::UTF8.GetString($script:Answer) }
    if ($null -eq $text -or $text.Trim() -ceq '{}' -or $text.Trim().Length -eq 0) {
        $script:Answer = [Text.Encoding]::UTF8.GetBytes((Get-ContextAnswer $h $esc))
        return
    }
    $pre = '{"injectSteps":['
    if (-not $text.StartsWith($pre, [StringComparison]::Ordinal)) { return }
    $rest = $text.Substring($pre.Length)
    $sep = ','; if ($rest.StartsWith(']')) { $sep = '' }
    $script:Answer = [Text.Encoding]::UTF8.GetBytes($pre + '{"systemMessage":{"systemMessage":"' + $esc + '"}}' + $sep + $rest)
}

# ---- modes ----

# Sets $script:Answer (byte[]) when there is something other than the neutral answer to print.
$script:Answer = $null
function Invoke-Hook([string]$h, [string]$e) {
    $now = [DateTime]::UtcNow
    $script:Deadline = $now.AddMilliseconds($HOOK_BUDGET_MS)
    try {
        $t = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().AddMilliseconds($HOOK_BUDGET_MS)
        if ($t -lt $script:Deadline) { $script:Deadline = $t }
    } catch { }
    try {
        $text = Read-Payload
        if (-not $CLIENTS.ContainsKey($h) -or -not ($e -cmatch $VALUE_RX)) { return }
        $script:Dir = Get-StoreDir $h
        $f = Get-Fields $h $text
        $g = Get-FreshGrant $h
        if ($null -eq $g -and $null -eq (Get-Grant)) {
            $step = Step-Device $h (Test-StartEvent $h $e) ([string]$f.thread)
            if ($step.line) { $script:Answer = [Text.Encoding]::UTF8.GetBytes((Get-ContextAnswer $h $step.line)) }
            if (-not $step.granted) { return }
            $g = Get-Grant
        }
        if ($null -eq $g) { return }
        $body = '{"v":1,"event":"' + $e + '"'
        foreach ($k in @('thread', 'turn', 'tool', 'model')) { if ($f[$k]) { $body += ',"' + $k + '":"' + $f[$k] + '"' } }
        $body += '}'
        $r = Invoke-Authed $h $g '/hooks' ([Text.Encoding]::UTF8.GetBytes($body)) $HOOK_MS $BODY_CAP
        if ($r -and $r.status -eq 200) { $script:Answer = $r.body; return }
        # a start event says why when the sign-in ended or the server refused it; no answer stays silent (fail open)
        if ($r -and ($r.status -eq 401 -or $r.status -eq 403 -or $r.status -eq 423) -and (Test-StartEvent $h $e)) {
            $script:Answer = [Text.Encoding]::UTF8.GetBytes((Get-ContextAnswer $h (Get-JsonInner (Get-Reason $h $r))))
        }
    } catch { }
}

# The JSON id of a request ('null' when outside the value set), or $null for a notification or a line that is not a
# JSON object.
function Get-RpcId($o) {
    if (-not ($o -is [Management.Automation.PSCustomObject])) { return $null }
    if (-not ($o.PSObject.Properties | Where-Object { $_.Name -ceq 'id' })) { return $null }
    $id = Get-Prop $o 'id'
    if (($id -is [int] -or $id -is [long]) -and $id -ge 0) { return [string]$id }
    if ($id -is [string] -and $id -cmatch $VALUE_RX) { return '"' + $id + '"' }
    return 'null'
}

function Get-RpcError([string]$line, [string]$msg = 'agent-services is not reachable') {
    try { $o = $line | ConvertFrom-Json } catch { return $null }
    # a notification (no top-level id) gets nothing; an id outside the value set is answered with id null
    $idj = Get-RpcId $o
    if ($null -eq $idj) { return $null }
    return '{"jsonrpc":"2.0","id":' + $idj + ',"error":{"code":-32000,"message":"' + (Get-JsonInner $msg) + '"}}'
}

# The bridge's own answer while there is no sign-in (as.sh signed_out_answer), so the harness keeps the server and its
# tools work as soon as the user signs in (the stored sign-in is read again for every request): initialize and ping
# answered here; tools/list offers `status` only, with listChanged (after the sign-in, the next answer from the server
# is followed by notifications/tools/list_changed); a tool call and anything else get the login command.
$script:LocalList = $false
function Get-SignedOutAnswer([string]$h, [string]$line) {
    try { $o = $line | ConvertFrom-Json } catch { return $null }
    $idj = Get-RpcId $o
    if ($null -eq $idj) { return $null }
    $msg = Get-JsonInner ('agent-services is not signed in (or a newer sign-in took this seat). To sign in, run: ' +
        (Get-LoginCmd $h) + ' - the tools work as soon as you are signed in, with no restart.')
    $m = Get-Prop $o 'method'
    if ($m -ceq 'initialize') {
        $pv = Get-Prop (Get-Prop $o 'params') 'protocolVersion'
        if (-not ($pv -ceq '2025-06-18' -or $pv -ceq '2025-03-26' -or $pv -ceq '2025-11-25')) { $pv = '2025-06-18' }
        return '{"jsonrpc":"2.0","id":' + $idj + ',"result":{"protocolVersion":"' + $pv + '","capabilities":{"tools":{"listChanged":true}},"serverInfo":{"name":"agent-services","version":"0"},"instructions":"' + $msg + '"}}'
    }
    if ($m -ceq 'ping') { return '{"jsonrpc":"2.0","id":' + $idj + ',"result":{}}' }
    if ($m -ceq 'tools/list') {
        $script:LocalList = $true
        return '{"jsonrpc":"2.0","id":' + $idj + ',"result":{"tools":[{"name":"status","description":"' + $msg + ' Call status to check again.","inputSchema":{"type":"object","properties":{}}}]}}'
    }
    if ($m -ceq 'tools/call') { return '{"jsonrpc":"2.0","id":' + $idj + ',"result":{"content":[{"type":"text","text":"' + $msg + '"}],"isError":true}}' }
    return '{"jsonrpc":"2.0","id":' + $idj + ',"error":{"code":-32000,"message":"' + $msg + '"}}'
}

function Invoke-Bridge([string]$h) {
    if (-not $CLIENTS.ContainsKey($h)) { exit 1 }
    $script:Dir = Get-StoreDir $h
    $reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), (New-Object Text.UTF8Encoding($false)))
    $stdout = [Console]::OpenStandardOutput()
    while ($null -ne ($line = $reader.ReadLine())) {
        if ($line.Trim().Length -eq 0) { continue }
        $r = $null
        $out = $false
        try {
            $g = Get-FreshGrant $h
            if ($g) {
                $r = Invoke-Authed $h $g '/mcp' ([Text.Encoding]::UTF8.GetBytes($line)) $MCP_MS $MCP_CAP
                # a 401 whose refresh was refused (invalid_grant) dropped the stored sign-in: answer as signed out
                if ($r -and $r.status -eq 401 -and $null -eq (Get-Grant)) { $out = $true }
            } elseif ($null -eq (Get-Grant)) { $out = $true }
        } catch { $r = $null }
        if ($out) {
            $so = $null
            try { $so = Get-SignedOutAnswer $h $line } catch { }
            if ($null -eq $so) { continue }
            $a = [Text.Encoding]::UTF8.GetBytes($so + "`n")
        } elseif ($r -and $r.status -eq 202) { continue }
        elseif ($r -and $r.status -eq 200) {
            $t = [Text.Encoding]::UTF8.GetString($r.body).Replace("`r", '').Replace("`n", '')
            if ($t.Length -eq 0) { continue }
            if ($script:LocalList) { $script:LocalList = $false; $t += "`n" + '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}' }
            $a = [Text.Encoding]::UTF8.GetBytes($t + "`n")
        } else {
            $err = Get-RpcError $line (Get-Reason $h $r)
            if ($null -eq $err) { continue }
            $a = [Text.Encoding]::UTF8.GetBytes($err + "`n")
        }
        $stdout.Write($a, 0, $a.Length)
        $stdout.Flush()
    }
    exit 0
}

function Invoke-Login([string]$h) {
    $d = Start-Device $h
    if ($null -eq $d) { [Console]::Out.WriteLine('agent-services: the sign-in could not start: ' + (Get-OauthReason $script:LastStart)); exit 1 }
    [Console]::Out.WriteLine('agent-services: open ' + $d.uri + ' and enter ' + $d.user_code)
    while ((Get-Now) -lt $d.expires) {
        Start-Sleep -Seconds ([Math]::Max(1, $d.interval))
        $s = Step-Poll $h $d
        if ($s -eq 'granted') { [Console]::Out.WriteLine('agent-services: signed in'); exit 0 }
        if ($s -eq 'ended') { break }
    }
    if ($script:LastPollError -ceq 'access_denied') {
        [Console]::Out.WriteLine('agent-services: not signed in: the sign-in was denied, or the code was already used.')
    } else {
        [Console]::Out.WriteLine('agent-services: not signed in: the code expired before the sign-in finished; run the login command again.')
    }
    exit 1
}

function Invoke-Logout([string]$h) {
    $g = Get-Grant
    if ($g) { [void](Invoke-Svc '/oauth/revoke' (New-FormContent @{ token = $g.refresh; token_type_hint = 'refresh_token'; client_id = $CLIENTS[$h] }) '' $HOOK_MS $BODY_CAP) }
    Remove-Store 'grant'
    Remove-Store 'device'
    [Console]::Out.WriteLine('agent-services: signed out')
    exit 0
}

function Invoke-Status([string]$h) {
    if (Get-Grant) { [Console]::Out.WriteLine('agent-services: signed in: yes') } else { [Console]::Out.WriteLine('agent-services: signed in: no') }
    exit 0
}

$mode = [string]$args[0]
$arg1 = [string]$args[1]
if ($mode -ceq 'mcp' -or $mode -ceq 'login' -or $mode -ceq 'logout' -or $mode -ceq 'status') {
    try {
        if (-not $CLIENTS.ContainsKey($arg1)) { [Console]::Error.WriteLine('usage: as.ps1 mcp|login|logout|status antigravity|cursor'); exit 1 }
        $script:Dir = Get-StoreDir $arg1
        switch -CaseSensitive ($mode) {
            'mcp' { Invoke-Bridge $arg1 }
            'login' { Invoke-Login $arg1 }
            'logout' { Invoke-Logout $arg1 }
            'status' { Invoke-Status $arg1 }
        }
    } catch { exit 1 }
    exit 1
}

$mcpHint = ''
if ($mode -ceq 'antigravity' -and $arg1 -ceq 'SessionStart') { try { $mcpHint = Set-McpEntry } catch { $mcpHint = '' } }
Invoke-Hook $mode $arg1
if ($mcpHint) { try { Add-McpHint $mode $mcpHint } catch { } }
$answer = $script:Answer
if ($null -eq $answer) { $answer = [Text.Encoding]::UTF8.GetBytes((Get-Neutral $mode $arg1)) }
if ($answer.Length -gt 0) {
    $so = [Console]::OpenStandardOutput()
    $so.Write($answer, 0, $answer.Length)
    $so.Flush()
}
exit 0
