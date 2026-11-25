param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d+$')]
    [string]$RunId,
    [ValidatePattern('^[0-9a-f]{40}$')]
    [string]$Commit,
    [string]$OutputDirectory = (Join-Path $env:LOCALAPPDATA 'iLampa\SimulatorReports')
)

$ErrorActionPreference = 'Stop'
$repository = 'steel-snake-sx/ILampa-CI'
$workflow = 'ILampa Public macOS Lab (XCTest + Unsigned IPA)'

function Get-Run {
    $json = gh run view $RunId --repo $repository --json name,headSha,status,attempt,conclusion,url
    if ($LASTEXITCODE -ne 0) { throw "Cannot read run $RunId" }
    $run = $json | ConvertFrom-Json
    if ($run.name -cne $workflow) { throw 'Not the iLampa simulator workflow' }
    if ($Commit -and $run.headSha -cne $Commit) { throw 'Unexpected source commit' }
    $run
}

function Test-Report($Directory, $Run, $ReportAttempt) {
    $report = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $Directory 'report.json') | ConvertFrom-Json
    if ($report.schema -ne 1 -or $report.commit -cne $Run.headSha -or
        $report.run_id -ne $RunId -or $report.attempt -ne "$ReportAttempt") {
        throw 'Simulator report identity does not match the requested CI run'
    }
}

$run = Get-Run
if ($run.status -ne 'completed') {
    # Deliberately no --exit-status: a failed test run is worth downloading.
    gh run watch $RunId --repo $repository --compact --interval 45
    if ($LASTEXITCODE -ne 0) { throw "Could not watch run $RunId" }
    $run = Get-Run
}
if ($run.status -ne 'completed') { throw "Run $RunId did not complete" }

$artifactsJson = gh api --paginate --slurp "repos/$repository/actions/runs/$RunId/artifacts?per_page=100"
if ($LASTEXITCODE -ne 0) { throw 'Could not list simulator artifacts' }
$allArtifacts = ($artifactsJson | ConvertFrom-Json) | ForEach-Object { $_.artifacts }
$reports = @($allArtifacts | Where-Object {
    !$_.expired -and $_.name -match "^iphone-simulator-$RunId-\d+$"
} | Sort-Object { [int]($_.name -split '-')[-1] } -Descending)

$null = New-Item -ItemType Directory -Path $OutputDirectory -Force
if ($reports.Count -eq 0) {
    # E.g. preflight failed or the runner never started. Keep that distinct
    # from a missing/failed XCTest report. This stays on the requesting PC.
    $path = Join-Path $OutputDirectory "$RunId-$($run.attempt)-no-simulator-report.log"
    $logs = gh run view $RunId --repo $repository --attempt $run.attempt --log-failed
    "Simulator artifact absent. Run: $($run.url); commit: $($run.headSha); conclusion: $($run.conclusion)",
        $logs | Set-Content -LiteralPath $path -Encoding UTF8
    Write-Warning "No simulator artifact. CI status and available failed logs saved to $path"
    return
}

$artifact = $reports[0]
$reportAttempt = ($artifact.name -split '-')[-1]
if ("$reportAttempt" -ne "$($run.attempt)") {
    Write-Warning "Simulator report is from attempt $reportAttempt, latest workflow attempt is $($run.attempt)."
}
$destination = Join-Path $OutputDirectory "$RunId-$reportAttempt-$($run.headSha.Substring(0, 7))"
if (Test-Path -LiteralPath $destination) {
    Test-Report $destination $run $reportAttempt
    Write-Output (Join-Path $destination 'REPORT.md')
    return
}
$stage = Join-Path $OutputDirectory ('.download-' + [Guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $stage
gh run download $RunId --repo $repository --name $artifact.name --dir $stage
if ($LASTEXITCODE -ne 0) { throw "Download failed. Partial files, if any: $stage" }
Test-Report $stage $run $reportAttempt
Move-Item -LiteralPath $stage -Destination $destination
Write-Output (Join-Path $destination 'REPORT.md')
