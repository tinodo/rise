# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16, after the registration Run Command was refused
# (run 51896765050: the handler started it six times with -File and PowerShell answered 'Cannot dot-source this command because it was
# defined in a different language mode' every time, while Run Commands with other names and without a protected parameter started).
# It does nothing: it says that it started, which language mode it got and how long the value of its parameter was. The pipeline sends it
# twice, to tell which part of the registration Run Command is refused: under a name that holds 'agent' without a parameter, and under a
# neutral name with a long protected parameter (a made-up value, no secret). It needs no token and changes nothing.
#
# Written to run in Constrained Language Mode, like the other scripts of the proof: only cmdlets, operators, casts and property reads. The
# output is a list of facts `rise.<name>=<value>`: the pipeline reads those lines and nothing else.
param(
    [string] $Secret = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Write-Output 'rise.ctl=started'
Write-Output ('rise.langmode=' + $ExecutionContext.SessionState.LanguageMode)
if ($Secret) {
    Write-Output ('rise.secretlen=' + [string] $Secret.Length)
}
exit 0
