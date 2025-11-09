<#
    new_setup_rubes_full.ps1 - COMPREHENSIVE ONE-COMMAND SETUP
    
    This PowerShell script provides a complete one-command setup for RUBES:
    
    • Checks prerequisites (Python, Docker)
    • Creates directory structure
    • Writes all configuration files
    • Downloads models (if URLs provided)
    • Sets up Docker containers (Qdrant + model servers)
    • Sets up Python virtual environment
    • Installs all dependencies
    • Starts orchestrator with Waitress (production-ready)
    • Performs comprehensive health checks
    • Sets up Windows Scheduled Task for auto-start
    
    USAGE (from PowerShell):
        .\new_setup_rubes_full.ps1
    
    Or with parameters:
        .\new_setup_rubes_full.ps1 -ModelFormat 'gguf' -UseGPU $false
    
    The script will automatically:
    - Detect available model backends
    - Use mock backend if no models found
    - Start everything and verify it's working
    - Provide a summary at the end
#>

[CmdletBinding()]
param(
    [ValidateSet('safetensors','gguf')]
    [string]$ModelFormat = 'gguf',
    [bool]$UseGPU = $true,
    [string]$Dolphin_URL_ST = '',
    [string]$Mistral_URL_ST = '',
    [string]$Venice_URL_ST = '',
    [string]$Dolphin_URL_GGUF = '',
    [string]$Mistral_URL_GGUF = '',
    [string]$Venice_URL_GGUF = '',
    [string]$Bind = '127.0.0.1:8081',
    [switch]$NoTask
)

$ErrorActionPreference = 'Stop'

#----------------------------------------------------------------------------------------------------------------------
# Paths
#----------------------------------------------------------------------------------------------------------------------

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
$LOGDIR   = Join-Path $ROOT 'logs'
$VenvPy   = Join-Path $VenvDir 'Scripts\python.exe'
$CFG      = Join-Path $Configs 'router.yaml'
$ORCHPY   = Join-Path $OrchD 'app.py'
$WRAP     = Join-Path $ROOT 'wsgi_wrapper.py'
$MOCK     = Join-Path $ROOT 'mock_model_8001.py'
$SRVLOG   = Join-Path $LOGDIR 'waitress.out.log'
$ERRLOG   = Join-Path $LOGDIR 'waitress.err.log'

#----------------------------------------------------------------------------------------------------------------------
# Helper functions
#----------------------------------------------------------------------------------------------------------------------

