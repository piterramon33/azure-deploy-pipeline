# PSScriptAnalyzer settings for scripts/*.ps1 (the "PowerShell lint" CI job).
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # bootstrap.ps1 and destroy.ps1 are interactive console scripts: their
        # progress lines and prompts are meant for the operator, not the
        # pipeline. Since PowerShell 5, Write-Host writes to the information
        # stream, so it can still be captured or silenced.
        'PSAvoidUsingWriteHost'
    )
}
