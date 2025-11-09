# C:\RUBES\setup_rubes_full.ps1
# End-to-end local agent stack: Qdrant + models (vLLM for safetensors or llama.cpp for GGUF) + Orchestrator

$ErrorActionPreference = 'Stop'

function Info($m){ Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Warn($m){ Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Err ($m){ Write-Host "[ERR ] $m" -ForegroundColor Red }

# -------------------
# User options
# -------------------
# Pick one backend: 'safetensors' (GPU via vLLM) or 'gguf' (CPU/GPU via llama.cpp)
$ModelFormat = 'gguf'         # 'safetensors' or 'gguf'
$UseGPU      = $true          # vLLM needs NVIDIA GPU; llama.cpp can run CPU-only if $false

# Optional auto-download URLs. Leave blank if you already placed files locally.
# SAFETENSORS (full precision, vLLM):
$Dolphin_URL_ST = ''   # e.g. https://huggingface.co/.../dolphin-7b-instruct.safetensors
$Mistral_URL_ST = ''   # e.g. https://huggingface.co/.../mixtral-8x7b-instruct.safetensors
$Venice_URL_ST  = ''   # e.g. https://huggingface.co/.../mistral-24b-venice.safetensors  (may be sharded)
# GGUF (quantized, llama.cpp):
$Dolphin_URL_GGUF = '' # e.g. https://huggingface.co/.../dolphin-7b.Q5_K_M.gguf
$Mistral_URL_GGUF = '' # e.g. https://huggingface.co/.../mixtral-8x7b-instruct.Q4_K_M.gguf
$Venice_URL_GGUF  = '' # e.g. https://huggingface.co/mradermacher/Dolphin-Mistral-24B-Venice-Edition-GGUF/resolve/main/dolphin-mistral-24b-venice-edition.Q6_K.gguf

# -------------------
# Paths
# -------------------
$ROOT     = 'C:\RUBES'
$MODELS   = Join-Path $ROOT 'models'
$MDolphin = Join-Path $MODELS 'dolphin'
$MMistral = Join-Path $MODELS 'mistral'
$MVenice  = Join-Path $MODELS 'venice'
$Prompts  = Join-Path $ROOT 'prompts'
$Configs  = Join-Path $ROOT 'configs'
$ComposeD = Join-Path $ROOT 'compose'
$ComposeF = Join-Path $ComposeD 'docker-compose.core.yml'
$OrchD    = Join-Path $ROOT 'orchestrator'
$DataQ    = Join-Path $ROOT 'data\qdrant'
$VenvDir  = Join-Path $ROOT '.venv'

# -------------------
# Create directories
# -------------------
Info "Creating directories"
New-Item -ItemType Directory -Force -Path $MODELS,$MDolphin,$MMistral,$MVenice,$Prompts,$Configs,$ComposeD,$OrchD,$DataQ | Out-Null

# -------------------
# Helpers
# -------------------
function Has-Weights([string]$dir){
  if(-not (Test-Path $dir)){ return $false }
  $any = Get-ChildItem -Path $dir -Recurse -File -Include *.safetensors,*.bin,*.gguf -ErrorAction SilentlyContinue | Select-Object -First 1
  return [bool]$any
}

function Download-IfMissing([string]$url,[string]$dst){
  if([string]::IsNullOrWhiteSpace($url)){ return }
  if(Test-Path $dst){ Info "Exists: $dst"; return }
  $parent = Split-Path -Parent $dst
  if(-not (Test-Path $parent)){ New-Item -ItemType Directory -Force -Path $parent | Out-Null }
  Info "Downloading -> $dst"
  try {
    Invoke-WebRequest -Uri $url -OutFile $dst -UseBasicParsing
    Info "Downloaded: $dst"
  } catch {
    Err "Download failed: $url - $_"
    throw
  }
}

function Start-DockerDesktop {
  $exe="C:\Program Files\Docker\Docker\Docker Desktop.exe"
  if(-not (Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue)){
    if(Test-Path $exe){ 
      Start-Process $exe | Out-Null
      Info "Starting Docker Desktop..." 
    } else { 
      throw "Docker Desktop not found at $exe" 
    }
  } else { 
    Info "Docker Desktop already running" 
  }
}

function Wait-Docker {
  Info "Waiting for Docker engine..."
  for($i=0; $i -lt 60; $i++){
    try {
      $v = docker version --format '{{.Server.Os}}' 2>$null
      if($LASTEXITCODE -eq 0 -and $v){ 
        Info "Docker engine ready (OS: $v)"
        return 
      }
    } catch {}
    Start-Sleep 2
  }
  throw "Docker engine not responding after 120 seconds"
}

function Try-IWR($url,$method="GET",$body=$null){
  try{
    if($method -eq "POST"){
      return Invoke-WebRequest -UseBasicParsing -Uri $url -Method Post -Headers @{ "Content-Type"="application/json"} -Body $body -TimeoutSec 10
    } else {
      return Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 10
    }
  } catch { 
    return $null 
  }
}

# -------------------
# Write configs and prompts directly to disk
# -------------------
Info "Writing configuration files"

Set-Content -Path (Join-Path $Configs 'router.yaml') -Encoding UTF8 -Value @'
rules:
  - if: 'tokens < 1200 and not needs_tools'
    model: dolphin
  - if: 'needs_tools or code_present or citations_needed'
    model: mistral
  - if: 'is_planning or is_critique'
    model: venice
models:
  dolphin:
    endpoint: 'http://localhost:8001/v1'
    name: 'dolphin'
  mistral:
    endpoint: 'http://localhost:8002/v1'
    name: 'mixtral-8x7b-instruct'
  venice:
    endpoint: 'http://localhost:8003/v1'
    name: 'mistral-13b-reasoner'
'@

Set-Content -Path (Join-Path $Configs 'agent.yaml') -Encoding UTF8 -Value @'
privacy: { egress: deny, telemetry: off }
retrieval: { top_k: 6, chunk_tokens: 800, recency_days: 30, reranker: bge-reranker-tiny }
memory: { store: qdrant, url: 'http://localhost:6333', collection: rubes_mem }
tools: { registry: './configs/mcp-tools.yaml' }
prompts:
  system:      './prompts/system.txt'
  planner:     './prompts/planner.txt'
  synthesizer: './prompts/synthesizer.txt'
  critic:      './prompts/critic.txt'
router: './configs/router.yaml'
'@

Set-Content -Path (Join-Path $Configs 'mcp-tools.yaml') -Encoding UTF8 -Value @'
tools:
  - name: python.run
    endpoint: http://localhost:7001
    schema:
      type: object
      properties: { code: { type: string } }
      required: [code]
    limits: { cpu_ms: 5000, mem_mb: 512, write: false }
  - name: browser.navigate
    endpoint: http://localhost:7002
    schema:
      type: object
      properties: { url: { type: string, pattern: '^http://localhost' } }
      required: [url]
    limits: { network: ['localhost'], headless: true }
  - name: docs.read_pdf
    endpoint: http://localhost:7003
    schema:
      type: object
      properties: { path: { type: string } }
      required: [path]
    limits: { read_paths: ['C:/RUBES/data/'], write: false }
'@

Set-Content -Path (Join-Path $Configs 'retrieval.yaml') -Encoding UTF8 -Value @'
embed_model: e5-small-instruct
qdrant: { url: 'http://localhost:6333', collection: rubes_mem }
policy: { top_k: 6, rerank: true, max_context_tokens: 6000 }
'@

Info "Writing prompt templates"

Set-Content -Path (Join-Path $Prompts 'system.txt') -Encoding UTF8 -Value @'
You are a private local AI orchestrator. No external network. Follow JSON schemas. Refuse unapproved egress. Cite sources from RAG only.
'@

Set-Content -Path (Join-Path $Prompts 'planner.txt') -Encoding UTF8 -Value @'
Plan minimal tool steps in strict JSON: {"steps":[...],"limits":{"max_tools":4,"max_exec_ms":20000},"success_criteria":["citations>=2"]}. Use only registered tools.
'@

Set-Content -Path (Join-Path $Prompts 'synthesizer.txt') -Encoding UTF8 -Value @'
Write concise answers using provided tool outputs and retrieved snippets. Include inline citations [S1], [S2]. No new tools. No external links.
'@

Set-Content -Path (Join-Path $Prompts 'critic.txt') -Encoding UTF8 -Value @'
Checklist: JSON validity, policy, math, citations present, PII redaction. Output fixed final text only.
'@

# -------------------
# Optional model downloads based on format
# -------------------
Info "Checking/downloading model weights"
if($ModelFormat -eq 'safetensors'){
  if($Dolphin_URL_ST){ Download-IfMissing $Dolphin_URL_ST (Join-Path $MDolphin 'model.safetensors') }
  if($Mistral_URL_ST){ Download-IfMissing $Mistral_URL_ST (Join-Path $MMistral 'model.safetensors') }
  if($Venice_URL_ST ){ Download-IfMissing $Venice_URL_ST  (Join-Path $MVenice  'model.safetensors') }
} elseif($ModelFormat -eq 'gguf'){
  if($Dolphin_URL_GGUF){ Download-IfMissing $Dolphin_URL_GGUF (Join-Path $MDolphin 'model.gguf') }
  if($Mistral_URL_GGUF){ Download-IfMissing $Mistral_URL_GGUF (Join-Path $MMistral 'model.gguf') }
  if($Venice_URL_GGUF ){ Download-IfMissing $Venice_URL_GGUF  (Join-Path $MVenice  'model.gguf') }
} else {
  Err "Unknown ModelFormat: $ModelFormat (must be 'safetensors' or 'gguf')"
  exit 1
}

# -------------------
# Detect available models (FIXED: no inline if in strings)
# -------------------
$hasDolphin = Has-Weights $MDolphin
$hasMistral = Has-Weights $MMistral
$hasVenice  = Has-Weights $MVenice

$dw = if($hasDolphin){'✅ Found'} else {'❌ Missing'}
$mw = if($hasMistral){'✅ Found'} else {'❌ Missing'}
$vw = if($hasVenice){'✅ Found'} else {'❌ Missing'}

Info "Model Detection:"
Info "  Dolphin: $dw"
Info "  Mistral: $mw"
Info "  Venice:  $vw"
Info "  Format:  $ModelFormat"
Info "  GPU:     $UseGPU"

if(-not ($hasDolphin -or $hasMistral -or $hasVenice)){
  Warn "No model weights found. Please download models or set download URLs."
  Warn "Continuing with Qdrant only..."
}

# -------------------
# Generate Docker Compose file
# -------------------
Info "Generating docker-compose.core.yml"

Set-Content -Path $ComposeF -Encoding UTF8 -Value @'
version: '3.8'
services:
  qdrant:
    image: qdrant/qdrant:latest
    container_name: rubes-qdrant
    ports: 
      - "6333:6333"
    volumes: 
      - "C:/RUBES/data/qdrant:/qdrant/storage"
    restart: unless-stopped
'@

# Add model services based on format and availability
if($ModelFormat -eq 'safetensors'){
  if(-not $UseGPU){ 
    Warn "vLLM requires NVIDIA GPU. Set UseGPU=`$true or switch to 'gguf'."
  }
  
  if($hasDolphin){
    Add-Content -Path $ComposeF -Value @'

  vllm-dolphin:
    image: vllm/vllm-openai:latest
    container_name: rubes-vllm-dolphin
    command: 
      - "--model"
      - "/models/dolphin"
      - "--served-model-name"
      - "dolphin"
      - "--max-model-len"
      - "8192"
      - "--gpu-memory-utilization"
      - "0.90"
    ports: 
      - "8001:8000"
    volumes: 
      - "C:/RUBES/models/dolphin:/models/dolphin:ro"
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: [gpu]
    restart: unless-stopped
'@
  }

  if($hasMistral){
    Add-Content -Path $ComposeF -Value @'

  vllm-mistral:
    image: vllm/vllm-openai:latest
    container_name: rubes-vllm-mistral
    command: 
      - "--model"
      - "/models/mistral"
      - "--served-model-name"
      - "mixtral-8x7b-instruct"
      - "--max-model-len"
      - "32768"
      - "--gpu-memory-utilization"
      - "0.92"
      - "--enable-chunked-prefill"
      - "true"
    ports: 
      - "8002:8000"
    volumes: 
      - "C:/RUBES/models/mistral:/models/mistral:ro"
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: [gpu]
    restart: unless-stopped
'@
  }

  if($hasVenice){
    Add-Content -Path $ComposeF -Value @'

  vllm-venice:
    image: vllm/vllm-openai:latest
    container_name: rubes-vllm-venice
    command: 
      - "--model"
      - "/models/venice"
      - "--served-model-name"
      - "mistral-13b-reasoner"
      - "--max-model-len"
      - "16384"
      - "--gpu-memory-utilization"
      - "0.90"
    ports: 
      - "8003:8000"
    volumes: 
      - "C:/RUBES/models/venice:/models/venice:ro"
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: [gpu]
    restart: unless-stopped
'@
  }

} elseif($ModelFormat -eq 'gguf'){
  if($hasDolphin){
    Add-Content -Path $ComposeF -Value @'

  llcpp-dolphin:
    image: ghcr.io/ggerganov/llama.cpp:server
    container_name: rubes-llcpp-dolphin
    command: 
      - "-m"
      - "/models/dolphin/model.gguf"
      - "--host"
      - "0.0.0.0"
      - "--port"
      - "8001"
      - "--ctx-size"
      - "8192"
      - "--parallel"
      - "4"
    ports: 
      - "8001:8001"
    volumes: 
      - "C:/RUBES/models/dolphin:/models/dolphin:ro"
    restart: unless-stopped
'@
  }

  if($hasMistral){
    Add-Content -Path $ComposeF -Value @'

  llcpp-mistral:
    image: ghcr.io/ggerganov/llama.cpp:server
    container_name: rubes-llcpp-mistral
    command: 
      - "-m"
      - "/models/mistral/model.gguf"
      - "--host"
      - "0.0.0.0"
      - "--port"
      - "8002"
      - "--ctx-size"
      - "32768"
      - "--parallel"
      - "4"
    ports: 
      - "8002:8002"
    volumes: 
      - "C:/RUBES/models/mistral:/models/mistral:ro"
    restart: unless-stopped
'@
  }

  if($hasVenice){
    Add-Content -Path $ComposeF -Value @'

  llcpp-venice:
    image: ghcr.io/ggerganov/llama.cpp:server
    container_name: rubes-llcpp-venice
    command: 
      - "-m"
      - "/models/venice/model.gguf"
      - "--host"
      - "0.0.0.0"
      - "--port"
      - "8003"
      - "--ctx-size"
      - "16384"
      - "--parallel"
      - "4"
    ports: 
      - "8003:8003"
    volumes: 
      - "C:/RUBES/models/venice:/models/venice:ro"
    restart: unless-stopped
'@
  }
}

# -------------------
# Docker operations
# -------------------
Start-DockerDesktop
Wait-Docker

Info "Pulling Docker images"
try {
  docker pull qdrant/qdrant:latest
  Info "✅ Pulled qdrant/qdrant:latest"
} catch {
  Err "Failed to pull Qdrant image: $_"
}

if($ModelFormat -eq 'safetensors' -and ($hasDolphin -or $hasMistral -or $hasVenice)){
  try {
    docker pull vllm/vllm-openai:latest
    Info "✅ Pulled vllm/vllm-openai:latest"
  } catch {
    Err "Failed to pull vLLM image: $_"
  }
}

if($ModelFormat -eq 'gguf' -and ($hasDolphin -or $hasMistral -or $hasVenice)){
  try {
    docker pull ghcr.io/ggerganov/llama.cpp:server
    Info "✅ Pulled llama.cpp server image"
  } catch {
    Err "Failed to pull llama.cpp image: $_"
  }
}

Info "Starting Docker Compose services"
Push-Location $ComposeD
try {
  docker compose -f docker-compose.core.yml up -d
  Info "✅ Services started"
} catch {
  Err "Failed to start services: $_"
  Pop-Location
  throw
}
Pop-Location

Start-Sleep 5
Info "Container status:"
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

# -------------------
# Orchestrator setup
# -------------------
Info "Setting up Python orchestrator"

Set-Content -Path (Join-Path $ROOT 'requirements.txt') -Encoding UTF8 -Value @'
flask==3.0.0
requests==2.32.3
pyyaml==6.0.2
'@

Set-Content -Path (Join-Path $OrchD 'app.py') -Encoding UTF8 -Value @'
import json, requests, yaml, os
from flask import Flask, request, Response

# Load configs
CONFIG_PATH = os.path.join(os.path.dirname(__file__), '..', 'configs')
CFG = yaml.safe_load(open(os.path.join(CONFIG_PATH, 'agent.yaml'), 'r', encoding='utf-8'))
ROUTER_PATH = os.path.join(CONFIG_PATH, 'router.yaml')
ROUTER = yaml.safe_load(open(ROUTER_PATH, 'r', encoding='utf-8'))

def classify(text):
    """Route message to appropriate model based on content"""
    needs_tools = any(k in text.lower() for k in ['open', 'click', 'run', 'shell', 'browser', 'pdf', 'ocr'])
    tokens = len(text.split())
    is_plan = text.strip().startswith('[PLAN]')
    is_crit = text.strip().startswith('[CRITIC]')
    
    if tokens < 1200 and not needs_tools: 
        return 'dolphin'
    if needs_tools: 
        return 'mistral'
    if is_plan or is_crit: 
        return 'venice'
    return 'mistral'

def call_openai_compat(endpoint, model, prompt, max_tokens=256):
    """Call OpenAI-compatible API (vLLM) or llama.cpp server"""
    # vLLM: OpenAI-compatible endpoint
    if endpoint.endswith('/v1'):
        url = f'{endpoint}/chat/completions'
        payload = {
            'model': model, 
            'messages': [{'role':'user', 'content':prompt}], 
            'max_tokens': max_tokens
        }
        r = requests.post(url, json=payload, timeout=60)
        r.raise_for_status()
        return r.json()['choices'][0]['message']['content']
    
    # llama.cpp server (non-OpenAI format)
    url = endpoint.replace('/v1','').rstrip('/') + '/completion'
    payload = {'prompt': prompt, 'n_predict': max_tokens}
    r = requests.post(url, json=payload, timeout=60)
    r.raise_for_status()
    data = r.json()
    return data.get('content', data.get('choices',[{'text':''}])[0].get('text',''))

app = Flask(__name__)

@app.route('/health', methods=['GET'])
def health():
    return {'status': 'ok', 'service': 'rubes-orchestrator'}

@app.route('/chat', methods=['POST'])
def chat():
    try:
        data = request.get_json(force=True)
        user_msg = data.get('message','')
        
        if not user_msg:
            return Response('{"error":"Empty message"}', status=400, mimetype='application/json')
        
        # Route to appropriate model
        which = classify(user_msg)
        cfg = ROUTER['models'][which]
        
        # Call model
        result = call_openai_compat(cfg['endpoint'], cfg['name'], user_msg, 400)
        return Response(result, mimetype='text/plain')
    
    except Exception as e:
        return Response(f'{{"error":"{str(e)}"}}', status=500, mimetype='application/json')

if __name__ == '__main__':
    print('RUBES Orchestrator starting on http://0.0.0.0:8081')
    app.run('0.0.0.0', 8081, debug=False)
'@

Info "Creating Python virtual environment"
if(-not (Test-Path $VenvDir)){ 
  python -m venv $VenvDir
  Info "✅ Virtual environment created"
}

Info "Installing Python dependencies"
& "$VenvDir\Scripts\python.exe" -m pip install --quiet --upgrade pip
& "$VenvDir\Scripts\python.exe" -m pip install --quiet -r (Join-Path $ROOT 'requirements.txt')
Info "✅ Dependencies installed"

Info "Starting orchestrator (new PowerShell window)"
$orchCmd = "cd '$ROOT'; & '$VenvDir\Scripts\python.exe' '$OrchD\app.py'"
Start-Process powershell -ArgumentList "-NoExit", "-Command", $orchCmd

Start-Sleep 3

# -------------------
# Health checks
# -------------------
Info ""
Info "Running health checks..."
Info ""

$summaryTable = @()

# Check Qdrant
$okQ = $false
for($i=0; $i -lt 30; $i++){ 
  if(Try-IWR "http://localhost:6333/collections"){ 
    $okQ = $true
    break 
  } 
  Start-Sleep 2 
}
$qStatus = if($okQ){"✅ Ready"} else {"❌ Failed"}
$summaryTable += [PSCustomObject]@{
    Component = "Qdrant"
    Port      = "6333"
    Status    = $qStatus
}

# Check Dolphin
if($hasDolphin){
  $dUrl = if($ModelFormat -eq 'safetensors'){"http://localhost:8001/v1/models"}else{"http://localhost:8001/health"}
  $dOK = $false
  for($i=0; $i -lt 30; $i++){ 
    if(Try-IWR $dUrl){ 
      $dOK = $true
      break 
    } 
    Start-Sleep 2 
  }
  $dStatus = if($dOK){"✅ Ready"} else {"❌ Failed"}
  $summaryTable += [PSCustomObject]@{
      Component = "Dolphin"
      Port      = "8001"
      Status    = $dStatus
  }
}

# Check Mistral
if($hasMistral){
  $mUrl = if($ModelFormat -eq 'safetensors'){"http://localhost:8002/v1/models"}else{"http://localhost:8002/health"}
  $mOK = $false
  for($i=0; $i -lt 30; $i++){ 
    if(Try-IWR $mUrl){ 
      $mOK = $true
      break 
    } 
    Start-Sleep 2 
  }
  $mStatus = if($mOK){"✅ Ready"} else {"❌ Failed"}
  $summaryTable += [PSCustomObject]@{
      Component = "Mistral"
      Port      = "8002"
      Status    = $mStatus
  }
}

# Check Venice
if($hasVenice){
  $vUrl = if($ModelFormat -eq 'safetensors'){"http://localhost:8003/v1/models"}else{"http://localhost:8003/health"}
  $vOK = $false
  for($i=0; $i -lt 30; $i++){ 
    if(Try-IWR $vUrl){ 
      $vOK = $true
      break 
    } 
    Start-Sleep 2 
  }
  $vStatus = if($vOK){"✅ Ready"} else {"❌ Failed"}
  $summaryTable += [PSCustomObject]@{
      Component = "Venice"
      Port      = "8003"
      Status    = $vStatus
  }
}

# Check Orchestrator
$orchOK = $false
$body = '{"message":"hello from rubes"}'
for($i=0; $i -lt 20; $i++){ 
  $r = Try-IWR "http://localhost:8081/chat" "POST" $body
  if($r -and $r.Content){ 
    $orchOK = $true
    Info "Orchestrator response: $($r.Content)"
    break 
  } 
  Start-Sleep 2 
}
$oStatus = if($orchOK){"✅ Ready"} else {"❌ Failed"}
$summaryTable += [PSCustomObject]@{
    Component = "Orchestrator"
    Port      = "8081"
    Status    = $oStatus
}

# Display summary
Write-Host ""
Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Cyan
Write-Host "           RUBES SERVICE STATUS" -ForegroundColor Cyan
Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Cyan
$summaryTable | Format-Table -AutoSize
Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Cyan
Write-Host ""

# Final status message
$failedCount = ($summaryTable | Where-Object { $_.Status -like "*Failed*" }).Count
$allOK = $failedCount -eq 0
if($allOK){
  Info "✅ All services ready!"
  Info ""
  Info "Next steps:"
  Info "  1. Test orchestrator:"
  Info "     Invoke-RestMethod -Method Post -Uri 'http://localhost:8081/chat' -Body '{\"message\":\"Hello\"}' -ContentType 'application/json'"
  Info "  2. Access Qdrant dashboard: http://localhost:6333/dashboard"
  Info "  3. Check logs: docker compose -f '$ComposeF' logs -f"
} else {
  Warn "⚠️  Some services failed to start. Check logs:"
  Warn "  docker compose -f '$ComposeF' logs"
}

Info ""
Info "Setup complete! RUBES is ready at C:\RUBES"
Info "Done."