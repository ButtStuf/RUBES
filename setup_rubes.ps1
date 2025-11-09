# C:\RUBES\setup_rubes.ps1  — v2
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Info($m){ Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Warn($m){ Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Err ($m){ Write-Host "[ERR ] $m" -ForegroundColor Red }

# Paths
$ROOT='C:\RUBES'
$MODELS=Join-Path $ROOT 'models'
$MDolphin=Join-Path $MODELS 'dolphin'
$MMistral=Join-Path $MODELS 'mistral'
$MVenice =Join-Path $MODELS 'venice'
$Prompts =Join-Path $ROOT 'prompts'
$Configs =Join-Path $ROOT 'configs'
$ComposeD=Join-Path $ROOT 'compose'
$ComposeF=Join-Path $ComposeD 'docker-compose.core.yml'
$OrchD   =Join-Path $ROOT 'orchestrator'
$DataQ   =Join-Path $ROOT 'data\qdrant'

# Dirs
Info "Creating directories"
New-Item -ItemType Directory -Force -Path $MODELS,$MDolphin,$MMistral,$MVenice,$Prompts,$Configs,$ComposeD,$OrchD,$DataQ | Out-Null

# Helpers
function New-IfMissing([string]$path,[string]$content){
  if(-not (Test-Path $path)){ $content | Set-Content -Path $path -Encoding UTF8; Info "Created $path" } else { Info "Exists  $path" }
}
function Has-Weights([string]$dir){
  if(-not (Test-Path $dir)){ return $false }
  $any = Get-ChildItem -Path $dir -Recurse -File -Include *.safetensors,*.bin,*.gguf -ErrorAction SilentlyContinue | Select-Object -First 1
  return [bool]$any
}

# Config + prompts
$routerYaml = @"
rules:
  - if: "tokens < 1200 and not needs_tools"
    model: dolphin
  - if: "needs_tools or code_present or citations_needed"
    model: mistral
  - if: "is_planning or is_critique"
