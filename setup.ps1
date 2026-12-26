# 포맷 전 드라이버 백업 / 포맷 후 드라이버+프로그램 자동 설치
# Windows 10/11 기본 PowerShell 5.1에서 동작합니다. bat 파일로 실행하세요.
param(
    [ValidateSet('Install', 'Backup', 'Undo', 'FixIcons')]
    [string]$Mode = 'Install'
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$DriverRoot = Join-Path $PSScriptRoot 'Drivers'
$ProgramFile = Join-Path $PSScriptRoot 'programs.txt'
$SettingFile = Join-Path $PSScriptRoot 'settings.txt'
$script:NeedReboot = $false
$BrowserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Safari/537.36'

function Write-Step([string]$Text) { Write-Host "`n=== $Text ===" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "[완료] $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host "[주의] $Text" -ForegroundColor Yellow }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ProgramList([string]$Path) {
    # "ID | 이름" 형식. #으로 시작하는 줄과 빈 줄은 무시
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)) {
        $line = $line.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $parts = $line.Split('|')
        $id = $parts[0].Trim()
        if (-not $id) { continue }
        $name = $id
        if ($parts.Count -gt 1 -and $parts[1].Trim()) { $name = $parts[1].Trim() }
        [pscustomobject]@{ Id = $id; Name = $name }
    }
}

function Get-LatestBackup([string]$Root) {
    # 폴더 이름이 날짜라서 이름순 마지막이 최신. 드라이버가 들어있는 폴더만 사용
    if (-not (Test-Path -LiteralPath $Root)) { return }
    Get-ChildItem -LiteralPath $Root -Directory | Sort-Object Name -Descending |
        Where-Object { Get-ChildItem -LiteralPath $_.FullName -Recurse -Filter *.inf | Select-Object -First 1 } |
        Select-Object -First 1 -ExpandProperty FullName
}

function Backup-Drivers {
    Write-Step '현재 PC 드라이버 백업'
    $dest = Join-Path $DriverRoot (Get-Date -Format 'yyyyMMdd_HHmmss')
    New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop | Out-Null
    pnputil.exe /export-driver * "$dest" | Out-Host
    $code = $LASTEXITCODE
    $count = @(Get-ChildItem -LiteralPath $dest -Recurse -Filter *.inf).Count
    if ($count -eq 0) { throw '백업된 드라이버가 없습니다. 아직 포맷하지 마세요.' }
    if ($code -ne 0) { Write-Warn "일부 드라이버가 백업되지 않았을 수 있습니다 (코드 $code). 위 내용을 확인하세요." }
    Write-Ok "드라이버 $count 개 백업: $dest"
    if ($dest.StartsWith($env:SystemDrive, [StringComparison]::OrdinalIgnoreCase)) {
        Write-Warn "지금 $env:SystemDrive 드라이브에 저장됐습니다. 포맷하면 지워지니 이 폴더 전체를 USB로 복사하세요!"
    }
}

function Restore-Drivers {
    Write-Step '1/5 백업해 둔 드라이버 설치'
    $src = Get-LatestBackup $DriverRoot
    if (-not $src) { Write-Host '백업이 없어 건너뜁니다.'; return $true }
    pnputil.exe /add-driver "$src\*.inf" /subdirs /install | Out-Host
    $code = $LASTEXITCODE
    # 0 정상, 259 이미 최신, 3010/1641 재부팅 필요
    if ($code -eq 3010 -or $code -eq 1641) { $script:NeedReboot = $true }
    if (@(0, 259, 3010, 1641) -contains $code) { Write-Ok '드라이버 복원'; return $true }
    Write-Warn "일부 드라이버를 설치하지 못했습니다 (코드 $code)"
    return $false
}

function Test-Internet {
    try {
        $r = Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop
        return ([string]$r.Content).Contains('Microsoft Connect Test')
    } catch { return $false }
}

