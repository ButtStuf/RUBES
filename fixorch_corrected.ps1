# RUBES Complete Auto Fix and Validation
# This PowerShell script rebuilds the router configuration, patches the orchestrator app,
# stops any orphaned processes, verifies the Venice model health, starts the orchestrator,
# and exercises the health and chat endpoints.  It is self-contained and does not rely on
# any Python embedded in the PS1 file.

$ErrorActionPreference = 'Stop'
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  RUBES COMPLETE AUTO-FIX" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

function Write-Section($msg) { Write-Host "`n$msg" -ForegroundColor Cyan }
function Write-Ok($msg)      { Write-Host "[OK] $msg" -ForegroundColor Green }
function Write-Fail($msg)    { Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Write-Step($i,$n,$msg){ Write-Host "`n[$i/$n] $msg..." -ForegroundColor Yellow }

## Configuration paths
$BaseDir     = "C:\RUBES"
$CfgDir      = Join-Path $BaseDir "configs"
$RouterYaml  = Join-Path $CfgDir "router.yaml"
$VenvPy      = Join-Path $BaseDir ".venv\Scripts\python.exe"
$AppPy       = Join-Path $BaseDir "orchestrator\app.py"
$LogsDir     = Join-Path $BaseDir "logs"
$OrchLog     = Join-Path $LogsDir "orchestrator.log"
$HealthUrl   = "http://127.0.0.1:8081/health"
$ListenPort  = 8081
$VeniceUrl   = "http://127.0.0.1:8003/health"

# Ensure directories exist
New-Item -ItemType Directory -Force -Path $CfgDir | Out-Null
New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null

# Step 1: Update router configuration to use only the Venice model
Write-Step 1 6 "Fixing router.yaml"
$routerYamlContent = @"EOF_ROUTER
rules:
  - if: 'tokens < 1200 and not needs_tools'
    model: venice
  - if: 'needs_tools or code_present or citations_needed'
    model: venice
  - if: 'is_planning or is_critique'
    model: venice
models:
  venice:
    endpoint: 'http://localhost:8003'
    name: 'mistral-13b-reasoner'
EOF_ROUTER
"@
Set-Content -Path $RouterYaml -Encoding UTF8 -Value $routerYamlContent
Write-Ok "Router configured at $RouterYaml"

# Step 2: Replace orchestrator app with a simple router to Venice
Write-Step 2 6 "Fixing orchestrator app.py"
$appCode = @"EOF_APP
import json, requests, yaml, os
from flask import Flask, request, Response, jsonify

CONFIG_PATH = os.path.join(os.path.dirname(__file__), '..', 'configs')
router_path = os.path.join(CONFIG_PATH, 'router.yaml')
router_cfg = yaml.safe_load(open(router_path, 'r', encoding='utf-8'))

def classify(text):
    """Force classification to 'venice'"""
    return 'venice'

def call_model(endpoint, model, prompt, max_tokens=256):
    """Send a prompt to either a /v1 or old LLama endpoint."""
    if endpoint.endswith('/v1'):
        url = f"{endpoint}/chat/completions"
        payload = {
            'model': model,
            'messages': [{'role': 'user', 'content': prompt}],
            'max_tokens': max_tokens
        }
        r = requests.post(url, json=payload, timeout=120)
        r.raise_for_status()
        return r.json()['choices'][0]['message']['content']
    else:
        url = endpoint.rstrip('/') + '/completion'
        payload = {'prompt': prompt, 'n_predict': max_tokens}
        r = requests.post(url, json=payload, timeout=120)
        r.raise_for_status()
        data = r.json()
        return data.get('content', data.get('choices', [{'text': ''}])[0].get('text', ''))

app = Flask(__name__)

@app.route('/')
def index():
    return jsonify({'service': 'RUBES', 'status': 'running', 'model': 'venice'})

@app.route('/health')
def health():
    return jsonify({'status': 'ok', 'service': 'rubes-orchestrator', 'active_model': 'venice'})

@app.route('/chat', methods=['POST'])
def chat():
    data = request.get_json(force=True)
    user_msg = data.get('message') or data.get('prompt') or data.get('input')
    if not user_msg:
        return jsonify({'error': 'Empty message'}), 400
    model_key = classify(user_msg)
    cfg = router_cfg['models'].get(model_key)
    if not cfg:
        return jsonify({'error': f"Model {model_key} not configured"}), 500
    try:
        result = call_model(cfg['endpoint'], cfg.get('name', model_key), user_msg, max_tokens=400)
        return Response(result, mimetype='text/plain')
    except Exception as e:
        return jsonify({'error': str(e)}), 500

if __name__ == '__main__':
    print('RUBES Orchestrator - Venice Mode')
    app.run('0.0.0.0', 8081, debug=False)
EOF_APP
"@
Set-Content -Path $AppPy -Encoding UTF8 -Value $appCode
Write-Ok "App.py configured"

# Step 3: Kill orphaned Python processes listening on orchestrator port
Write-Step 3 6 "Stopping old processes on :$ListenPort"
try {
    $conns = Get-NetTCPConnection -LocalPort $ListenPort -State Listen -ErrorAction SilentlyContinue
    if ($conns) {
        $pids = $conns | Select-Object -ExpandProperty OwningProcess -Unique
        foreach ($pid in $pids) {
            try {
                Stop-Process -Id $pid -Force -ErrorAction Stop
                Write-Ok "Killed PID $pid on :$ListenPort"
            } catch {}
        }
    } else {
        Write-Ok "No listener on :$ListenPort"
    }
} catch {
    # Fallback: parse netstat
    & netstat -ano | Select-String ":$ListenPort\s+LISTENING" | ForEach-Object {
        $pid = ($_ -split '\s+')[-1]
        try { Stop-Process -Id $pid -Force } catch {}
    }
    Write-Ok "Cleanup via netstat done"
}

# Step 4: Verify the Venice model is responding
Write-Step 4 6 "Verifying Venice model"
$veniceHealthy = $false
try {
    $vresp = Invoke-RestMethod -Method Get -Uri $VeniceUrl -TimeoutSec 5
    if ($vresp -and ($vresp.status -eq 'ok' -or $vresp.ok -eq $true)) {
        $veniceHealthy = $true
    }
} catch {}
if ($veniceHealthy) {
    Write-Ok "Venice is ready"
} else {
    Write-Host "[WARN] Venice health check failed at $VeniceUrl" -ForegroundColor DarkYellow
}

# Step 5: Start the orchestrator in the background and wait for health
Write-Step 5 6 "Starting orchestrator"
# Rotate log if it exists
if (Test-Path $OrchLog) {
    Copy-Item $OrchLog "$OrchLog.bak" -Force
}
$startInfo = @{
  FilePath     = $VenvPy
  ArgumentList = @($AppPy)
  WorkingDirectory = (Split-Path -Parent $AppPy)
  RedirectStandardOutput = $true
  RedirectStandardError  = $true
  StandardOutputPath     = $OrchLog
  StandardErrorPath      = $OrchLog
  WindowStyle = 'Hidden'
}
try {
    $proc = Start-Process @startInfo -PassThru
    Write-Ok "Orchestrator pid $($proc.Id)"
} catch {
    Write-Fail "Failed to start orchestrator: $($_.Exception.Message)"
    exit 1
}

# Wait up to 30 seconds for the health endpoint to report ok
Write-Host "Waiting up to 30s for health..." -ForegroundColor Gray
$healthy = $false
for ($i = 1; $i -le 30; $i++) {
    Start-Sleep -Seconds 1
    try {
        $h = Invoke-RestMethod -Method Get -Uri $HealthUrl -TimeoutSec 2
        if ($h -and ($h.status -eq 'ok')) {
            $healthy = $true
            break
        }
    } catch {}
}
if ($healthy) {
    Write-Ok "Health: $((Invoke-RestMethod -Method Get -Uri $HealthUrl -TimeoutSec 5) | ConvertTo-Json -Depth 5)"
} else {
    Write-Fail "Orchestrator health not ready at $HealthUrl"
    Write-Host "`n--- Orchestrator log tail ---" -ForegroundColor DarkCyan
    if (Test-Path $OrchLog) {
        Get-Content $OrchLog -Tail 80 | Write-Host
    }
    exit 2
}

# Step 6: Exercise chat endpoint with multiple payload patterns
Write-Step 6 6 "Testing chat endpoints"
$base = "http://127.0.0.1:8081"
$endpoints = @(
  "/chat",
  "/api/chat",
  "/v1/chat",
  "/v1/chat/completions",
  "/message",
  "/respond"
)
$payloads = @(
  @{ message  = "ping" },
  @{ prompt   = "ping" },
  @{ input    = "ping" },
  @{ query    = "ping" },
  @{ messages = @(@{ role = "user"; content = "ping" }) }
)

function Try-Chat {
  param($url, $body)
  try {
    $json = $body | ConvertTo-Json -Depth 5
    $resp = Invoke-RestMethod -Method Post -Uri $url -Body $json -ContentType "application/json" -TimeoutSec 60
    return ,$true, $resp
  } catch {
    return ,$false, $_.Exception.Message
  }
}

$success = $false
$hitEndpoint = $null
$respPayload = $null
$errors = @()

foreach ($ep in $endpoints) {
    foreach ($p in $payloads) {
        $u = "$base$ep"
        $ok, $resp = Try-Chat -url $u -body $p
        if ($ok) {
            $success = $true
            $hitEndpoint = $u
            $respPayload = $resp
            break
        } else {
            $errors += "POST $u :: $resp"
        }
    }
    if ($success) { break }
}

if ($success) {
    Write-Ok "Chat succeeded at $hitEndpoint"
    try {
        $out = ($respPayload | ConvertTo-Json -Depth 7)
        Write-Host $out -ForegroundColor Gray
    } catch {}
    Write-Host "`nService Endpoints:" -ForegroundColor Cyan
    Write-Host "  Venice:       $VeniceUrl" -ForegroundColor White
    Write-Host "  Orchestrator: $HealthUrl" -ForegroundColor White
    exit 0
} else {
    Write-Fail "Chat test failed on all known endpoints."
    Write-Host "`nTried endpoints:" -ForegroundColor DarkCyan
    $endpoints | ForEach-Object { Write-Host "  $base$_" }
    Write-Host "`nLast 10 errors:" -ForegroundColor DarkCyan
    $errors | Select-Object -Last 10 | ForEach-Object { Write-Host "  $_" }
    Write-Host "`n--- Orchestrator log tail ---" -ForegroundColor DarkCyan
    if (Test-Path $OrchLog) {
        Get-Content $OrchLog -Tail 120 | Write-Host
    }
    exit 3
}