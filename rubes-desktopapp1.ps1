<# ===========================================================
 C:\RUBES\RUBES-DesktopApp.ps1
 One-click Windows 11 desktop launcher + chat UI for RUBES
=========================================================== #>

[CmdletBinding()]
param(
  [string]$Bind = '127.0.0.1:8081',     # where the local server listens
  [string]$Backend = 'auto'             # 'auto' | '8003' | '8001'
)

# Prevent pipeline stops - use Continue instead of Stop
$ErrorActionPreference = 'Continue'
$PSDefaultParameterValues['*:ErrorAction'] = 'SilentlyContinue'

function Info($m){ Write-Host "[INFO] $m" -ForegroundColor Cyan }
function Warn($m){ Write-Host "[WARN] $m" -ForegroundColor Yellow }
function Err ($m){ Write-Host "[ERR ] $m" -ForegroundColor Red }

function Test-Listen([int]$port){
  try { 
    $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    return [bool]$conn
  } catch { 
    return $false 
  }
}

function Try-POST($url,$json){
  $maxRetries = 3
  $retryDelay = 1.0
  
  for ($attempt = 0; $attempt -lt $maxRetries; $attempt++) {
    try {
      $response = Invoke-RestMethod -Uri $url -Method Post -ContentType "application/json" -Body $json -TimeoutSec 60 -ErrorAction Stop
      return $response
    } catch {
      $errorMsg = $_.Exception.Message
      $shouldRetry = $false
      
      # Check if error is retryable
      if ($_.Exception.Response) {
        $statusCode = [int]$_.Exception.Response.StatusCode
        if ($statusCode -eq 429 -or $statusCode -eq 503 -or $statusCode -eq 502 -or $statusCode -eq 504) {
          $shouldRetry = $true
        }
        
        try {
          $stream = $_.Exception.Response.GetResponseStream()
          if ($stream) {
            $reader = New-Object System.IO.StreamReader($stream)
            $responseBody = $reader.ReadToEnd()
            $reader.Close()
            $stream.Close()
            if ($responseBody) { 
              try {
                $errorData = $responseBody | ConvertFrom-Json
                if ($errorData.error) { $errorMsg = $errorData.error }
              } catch {
                $errorMsg = "Error: $responseBody"
              }
            }
          }
        } catch {
          # Ignore stream reading errors
        }
      }
      
      # Check for network/connection errors
      $errorLower = $errorMsg.ToLower()
      if ($errorLower -match "timeout|connection|network|unreachable") {
        $shouldRetry = $true
      }
      
      # Retry if appropriate
      if ($shouldRetry -and $attempt -lt $maxRetries - 1) {
        $delay = $retryDelay * [Math]::Pow(2, $attempt)  # Exponential backoff
        Start-Sleep -Seconds $delay
        continue
      }
      
      return @{error = $errorMsg}
    }
  }
  
  return @{error = "Request failed after $maxRetries attempts"}
}

function Try-POST-Stream($url, $json, $onChunk){
  try {
    $request = [System.Net.HttpWebRequest]::Create($url)
    $request.Method = "POST"
    $request.ContentType = "application/json"
    $request.Timeout = 120000
    
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $request.ContentLength = $bodyBytes.Length
    
    $requestStream = $request.GetRequestStream()
    $requestStream.Write($bodyBytes, 0, $bodyBytes.Length)
    $requestStream.Close()
    
    $response = $request.GetResponse()
    $stream = $response.GetResponseStream()
    $reader = New-Object System.IO.StreamReader($stream)
    
    $buffer = New-Object System.Text.StringBuilder
    while (-not $reader.EndOfStream) {
      $line = $reader.ReadLine()
      if ($line -match "^data: (.+)$") {
        $dataStr = $matches[1]
        if ($dataStr -eq "[DONE]") {
          break
        }
        try {
          $data = $dataStr | ConvertFrom-Json
          if ($data.chunk) {
            & $onChunk $data.chunk
          }
          if ($data.done) {
            return $data
          }
        } catch {
          # Ignore JSON parse errors
        }
      }
    }
    
    $reader.Close()
    $stream.Close()
    $response.Close()
    
    return $null
  } catch {
    return @{error = $_.Exception.Message}
  }
}

function Try-GET($url){
  try {
    $response = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 30 -ErrorAction Stop
    return $response
  } catch {
    return $null
  }
}