function Write-Info($m)  { Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Write-Warn($m)  { Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Write-ErrorMsg ($m)  { Write-Host "[ERR ] $m" -ForegroundColor Red }
function Write-Success($m) { Write-Host "[OK] $m" -ForegroundColor Green }

function Test-ModelWeights([string]$dir) {
    if (-not (Test-Path $dir)) { return $false }
    $files = Get-ChildItem -Path $dir -Recurse -File -Include '*.safetensors','*.bin','*.gguf','*.pt','*.pth','*.ckpt' -ErrorAction SilentlyContinue
    if ($files) {
        $fileList = $files | Select-Object -First 3 | ForEach-Object { $_.Name }
        Write-Info "Found model files in $dir : $($fileList -join ', ')"
    }
    return [bool]$files
}

function Get-FileIfMissing([string]$url, [string]$dst) {
    if ([string]::IsNullOrWhiteSpace($url)) { return }
    if (Test-Path $dst) { Write-Info "Exists  $dst"; return }
    $parent = Split-Path -Parent $dst
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Write-Info "Downloading -> $dst"
    try {
        Invoke-WebRequest -Uri $url -OutFile $dst -UseBasicParsing
        Write-Info "Downloaded $dst"
    } catch {
        Write-ErrorMsg "Download failed: $url"
        throw
    }
}

function Start-DockerDesktop {
    $exe = "C:\\Program Files\\Docker\\Docker\\Docker Desktop.exe"
    if (-not (Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue)) {
        if (Test-Path $exe) {
            Start-Process $exe | Out-Null
            Write-Info "Starting Docker Desktop..."
        } else {
            throw "Docker Desktop not found at $exe"
        }
    } else {
        Write-Info "Docker Desktop already running"
    }
}

function Wait-DockerEngine {
    Write-Info "Waiting for Docker engine..."
    for ($i = 0; $i -lt 60; $i++) {
        try {
            $v = docker version --format '{{.Server.Os}}' 2>$null
            if ($LASTEXITCODE -eq 0 -and $v) {
                Write-Info "Docker engine OS: $v"
                return
            }
        } catch {}
        Start-Sleep 2
    }
    throw "Docker engine not responding"
}

function Invoke-WebRequestSafe($url, $method = "GET", $body = $null) {
    try {
        if ($method -eq "POST") {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri $url -Method Post -Headers @{ "Content-Type" = "application/json" } -Body $body -TimeoutSec 30 -ErrorAction Stop
            return $resp
        } else {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 15 -ErrorAction Stop
            return $resp
        }
    } catch {
        # Check if it's a 503 (service unavailable - still loading)
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode -eq 503) {
            return "LOADING"
        }
        return $null
    }
}

function Test-PortListening([int]$port) {
    try { return [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop) } catch { return $false }
}

function Test-Prerequisites {
    Write-Info "Checking prerequisites..."
    
    # Check Python
    try {
        $pyVersion = python --version 2>&1
        Write-Info "Python: $pyVersion"
    } catch {
        Write-ErrorMsg "Python not found. Please install Python 3.8+ and add it to PATH."
        exit 1
    }
    
    # Check Docker
    try {
        $dockerVersion = docker --version 2>&1
        Write-Info "Docker: $dockerVersion"
    } catch {
        Write-Warn "Docker not found. Will attempt to start Docker Desktop..."
        Start-DockerDesktop
        Wait-DockerEngine
    }
    
    Write-Success "Prerequisites OK"
}

#----------------------------------------------------------------------------------------------------------------------
# Main setup
#----------------------------------------------------------------------------------------------------------------------

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "         RUBES - Comprehensive One-Command Setup              " -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""

Test-Prerequisites

# Create directories
Write-Info "Creating directory structure"
$dirs = @($MODELS, $MDolphin, $MMistral, $MVenice, $Prompts, $Configs, $ComposeD, $OrchD, $DataQ, $LOGDIR)
New-Item -ItemType Directory -Force -Path $dirs | Out-Null
Set-Location $ROOT

# Write configuration files
Write-Info "Writing configuration files"

Set-Content -Path $CFG -Encoding UTF8 -Value @'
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

# Write prompt templates
Write-Info "Writing prompt templates"
$systemPrompt = @'
You are a private local AI orchestrator. No external network. Follow JSON schemas. Refuse unapproved egress. Cite sources from RAG only.
'@
Set-Content -Path (Join-Path $Prompts 'system.txt') -Encoding UTF8 -Value $systemPrompt

$plannerPrompt = @'
Plan minimal tool steps in strict JSON: {"steps":[...],"limits":{"max_tools":4,"max_exec_ms":20000},"success_criteria":["citations>=2"]}. Use only registered tools.
'@
Set-Content -Path (Join-Path $Prompts 'planner.txt') -Encoding UTF8 -Value $plannerPrompt

$synthesizerPrompt = @'
Write concise answers using provided tool outputs and retrieved snippets. Include inline citations [S1], [S2]. No new tools. No external links.
'@
Set-Content -Path (Join-Path $Prompts 'synthesizer.txt') -Encoding UTF8 -Value $synthesizerPrompt

$criticPrompt = @'
Checklist: JSON validity, policy, math, citations present, PII redaction. Output fixed final text only.
'@
Set-Content -Path (Join-Path $Prompts 'critic.txt') -Encoding UTF8 -Value $criticPrompt

# Optional model downloads
Write-Info "Checking for model downloads"
if ($ModelFormat -eq 'safetensors') {
    if ($Dolphin_URL_ST) { Get-FileIfMissing $Dolphin_URL_ST (Join-Path $MDolphin 'model.safetensors') }
    if ($Mistral_URL_ST) { Get-FileIfMissing $Mistral_URL_ST (Join-Path $MMistral 'model.safetensors') }
    if ($Venice_URL_ST)  { Get-FileIfMissing $Venice_URL_ST  (Join-Path $MVenice  'model.safetensors') }
} elseif ($ModelFormat -eq 'gguf') {
    if ($Dolphin_URL_GGUF) { Get-FileIfMissing $Dolphin_URL_GGUF (Join-Path $MDolphin 'model.gguf') }
    if ($Mistral_URL_GGUF) { Get-FileIfMissing $Mistral_URL_GGUF (Join-Path $MMistral 'model.gguf') }
    if ($Venice_URL_GGUF)  { Get-FileIfMissing $Venice_URL_GGUF  (Join-Path $MVenice  'model.gguf') }
}

# Generate docker-compose file
Write-Info "Generating docker-compose configuration"
Set-Content -Path $ComposeF -Encoding UTF8 -Value @'
services:
  qdrant:
    image: qdrant/qdrant:latest
    ports: ["6333:6333"]
    volumes: ["C:/RUBES/data/qdrant:/qdrant/storage"]
    restart: unless-stopped
'@

Write-Info "Scanning for model files in model directories..."
$hasDolphin = Test-ModelWeights $MDolphin
$hasMistral = Test-ModelWeights $MMistral
$hasVenice  = Test-ModelWeights $MVenice

Write-Info "Model detection summary:"
if ($hasDolphin) {
    $dolphinFiles = Get-ChildItem -Path $MDolphin -Recurse -File -Include '*.safetensors','*.bin','*.gguf','*.pt','*.pth','*.ckpt' -ErrorAction SilentlyContinue
    $dolphinSize = ($dolphinFiles | Measure-Object -Property Length -Sum).Sum / 1GB
    Write-Info "  Dolphin: Found ($([math]::Round($dolphinSize, 2)) GB) in $MDolphin"
} else {
    Write-Info "  Dolphin: Not found - place .gguf or .safetensors files in $MDolphin"
}
if ($hasMistral) {
    $mistralFiles = Get-ChildItem -Path $MMistral -Recurse -File -Include '*.safetensors','*.bin','*.gguf','*.pt','*.pth','*.ckpt' -ErrorAction SilentlyContinue
    $mistralSize = ($mistralFiles | Measure-Object -Property Length -Sum).Sum / 1GB
    Write-Info "  Mistral: Found ($([math]::Round($mistralSize, 2)) GB) in $MMistral"
} else {
    Write-Info "  Mistral: Not found - place .gguf or .safetensors files in $MMistral"
}
if ($hasVenice) {
    $veniceFiles = Get-ChildItem -Path $MVenice -Recurse -File -Include '*.safetensors','*.bin','*.gguf','*.pt','*.pth','*.ckpt' -ErrorAction SilentlyContinue
    $veniceSize = ($veniceFiles | Measure-Object -Property Length -Sum).Sum / 1GB
    Write-Info "  Venice: Found ($([math]::Round($veniceSize, 2)) GB) in $MVenice"
} else {
    Write-Info "  Venice: Not found - place .gguf or .safetensors files in $MVenice"
}

if ($ModelFormat -eq 'safetensors') {
    if (-not $UseGPU) { 
        $msg = 'vLLM requires GPU. Set UseGPU to true or switch to gguf format.'
        Write-Warn $msg
    }
    if ($hasDolphin) {
        Add-Content -Path $ComposeF -Value @'
  vllm-dolphin:
    image: vllm/vllm-openai:latest
    command: ["--model","/models/dolphin","--served-model-name","dolphin","--max-model-len","8192","--gpu-memory-utilization","0.90"]
    ports: ["8001:8000"]
    volumes: ["C:/RUBES/models/dolphin:/models/dolphin:ro"]
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: ["gpu"]
    restart: unless-stopped
'@
    }
    if ($hasMistral) {
        Add-Content -Path $ComposeF -Value @'
  vllm-mistral:
    image: vllm/vllm-openai:latest
    command: ["--model","/models/mistral","--served-model-name","mixtral-8x7b-instruct","--max-model-len","32768","--gpu-memory-utilization","0.92","--enable-chunked-prefill","true"]
    ports: ["8002:8000"]
    volumes: ["C:/RUBES/models/mistral:/models/mistral:ro"]
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: ["gpu"]
    restart: unless-stopped
'@
    }
    if ($hasVenice) {
        Add-Content -Path $ComposeF -Value @'
  vllm-venice:
    image: vllm/vllm-openai:latest
    command: ["--model","/models/venice","--served-model-name","mistral-13b-reasoner","--max-model-len","16384","--gpu-memory-utilization","0.90"]
    ports: ["8003:8000"]
    volumes: ["C:/RUBES/models/venice:/models/venice:ro"]
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: ["gpu"]
    restart: unless-stopped
'@
    }
} else {
    if ($hasDolphin) {
        Add-Content -Path $ComposeF -Value @'
  llcpp-dolphin:
    image: ghcr.io/ggerganov/llama.cpp:server
    command: ["-m","/models/dolphin/model.gguf","--host","0.0.0.0","--port","8001","--ctx-size","8192","--parallel","4"]
    ports: ["8001:8001"]
    volumes: ["C:/RUBES/models/dolphin:/models/dolphin:ro"]
    restart: unless-stopped
'@
    }
    if ($hasMistral) {
        Add-Content -Path $ComposeF -Value @'
  llcpp-mistral:
    image: ghcr.io/ggerganov/llama.cpp:server
    command: ["-m","/models/mistral/model.gguf","--host","0.0.0.0","--port","8002","--ctx-size","32768","--parallel","4"]
    ports: ["8002:8002"]
    volumes: ["C:/RUBES/models/mistral:/models/mistral:ro"]
    restart: unless-stopped
'@
    }
    if ($hasVenice) {
        Add-Content -Path $ComposeF -Value @'
  llcpp-venice:
    image: ghcr.io/ggerganov/llama.cpp:server
    command: ["-m","/models/venice/model.gguf","--host","0.0.0.0","--port","8003","--ctx-size","16384","--parallel","4"]
    ports: ["8003:8003"]
    volumes: ["C:/RUBES/models/venice:/models/venice:ro"]
    restart: unless-stopped
'@
    }
}

# Start Docker containers
Write-Info "Starting Docker services"
Start-DockerDesktop
Wait-DockerEngine

Write-Info "Pulling Docker images"
docker pull qdrant/qdrant:latest 2>&1 | Out-Null
if ($ModelFormat -eq 'safetensors' -and ($hasDolphin -or $hasMistral -or $hasVenice)) {
    docker pull vllm/vllm-openai:latest 2>&1 | Out-Null
}
if ($ModelFormat -eq 'gguf' -and ($hasDolphin -or $hasMistral -or $hasVenice)) {
    docker pull ghcr.io/ggerganov/llama.cpp:server 2>&1 | Out-Null
}

Write-Info "Starting Docker Compose stack"
Push-Location $ComposeD
docker compose -f .\docker-compose.core.yml up -d
Pop-Location

Start-Sleep 3
Write-Info "Container status:"
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

# Verify Venice model is accessible in container
if ($hasVenice -and $ModelFormat -eq 'gguf') {
    Write-Info "Verifying Venice model connection..."
    Start-Sleep 2
    $veniceContainer = docker ps --filter "name=llcpp-venice" --format "{{.Names}}" 2>$null
    if ($veniceContainer) {
        docker exec $veniceContainer test -f /models/venice/model.gguf 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Success "Venice model file confirmed accessible in container"
        } else {
            Write-Warn "Venice model file may not be accessible in container. Check volume mount."
        }
    }
}

