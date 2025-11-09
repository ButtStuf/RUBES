<# ======================================================================
 C:\RUBES\run_rubes_dynamic.ps1
 Fully dynamic RUBES orchestrator bring-up script
 ======================================================================= #>

 [CmdletBinding()]
 param(
   [ValidateSet('8001','8002','8003')]
   [string]$Prefer = '8003',
   [switch]$ForceMock,
   [switch]$NoTask,
   [string]$Bind = '127.0.0.1:8081'
 )
 
 $ErrorActionPreference = 'Stop'
 function Write-Info($m){ Write-Host "[INFO] $m" -ForegroundColor Cyan }
 function Write-Warn($m){ Write-Host "[WARN] $m" -ForegroundColor Yellow }
 function Write-ErrorMsg($m){ Write-Host "[ERR ] $m" -ForegroundColor Red }
 
 function Invoke-WebRequestSafe($url,$method="GET",$body=$null){
   try{
     if($method -eq "POST"){
       return Invoke-WebRequest -UseBasicParsing -Uri $url -Method Post -Headers @{ "Content-Type"="application/json"} -Body $body -TimeoutSec 30
     } else {
       return Invoke-WebRequest -UseBasicParsing -Uri $url -Method Get -TimeoutSec 15
     }
   } catch { return $null }
 }
 
 function Test-PortListening([int]$port){
   try { return [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop) } catch { return $false }
 }
 
 # ===== Paths =====
 $ROOT    = "C:\RUBES"
 $VenvPy  = Join-Path $ROOT ".venv\Scripts\python.exe"
 $CFG     = Join-Path $ROOT "configs\router.yaml"
 $ORCHPY  = Join-Path $ROOT "orchestrator\app.py"
 $WRAP    = Join-Path $ROOT "wsgi_wrapper.py"
 $MOCK    = Join-Path $ROOT "mock_model_8001.py"
 $LOGDIR  = Join-Path $ROOT "logs"
 $SRVLOG  = Join-Path $LOGDIR "waitress.out.log"
 $ERRLOG  = Join-Path $LOGDIR "waitress.err.log"
 
 # ===== Sanity =====
 if(-not (Test-Path $ROOT)){ Write-ErrorMsg "Missing $ROOT"; exit 1 }
 if(-not (Test-Path $VenvPy)){ Write-ErrorMsg "Missing venv python: $VenvPy"; exit 1 }
 if(-not (Test-Path $ORCHPY)){ Write-ErrorMsg "Missing orchestrator: $ORCHPY"; exit 1 }
 if(-not (Test-Path $CFG)){ Write-ErrorMsg "Missing router config: $CFG"; exit 1 }
 if(-not (Test-Path $LOGDIR)){ New-Item -ItemType Directory -Force -Path $LOGDIR | Out-Null }
 
 Set-Location $ROOT
 
 # ===== Free service port =====
 $bindParts = $Bind.Split(':')
 if($bindParts.Count -ne 2){ Write-ErrorMsg "Bind must look like 127.0.0.1:8081"; exit 1 }
 [int]$BindPort = $bindParts[1]
 Write-Info "Freeing port $BindPort"
 $listenerPid = (Get-NetTCPConnection -LocalPort $BindPort -ErrorAction SilentlyContinue).OwningProcess
 if($listenerPid){ Stop-Process -Id $listenerPid -Force -ErrorAction SilentlyContinue }
 
 # ===== Probe backends =====
 Write-Info "Probing model backends"
 $alive = @{}
 $alive['8001'] = [bool](Invoke-WebRequestSafe "http://127.0.0.1:8001/v1/models")
 $alive['8002'] = [bool](Invoke-WebRequestSafe "http://127.0.0.1:8002/v1/models")
 $alive['8003'] = [bool](Invoke-WebRequestSafe "http://127.0.0.1:8003/v1/models")
 $liveList = (($alive.GetEnumerator() | Where-Object { $_.Value } | ForEach-Object { $_.Key } | Sort-Object -Unique) -Join ',')
 Write-Info ("Backends live: " + ($liveList -replace '^$','none'))
 
 # ===== Decide target backend =====
 $target = $null
 if($ForceMock){
   Write-Warn "ForceMock enabled; selecting 8001 mock"
   $target = '8001'
 } elseif(($alive['8001'] -or $alive['8002'] -or $alive['8003'])){
   $prefOrder = @($Prefer,'8003','8002','8001') | Select-Object -Unique
   foreach($p in $prefOrder){ if($alive[$p]){ $target = $p; break } }
   Write-Info "Selected backend $target"
 } else {
   Write-Warn "No backend live; will use local mock on 8001"
   $target = '8001'
 }