function Save-Conversation($convId, $messages){
  try {
    $data = @{
      conversation_id = $convId
      messages = $messages
      saved_at = (Get-Date).ToString("o")
    }
    $data | ConvertTo-Json -Depth 10 | Set-Content -Path $CurrentConversationFile -Encoding UTF8
    return $true
  } catch {
    return $false
  }
}

function Load-Conversation{
  try {
    if (Test-Path $CurrentConversationFile) {
      $data = Get-Content -Path $CurrentConversationFile -Raw -Encoding UTF8 | ConvertFrom-Json
      return $data
    }
    return $null
  } catch {
    return $null
  }
}

function Load-ConversationHistory{
  try {
    if (Test-Path $ConversationsFile) {
      $data = Get-Content -Path $ConversationsFile -Raw -Encoding UTF8 | ConvertFrom-Json
      return $data
    }
    return @()
  } catch {
    return @()
  }
}

function Save-ConversationHistory($conversations){
  try {
    $conversations | ConvertTo-Json -Depth 10 | Set-Content -Path $ConversationsFile -Encoding UTF8
    return $true
  } catch {
    return $false
  }
}

# ===== Paths =====
$AppDir = "C:\RUBES"
$VenvPy = Join-Path $AppDir ".venv\Scripts\python.exe"
$WrapPy = Join-Path $AppDir "wsgi_wrapper.py"
$Runner = Join-Path $AppDir "run_waitress.py"
$Cfg    = Join-Path $AppDir "configs\router.yaml"
$Desktop = [Environment]::GetFolderPath('Desktop')
$Shortcut = Join-Path $Desktop "RUBES Chat.lnk"

# Conversation storage
$AppDataDir = Join-Path $env:APPDATA "RUBES"
$ConversationsFile = Join-Path $AppDataDir "conversations.json"
$CurrentConversationFile = Join-Path $AppDataDir "current_conversation.json"
if (-not (Test-Path $AppDataDir)) { New-Item -ItemType Directory -Force -Path $AppDataDir | Out-Null }

# ===== Sanity =====
if(!(Test-Path $AppDir)){ Err "Missing $AppDir"; exit 1 }
if(!(Test-Path $VenvPy)){ Err "Missing $VenvPy"; exit 1 }
if(!(Test-Path $WrapPy)){
  # minimal wrapper that exposes "/" and delegates to orchestrator.app
  @'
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
'@ | Set-Content -Path $WrapPy -Encoding UTF8 -NoNewline
}

# ===== Ensure a clean Python runner that avoids quoting problems =====
@"
from waitress import serve
import importlib.util, sys

WRAP = r"$WrapPy"
spec = importlib.util.spec_from_file_location("wsgi_wrapper", WRAP)
mod  = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

serve(mod.application, listen="$Bind")
"@ | Set-Content -Path $Runner -Encoding UTF8 -NoNewline

# ===== Optional: choose backend and patch router.yaml =====
if(Test-Path $Cfg){
  $target = $null
  if($Backend -eq '8003'){
    $target = '8003'
  } elseif($Backend -eq '8001'){
    $target = '8001'
  } else {
    # auto: prefer 8003 if reachable, else 8001
    $ok8003 = $false
    try { $null = Invoke-WebRequest "http://127.0.0.1:8003/v1/models" -UseBasicParsing -TimeoutSec 3; $ok8003=$true } catch { }
    $target = $(if($ok8003){'8003'} else {'8001'})
  }
  (Get-Content $Cfg -Raw) -replace 'endpoint:\s*"http://localhost:\d+/v1"',"endpoint: `"http://localhost:$target/v1`"" |
    Set-Content $Cfg -Encoding UTF8
}