# Set up Python environment
Write-Info "Setting up Python virtual environment"
if (-not (Test-Path $VenvDir)) {
    python -m venv $VenvDir
    Write-Success "Virtual environment created"
}

# Create requirements.txt if missing
$reqFile = Join-Path $ROOT 'requirements.txt'
if (-not (Test-Path $reqFile)) {
    Write-Info "Creating requirements.txt"
    Set-Content -Path $reqFile -Encoding UTF8 -Value @'
flask==3.0.0
requests==2.32.3
pyyaml==6.0.2
waitress==3.0.0
werkzeug==3.0.0
'@
}

Write-Info "Installing Python dependencies"
if (-not (Test-Path $VenvPy)) {
    Write-ErrorMsg "Python virtual environment not found at $VenvPy. Please run the script again."
    exit 1
}
$pythonCmd = $VenvPy
& $pythonCmd -m pip install --quiet --upgrade pip
& $pythonCmd -m pip install --quiet -r $reqFile
Write-Success "Dependencies installed"

# Start MCP Tool Servers
Write-Info "Starting MCP Tool Servers..."
$mcpServersDir = Join-Path $ROOT 'mcp_servers'
if (-not (Test-Path $mcpServersDir)) {
    New-Item -ItemType Directory -Force -Path $mcpServersDir | Out-Null
}