function Wait-Internet([int]$Minutes = 10) {
    if (Test-Internet) { return $true }
    Write-Warn "인터넷에 연결되어 있지 않습니다. 랜선을 꽂거나 와이파이를 연결하면 자동으로 계속합니다. (최대 $Minutes 분 대기)"
    $end = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $end) {
        Start-Sleep -Seconds 5
        if (Test-Internet) { return $true }
    }
    return $false
}

function Install-WindowsUpdateDrivers {
    Write-Step '2/5 Windows 업데이트에서 드라이버 찾아 설치 (몇 분 걸릴 수 있습니다)'
    try {
        $session = New-Object -ComObject Microsoft.Update.Session -ErrorAction Stop
        $searcher = $session.CreateUpdateSearcher()
        $searcher.ServerSelection = 2   # Windows Update
        $found = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Driver'")
        $list = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $found.Updates) {
            # BIOS/펌웨어는 설치 중 전원이 꺼지면 위험하므로 자동 설치하지 않음
            if ("$($u.DriverClass) $($u.Title)" -match 'firmware|펌웨어|\bBIOS\b') {
                Write-Host "건너뜀(펌웨어): $($u.Title)"; continue
            }
            if (-not $u.EulaAccepted) { $u.AcceptEula() }
            Write-Host " - $($u.Title)"
            [void]$list.Add($u)
        }
        if ($list.Count -eq 0) { Write-Ok '추가로 설치할 드라이버가 없습니다'; return $true }

        $down = $session.CreateUpdateDownloader()
        $down.Updates = $list
        [void]$down.Download()
        $ready = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $list) { if ($u.IsDownloaded) { [void]$ready.Add($u) } }
        if ($ready.Count -eq 0) { throw '드라이버를 내려받지 못했습니다.' }

        $inst = $session.CreateUpdateInstaller()
        $inst.Updates = $ready
        try { $inst.ForceQuiet = $true } catch { }   # 질문 창 없이 설치
        $result = $inst.Install()
        if ($result.RebootRequired) { $script:NeedReboot = $true }
        $okCount = 0
        for ($i = 0; $i -lt $ready.Count; $i++) {
            if ($result.GetUpdateResult($i).ResultCode -eq 2) { $okCount++ }
            else { Write-Warn "설치 실패: $($ready.Item($i).Title)" }
        }
        Write-Ok "드라이버 $okCount / $($list.Count) 개 설치"
        return ($okCount -eq $list.Count)
    } catch {
        Write-Warn "Windows 업데이트 드라이버 설치 실패: $($_.Exception.Message)"
        return $false
    }
}

function Find-Winget {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $path = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $path) { return $path }
}

function Test-Winget([string]$Exe) {
    if (-not $Exe) { return $false }
    try {
        & $Exe search --id Google.Chrome -e --source winget --accept-source-agreements | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}

function Initialize-Winget {
    # 갓 설치한 윈도우는 winget이 없거나 너무 오래돼 동작하지 않을 수 있어 확인 후 복구
    $exe = Find-Winget
    if (Test-Winget $exe) { return $exe }
    Write-Host 'winget(윈도우 공식 설치 도구)을 준비합니다...'
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop
    } catch { Write-Host '앱 설치 관리자가 없어 새로 설치합니다.' }
    $exe = Find-Winget
    if (Test-Winget $exe) { return $exe }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -ErrorAction Stop | Out-Null
        Install-Module Microsoft.WinGet.Client -Repository PSGallery -Force -ErrorAction Stop | Out-Null
        Import-Module Microsoft.WinGet.Client -ErrorAction Stop
        Repair-WinGetPackageManager -Latest -Force -ErrorAction Stop | Out-Null
    } catch { Write-Warn "winget 복구 실패: $($_.Exception.Message)" }
    $exe = Find-Winget
    if (Test-Winget $exe) { return $exe }
}

