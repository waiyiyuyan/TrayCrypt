# ==============================================================================
# 托盘框架 + 双向密钥管理 + 全自动 AES-RSA 混合长文本双向静默拦截
# ==============================================================================

# 自动清理遗留的老后台进程
Get-Process -Name "pwsh" | Where-Object { $_.Id -ne $PID -and $_.MainWindowTitle -eq "" } | Stop-Process -Force -ErrorAction SilentlyContinue

# 1. 启动瞬间：隐藏自己的 PowerShell 命令行黑框
$WindowCode = '[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);'
$ShowWindow = Add-Type -MemberDefinition $WindowCode -Name "Win32ShowWindow" -Namespace "Win32" -PassThru
$Process = Get-Process -Id $PID
$ShowWindow::ShowWindow($Process.MainWindowHandle, 0)

# 2. 引入必要的 .NET 库
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

# 3. 配置文件路径
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$KeyPath = Join-Path $ScriptDir "keys.xml"
$FriendKeyPath = Join-Path $ScriptDir "friend_public_key.txt"

# 辅助函数：快速更新悬浮文本日志（限制 63 字符内，防止 Windows 限制报错）
function Update-TrayLog ($status, $log) {
    $TimeStr = Get-Date -Format "HH:mm:ss"
    $FullText = "[$TimeStr] $status`n$log"
    if ($FullText.Length -gt 63) {
        $FullText = $FullText.Substring(0, 60) + "..."
    }
    $global:trayIcon.Text = $FullText
}

# 4. 初始化/加载 自身的 RSA 密钥对
$global:rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)
if (Test-Path $KeyPath) {
    $KeyXml = Get-Content $KeyPath -Raw
    $global:rsa.FromXmlString($KeyXml)
} else {
    $KeyXml = $global:rsa.ToXmlString($true) 
    Set-Content -Path $KeyPath -Value $KeyXml
}

$PublicKeyXml = $global:rsa.ToXmlString($false) 
$PublicKeyBytes = [System.Text.Encoding]::UTF8.GetBytes($PublicKeyXml)
$global:MyPublicKeyString = [Convert]::ToBase64String($PublicKeyBytes)

# 5. 加载/准备 好友的公钥
$global:friendRsa = $null
function Load-FriendKey {
    if (Test-Path $FriendKeyPath) {
        try {
            $Base64Str = (Get-Content $FriendKeyPath -Raw).Trim()
            $XmlBytes = [Convert]::FromBase64String($Base64Str)
            $XmlStr = [System.Text.Encoding]::UTF8.GetString($XmlBytes)
            $global:friendRsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
            $global:friendRsa.FromXmlString($XmlStr)
        } catch { $global:friendRsa = $null }
    }
}
Load-FriendKey

# 6. 全局状态变量与剪贴板防死循环变量
$global:isEncryptMode = $false
$global:lastClipboardText = ""
$global:lastEncryptedData = "" # 专属防重加密密文快照

# 7. 创建托盘图标对象
$global:trayIcon = New-Object System.Windows.Forms.NotifyIcon
$global:trayIcon.Visible = $true
$global:trayIcon.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon("C:\Windows\System32\shell32.dll")
Update-TrayLog "已暂停" "等待操作..."

# 8. 创建右键菜单
$contextMenu = New-Object System.Windows.Forms.ContextMenuStrip

$menuToggle = New-Object System.Windows.Forms.ToolStripMenuItem
$menuToggle.Text = "开启加密模式"
$menuToggle.Add_Click({
    if ($null -eq $global:friendRsa) {
        Update-TrayLog "拦截" "未导入好友公钥，拒绝开启"
        return
    }
    $global:isEncryptMode = !$global:isEncryptMode
    if ($global:isEncryptMode) {
        $menuToggle.Text = "暂停加密模式 (已开启)"
        $global:lastClipboardText = [System.Windows.Forms.Clipboard]::GetText()
        Update-TrayLog "加密中" "复制明文将全自动拦截"
    } else {
        $menuToggle.Text = "开启加密模式"
        Update-TrayLog "已暂停" "处于静默解密状态"
    }
})

$menuCopyKey = New-Object System.Windows.Forms.ToolStripMenuItem
$menuCopyKey.Text = "复制我的公钥 (发给好友)"
$menuCopyKey.Add_Click({
    [System.Windows.Forms.Clipboard]::SetText($global:MyPublicKeyString)
    Update-TrayLog "公钥" "我的公钥已复制到剪贴板"
})

$menuImportKey = New-Object System.Windows.Forms.ToolStripMenuItem
$menuImportKey.Text = "导入好友公钥"
$menuImportKey.Add_Click({
    $InputStr = [Microsoft.VisualBasic.Interaction]::InputBox("请在下方粘贴好友发给你的公钥文本（Base64格式）:", "导入好友公钥", "")
    if (![string]::IsNullOrWhiteSpace($InputStr)) {
        Set-Content -Path $FriendKeyPath -Value $InputStr.Trim()
        Load-FriendKey
        if ($null -ne $global:friendRsa) {
            Update-TrayLog "成功" "好友公钥已加载，随时可加密"
        } else {
            Update-TrayLog "失败" "公钥Base64格式解析有误"
        }
    }
})

$menuExit = New-Object System.Windows.Forms.ToolStripMenuItem
$menuExit.Text = "退出"
$menuExit.Add_Click({
    $global:trayIcon.Visible = $false
    [System.Windows.Forms.Application]::Exit()
    exit
})