# Python Runner (7001)
Write-Info "Starting Python Runner server (port 7001)..."
$pythonRunner = Join-Path $mcpServersDir 'python_runner.py'
if (Test-Path $pythonRunner) {
    Start-Process -FilePath $waitressPython -ArgumentList @("-u", $pythonRunner) -WorkingDirectory $ROOT -WindowStyle Minimized | Out-Null
    Start-Sleep 2
}

# Browser Automation (7002)
Write-Info "Starting Browser Automation server (port 7002)..."
$browserAuto = Join-Path $mcpServersDir 'browser_automation.py'
if (Test-Path $browserAuto) {
    Start-Process -FilePath $waitressPython -ArgumentList @("-u", $browserAuto) -WorkingDirectory $ROOT -WindowStyle Minimized | Out-Null
    Start-Sleep 2
}

# PDF Reader (7003)
Write-Info "Starting PDF Reader server (port 7003)..."
$pdfReader = Join-Path $mcpServersDir 'pdf_reader.py'
if (Test-Path $pdfReader) {
    Start-Process -FilePath $waitressPython -ArgumentList @("-u", $pdfReader) -WorkingDirectory $ROOT -WindowStyle Minimized | Out-Null
    Start-Sleep 2
}

# Start Embedding Service
Write-Info "Starting Embedding Service (port 7004)..."
$embeddingService = Join-Path $ROOT 'services\embedding_service.py'
if (Test-Path $embeddingService) {
    Start-Process -FilePath $waitressPython -ArgumentList @("-u", $embeddingService) -WorkingDirectory $ROOT -WindowStyle Minimized | Out-Null
    Write-Info "Embedding service starting (may take time to load models)..."
    Start-Sleep 5
}