function Install-Program([string]$Exe, $Program) {
    # 출력을 파이프로 넘기면 winget이 진행률을 숨기므로 콘솔에 직접 표시하게 함
    # -Wait는 설치 후 자동 실행된 프로그램(카카오톡 등)이 꺼질 때까지 기다리므로 쓰지 않음
    $proc = Start-Process $Exe -NoNewWindow -PassThru -ErrorAction Stop -ArgumentList `
        "install --id $($Program.Id) -e --source winget --silent --accept-package-agreements --accept-source-agreements"
    $null = $proc.Handle   # PowerShell 5.1에서 ExitCode를 읽으려면 필요
    $proc.WaitForExit()
    $code = $proc.ExitCode
    if ($code -ne 0) { Write-Host "(winget 코드 $code)" }
    if ($code -eq -1978334967 -or $code -eq 3010) { $script:NeedReboot = $true }  # 재부팅하면 완료
    # 0 정상, 이미 최신 버전, 이미 설치됨, 재부팅 필요
    return (@(0, -1978335189, -1978335135, -1978334967, 3010) -contains $code)
}

function Install-Programs {
    Write-Step '3/5 프로그램 설치'
    $programs = @(Get-ProgramList $ProgramFile)
    if ($programs.Count -eq 0) { Write-Host 'programs.txt에 설치할 프로그램이 없습니다.'; return }
    $exe = Initialize-Winget
    if (-not $exe) {
        Write-Warn 'winget을 사용할 수 없습니다. Microsoft Store에서 "앱 설치 관리자"를 업데이트한 뒤 다시 실행하세요.'
        return $programs
    }
    $i = 0
    foreach ($p in $programs) {
        $i++
        Write-Host "`n[$i/$($programs.Count)] $($p.Name)" -ForegroundColor White
        $ok = Install-Program $exe $p
        if (-not $ok) { Write-Host '다시 시도합니다...'; $ok = Install-Program $exe $p }
        if ($ok) { Write-Ok $p.Name } else { Write-Warn "$($p.Name) 설치 실패"; $p }
    }
}

function Get-Gpus {
    # 이름이 아직 "기본 디스플레이 어댑터"여도 하드웨어 ID로 제조사를 알 수 있음
    $vendors = @{ 'VEN_10DE' = 'NVIDIA'; 'VEN_1002' = 'AMD'; 'VEN_8086' = 'Intel' }
    foreach ($g in (Get-CimInstance Win32_VideoController)) {
        if ("$($g.PNPDeviceID)" -match 'VEN_(10DE|1002|8086)') {
            [pscustomobject]@{ Vendor = $vendors[$Matches[0]]; Name = "$($g.Name)"; Version = "$($g.DriverVersion)" }
        }
    }
}

function Test-Laptop { (Get-CimInstance Win32_ComputerSystem).PCSystemType -eq 2 }

function Get-NvidiaLookup([int]$Type) {
    $r = Invoke-WebRequest "https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=$Type" -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
    ([xml]$r.Content).SelectNodes('//LookupValue')
}

function Get-NvidiaShortName([string]$Name) {
    ($Name -replace '\(.*?\)', '' -replace '\bNVIDIA\b', '' -replace '\s+', ' ').Trim()
}

function Find-NvidiaDriver([string]$GpuName, [bool]$Laptop) {
    $want = Get-NvidiaShortName $GpuName
    $all = @(Get-NvidiaLookup 3)
    $found = @($all | Where-Object { (Get-NvidiaShortName $_.Name) -eq $want })
    if ($found.Count -eq 0) {
        # "GTX 1060 6GB"처럼 용량이 붙은 이름은 용량을 빼고 다시 찾음
        $want = $want -replace '\s+\d+\s*GB\b', ''
        $found = @($all | Where-Object { (Get-NvidiaShortName $_.Name) -eq $want })
    }
    if ($found.Count -gt 1) {
        # 구형 모델은 데스크톱/노트북 이름이 같아서 제품군 이름으로 구분
        $books = @(Get-NvidiaLookup 2 | Where-Object { $_.Name -match 'Notebook' } | ForEach-Object { $_.Value })
        $found = @($found | Where-Object { ($books -contains $_.ParentID) -eq $Laptop })
    }
    if ($found.Count -eq 0) { throw "NVIDIA 제품 목록에서 '$GpuName'을(를) 찾지 못했습니다." }
    $url = 'https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php?func=DriverManualLookup' +
        "&psfid=$($found[0].ParentID)&pfid=$($found[0].Value)&osID=57&languageCode=1033&isWHQL=1&dch=1&sort1=0&numberOfResults=1"
    $info = (Invoke-RestMethod $url -TimeoutSec 60 -ErrorAction Stop).IDS[0].downloadInfo
    if (-not $info.DownloadURL) { throw 'NVIDIA 최신 드라이버 정보를 가져오지 못했습니다.' }
    [pscustomobject]@{ Version = "$($info.Version)"; Url = [Uri]::UnescapeDataString($info.DownloadURL) }
}

