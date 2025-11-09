<# save as: C:\RUBES\run_rubes_all.ps1
Run with:  powershell -ExecutionPolicy Bypass -File C:\RUBES\run_rubes_all.ps1
#>

# ===== Strict mode =====
$ErrorActionPreference = 'Stop'

# ===== Helpers =====
function Info($m){ Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Warn($m){ Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Err ($m){ Write-Host "[ERR ] $m" -ForegroundColor Red }
function Try-IWR($url,$method="GET",$body=$null){
  try {
    if ($method -eq "POST") {
      return Invoke-WebRequest -UseBasicParsing -Uri $url -Method Post -Headers @{ "Content-Type"="application/json"} -Body $body
    } else {
      return Invoke-WebRequest -UseBasicParsing -Uri $url -Method Get
    }
  } catch { return $null }
}
function Test-Listen([int]$port){
  try { return [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop) } catch { return $false }
}

# ===== Vars =====
$AppDir  = "C:\RUBES"
$CfgDir  = Join-Path $AppDir "configs"
$CfgFile = Join-Path $CfgDir "router.yaml"
$VenvPy  = Join-Path $AppDir ".venv\Scripts\python.exe"
$OrchPy  = Join-Path $AppDir "orchestrator\app.py"
$MockPy  = Join-Path $AppDir "mock_model_8001.py"

# ===== Sanity =====
Set-Location $AppDir
if (-not (Test-Path $VenvPy)) { Err "Missing venv python: $VenvPy"; exit 1 }
if (-not (Test-Path $OrchPy)) { Err "Missing orchestrator: $OrchPy"; exit 1 }
if (-not (Test-Path $CfgFile)) { Err "Missing router config: $CfgFile"; exit 1 }

# ===== Kill conflicting processes on 8081 =====
Info "Freeing port 8081"
$pid8081 = (Get-NetTCPConnection -LocalPort 8081 -ErrorAction SilentlyContinue).OwningProcess
if ($pid8081) { Stop-Process -Id $pid8081 -Force -ErrorAction SilentlyContinue }

# ===== Probe model backends =====
Info "Probing model backends"
$ok8001 = Try-IWR "http://127.0.0.1:8001/v1/models"
$ok8002 = Try-IWR "http://127.0.0.1:8002/v1/models"
$ok8003 = Try-IWR "http://127.0.0.1:8003/v1/models"

if ($ok8003) {
  Info "Backend 8003 is alive; pointing router to 8003"
  (Get-Content $CfgFile -Raw) -replace 'endpoint:\s*"http://localhost:8001/v1"', 'endpoint: "http://localhost:8003/v1"' |
    Set-Content $CfgFile -Encoding UTF8
} elseif (-not $ok8001 -and -not $ok8002 -and -not $ok8003) {
  Info "No backend detected; creating mock for 8001"
  @'
from flask import Flask, request, jsonify
app = Flask(__name__)
@app.post("/v1/chat/completions")
def completions():
    d = request.get_json(force=True) or {}
    msg = ""
    if isinstance(d.get("messages"), list):
        for m in reversed(d["messages"]):
            if m.get("role")=="user":
                msg = m.get("content",""); break
    elif "message" in d:
        msg = d["message"]
    return jsonify({"id":"mockcmpl_1","object":"chat.completion",
                    "choices":[{"index":0,"message":{"role":"assistant","content":f"Echo: {msg}"},"finish_reason":"stop"}],
                    "model":"mock-8001"})
if __name__ == "__main__":
    app.run("127.0.0.1", 8001)
'@ | Set-Content -Path $MockPy -Encoding UTF8 -NoNewline

  & $VenvPy -m pip install --upgrade flask | Out-Null

  if (Test-Listen 8001) {
    Warn "Port 8001 already in use; skipping mock start"
  } else {
    Info "Starting mock backend on 127.0.0.1:8001"
    Start-Process powershell -ArgumentList '-NoExit','-Command', "cd $AppDir; `"$VenvPy`" -u `"$MockPy`""
    Start-Sleep 2
  }
} else {
  Info "A backend on 8001 or 8002 is up; router unchanged"
}

# ===== Start orchestrator (foreground) =====
Info "Starting orchestrator in foreground"
$env:FLASK_ENV = "production"
$orchJob = Start-Job -ScriptBlock {
  param($py,$appdir,$orch)
  Set-Location $appdir
  & $py -u $orch
} -ArgumentList $VenvPy,$AppDir,$OrchPy

Start-Sleep 2

# ===== Wait for port 8081 =====
Info "Waiting for orchestrator on 127.0.0.1:8081"
$ready = $false
for($i=0;$i -lt 30;$i++){
  if (Test-Listen 8081) { $ready = $true; break }
  Start-Sleep 1
}
if (-not $ready) {
  Warn "Orchestrator did not bind 8081 in time; dumping job output"
  Receive-Job $orchJob -Keep
}

# ===== Functional test: POST /chat =====
Info "POST /chat smoke test"
$body = '{ "message": "hello" }'
$response = Try-IWR "http://127.0.0.1:8081/chat" "POST" $body
if ($response) {
  Info ("Chat OK -> " + ($response.Content | Out-String).Trim())
} else {
  Warn "Chat endpoint failed; dumping orchestrator output"
  Receive-Job $orchJob -Keep
}

# ===== Guidance =====
Info "Leave this window open if you want logs: Receive-Job -Id $($orchJob.Id)"
Info "To stop: Stop-Job -Id $($orchJob.Id); Remove-Job -Id $($orchJob.Id)"
