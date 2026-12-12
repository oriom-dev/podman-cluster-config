# Relays stdin/stdout to the Windows OpenSSH agent (\\.\pipe\openssh-ssh-agent).
# Started by bin/win-agent-bridge.sh through WSL interop, once per agent connection,
# and exits when either side closes. Nothing is installed or registered on Windows.
#
#   powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File win-agent-pipe.ps1
#
# The agent protocol is request/response, one message at a time. Requests are read
# whole and passed on, except the `session-bind@openssh.com` extension: OpenSSH 10.6
# sends it before using the agent, and the Windows agent (Win32-OpenSSH 10.4p1)
# never answers it and then answers nothing more on that connection (2026-12-13).
# The relay answers it with SSH_AGENT_FAILURE, as an agent without the extension
# does; ssh then goes on. The binding only matters for agent forwarding with
# destination constraints, which is not used here.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# Asynchronous: a read pending on a synchronous pipe handle blocks writes to it.
$pipe = New-Object System.IO.Pipes.NamedPipeClientStream('.', 'openssh-ssh-agent',
    [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::Asynchronous)
$pipe.Connect(5000)
$stdin = [Console]::OpenStandardInput()
$stdout = [Console]::OpenStandardOutput()
$down = $pipe.CopyToAsync($stdout)

function Read-Exactly([System.IO.Stream] $s, [int] $n) {
    $buf = New-Object byte[] $n
    $off = 0
    while ($off -lt $n) {
        $r = $s.Read($buf, $off, $n - $off)
        if ($r -le 0) { return $null }
        $off += $r
    }
    return ,$buf
}
$bind = [Text.Encoding]::ASCII.GetBytes('session-bind@openssh.com')
$failure = [byte[]](0, 0, 0, 1, 5)
try {
    while (-not $down.IsCompleted) {
        $hdr = Read-Exactly $stdin 4
        if ($null -eq $hdr) { break }
        $len = ([int]$hdr[0] -shl 24) -bor ([int]$hdr[1] -shl 16) -bor ([int]$hdr[2] -shl 8) -bor [int]$hdr[3]
        if ($len -le 0 -or $len -gt 262144) { break }
        $body = Read-Exactly $stdin $len
        if ($null -eq $body) { break }
        $isBind = $false
        if ($body[0] -eq 27 -and $len -ge 5 + $bind.Length) {
            $nlen = ([int]$body[1] -shl 24) -bor ([int]$body[2] -shl 16) -bor ([int]$body[3] -shl 8) -bor [int]$body[4]
            if ($nlen -eq $bind.Length) {
                $isBind = $true
                for ($i = 0; $i -lt $nlen; $i++) { if ($body[5 + $i] -ne $bind[$i]) { $isBind = $false; break } }
            }
        }
        if ($isBind) {
            $stdout.Write($failure, 0, $failure.Length)
            $stdout.Flush()
        } else {
            $pipe.Write($hdr, 0, 4)
            $pipe.Write($body, 0, $len)
            $pipe.Flush()
        }
    }
} finally {
    $pipe.Dispose()
}