# Start RAG Service
Write-Info "Starting RAG Service (port 7005)..."
$ragService = Join-Path $ROOT 'services\rag_system.py'
if (Test-Path $ragService) {
    Start-Process -FilePath $waitressPython -ArgumentList @("-u", $ragService) -WorkingDirectory $ROOT -WindowStyle Minimized | Out-Null
    Start-Sleep 3
}

# Write orchestrator app
Write-Info "Writing orchestrator application"
$orchAppContent = @'
import json, requests, yaml, os
from flask import Flask, request, Response

# Load configs
ROOT_DIR = os.path.join(os.path.dirname(__file__), '..')
CONFIG_PATH = os.path.join(ROOT_DIR, 'configs')
os.chdir(os.path.dirname(os.path.abspath(__file__)))

try:
    agent_yaml_path = os.path.join(CONFIG_PATH, 'agent.yaml')
    CFG = yaml.safe_load(open(agent_yaml_path, 'r', encoding='utf-8'))
    # Resolve router path relative to ROOT_DIR, not current working directory
    router_path = CFG.get('router', './configs/router.yaml')
    if router_path.startswith('./'):
        router_path = os.path.join(ROOT_DIR, router_path[2:])
    elif not os.path.isabs(router_path):
        router_path = os.path.join(ROOT_DIR, router_path)
    ROUTER = yaml.safe_load(open(router_path, 'r', encoding='utf-8'))
except Exception as e:
    print(f"Config load error: {e}")
    CFG = {}
    ROUTER = {'models': {}}

def classify(text):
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
    try:
        if endpoint.endswith('/v1'):
            url = f"{endpoint}/chat/completions"
            payload = {
                'model': model,
                'messages': [{'role': 'user', 'content': prompt}],
                'max_tokens': max_tokens
            }
            r = requests.post(url, json=payload, timeout=60)
            r.raise_for_status()
            return r.json()['choices'][0]['message']['content']
        else:
            url = endpoint.replace('/v1','').rstrip('/') + '/completion'
            payload = {'prompt': prompt, 'n_predict': max_tokens}
            r = requests.post(url, json=payload, timeout=60)
            r.raise_for_status()
            data = r.json()
            return data.get('content', data.get('choices', [{'text': ''}])[0].get('text', ''))
    except Exception as e:
        return f"Error: {str(e)}"

app = Flask(__name__)

@app.route('/', methods=['GET'])
def root():
    routes = [{"rule": str(r), "methods": sorted(list(r.methods))} for r in app.url_map.iter_rules()]
    return Response(json.dumps({"hello": "rubes", "routes": routes}, indent=2), mimetype='application/json')

@app.route('/chat', methods=['POST'])
def chat():
    try:
        data = request.get_json(force=True)
        user = data.get('message', '')
        if not user:
            return Response('{"error":"Empty message"}', status=400, mimetype='application/json')
        which = classify(user)
        if which not in ROUTER.get('models', {}):
            return Response(f'{{"error":"Model {which} not configured"}}', status=500, mimetype='application/json')
        cfg = ROUTER['models'][which]
        out = call_openai_compat(cfg['endpoint'], cfg['name'], user, 400)
        return Response(out, mimetype='text/plain')
    except Exception as e:
        return Response(f'{{"error":"{str(e)}"}}', status=500, mimetype='application/json')

if __name__ == '__main__':
    print('RUBES Orchestrator starting on http://0.0.0.0:8081')
    app.run('0.0.0.0', 8081, debug=False)
'@
$lines = $orchAppContent -split "`r?`n"
if($lines[0] -match '^\s+'){ $lines[0] = $lines[0] -replace '^\s+','' }
$orchAppContent = $lines -join "`n"
Set-Content -Path $ORCHPY -Encoding UTF8 -Value $orchAppContent

# Write WSGI wrapper (enhanced version that tries enhanced app first)
Write-Info "Writing WSGI wrapper"
$wrapSourceEnhanced = @'
import json
import sys
import os
sys.path.insert(0, os.path.join(os.path.dirname(__file__), 'orchestrator'))
try:
    from enhanced_app import app as rubes
    print("Using enhanced orchestrator with multi-agent system")
except Exception as e:
    print(f"Enhanced app not available ({e}), using basic app")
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
$lines = $wrapSourceEnhanced -split "`r?`n"
if($lines[0] -match '^\s+'){ $lines[0] = $lines[0] -replace '^\s+','' }
$wrapSourceEnhanced = $lines -join "`n"
Set-Content -Path $WRAP -Encoding UTF8 -Value $wrapSourceEnhanced