# ===== Start local server on 8081 if not already =====
$bindPort = [int]($Bind.Split(':')[1])
$serverProc = $null
if(-not (Test-Listen $bindPort)){
  try {
    Info "Starting local server on $Bind"
    $serverProc = Start-Process -FilePath $VenvPy -ArgumentList @("-u","`"$Runner`"") -WorkingDirectory $AppDir -PassThru -ErrorAction Stop
    Start-Sleep 2
    # wait up to 20s for bind
    $ok=$false
    for($i=0;$i -lt 20;$i++){ 
      if(Test-Listen $bindPort){ 
        $ok=$true
        break 
      }
      Start-Sleep 1 
    }
    if(-not $ok){ 
      Warn "Server may still be starting. You can use 'Start Server' button if needed."
    } else {
      Info "Server is ready on $Bind"
    }
  } catch {
    Warn "Could not auto-start server: $($_.Exception.Message)"
    Warn "Use 'Start Server' button to start manually"
  }
}

# ===== Build simple chat UI (WinForms) =====
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$form              = New-Object System.Windows.Forms.Form
$form.Text         = "RUBES Chat"
$form.Font         = New-Object System.Drawing.Font("Segoe UI",10)
$form.Size         = New-Object System.Drawing.Size(900,600)
$form.StartPosition= "CenterScreen"

$lblStatus         = New-Object System.Windows.Forms.Label
$lblStatus.Text    = "Status: ready  •  Endpoint: http://$Bind/chat"
$lblStatus.AutoSize= $true
$lblStatus.Location= New-Object System.Drawing.Point(12,10)

# Conversation list panel
$pnlHistory        = New-Object System.Windows.Forms.Panel
$pnlHistory.Location = New-Object System.Drawing.Point(12,40)
$pnlHistory.Size   = New-Object System.Drawing.Size(180,360)
$pnlHistory.BorderStyle = "FixedSingle"
$pnlHistory.BackColor = [System.Drawing.Color]::LightGray

$lblHistory        = New-Object System.Windows.Forms.Label
$lblHistory.Text   = "Conversations"
$lblHistory.Location = New-Object System.Drawing.Point(5,5)
$lblHistory.Size   = New-Object System.Drawing.Size(170,20)
$lblHistory.Font   = New-Object System.Drawing.Font("Segoe UI",9,[System.Drawing.FontStyle]::Bold)

$lstConversations  = New-Object System.Windows.Forms.ListBox
$lstConversations.Location = New-Object System.Drawing.Point(5,25)
$lstConversations.Size   = New-Object System.Drawing.Size(170,300)
$lstConversations.Font   = New-Object System.Drawing.Font("Segoe UI",8)

$btnNewConv        = New-Object System.Windows.Forms.Button
$btnNewConv.Text   = "New"
$btnNewConv.Location = New-Object System.Drawing.Point(5,330)
$btnNewConv.Size   = New-Object System.Drawing.Size(80,25)

$btnRefreshConv    = New-Object System.Windows.Forms.Button
$btnRefreshConv.Text = "Refresh"
$btnRefreshConv.Location = New-Object System.Drawing.Point(90,330)
$btnRefreshConv.Size   = New-Object System.Drawing.Size(80,25)

$pnlHistory.Controls.AddRange(@($lblHistory,$lstConversations,$btnNewConv,$btnRefreshConv))

# Main chat log
$txtLog            = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline  = $true
$txtLog.ScrollBars = "Vertical"
$txtLog.ReadOnly   = $true
$txtLog.Location   = New-Object System.Drawing.Point(200,40)
$txtLog.Size       = New-Object System.Drawing.Size(680,360)

$txtInput          = New-Object System.Windows.Forms.TextBox
$txtInput.Multiline= $false
$txtInput.Location = New-Object System.Drawing.Point(200,410)
$txtInput.Size     = New-Object System.Drawing.Size(560,32)

$btnSend           = New-Object System.Windows.Forms.Button
$btnSend.Text      = "Send"
$btnSend.Location  = New-Object System.Drawing.Point(768,408)
$btnSend.Size      = New-Object System.Drawing.Size(112,34)

$btnStart          = New-Object System.Windows.Forms.Button
$btnStart.Text     = "Start Server"
$btnStart.Location = New-Object System.Drawing.Point(200,450)
$btnStart.Size     = New-Object System.Drawing.Size(120,32)

$btnStop           = New-Object System.Windows.Forms.Button
$btnStop.Text      = "Stop Server"
$btnStop.Location  = New-Object System.Drawing.Point(328,450)
$btnStop.Size      = New-Object System.Drawing.Size(120,32)

# Current conversation ID
$script:currentConversationId = $null

$form.Controls.AddRange(@($lblStatus,$pnlHistory,$txtLog,$txtInput,$btnSend,$btnStart,$btnStop))

function Append-Log([string]$text){
  try {
    $ts = (Get-Date).ToString("HH:mm:ss")
    [void]$txtLog.AppendText("[$ts] $text`r`n")
  } catch {
    # Ignore append errors
  }
}

# Load last conversation
function Load-LastConversation{
  try {
    $saved = Load-Conversation
    if ($saved -and $saved.messages) {
      $script:currentConversationId = $saved.conversation_id
      Append-Log "Loaded previous conversation ($($saved.messages.Count) messages)"
      foreach ($msg in $saved.messages) {
        $role = if ($msg.role -eq "user") { "You" } else { "Bot" }
        $ts = if ($msg.timestamp) { 
          try { [DateTime]::Parse($msg.timestamp).ToString("HH:mm:ss") } catch { "" }
        } else { "" }
        if ($ts) {
          Append-Log "[$ts] $role`: $($msg.content)"
        } else {
          Append-Log "$role`: $($msg.content)"
        }
      }
      Append-Log "---"
      return $true
    }
  } catch {
    # Ignore load errors
  }
  return $false
}