function ConvertTo-NvidiaVersion([string]$WindowsVersion) {
    # 32.0.15.9730 -> 597.30
    $d = $WindowsVersion -replace '\D', ''
    if ($d.Length -lt 5) { return '' }
    $d = $d.Substring($d.Length - 5)
    $d.Substring(0, 3) + '.' + $d.Substring(3)
}

function Find-AmdDriver {
    # AMD 공식 페이지의 "자동 감지 및 설치" 파일. 그래픽카드에 맞는 드라이버를 스스로 고름
    $r = Invoke-WebRequest 'https://www.amd.com/en/support/download/drivers.html' -UseBasicParsing -UserAgent $BrowserAgent -TimeoutSec 60 -ErrorAction Stop
    if ($r.Content -notmatch 'https://drivers\.amd\.com/[^"''\s<>]*minimalsetup[^"''\s<>]*\.exe') {
        throw 'AMD 드라이버 다운로드 주소를 찾지 못했습니다.'
    }
    $Matches[0]
}

function Install-SignedExe([string]$Url, [string]$Publisher, [string]$Arguments) {
    # 제조사 서명이 확인된 파일만 실행
    $uri = [Uri]$Url
    if ($uri.Scheme -ne 'https' -or $uri.Host -notmatch '\.(nvidia|amd)\.com$') { throw "제조사 주소가 아닙니다: $Url" }
    $file = Join-Path $env:TEMP 'gpu_driver_setup.exe'
    try {
        Write-Host '내려받는 중... (용량이 커서 몇 분 걸릴 수 있습니다)'
        Invoke-WebRequest $Url -OutFile $file -UseBasicParsing -UserAgent $BrowserAgent -Headers @{ Referer = 'https://www.amd.com/' } -ErrorAction Stop
        $sig = Get-AuthenticodeSignature -LiteralPath $file
        if ("$($sig.Status)" -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch $Publisher) { throw '설치 파일의 제조사 서명을 확인하지 못했습니다.' }
        Write-Host '설치하는 중... (화면이 깜빡일 수 있습니다)'
        (Start-Process $file -ArgumentList $Arguments -Wait -PassThru -ErrorAction Stop).ExitCode
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Install-GpuDrivers {
    # 설치하지 못한 항목의 이름을 돌려줌
    Write-Step '4/5 최신 그래픽 드라이버 설치'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $gpus = @(Get-Gpus)
    if ($gpus.Count -eq 0) { Write-Host 'NVIDIA/AMD/인텔 그래픽을 찾지 못해 건너뜁니다.'; return }
    foreach ($g in $gpus) { Write-Host " - $($g.Vendor): $($g.Name) (현재 $($g.Version))" }

    $nv = $gpus | Where-Object { $_.Vendor -eq 'NVIDIA' } | Select-Object -First 1
    if ($nv) {
        try {
            $new = Find-NvidiaDriver $nv.Name (Test-Laptop)
            if ((ConvertTo-NvidiaVersion $nv.Version) -eq $new.Version) { Write-Ok "NVIDIA 이미 최신 버전입니다 ($($new.Version))" }
            else {
                Write-Host "NVIDIA 최신 버전: $($new.Version)"
                $code = Install-SignedExe $new.Url 'NVIDIA' '-s -noreboot'
                if (@(0, 1) -notcontains $code) { throw "설치 프로그램 오류 (코드 $code)" }
                $script:NeedReboot = $true
                Write-Ok "NVIDIA 드라이버 $($new.Version)"
            }
        } catch { Write-Warn "NVIDIA: $($_.Exception.Message)"; 'NVIDIA 최신 그래픽 드라이버 (nvidia.com/drivers 에서 직접 설치)' }
    }

    $amd = $gpus | Where-Object { $_.Vendor -eq 'AMD' } | Select-Object -First 1
    if ($amd) {
        try {
            $code = Install-SignedExe (Find-AmdDriver) 'Advanced Micro Devices' '-INSTALL'
            $now = (Get-Gpus | Where-Object { $_.Vendor -eq 'AMD' } | Select-Object -First 1).Version
            # AMD는 성공해도 0이 아닌 코드를 줄 수 있어 드라이버 버전이 바뀌었는지도 확인
            if (@(0, 3010) -notcontains $code -and $now -eq $amd.Version) { throw "설치 프로그램 오류 (코드 $code)" }
            $script:NeedReboot = $true
            Write-Ok "AMD 드라이버 $now"
        } catch { Write-Warn "AMD: $($_.Exception.Message)"; 'AMD 최신 그래픽 드라이버 (amd.com/support 에서 직접 설치)' }
    }

    if (($gpus | Where-Object { $_.Vendor -eq 'Intel' }) -and -not $nv -and -not $amd) {
        # 인텔은 무인 설치 방법이 없어 공식 업데이트 도구만 설치
        $exe = Initialize-Winget
        $tool = [pscustomobject]@{ Id = 'Intel.IntelDriverAndSupportAssistant'; Name = '인텔 드라이버 업데이트 도구' }
        if ($exe -and (Install-Program $exe $tool)) {
            Write-Ok $tool.Name
            Write-Warn '인텔 그래픽은 Windows 업데이트 버전이 설치됐습니다. 최신 버전은 "Intel Driver & Support Assistant"를 열어 설치하세요.'
        } else { $tool.Name }
    }
}

function Set-Reg([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord') {
    # 이미 있는 키에 New-Item -Force를 쓰면 안의 값이 지워지므로 없을 때만 만듦
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
    Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type -ErrorAction Stop
}

function Remove-Reg([string]$Path, [string]$Name) {
    if (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue) {
        Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
    }
}

function Invoke-PowerCfg([string[]]$Arguments) {
    powercfg.exe $Arguments | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "powercfg $Arguments 실패 (코드 $LASTEXITCODE)" }
}

function New-BlankIcon([string]$Path) {
    # 투명한 아이콘(16/32/48픽셀)을 직접 만듦
    $images = foreach ($size in 16, 32, 48) {
        $mask = [int]([Math]::Ceiling($size / 32) * 4) * $size
        $b = New-Object byte[] (40 + $size * $size * 4 + $mask)
        [BitConverter]::GetBytes(40).CopyTo($b, 0)
        [BitConverter]::GetBytes($size).CopyTo($b, 4)
        [BitConverter]::GetBytes($size * 2).CopyTo($b, 8)
        $b[12] = 1; $b[14] = 32
        # 투명도가 전부 0이면 윈도우가 투명도 정보가 없다고 보고 검게 그릴 수 있어, 한 점만 거의 투명(1/255)하게 둠
        $b[43] = 1
        for ($i = $b.Length - $mask; $i -lt $b.Length; $i++) { $b[$i] = 255 }
        , @{ Size = $size; Bytes = $b }
    }
    $ms = New-Object IO.MemoryStream
    $w = New-Object IO.BinaryWriter $ms
    $w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$images.Count)
    $offset = 6 + 16 * $images.Count
    foreach ($m in $images) {
        $w.Write([byte]$m.Size); $w.Write([byte]$m.Size); $w.Write([uint16]0)
        $w.Write([uint16]1); $w.Write([uint16]32)
        $w.Write([uint32]$m.Bytes.Length); $w.Write([uint32]$offset)
        $offset += $m.Bytes.Length
    }
    foreach ($m in $images) { $w.Write([byte[]]$m.Bytes) }
    $w.Flush()
    New-Item -ItemType Directory -Path (Split-Path $Path) -Force -ErrorAction Stop | Out-Null
    [IO.File]::WriteAllBytes($Path, $ms.ToArray())
}

function Reset-IconCache {
    # 윈도우가 저장해 둔 아이콘 그림을 지워 새로 그리게 함 (자동으로 다시 만들어지는 파일)
    $session = (Get-Process -Id $PID).SessionId
    Get-Process explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500
    Get-ChildItem -LiteralPath "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -Filter 'iconcache*.db' -Force -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath "$env:LOCALAPPDATA\IconCache.db" -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    if (-not (Get-Process explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session })) { Start-Process explorer.exe }
}

function Repair-Icons {
    Write-Step '바로가기 아이콘 검은 네모 고치기'
    & $SettingActions['NoShortcutArrow']['Off']
    Write-Ok '원래 화살표 아이콘으로 되돌렸습니다'
    Write-Warn '검은 네모가 남아 있으면 PC를 다시 시작하세요.'
}

function Get-OneDriveUninstall {
    foreach ($root in 'HKCU:\Software', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node') {
        $p = Get-ItemProperty -LiteralPath "$root\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe" -ErrorAction SilentlyContinue
        if ($p.UninstallString) { $p.UninstallString }
    }
}

function Test-FoldersInOneDrive {
    foreach ($f in 'Desktop', 'MyDocuments', 'MyPictures') {
        if ([Environment]::GetFolderPath($f) -match '\\OneDrive') { return $true }
    }
    return $false
}

function Remove-OneDrive {
    # 프로그램만 제거. 사용자 파일이 든 OneDrive 폴더는 절대 지우지 않음
    $commands = @(Get-OneDriveUninstall)
    if ($commands.Count -eq 0) { Write-Host '원드라이브가 이미 없습니다.'; return }
    if (Test-FoldersInOneDrive) {
        throw '바탕화면/문서/사진 폴더가 원드라이브에 연결되어 있어 파일 보호를 위해 제거하지 않았습니다. 원드라이브 설정에서 "백업 중지"를 한 뒤 다시 실행하세요.'
    }
    Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    foreach ($c in $commands) {
        if ($c -notmatch '^"?(.+?\.exe)"?\s*(.*)$') { continue }
        $proc = Start-Process $Matches[1] -ArgumentList $Matches[2] -PassThru -ErrorAction Stop
        [void]$proc.WaitForExit(180000)
    }
    for ($i = 0; $i -lt 10 -and @(Get-OneDriveUninstall).Count -gt 0; $i++) { Start-Sleep -Seconds 2 }
    if (@(Get-OneDriveUninstall).Count -gt 0) { throw '제거가 끝나지 않았습니다. 설정 > 앱에서 직접 제거하세요.' }
}

$HighPerf = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$Balanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
# 이 키가 비어 있으면 윈도우 11이 예전 우클릭 메뉴를 사용함 (윈도우 10에서는 영향 없음)
$ClassicMenuKey = 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}'
$MenuKey = 'HKLM:\SOFTWARE\Classes\DesktopBackground\Shell\OneClickControlPanel'
$ShellIcons = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons'
$TelemetryKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection'
$ToastKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PushNotifications'