# Probe backends and select target
Write-Info "Probing model backends (waiting for models to load if needed)..."
$alive = @{}
# Check each backend with retries (models may still be loading)
foreach ($port in @('8001','8002','8003')) {
    Write-Info "  Checking port $port..."
    for ($i = 0; $i -lt 20; $i++) {
        $resp = Invoke-WebRequestSafe "http://127.0.0.1:$port/v1/models"
        if ($resp -eq "LOADING") {
            Write-Info "    Port $port still loading model, waiting..."
            Start-Sleep 5
            continue
        }
        if ($resp) {
            $alive[$port] = $true
            Write-Info "    Port $port is ready"
            break
        }
        Start-Sleep 2
    }
    if (-not $alive[$port]) {
        $alive[$port] = $false
    }
}
$liveList = (($alive.GetEnumerator() | Where-Object { $_.Value } | ForEach-Object { $_.Key } | Sort-Object -Unique) -Join ',')
Write-Info "Backends live: " + ($liveList -replace '^$','none')

# Decide target backend
$target = $null
if (($alive['8001'] -or $alive['8002'] -or $alive['8003'])) {
    $prefOrder = @('8003','8002','8001') | Select-Object -Unique
    foreach($p in $prefOrder){ if($alive[$p]){ $target = $p; break } }
    Write-Info "Selected backend $target"
} else {
    Write-Warn "No backend live"
    Write-Warn "Will use local mock on 8001"
    $target = '8001'
}

# Create/Start mock if needed
if($target -eq '8001' -and (-not $alive['8001'])){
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
    if (Test-Path $VenvPy) {
        & $VenvPy -m pip install --quiet flask | Out-Null
    } else {
        python -m pip install --quiet flask | Out-Null
    }
    if(-not (Test-PortListening 8001)){
        if (Test-Path $VenvPy) {
            $mockPython = $VenvPy
            Start-Process -FilePath $mockPython -ArgumentList @("-u", $MOCK) -WorkingDirectory $ROOT -WindowStyle Normal | Out-Null
        } else {
            Start-Process -FilePath "python" -ArgumentList @("-u", $MOCK) -WorkingDirectory $ROOT -WindowStyle Normal | Out-Null
        }
        Start-Sleep 2
    }
}

# Update router.yaml to chosen endpoint
$endOlds = @(
    'endpoint:\s*"http://localhost:8001/v1"',
    'endpoint:\s*"http://localhost:8002/v1"',
    'endpoint:\s*"http://localhost:8003/v1"'
)
$endNew = "endpoint: `"http://localhost:$target/v1`""
$cfgRaw = Get-Content $CFG -Raw
foreach($pat in $endOlds){ $cfgRaw = [regex]::Replace($cfgRaw,$pat,$endNew) }
Set-Content $CFG -Encoding UTF8 -Value $cfgRaw
Write-Info "Router updated to $endNew"

# Free service port
$bindParts = $Bind.Split(':')
if($bindParts.Count -ne 2){ Write-ErrorMsg "Bind must look like 127.0.0.1:8081"; exit 1 }
[int]$BindPort = $bindParts[1]
Write-Info "Freeing port $BindPort"
$listenerPid = (Get-NetTCPConnection -LocalPort $BindPort -ErrorAction SilentlyContinue).OwningProcess
if($listenerPid){ Stop-Process -Id $listenerPid -Force -ErrorAction SilentlyContinue }

# Enhanced orchestrator will be used automatically via WSGI wrapper

# Start Waitress
Write-Info "Starting Waitress on $Bind"
Write-Info "Using enhanced orchestrator with multi-agent system"
$serveScript = Join-Path $ROOT "serve_waitress.py"
$serveScriptContent = @'
from waitress import serve
import importlib.util
p = r'WRAP_PATH_PLACEHOLDER'
s = importlib.util.spec_from_file_location('wsgi_wrapper', p)
m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
serve(m.application, listen='BIND_PLACEHOLDER')
'@
$serveScriptContent = $serveScriptContent -replace 'WRAP_PATH_PLACEHOLDER', $WRAP
$serveScriptContent = $serveScriptContent -replace 'BIND_PLACEHOLDER', $Bind
Set-Content -Path $serveScript -Encoding UTF8 -Value $serveScriptContent

$listenerPid = (Get-NetTCPConnection -LocalPort $BindPort -ErrorAction SilentlyContinue).OwningProcess
if($listenerPid){ Stop-Process -Id $listenerPid -Force -ErrorAction SilentlyContinue }

if (-not (Test-Path $VenvPy)) {
    Write-ErrorMsg "Python virtual environment not found at $VenvPy. Cannot start Waitress."
    exit 1
}
$waitressPython = $VenvPy
Start-Process -FilePath $waitressPython -ArgumentList @("-u", $serveScript) -WorkingDirectory $ROOT -WindowStyle Normal | Out-Null