$contextMenu.Items.Add($menuToggle) | Out-Null
$contextMenu.Items.Add($menuCopyKey) | Out-Null
$contextMenu.Items.Add($menuImportKey) | Out-Null
$contextMenu.Items.Add($menuExit) | Out-Null
$global:trayIcon.ContextMenuStrip = $contextMenu

# ==============================================================================
# 9. 核心剪贴板自动化监听器 (AES-RSA 混合双向静默加解密 - 悬浮日志整合版)
# ==============================================================================
$clipTimer = New-Object System.Windows.Forms.Timer
$clipTimer.Interval = 300 
$clipTimer.Add_Tick({
    if ([System.Windows.Forms.Clipboard]::ContainsText()) {
        $currentText = [System.Windows.Forms.Clipboard]::GetText().Trim()
        
        # 【解密流最高优先】：只要是密文，且这串密文不是我们上一次解密出来的明文
        if ($currentText.StartsWith("[ENC]:")) {
            if ($currentText -ne $global:lastEncryptedData) {
                try {
                    $PureBase64 = $currentText.Substring(6)
                    $TotalBytes = [Convert]::FromBase64String($PureBase64)
                    
                    # 1. 拆包
                    $EncryptedKey = New-Object byte[] 256
                    [Array]::Copy($TotalBytes, 0, $EncryptedKey, 0, 256)
                    
                    $CipherBytes = New-Object byte[] ($TotalBytes.Length - 256)
                    [Array]::Copy($TotalBytes, 256, $CipherBytes, 0, $CipherBytes.Length)
                    
                    # 2. RSA 解出 AES 密钥信息
                    $AesRawRaw = $global:rsa.Decrypt($EncryptedKey, $true)
                    
                    $AesKey = New-Object byte[] 32
                    $AesIV = New-Object byte[] 16
                    [Array]::Copy($AesRawRaw, 0, $AesKey, 0, 32)
                    [Array]::Copy($AesRawRaw, 32, $AesIV, 0, 16)
                    
                    # 3. AES 解密超长文本
                    $AesManaged = New-Object System.Security.Cryptography.AesManaged
                    $AesManaged.Key = $AesKey
                    $AesManaged.IV = $AesIV
                    $Decryptor = $AesManaged.CreateDecryptor()
                    
                    $PlainBytes = $Decryptor.TransformFinalBlock($CipherBytes, 0, $CipherBytes.Length)
                    $PlainStr = [System.Text.Encoding]::UTF8.GetString($PlainBytes)
                    
                    # 释放资源
                    $AesManaged.Dispose()
                    
                    # 记录状态：把当前密文记录下来防止重解；明文记下来防止被加密流误抓
                    $global:lastEncryptedData = $currentText
                    $global:lastClipboardText = $PlainStr
                    
                    # 悄悄写回剪贴板
                    [System.Windows.Forms.Clipboard]::SetText($global:lastClipboardText)
                    
                    # 悬浮日志提示
                    Update-TrayLog "解密成功" "密文已还原为明文大白话"
                } catch { 
                    # 解密失败静默放行
                }
            }
        }
        # 【加密流】：内容真正改变，且处于加密模式，且不属于被动解密出来的明文
        elseif ($currentText -ne $global:lastClipboardText) {
            if ($global:isEncryptMode -and $null -ne $global:friendRsa) {
                try {
                    $PlainBytes = [System.Text.Encoding]::UTF8.GetBytes($currentText)
                    
                    # 1. 动态生成随机 AES 密钥与 IV
                    $AesManaged = New-Object System.Security.Cryptography.AesManaged
                    $AesManaged.GenerateKey()
                    $AesManaged.GenerateIV()
                    
                    # 2. AES 加密明文
                    $Encryptor = $AesManaged.CreateEncryptor()
                    $CipherBytes = $Encryptor.TransformFinalBlock($PlainBytes, 0, $PlainBytes.Length)
                    
                    # 3. 拼接 AES 密钥包并用对方 RSA 公钥加密
                    $AesRawInfo = New-Object byte[] 48
                    [Array]::Copy($AesManaged.Key, 0, $AesRawInfo, 0, 32)
                    [Array]::Copy($AesManaged.IV, 0, $AesRawInfo, 32, 16)
                    $EncryptedKey = $global:friendRsa.Encrypt($AesRawInfo, $true)
                    
                    # 4. 终极组合封包
                    $FinalPayload = New-Object byte[] ($EncryptedKey.Length + $CipherBytes.Length)
                    [Array]::Copy($EncryptedKey, 0, $FinalPayload, 0, $EncryptedKey.Length)
                    [Array]::Copy($CipherBytes, 0, $FinalPayload, $EncryptedKey.Length, $CipherBytes.Length)
                    
                    # 输出到剪贴板
                    $Base64Payload = [Convert]::ToBase64String($FinalPayload)
                    $global:lastClipboardText = "[ENC]:" + $Base64Payload
                    $global:lastEncryptedData = $global:lastClipboardText # 同步快照，阻断自身解密
                    
                    $AesManaged.Dispose()
                    [System.Windows.Forms.Clipboard]::SetText($global:lastClipboardText)
                    
                    # 悬浮日志提示
                    Update-TrayLog "加密中" "明文已混淆打包发往剪贴板"
                } catch { 
                    # 异常处理 
                }
            }
        }
    }
})
$clipTimer.Start()

# ==============================================================================
# 10. 维持消息循环
# ==============================================================================
[System.Windows.Forms.Application]::Run()