# Refresh conversation list
function Refresh-ConversationList{
  try {
    $lstConversations.Items.Clear()
    $convs = Try-GET "http://$Bind/conversations?limit=20"
    if ($convs -and $convs.conversations) {
      foreach ($conv in $convs.conversations) {
        $preview = if ($conv.last_user_message) {
          if ($conv.last_user_message.Length -gt 40) {
            $conv.last_user_message.Substring(0, 37) + "..."
          } else {
            $conv.last_user_message
          }
        } else {
          "New conversation"
        }
        $date = if ($conv.updated_at) {
          try {
            [DateTime]::Parse($conv.updated_at).ToString("MM/dd HH:mm")
          } catch {
            $conv.updated_at
          }
        } else {
          ""
        }
        $lstConversations.Items.Add("$date - $preview") | Out-Null
        $lstConversations.Tag = $convs.conversations
      }
    }
  } catch {
    # Ignore refresh errors
  }
}

# New conversation handler
$btnNewConv.Add_Click({
  $action = {
    try {
      $script:currentConversationId = $null
      $txtLog.Clear()
      Append-Log "Started new conversation"
      Save-Conversation $null @()
    } catch {
      # Ignore errors
    }
  }
  try { & $action } catch { }
})

# Refresh conversations handler
$btnRefreshConv.Add_Click({
  $action = {
    try {
      Refresh-ConversationList
    } catch {
      # Ignore errors
    }
  }
  try { & $action } catch { }
})

# Load conversation when selected
$lstConversations.Add_SelectedIndexChanged({
  $action = {
    try {
      if ($lstConversations.SelectedIndex -ge 0 -and $lstConversations.Tag) {
        $convs = $lstConversations.Tag
        $selectedConv = $convs[$lstConversations.SelectedIndex]
        if ($selectedConv -and $selectedConv.id) {
          $convData = Try-GET "http://$Bind/conversations/$($selectedConv.id)"
          if ($convData -and $convData.messages) {
            $script:currentConversationId = $selectedConv.id
            $txtLog.Clear()
            Append-Log "Loaded conversation: $($selectedConv.id)"
            foreach ($msg in $convData.messages) {
              $role = if ($msg.role -eq "user") { "You" } else { "Bot" }
              $ts = if ($msg.timestamp) {
                try { [DateTime]::Parse($msg.timestamp).ToString("HH:mm:ss") } catch { "" }
              } else { "" }
              if ($ts) {
                Append-Log "[$ts] $role`: $($msg.content)"
              } else {
                Append-Log "$role`: $($msg.content)"
              }
            }
            Append-Log "---"
            Save-Conversation $selectedConv.id $convData.messages
          }
        }
      }
    } catch {
      Append-Log "Error loading conversation: $($_.Exception.Message)"
    }
  }
  try { & $action } catch { }
})

# initial status
Append-Log "Chat UI ready. Type a message and press Send."
if (-not (Load-LastConversation)) {
  Append-Log "Starting new conversation"
}
Refresh-ConversationList

