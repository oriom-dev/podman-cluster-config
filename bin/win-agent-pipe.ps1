# Relays stdin/stdout to the Windows OpenSSH agent (\\.\pipe\openssh-ssh-agent).
# Started by bin/win-agent-bridge.sh through WSL interop, once per agent connection,
# and exits when either side closes. Nothing is installed or registered on Windows.
#
#   powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File win-agent-pipe.ps1
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$pipe = New-Object System.IO.Pipes.NamedPipeClientStream('.', 'openssh-ssh-agent',
    [System.IO.Pipes.PipeDirection]::InOut)
$pipe.Connect(5000)
$stdin = [Console]::OpenStandardInput()
$stdout = [Console]::OpenStandardOutput()
$up = $stdin.CopyToAsync($pipe)
$down = $pipe.CopyToAsync($stdout)
[void][System.Threading.Tasks.Task]::WaitAny(@($up, $down))
$pipe.Dispose()
