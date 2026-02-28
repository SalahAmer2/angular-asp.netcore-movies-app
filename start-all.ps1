param(
    [int]$ApiPort = 5026,
    [int]$WebPort = 4200
)

$ErrorActionPreference = "Stop"

$root = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($root)) {
    $root = (Get-Location).Path
}

$apiProject = Join-Path $root "MoviesAPI\MoviesAPI"
$webProject = Join-Path $root "angular-movies"
$logsDir = Join-Path $root ".run-logs"
$stateFile = Join-Path $logsDir "state.json"

if (-not (Test-Path $apiProject)) {
    throw "API project path was not found: $apiProject"
}

if (-not (Test-Path $webProject)) {
    throw "Angular project path was not found: $webProject"
}

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    throw "dotnet was not found in PATH."
}

if (-not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) {
    throw "npm.cmd was not found in PATH."
}

$ngrokCommand = Get-Command ngrok -ErrorAction SilentlyContinue
if ($ngrokCommand) {
    $ngrokFilePath = $ngrokCommand.Source
    $ngrokArgs = @("http", $WebPort.ToString())
}
elseif (Get-Command npx.cmd -ErrorAction SilentlyContinue) {
    $ngrokFilePath = "npx.cmd"
    $ngrokArgs = @("ngrok", "http", $WebPort.ToString())
}
else {
    throw "Neither ngrok nor npx.cmd was found in PATH."
}

New-Item -ItemType Directory -Path $logsDir -Force | Out-Null

function Test-PortListening {
    param([int]$Port)

    try {
        return $null -ne (
            Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -eq $Port } |
            Select-Object -First 1
        )
    }
    catch {
        return $false
    }
}

function Wait-Port {
    param(
        [int]$Port,
        [string]$Name,
        [int]$TimeoutSec = 120
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-PortListening -Port $Port) {
            Write-Host "$Name is listening on port $Port."
            return
        }

        Start-Sleep -Seconds 2
    }

    throw "$Name did not start on port $Port within $TimeoutSec seconds."
}

function Start-ManagedProcess {
    param(
        [string]$Name,
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$WorkingDirectory,
        [string]$StdOutLog,
        [string]$StdErrLog
    )

    if (Test-Path $StdOutLog) {
        Remove-Item $StdOutLog -Force
    }

    if (Test-Path $StdErrLog) {
        Remove-Item $StdErrLog -Force
    }

    $process = Start-Process `
        -FilePath $FilePath `
        -ArgumentList $Arguments `
        -WorkingDirectory $WorkingDirectory `
        -RedirectStandardOutput $StdOutLog `
        -RedirectStandardError $StdErrLog `
        -PassThru

    Write-Host "$Name started (PID $($process.Id))."
    return $process
}

function Wait-NgrokUrl {
    param([int]$TimeoutSec = 60)

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $response = Invoke-RestMethod -Uri "http://127.0.0.1:4040/api/tunnels" -TimeoutSec 3
            $httpsTunnel = $response.tunnels |
                Where-Object { $_.proto -eq "https" } |
                Select-Object -First 1

            if ($httpsTunnel -and $httpsTunnel.public_url) {
                return $httpsTunnel.public_url
            }
        }
        catch {
        }

        Start-Sleep -Seconds 2
    }

    throw "ngrok did not return a public URL. Check .run-logs\ngrok.err.log for details."
}

$webNodeModules = Join-Path $webProject "node_modules"
if (-not (Test-Path $webNodeModules)) {
    Write-Host "node_modules not found in angular-movies, running npm install..."
    Push-Location $webProject
    try {
        & npm.cmd install
        if ($LASTEXITCODE -ne 0) {
            throw "npm install failed with exit code $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }
}

$apiProcess = $null
$webProcess = $null

$apiOutLog = Join-Path $logsDir "api.out.log"
$apiErrLog = Join-Path $logsDir "api.err.log"
$webOutLog = Join-Path $logsDir "web.out.log"
$webErrLog = Join-Path $logsDir "web.err.log"
$ngrokOutLog = Join-Path $logsDir "ngrok.out.log"
$ngrokErrLog = Join-Path $logsDir "ngrok.err.log"

if (Test-PortListening -Port $ApiPort) {
    Write-Host "API already running on port $ApiPort. Skipping API start."
}
else {
    $apiProcess = Start-ManagedProcess `
        -Name "API" `
        -FilePath "cmd.exe" `
        -Arguments @("/c", "set ASPNETCORE_ENVIRONMENT=Development&& dotnet run --no-launch-profile --urls http://localhost:$ApiPort") `
        -WorkingDirectory $apiProject `
        -StdOutLog $apiOutLog `
        -StdErrLog $apiErrLog

    Wait-Port -Port $ApiPort -Name "API"
}

if (Test-PortListening -Port $WebPort) {
    Write-Host "Angular already running on port $WebPort. Skipping Angular start."
}
else {
    $webProcess = Start-ManagedProcess `
        -Name "Angular" `
        -FilePath "npm.cmd" `
        -Arguments @("start") `
        -WorkingDirectory $webProject `
        -StdOutLog $webOutLog `
        -StdErrLog $webErrLog

    Wait-Port -Port $WebPort -Name "Angular" -TimeoutSec 180
}

$existingNgrok = Get-Process -Name ngrok -ErrorAction SilentlyContinue
if ($existingNgrok) {
    $existingNgrok | Stop-Process -Force
    Start-Sleep -Seconds 1
    Write-Host "Stopped existing ngrok process(es)."
}

$ngrokProcess = Start-ManagedProcess `
    -Name "ngrok" `
    -FilePath $ngrokFilePath `
    -Arguments $ngrokArgs `
    -WorkingDirectory $root `
    -StdOutLog $ngrokOutLog `
    -StdErrLog $ngrokErrLog

$publicUrl = Wait-NgrokUrl

$state = [ordered]@{
    createdAt = (Get-Date).ToString("s")
    apiPort = $ApiPort
    webPort = $WebPort
    publicUrl = $publicUrl
    processes = [ordered]@{
        apiPid = if ($apiProcess) { $apiProcess.Id } else { $null }
        webPid = if ($webProcess) { $webProcess.Id } else { $null }
        ngrokPid = $ngrokProcess.Id
    }
    logs = [ordered]@{
        apiOut = $apiOutLog
        apiErr = $apiErrLog
        webOut = $webOutLog
        webErr = $webErrLog
        ngrokOut = $ngrokOutLog
        ngrokErr = $ngrokErrLog
    }
}

$state | ConvertTo-Json -Depth 5 | Set-Content -Path $stateFile -Encoding UTF8

Write-Host ""
Write-Host "Live URL: $publicUrl"
Write-Host "Local Angular: http://localhost:$WebPort"
Write-Host "Local API: http://localhost:$ApiPort"
Write-Host "Logs: $logsDir"
Write-Host "State file: $stateFile"