# Send handler - properly handles enhanced orchestrator response format
$btnSend.Add_Click({
  $action = {
    try {
      $msg = $txtInput.Text.Trim()
      if([string]::IsNullOrWhiteSpace($msg)){ return }
      
      $txtInput.Enabled = $false
      $btnSend.Enabled = $false
      
      try {
        Append-Log "You: $msg"
        
        # Include conversation ID if we have one
        $payload = @{ message = $msg }
        if ($script:currentConversationId) {
          $payload.conversation_id = $script:currentConversationId
        }
        $payloadJson = $payload | ConvertTo-Json -Compress -ErrorAction SilentlyContinue
        if (-not $payloadJson) {
          Append-Log "Error: Failed to create request"
          return
        }
        
        # Check if streaming is available (try streaming first)
        $useStreaming = $true
        $streamingResponse = ""
        
        if ($useStreaming) {
          try {
            $streamPayload = $payload.Clone()
            $streamPayload.stream = $true
            $streamPayloadJson = $streamPayload | ConvertTo-Json -Compress -ErrorAction SilentlyContinue
            
            $chunkHandler = {
              param($chunk)
              $script:streamingResponse += $chunk
              # Update last line with accumulated response
              $lines = $txtLog.Lines
              if ($lines.Count -gt 0 -and $lines[-1] -match "^Bot:") {
                $txtLog.Select($txtLog.TextLength - $lines[-1].Length, $lines[-1].Length)
                $txtLog.SelectedText = "Bot: $script:streamingResponse"
              } else {
                Append-Log "Bot: $script:streamingResponse"
              }
              [System.Windows.Forms.Application]::DoEvents()
            }
            
            $resp = Try-POST-Stream "http://$Bind/chat/stream" $streamPayloadJson $chunkHandler
            
            if ($resp -and $resp.done) {
              if ($resp.response) {
                $script:streamingResponse = $resp.response
              }
              if ($resp.conversation_id) {
                $script:currentConversationId = $resp.conversation_id
              }
            } elseif ($resp -and $resp.error) {
              Append-Log "Streaming error: $($resp.error)"
              $useStreaming = $false
            } else {
              # Streaming completed
              if ($script:streamingResponse) {
                # Final update
                $lines = $txtLog.Lines
                if ($lines.Count -gt 0 -and $lines[-1] -match "^Bot:") {
                  $txtLog.Select($txtLog.TextLength - $lines[-1].Length, $lines[-1].Length)
                  $txtLog.SelectedText = "Bot: $script:streamingResponse"
                }
              }
            }
          } catch {
            Append-Log "Streaming failed, falling back to regular mode: $($_.Exception.Message)"
            $useStreaming = $false
          }
        }
        
        # Fallback to non-streaming if streaming failed
        if (-not $useStreaming -or -not $script:streamingResponse) {
          $resp = $null
          try {
            $resp = Try-POST "http://$Bind/chat" $payloadJson
          } catch {
            Append-Log "Error calling API: $($_.Exception.Message)"
            return
          }
          
          # Save conversation ID from response
          if ($resp -and $resp.conversation_id) {
            $script:currentConversationId = $resp.conversation_id
          }
          
          if ($resp -and $resp.error) {
            Append-Log "Error: $($resp.error)"
          }
          elseif($resp -and $resp.response){
            # Enhanced orchestrator format (preferred)
            Append-Log "Bot: $($resp.response)"
            if ($resp.metadata) {
              $meta = $resp.metadata
              if ($meta.tool_results_count -gt 0 -or $meta.rag_context_count -gt 0) {
                Append-Log "[Used tools: $($meta.tool_results_count), RAG sources: $($meta.rag_context_count)]"
              }
            }
          }
        } else {
          # Streaming succeeded - show metadata if available
          if ($resp -and $resp.metadata) {
            $meta = $resp.metadata
            if ($meta.tool_results_count -gt 0 -or $meta.rag_context_count -gt 0) {
              Append-Log "[Used tools: $($meta.tool_results_count), RAG sources: $($meta.rag_context_count)]"
            }
          }
        }
        
        # Handle non-streaming fallback responses
        if (-not $useStreaming -or -not $script:streamingResponse) {
          if ($resp -is [string]){
            Append-Log "Bot: $resp"
          }
          elseif($resp -and $resp.choices -and $resp.choices.Count -gt 0){
            # OpenAI-style fallback
            $content = $resp.choices[0].message.content
            Append-Log "Bot: $content"
          }
          elseif($resp -and -not $resp.response -and -not $resp.error){
            try {
              $json = $resp | ConvertTo-Json -Depth 6 -ErrorAction SilentlyContinue
              if ($json) {
                Append-Log "Bot: $json"
              } else {
                Append-Log "Bot: [Response received but could not format]"
              }
            } catch {
              Append-Log "Bot: [Response received]"
            }
          }
          elseif(-not $resp -or (-not $resp.response -and -not $resp.error)){
            Append-Log "Bot: [No response received]"
          }
        }
        
        # Auto-save conversation
        if ($script:currentConversationId) {
          try {
            $convData = Try-GET "http://$Bind/conversations/$script:currentConversationId"
            if ($convData -and $convData.messages) {
              Save-Conversation $script:currentConversationId $convData.messages
              Refresh-ConversationList
            }
          } catch {
            # Ignore save errors
          }
        }
      } finally {
        try {
          $txtInput.Enabled = $true
          $btnSend.Enabled = $true
          $txtInput.Select()
          $txtInput.Clear()
        } catch {
          # Ignore UI errors
        }
      }
    } catch {
      try {
        Append-Log "Error: $($_.Exception.Message)"
      } catch {
        # Ignore append errors
      }
      try {
        $txtInput.Enabled = $true
        $btnSend.Enabled = $true
        $txtInput.Select()
      } catch {
        # Ignore UI errors
      }
    }
  }
  try { & $action } catch { }
})

