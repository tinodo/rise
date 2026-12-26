# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16, at the end of the run on a host whose registration
# Run Command was refused (run 51896765050: the handler started it with -File and PowerShell answered 'Cannot dot-source this command
# because it was defined in a different language mode'). It does nothing: it says that it started, which language mode it got and how
# long the value of its parameter was. In run 51910559200 it started on every host with a protected parameter of 1362 characters, while the
# text of the registration script with an argument did not. The pipeline sends it once more with [Parameter(Mandatory)] on its
# parameter, to see whether that attribute is refused. It needs no token and changes nothing.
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