# settings.txt의 ID별 적용(On) / 되돌리기(Off)
$SettingActions = @{
    ClassicMenu      = @{
        On  = { Set-Reg "$ClassicMenuKey\InprocServer32" '(default)' '' 'String' }
        Off = { if (Test-Path -LiteralPath $ClassicMenuKey) { Remove-Item -LiteralPath $ClassicMenuKey -Recurse -Force -ErrorAction Stop } }
    }
    ControlPanelMenu = @{
        On  = {
            Set-Reg $MenuKey '(default)' '제어판' 'String'
            Set-Reg $MenuKey 'Icon' 'control.exe' 'String'
            Set-Reg "$MenuKey\command" '(default)' 'control.exe' 'String'
        }
        Off = { if (Test-Path -LiteralPath $MenuKey) { Remove-Item -LiteralPath $MenuKey -Recurse -Force -ErrorAction Stop } }
    }
    HighPerformance  = @{
        On  = {
            try { Invoke-PowerCfg '/setactive', $HighPerf }
            catch {
                # 일부 노트북은 고성능 항목이 숨겨져 있어 만든 뒤 다시 시도
                Invoke-PowerCfg '/duplicatescheme', $HighPerf, $HighPerf
                Invoke-PowerCfg '/setactive', $HighPerf
            }
        }
        Off = { Invoke-PowerCfg '/setactive', $Balanced }
    }
    NoSleepOnAC      = @{
        On  = { Invoke-PowerCfg '/change', 'standby-timeout-ac', '0' }
        Off = { Invoke-PowerCfg '/change', 'standby-timeout-ac', '30' }
    }
    HibernateOff     = @{
        On  = { Invoke-PowerCfg '/hibernate', 'off' }
        Off = { Invoke-PowerCfg '/hibernate', 'on' }
    }
    LessTelemetry    = @{
        On  = { Set-Reg $TelemetryKey 'AllowTelemetry' 1 }   # 1 = 필수 데이터만 (Home/Pro에서 가능한 최소)
        Off = { Remove-Reg $TelemetryKey 'AllowTelemetry' }
    }
    NoShortcutArrow  = @{
        On  = {
            $icon = Join-Path $env:ProgramData 'OneClickSetup\blank2.ico'
            New-BlankIcon $icon
            Set-Reg $ShellIcons '29' "$icon,0" 'String'
            Reset-IconCache
        }
        Off = { Remove-Reg $ShellIcons '29'; Reset-IconCache }
    }
    NotificationsOff = @{
        On  = { Set-Reg $ToastKey 'ToastEnabled' 0 }
        Off = { Set-Reg $ToastKey 'ToastEnabled' 1 }
    }
    RemoveOneDrive   = @{
        On  = { Remove-OneDrive }
        Off = {
            $setup = "$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe" |
                Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
            if (-not $setup) { throw 'onedrive.com 에서 받아 다시 설치하세요.' }
            Start-Process $setup -ErrorAction Stop
        }
    }
    RemoveCortana    = @{
        On  = {
            $app = Get-AppxPackage -AllUsers -Name Microsoft.549981C3F5F10 -ErrorAction Stop
            if ($app) { $app | Remove-AppxPackage -AllUsers -ErrorAction Stop }
            else { Write-Host '코타나가 이미 없습니다.' }
        }
        Off = { Write-Host '코타나는 필요하면 Microsoft Store에서 다시 설치하세요.' }
    }
}