# Start Server button
$btnStart.Add_Click({
  $action = {
    try {
      if(Test-Listen $bindPort){ 
        Append-Log "Server already listening on $Bind"
        return 
      }
      
      try {
        $script:serverProc = Start-Process -FilePath $VenvPy -ArgumentList @("-u","`"$Runner`"") -WorkingDirectory $AppDir -PassThru -ErrorAction Stop
        Start-Sleep 2
        $ok=$false
        for($i=0;$i -lt 20;$i++){ 
          if(Test-Listen $bindPort){ 
            $ok=$true
            break 
          }
          Start-Sleep 1 
        }
        if($ok){ 
          Append-Log "Server started on $Bind"
          $lblStatus.Text = "Status: running  •  Endpoint: http://$Bind/chat"
        } else { 
          Append-Log "Server failed to start - check if port is available"
        }
      } catch {
        Append-Log ("Start error: " + $_.Exception.Message)
      }
    } catch {
      Append-Log ("Error: " + $_.Exception.Message)
    }
  }
  try { & $action } catch { }
})

# Stop Server button
$btnStop.Add_Click({
  $action = {
    try {
      try {
        $listenerPid = (Get-NetTCPConnection -LocalPort $bindPort -ErrorAction SilentlyContinue | Select-Object -First 1).OwningProcess
        if($listenerPid){ 
          Stop-Process -Id $listenerPid -Force -ErrorAction SilentlyContinue
          Append-Log "Server on $Bind stopped"
          $lblStatus.Text = "Status: stopped  •  Endpoint: http://$Bind/chat"
        }
      } catch {
        # Ignore process errors
      }
      
      try {
        if($script:serverProc -and !$script:serverProc.HasExited){ 
          $script:serverProc.Kill() | Out-Null
        }
      } catch {
        # Ignore kill errors
      }
    } catch {
      Append-Log ("Stop error: " + $_.Exception.Message)
    }
  }
  try { & $action } catch { }
})

# On close, do not kill the server unless the user stopped it
$form.Add_FormClosed({
  $action = {
    # no-op; leave server running unless user pressed Stop
    try {
      # Cleanup if needed
    } catch {
      # Ignore cleanup errors
    }
  }
  try { & $action } catch { }
})

# ===== Create Desktop shortcut =====
try{
  $WshShell = New-Object -ComObject WScript.Shell
  $lnk = $WshShell.CreateShortcut($Shortcut)
  $lnk.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
  $lnk.Arguments  = "-ExecutionPolicy Bypass -File `"$($MyInvocation.MyCommand.Path)`""
  $lnk.WorkingDirectory = $AppDir
  $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,43"
  $lnk.Save()
  Info "Desktop shortcut created: $Shortcut"
} catch {
  Warn "Could not create desktop shortcut: $($_.Exception.Message)"
}

# ===== Launch UI =====
# Suppress unhandled exceptions
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)

try {
  [System.Windows.Forms.Application]::EnableVisualStyles()
  [void]$form.ShowDialog()
} catch {
  Err "Error launching UI: $($_.Exception.Message)"
  exit 1
}
