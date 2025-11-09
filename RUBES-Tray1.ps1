<# ========= C:\RUBES\RUBES-Tray.ps1 ========= #>
# Disable JIT debugging and prevent pipeline stops
$ErrorActionPreference = 'SilentlyContinue'
$PSDefaultParameterValues['*:ErrorAction'] = 'SilentlyContinue'

# Suppress all error output
$Error.Clear()

# Global exception handler
$null = Register-EngineEvent PowerShell.Exiting -Action {
    # Cleanup on exit
}

Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue

# ---- config ----
$AppDir   = "C:\RUBES"
$Python   = "$AppDir\.venv\Scripts\python.exe"
$Runner   = "$AppDir\run_waitress.py"
$Bind     = "127.0.0.1:8081"
$HostUrl  = "http://127.0.0.1:8081"
$ChatUrl  = "$HostUrl/chat"
$IconIco  = "C:\RUBES\diamond.ico"  # falls back to default if missing
$LogDir   = "$AppDir\logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

# ---- helpers ----
function Test-Listen([int]$port){ 
  try{ 
    $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    return [bool]$conn
  } catch { 
    return $false 
  }
}
function Start-Server{
  try {
    $port=[int]($Bind.Split(':')[1])
    if(Test-Listen $port){ return $true }
    if(!(Test-Path $Python)){ 
      [void][System.Windows.Forms.MessageBox]::Show("Missing $Python", "Error", "OK", "Error")
      return $false 
    }
    if(!(Test-Path $Runner)){ 
      [void][System.Windows.Forms.MessageBox]::Show("Missing $Runner", "Error", "OK", "Error")
      return $false 
    }
    [void](Start-Process -FilePath $Python -ArgumentList @("-u","`"$Runner`"") -WorkingDirectory $AppDir -ErrorAction SilentlyContinue -WindowStyle Hidden)
    for($i=0;$i -lt 20;$i++){ 
      if(Test-Listen $port){ return $true }
      Start-Sleep 1 
    }
    return $false
  } catch {
    return $false
  }
}
function Stop-Server{
  try {
    $port=[int]($Bind.Split(':')[1])
    $processId=(Get-NetTCPConnection -LocalPort $port -ErrorAction SilentlyContinue | Select-Object -First 1).OwningProcess
    if($processId){ 
      Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
    }
  } catch {
    # Ignore errors when stopping
  }
}
function POST-Chat([string]$msg){
  try{
    $body = @{ message=$msg } | ConvertTo-Json -Compress -ErrorAction SilentlyContinue
    if (-not $body) { return "Error: Failed to create request body" }
    
    $response = $null
    try {
      $response = Invoke-RestMethod -Uri $ChatUrl -Method Post -ContentType "application/json" -Body $body -TimeoutSec 30 -ErrorAction SilentlyContinue
    } catch {
      $errorMsg = $_.Exception.Message
      if ($_.Exception.Response) {
        try {
          $stream = $_.Exception.Response.GetResponseStream()
          if ($stream) {
            $reader = New-Object System.IO.StreamReader($stream)
            $responseBody = $reader.ReadToEnd()
            $reader.Close()
            $stream.Close()
            if ($responseBody) { $errorMsg = "Error: $responseBody" }
          }
        } catch {
          # Ignore stream reading errors
        }
      }
      return $errorMsg
    }
    
    if ($response) {
      return $response
    } else {
      return "Error: No response received"
    }
  } catch {
    return "Error: $($_.Exception.Message)"
  }
}

# ---- chat window ----
$form              = New-Object System.Windows.Forms.Form
$form.Text         = "RUBES Chat"
$form.Font         = New-Object System.Drawing.Font("Segoe UI",10)
$form.Size         = New-Object System.Drawing.Size(680,500)
$form.StartPosition= "CenterScreen"

$lbl               = New-Object System.Windows.Forms.Label
$lbl.Text          = "Endpoint: $ChatUrl"
$lbl.AutoSize      = $true
$lbl.Location      = New-Object System.Drawing.Point(10,10)

$log               = New-Object System.Windows.Forms.TextBox
$log.Multiline     = $true
$log.ScrollBars    = "Vertical"
$log.ReadOnly      = $true
$log.Location      = New-Object System.Drawing.Point(10,40)
$log.Size          = New-Object System.Drawing.Size(640,360)

$inputBox          = New-Object System.Windows.Forms.TextBox
$inputBox.Location = New-Object System.Drawing.Point(10,410)
$inputBox.Size     = New-Object System.Drawing.Size(540,28)

$send              = New-Object System.Windows.Forms.Button
$send.Text         = "Send"
$send.Location     = New-Object System.Drawing.Point(560,408)
$send.Size         = New-Object System.Drawing.Size(90,30)

$form.Controls.AddRange(@($lbl,$log,$inputBox,$send))

function Append([string]$t){ 
  try {
    $ts=(Get-Date).ToString("HH:mm:ss")
    [void]$log.AppendText("[$ts] $t`r`n")
  } catch {
    # Ignore append errors
  }
}

$send.Add_Click({
  $action = {
    try {
      $m = $inputBox.Text.Trim()
      if([string]::IsNullOrWhiteSpace($m)){ 
        return 
      }
      
      $inputBox.Enabled = $false
      $send.Enabled = $false
      
      try {
        Append "You: $m"
        
        $r = $null
        try {
          $r = POST-Chat $m
        } catch {
          Append "Error calling API: $($_.Exception.Message)"
          $inputBox.Enabled = $true
          $send.Enabled = $true
          $inputBox.Select()
          return
        }
        
        if($r -is [string]){
          Append "Bot: $r"
        }
        elseif($r -and $r.response){
          Append "Bot: $($r.response)"
        }
        elseif($r -and $r.choices -and $r.choices.Count -gt 0){
          Append ("Bot: " + $r.choices[0].message.content)
        }
        elseif($r){
          try {
            $json = $r | ConvertTo-Json -Depth 6 -ErrorAction SilentlyContinue
            if ($json) {
              Append "Bot: $json"
            } else {
              Append "Bot: [Response received but could not format]"
            }
          } catch {
            Append "Bot: [Response received]"
          }
        }
        else{
          Append "Bot: [No response received]"
        }
      } finally {
        try {
          $inputBox.Clear()
          $inputBox.Enabled = $true
          $send.Enabled = $true
          $inputBox.Select()
        } catch {
          # Ignore UI errors
        }
      }
    } catch {
      try {
        Append "Error: $($_.Exception.Message)"
      } catch {
        # Ignore append errors
      }
      try {
        $inputBox.Enabled = $true
        $send.Enabled = $true
        $inputBox.Select()
      } catch {
        # Ignore UI errors
      }
    }
  }
  try { & $action } catch { }
})

# ---- tray icon ----
$ni = New-Object System.Windows.Forms.NotifyIcon
$ni.Icon = if(Test-Path $IconIco){ [System.Drawing.Icon]::ExtractAssociatedIcon($IconIco) } else { [System.Drawing.SystemIcons]::Information }
$ni.Text = "RUBES"
$ni.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen   = $menu.Items.Add("Open Chat")
$miStart  = $menu.Items.Add("Start Server")
$miStop   = $menu.Items.Add("Stop Server")
$menu.Items.Add("-") | Out-Null
$miTest   = $menu.Items.Add("Test: hello")
$miLogs   = $menu.Items.Add("Open Logs Folder")
$menu.Items.Add("-") | Out-Null
$miExit   = $menu.Items.Add("Exit")

$ni.ContextMenuStrip = $menu

$miOpen.Add_Click({
  $action = {
    try {
      $form.Show()
      $form.WindowState='Normal'
      $form.Activate()
    } catch {
      # Ignore UI errors
    }
  }
  try { & $action } catch { }
})
$miStart.Add_Click({
  $action = {
    $result = $false
    try {
      $result = Start-Server
    } catch {
      $result = $false
    }
    
    if($result){ 
      $ni.BalloonTipTitle="RUBES"
      $ni.BalloonTipText="Server started on $Bind"
      [void]$ni.ShowBalloonTip(2000)
    } else { 
      $ni.BalloonTipTitle="RUBES"
      $ni.BalloonTipText="Failed to start server"
      [void]$ni.ShowBalloonTip(2000)
    }
  }
  try { & $action } catch { }
})

$miStop.Add_Click({
  $action = {
    try {
      Stop-Server
    } catch {
      # Ignore stop errors
    }
    
    try {
      $ni.BalloonTipTitle="RUBES"
      $ni.BalloonTipText="Server stopped"
      [void]$ni.ShowBalloonTip(1500)
    } catch {
      # Ignore balloon tip errors
    }
  }
  try { & $action } catch { }
})

$miTest.Add_Click({
  $action = {
    $r = $null
    try {
      $r = POST-Chat "hello"
    } catch {
      $r = "Error: $($_.Exception.Message)"
    }
    
    try {
      if($r -is [string]){
        $text = if($r.Length -gt 120) { $r.Substring(0,120) } else { $r }
        $ni.BalloonTipTitle="Reply"
        $ni.BalloonTipText=$text
        [void]$ni.ShowBalloonTip(2000)
      }
      elseif($r -and $r.response){
        $text = if($r.response.Length -gt 120) { $r.response.Substring(0,120) } else { $r.response }
        $ni.BalloonTipTitle="Reply"
        $ni.BalloonTipText=$text
        [void]$ni.ShowBalloonTip(2000)
      }
      else{
        $ni.BalloonTipTitle="Reply"
        $ni.BalloonTipText="OK"
        [void]$ni.ShowBalloonTip(1500)
      }
    } catch {
      try {
        $ni.BalloonTipTitle="Error"
        $ni.BalloonTipText="Test failed"
        [void]$ni.ShowBalloonTip(2000)
      } catch {
        # Ignore balloon tip errors
      }
    }
  }
  try { & $action } catch { }
})

$miLogs.Add_Click({
  $action = {
    try {
      [void](Start-Process explorer.exe -ArgumentList $LogDir -ErrorAction SilentlyContinue)
    } catch {
      try {
        [void][System.Windows.Forms.MessageBox]::Show("Error opening logs folder: $($_.Exception.Message)", "Error", "OK", "Error")
      } catch {
        # Ignore message box errors
      }
    }
  }
  try { & $action } catch { }
})

$miExit.Add_Click({
  $action = {
    try {
      $ni.Visible=$false
    } catch {
      # Ignore
    }
    try {
      Stop-Server
    } catch {
      # Ignore
    }
  }
  try { & $action } catch { }
  try {
    [System.Windows.Forms.Application]::Exit()
  } catch {
    exit
  }
})

$ni.Add_MouseDoubleClick({
  $action = {
    try {
      $form.Show()
      $form.WindowState='Normal'
      $form.Activate()
    } catch {
      # Ignore UI errors
    }
  }
  try { & $action } catch { }
})

# ---- health poller ----
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({
  try {
    try {
      $port=[int]($Bind.Split(':')[1])
      if(Test-Listen $port){
        $ni.Text = "RUBES: listening $Bind"
      } else {
        $ni.Text = "RUBES: stopped"
      }
    } catch {
      # Ignore port check errors
    }
  } catch {
    # Ignore all timer errors
  }
})
$timer.Start()

# ---- autostart if not running ----
try {
  $null = Start-Server
  Append "Tray ready. Use the tray icon to control the server."
  $inputBox.Select()
} catch {
  # Ignore startup errors
}

# Suppress unhandled exceptions
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)

[System.Windows.Forms.Application]::EnableVisualStyles()
try {
  [System.Windows.Forms.Application]::Run($form)
} catch {
  # Ignore application run errors
  exit
}