function Set-WindowsSettings([string]$Way = 'On') {
    # 적용하지 못한 항목의 이름을 돌려줌
    if ($Way -eq 'On') { Write-Step '5/5 윈도우 설정' } else { Write-Step '윈도우 설정 되돌리기' }
    if (-not (Test-Path -LiteralPath $SettingFile)) { Write-Host 'settings.txt가 없어 건너뜁니다.'; return }
    foreach ($s in @(Get-ProgramList $SettingFile)) {
        $action = $SettingActions[$s.Id]
        if (-not $action) { Write-Warn "모르는 설정입니다: $($s.Id)"; $s.Name; continue }
        try {
            & $action[$Way] | Out-Null
            $script:NeedReboot = $true
            if ($Way -eq 'On') { Write-Ok $s.Name } else { Write-Ok "되돌림: $($s.Name)" }
        } catch { Write-Warn "$($s.Name): $($_.Exception.Message)"; $s.Name }
    }
}

function Get-DefaultBrowserId {
    # 최신 윈도우 11은 UserChoiceLatest, 그 외에는 UserChoice에 저장
    $base = 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https'
    foreach ($key in "$base\UserChoiceLatest\ProgId", "$base\UserChoice") {
        $id = (Get-ItemProperty -LiteralPath $key -Name ProgId -ErrorAction SilentlyContinue).ProgId
        if ($id) { return "$id" }
    }
}