# ===== Write/Start mock if needed =====
if($target -eq '8001' -and (-not $alive['8001'] -or $ForceMock)){
  Write-Info "Ensuring mock model on 127.0.0.1:8001"
  $mockSource = @'
from flask import Flask, request, jsonify
app = Flask(__name__)

@app.post("/v1/chat/completions")
def chat():
    d=request.get_json(force=True) or {}
    msg=""
    if isinstance(d.get("messages"), list):
        for m in reversed(d["messages"]):
            if m.get("role")=="user":
                msg=m.get("content",""); break
    elif "message" in d:
        msg=d["message"]
    return jsonify({
        "id":"mockcmpl_1","object":"chat.completion",
        "choices":[{"index":0,"message":{"role":"assistant","content":f"Echo: {msg}"},
                    "finish_reason":"stop"}],
        "model":"mock-8001"
    })
if __name__=="__main__":
    app.run("127.0.0.1",8001)
'@
   Set-Content -Path $MOCK -Encoding UTF8 -Value $mockSource
 
   & $VenvPy -m pip install --upgrade flask | Out-Null
   if(-not (Test-PortListening 8001)){
     Start-Process powershell -ArgumentList '-NoExit','-Command', "cd `"$ROOT`"; `"$VenvPy`" -u `"$MOCK`""
     Start-Sleep 2
     if(-not (Test-PortListening 8001)){ Write-ErrorMsg "Mock backend failed to bind 8001"; exit 1 }
   }
 }
 
 # ===== Update router.yaml to chosen endpoint =====
 $endOlds = @(
   'endpoint:\s*"http://localhost:8001/v1"',
   'endpoint:\s*"http://localhost:8002/v1"',
   'endpoint:\s*"http://localhost:8003/v1"'
 )
 $endNew  = "endpoint: `"http://localhost:$target/v1`""
 $cfgRaw  = Get-Content $CFG -Raw
 foreach($pat in $endOlds){ $cfgRaw = [regex]::Replace($cfgRaw,$pat,$endNew) }
 Set-Content $CFG -Encoding UTF8 -Value $cfgRaw
 Write-Info "Router updated to $endNew"
 
# ===== Ensure WSGI wrapper =====
$wrapSource = @'
import json
try:
    from orchestrator.app import app as rubes
except Exception:
    from app import app as rubes
def application(environ, start_response):
    path = environ.get("PATH_INFO", "/") or "/"
    if path == "/":
        routes=[{"rule":str(r),"methods":sorted(list(r.methods))} for r in rubes.url_map.iter_rules()]
        body=(json.dumps({"hello":"rubes","routes":routes}, indent=2)+"\n").encode("utf-8")
        start_response("200 OK",[("Content-Type","application/json"),("Content-Length",str(len(body)))])
        return [body]
    return rubes.wsgi_app(environ, start_response)
'@
$lines = $wrapSource -split "`r?`n"
if($lines[0] -match '^\s+'){ $lines[0] = $lines[0] -replace '^\s+','' }
$wrapSource = $lines -join "`n"
Set-Content -Path $WRAP -Encoding UTF8 -Value $wrapSource
 
 # ===== Dependencies =====
 & $VenvPy -m pip install --upgrade waitress werkzeug flask requests pyyaml | Out-Null
 
# ===== Start Waitress =====
Write-Info "Starting Waitress on $Bind"
$serveScript = Join-Path $ROOT "serve_waitress.py"
$serveScriptContent = @"
from waitress import serve
import importlib.util
p = r'$WRAP'
s = importlib.util.spec_from_file_location('wsgi_wrapper', p)
m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
serve(m.application, listen='$Bind')
"@
Set-Content -Path $serveScript -Encoding UTF8 -Value $serveScriptContent

$listenerPid = (Get-NetTCPConnection -LocalPort $BindPort -ErrorAction SilentlyContinue).OwningProcess
if($listenerPid){ Stop-Process -Id $listenerPid -Force -ErrorAction SilentlyContinue }

$cmdLine = "cd `"$ROOT`"; `"$VenvPy`" -u `"$serveScript`" *>> `"$SRVLOG`" 2>> `"$ERRLOG`""
Start-Process powershell -ArgumentList @('-NoExit','-Command', $cmdLine)
 
 # ===== Wait for bind =====
 $ready = $false
 for($i=0;$i -lt 30;$i++){
   if(Test-PortListening $BindPort){ $ready = $true; break }
   Start-Sleep 1
 }
 if(-not $ready){
   Write-ErrorMsg "Waitress did not bind $Bind in time"
   Get-Content $ERRLOG -Tail 200 -ErrorAction SilentlyContinue
   exit 1
 }
 
 # ===== Health Checks =====
 Write-Info "Health-check: GET /"
 $rootResp = Invoke-WebRequestSafe "http://$Bind/"
 if($rootResp){ Write-Info "Root OK" } else { Write-Warn "Root not responding" }
 
 Write-Info "Health-check: POST /chat"
 $body = '{ "message": "hello from RUBES" }'
 $chatResp = Invoke-WebRequestSafe "http://$Bind/chat" "POST" $body
 if($chatResp){
   Write-Info ("Chat OK: " + ($chatResp.Content | Out-String).Trim())
 } else {
   Write-Warn "Chat failed; check logs below:"
   Get-Content $SRVLOG -Tail 150 -ErrorAction SilentlyContinue
   Get-Content $ERRLOG -Tail 150 -ErrorAction SilentlyContinue
   exit 1
 }
 
# ===== Scheduled Task =====
if(-not $NoTask){
  Write-Info "Registering Scheduled Task 'RUBES-Orchestrator'"
  $Arg = "-u `"$serveScript`""
  $Action    = New-ScheduledTaskAction -Execute $VenvPy -Argument $Arg -WorkingDirectory $ROOT
   $Trigger   = New-ScheduledTaskTrigger -AtStartup
   $Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
   try{
     Stop-ScheduledTask -TaskName "RUBES-Orchestrator" -ErrorAction SilentlyContinue
     Unregister-ScheduledTask -TaskName "RUBES-Orchestrator" -Confirm:$false -ErrorAction SilentlyContinue
     Register-ScheduledTask -TaskName "RUBES-Orchestrator" -Action $Action -Trigger $Trigger -Principal $Principal -Force | Out-Null
     Start-ScheduledTask -TaskName "RUBES-Orchestrator"
     Write-Info "Scheduled Task installed and started."
   } catch {
     Write-Warn "Could not register Scheduled Task: $($_.Exception.Message)"
   }
 }
 
 Write-Info "All done. Server: http://$Bind/"