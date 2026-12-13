$ErrorActionPreference = 'Stop'
$appRoot = Join-Path $PSScriptRoot '../release/win-unpacked'
$exe = Join-Path $appRoot 'Prompt Improver.exe'
$server = Join-Path $appRoot 'resources/next-standalone/server.js'
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
  throw "Packaged executable missing: $exe"
}
if (-not (Test-Path -LiteralPath $server -PathType Leaf)) {
  throw "Standalone server missing: $server"
}

# Do not fall back to the checkout's node_modules when checking the packaged copy.
$preflight = @'
const path = require('node:path');
const { createRequire } = require('node:module');
const server = path.resolve(process.argv[1]);
const located = createRequire(server).resolve('next');
const rel = path.relative(path.dirname(server), located);
if (rel === '..' || rel.startsWith('..' + path.sep) || path.isAbsolute(rel)) {
  throw new Error('Next resolved outside the packaged resources');
}
console.log('Packaged standalone resolves Next from its own resources.');
'@
& node -e $preflight $server
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$temp = Join-Path ([System.IO.Path]::GetTempPath()) "prompt-improver-smoke-$([guid]::NewGuid())"
$null = New-Item -ItemType Directory -Path $temp
$stdout = Join-Path $temp 'app.stdout.log'
$stderr = Join-Path $temp 'app.stderr.log'
$profilePath = Join-Path $temp 'profile'
foreach ($name in @('ELECTRON_DEV_URL', 'ELECTRON_RUN_AS_NODE', 'ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'ZHIPU_API_KEY', 'GOOGLE_GENERATIVE_AI_API_KEY', 'GEMINI_API_KEY')) {
  Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
}
$env:NEXT_TELEMETRY_DISABLED = '1'
$app = $null
try {
  $app = Start-Process -FilePath $exe -ArgumentList "--user-data-dir=`"$profilePath`"" `
    -WorkingDirectory $temp -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
  $deadline = (Get-Date).AddSeconds(65)
  do {
    $app.Refresh()
    if ($app.HasExited) { throw "Packaged application exited early ($($app.ExitCode))" }

    $children = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($app.Id)"
    foreach ($child in $children) {
      foreach ($socket in (Get-NetTCPConnection -OwningProcess $child.ProcessId -State Listen -LocalAddress '127.0.0.1' -ErrorAction SilentlyContinue)) {
        $url = "http://127.0.0.1:$($socket.LocalPort)/en"
        try {
          $response = Invoke-WebRequest -Uri $url -TimeoutSec 3 -NoProxy -SkipHttpErrorCheck
          if ($response.StatusCode -eq 200 -and $response.Content -match '<title>Prompt Improver</title>') {
            Write-Output "Packaged app returned the Prompt Improver UI on localhost ($($response.StatusCode))."
            return
          }
        } catch {
          # The child may have bound its socket before the application is ready.
        }
      }
    }
    Start-Sleep -Seconds 1
  } while ((Get-Date) -lt $deadline)
  throw 'Packaged application did not serve its UI before the deadline.'
} catch {
  foreach ($log in @($stdout, $stderr)) {
    if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 30 }
  }
  throw
} finally {
  if ($app -and -not $app.HasExited) {
    & taskkill.exe /PID $app.Id /T /F | Out-Null
  }
  Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}