function Get-ChromeSettingsUri {
    # 크롬이 등록되어 있으면 기본 앱 설정 화면 주소를 돌려줌
    foreach ($hive in @('HKLM', 'registeredAppMachine'), @('HKCU', 'registeredAppUser')) {
        $apps = Get-Item -LiteralPath "$($hive[0]):\SOFTWARE\RegisteredApplications" -ErrorAction SilentlyContinue
        $name = @($apps.Property) | Where-Object { $_ -match '^Google Chrome(\.|$)' } | Select-Object -First 1
        if (-not $name) { continue }
        if ([Environment]::OSVersion.Version.Build -lt 22000) { return 'ms-settings:defaultapps' }
        return "ms-settings:defaultapps?$($hive[1])=$([Uri]::EscapeDataString($name))"
    }
}

function Request-ChromeDefault {
    # 윈도우가 프로그램의 기본 브라우저 변경을 막으므로, 화면을 열어 주고 사용자가 직접 누르게 함
    $uri = Get-ChromeSettingsUri
    if (-not $uri) { return }
    Write-Step '크롬을 기본 브라우저로'
    if ("$(Get-DefaultBrowserId)" -like 'ChromeHTML*') { Write-Ok '크롬이 이미 기본 브라우저입니다'; return }
    try { Start-Process $uri -ErrorAction Stop }
    catch { Write-Warn '설정 > 앱 > 기본 앱에서 Chrome을 기본값으로 바꿔 주세요.'; return }
    if ($uri -like '*=*') { Write-Warn '방금 열린 설정 창에서 맨 위 [기본값으로 설정] 버튼을 눌러 주세요.' }
    else { Write-Warn '방금 열린 설정 창에서 [웹 브라우저] 아래를 눌러 Chrome을 선택해 주세요.' }
}