# Wait for bind
Write-Info "Waiting for orchestrator to start..."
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

# Scheduled Task
if(-not $NoTask){
    Write-Info "Registering Scheduled Task 'RUBES-Orchestrator'"
    if (-not (Test-Path $VenvPy)) {
        Write-Warn "Python virtual environment not found. Skipping scheduled task."
    } else {
        $Arg = "-u `"$serveScript`""
        $taskPython = $VenvPy
        $Action = New-ScheduledTaskAction -Execute $taskPython -Argument $Arg -WorkingDirectory $ROOT
        $Trigger = New-ScheduledTaskTrigger -AtStartup
        $Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        try{
            Stop-ScheduledTask -TaskName "RUBES-Orchestrator" -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName "RUBES-Orchestrator" -Confirm:$false -ErrorAction SilentlyContinue
            Register-ScheduledTask -TaskName "RUBES-Orchestrator" -Action $Action -Trigger $Trigger -Principal $Principal -Force | Out-Null
            Start-ScheduledTask -TaskName "RUBES-Orchestrator"
            Write-Success "Scheduled Task installed and started"
        } catch {
            Write-Warn "Could not register Scheduled Task: $($_.Exception.Message)"
        }
    }
}

# Comprehensive health checks
Write-Host ""
Write-Info "Running comprehensive health checks..."
Write-Host ""

$healthResults = @()

# Qdrant - use /collections endpoint (healthz may not be available in all versions)
$okQ = $false
for ($i = 0; $i -lt 20; $i++) {
    $qdrantCheck = Invoke-WebRequestSafe "http://localhost:6333/collections"
    if ($qdrantCheck) { $okQ = $true; break }
    Start-Sleep 2
}
$qdrantStatus = if($okQ){"Ready"}else{"Failed"}
$healthResults += [PSCustomObject]@{Service="Qdrant"; Port="6333"; Status=$qdrantStatus}

# Model backends
if ($ModelFormat -eq 'safetensors') {
    if ($hasDolphin) { 
        $ok = [bool](Invoke-WebRequestSafe "http://localhost:8001/v1/models")
        $svcName = 'Dolphin-vLLM-Server'
        $status = if($ok){'Ready'}else{'Failed'}
        $healthResults += [PSCustomObject]@{Service=$svcName; Port="8001"; Status=$status}
    }
    if ($hasMistral) { 
        $ok = [bool](Invoke-WebRequestSafe "http://localhost:8002/v1/models")
        $svcName = 'Mistral-vLLM-Server'
        $status = if($ok){'Ready'}else{'Failed'}
        $healthResults += [PSCustomObject]@{Service=$svcName; Port="8002"; Status=$status}
    }
    if ($hasVenice) { 
        $ok = [bool](Invoke-WebRequestSafe "http://localhost:8003/v1/models")
        $svcName = 'Venice-vLLM-Server'
        $status = if($ok){'Ready'}else{'Failed'}
        $healthResults += [PSCustomObject]@{Service=$svcName; Port="8003"; Status=$status}
    }
} else {
    # For llama.cpp servers, use /v1/models endpoint (OpenAI compatibility)
    if ($hasDolphin) { 
        Write-Info "Checking Dolphin backend (may take time to load model)..."
        $ok = $false
        $loading = $false
        for ($i = 0; $i -lt 30; $i++) {
            $resp = Invoke-WebRequestSafe "http://localhost:8001/v1/models"
            if ($resp -eq "LOADING") {
                $loading = $true
                Start-Sleep 5
                continue
            }
            if ($resp) { $ok = $true; break }
            Start-Sleep 3
        }
        $svcName = 'Dolphin-llamacpp'
        $status = if($ok){'Ready'}elseif($loading){'Loading...'}else{'Failed'}
        $healthResults += [PSCustomObject]@{Service=$svcName; Port="8001"; Status=$status}
    }
    if ($hasMistral) { 
        Write-Info "Checking Mistral backend (may take time to load model)..."
        $ok = $false
        $loading = $false
        for ($i = 0; $i -lt 30; $i++) {
            $resp = Invoke-WebRequestSafe "http://localhost:8002/v1/models"
            if ($resp -eq "LOADING") {
                $loading = $true
                Start-Sleep 5
                continue
            }
            if ($resp) { $ok = $true; break }
            Start-Sleep 3
        }
        $svcName = 'Mistral-llamacpp'
        $status = if($ok){'Ready'}elseif($loading){'Loading...'}else{'Failed'}
        $healthResults += [PSCustomObject]@{Service=$svcName; Port="8002"; Status=$status}
    }
    if ($hasVenice) { 
        Write-Info "Checking Venice backend (may take time to load model)..."
        $ok = $false
        $loading = $false
        for ($i = 0; $i -lt 60; $i++) {
            $resp = Invoke-WebRequestSafe "http://localhost:8003/v1/models"
            if ($resp -eq "LOADING") {
                $loading = $true
                Write-Info "  Venice model still loading (attempt $($i+1)/60)..."
                Start-Sleep 10
                continue
            }
            if ($resp) { 
                $ok = $true
                Write-Success "Venice model loaded and ready!"
                break 
            }
            Start-Sleep 5
        }
        $svcName = 'Venice-llamacpp'
        $status = if($ok){'Ready'}elseif($loading){'Loading...'}else{'Failed'}
        $healthResults += [PSCustomObject]@{Service=$svcName; Port="8003"; Status=$status}
    }
}

# Orchestrator - wait a bit more and retry
Write-Info "Checking orchestrator health..."
Start-Sleep 2
$rootOk = $false
$chatOk = $false
for ($j = 0; $j -lt 15; $j++) {
    if (-not $rootOk) {
        $rootOk = [bool](Invoke-WebRequestSafe "http://$Bind/")
    }
    if (-not $chatOk) {
        $body = '{ "message": "hello from RUBES" }'
        $chatOk = [bool](Invoke-WebRequestSafe "http://$Bind/chat" "POST" $body)
    }
    if ($rootOk -and $chatOk) { break }
    Start-Sleep 2
}
$orchStatus = if($rootOk -and $chatOk){'Ready'}else{'Failed'}
$orchSvcName = 'Orchestrator-Waitress'
$healthResults += [PSCustomObject]@{Service=$orchSvcName; Port=$BindPort; Status=$orchStatus}

# Check new services
Write-Info "Checking new service health..."
$newServices = @(
    @{Name="Python-Runner"; Port="7001"; Endpoint="http://localhost:7001/health"},
    @{Name="Browser-Auto"; Port="7002"; Endpoint="http://localhost:7002/health"},
    @{Name="PDF-Reader"; Port="7003"; Endpoint="http://localhost:7003/health"},
    @{Name="Embedding-Service"; Port="7004"; Endpoint="http://localhost:7004/health"},
    @{Name="RAG-Service"; Port="7005"; Endpoint="http://localhost:7005/health"}
)

foreach ($svc in $newServices) {
    $ok = [bool](Invoke-WebRequestSafe $svc.Endpoint)
    $status = if($ok){'Ready'}else{'Failed'}
    $healthResults += [PSCustomObject]@{Service=$svc.Name; Port=$svc.Port; Status=$status}
}

# Display health summary
$healthResults | Format-Table -AutoSize

# Final summary
Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "                    SETUP COMPLETE                            " -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
Write-Host ""

# Check if orchestrator is running
if($orchStatus -eq 'Ready'){
    Write-Success "RUBES is now running!"
} else {
    Write-Warn "RUBES orchestrator may not be fully ready. Check logs below."
}

Write-Host ""
Write-Info "Service Status:"
Write-Info "  Qdrant: http://localhost:6333/collections"
Write-Info "  Orchestrator: http://$Bind/"
Write-Info "  API Endpoint: http://$Bind/chat"
Write-Info "  Enhanced Features: Multi-agent, RAG, Tools, Memory"
Write-Host ""
Write-Info "Tool Services:"
Write-Info "  Python Runner: http://localhost:7001"
Write-Info "  Browser Automation: http://localhost:7002"
Write-Info "  PDF Reader: http://localhost:7003"
Write-Info "  Embedding Service: http://localhost:7004"
Write-Info "  RAG Service: http://localhost:7005"
Write-Host ""

if(-not $hasDolphin -and -not $hasMistral -and -not $hasVenice){
    Write-Warn "No model weights detected. The system will use a mock backend."
    Write-Info "To add models, place .gguf or .safetensors files in:"
    Write-Info "  - C:\RUBES\models\dolphin\"
    Write-Info "  - C:\RUBES\models\mistral\"
    Write-Info "  - C:\RUBES\models\venice\"
    Write-Host ""
}

Write-Info "Test the orchestrator:"
$testBody = '{"message":"hello"}'
Write-Host "  Invoke-WebRequest -Uri http://$Bind/chat -Method POST -ContentType 'application/json' -Body '$testBody'" -ForegroundColor Gray
Write-Host ""
Write-Info "Logs:"
Write-Info "  Server: $SRVLOG"
Write-Info "  Errors: $ERRLOG"
Write-Host ""
if(-not $NoTask){
    Write-Info "Scheduled Task RUBES-Orchestrator is configured to start on boot"
}
Write-Host ""