function Invoke-Setup {
    $problems = @()
    if (-not (Restore-Drivers)) { $problems += '백업 드라이버 일부' }
    if (Wait-Internet) {
        if (-not (Install-WindowsUpdateDrivers)) { $problems += 'Windows 업데이트 드라이버' }
        # 랜/와이파이 드라이버가 바뀌면 잠시 끊길 수 있어 다시 연결될 때까지 기다림
        [void](Wait-Internet)
        $problems += @(Install-Programs | ForEach-Object { $_.Name })
        $problems += @(Install-GpuDrivers)
    } else {
        $problems += '인터넷 연결 안 됨 (온라인 드라이버/프로그램 설치 못 함)'
    }

    $problems += @(Set-WindowsSettings)   # 인터넷이 없어도 적용
    Show-Result $problems
    Request-ChromeDefault
}

function Show-Result($Problems) {
    Write-Step '결과'
    if (@($Problems).Count -eq 0) { Write-Ok '모두 끝났습니다!' }
    else {
        Write-Warn '아래 항목은 처리하지 못했습니다. 다시 실행하면 재시도합니다.'
        $Problems | ForEach-Object { Write-Host "  - $_" }
    }
    if ($script:NeedReboot) { Write-Warn '마무리하려면 PC를 다시 시작하세요.' }
}

# 점(.)으로 불러오면 함수만 정의 (테스트용)
if ($MyInvocation.InvocationName -eq '.') { return }

if (-not (Test-Admin)) {
    try {
        Start-Process powershell.exe -Verb RunAs -ErrorAction Stop -ArgumentList `
            "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode $Mode"
    } catch {
        Write-Warn '관리자 권한이 필요합니다. 다시 실행해서 "예"를 눌러 주세요.'
        [void](Read-Host '엔터를 누르면 닫힙니다')
    }
    exit
}

try { Start-Transcript -Path (Join-Path $PSScriptRoot 'log.txt') -Append -ErrorAction Stop | Out-Null } catch { }
try {
    switch ($Mode) {
        'Backup' { Backup-Drivers }
        'FixIcons' { Repair-Icons }
        'Undo' { Show-Result @(Set-WindowsSettings 'Off') }
        default { Invoke-Setup }
    }
} catch {
    Write-Host "[오류] $($_.Exception.Message)" -ForegroundColor Red
} finally {
    try { Stop-Transcript | Out-Null } catch { }
}
[void](Read-Host "`n엔터를 누르면 닫힙니다")
