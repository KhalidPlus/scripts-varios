$ErrorActionPreference = 'Stop'

try {
    $VmName = 'WinServer-Core'
    $AdminUser = 'Administrator'
    $AdminPassword = 'Password123!'
    $Locale = 'es_ES'
    $Country = 'ES'
    $DesiredLanguage = 'es-ES'
    $TimeZone = 'Romance Standard Time'
    $RamMB = 4096
    $CpuCount = 2
    $DiskSizeMB = 61440

    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($cs.HypervisorPresent) {
            $CpuCount = 1
            Write-Host '[!] Hyper-V/NEM activo en Windows: usando 1 CPU para evitar bloqueo EFI.' -ForegroundColor Yellow
        }
    } catch {
        $CpuCount = 1
    }

    Write-Host '[1/7] Buscando VBoxManage.exe...' -ForegroundColor Cyan
    $VBoxManage = $null
    $vboxCmd = Get-Command 'VBoxManage.exe' -ErrorAction SilentlyContinue
    if ($vboxCmd) {
        $VBoxManage = $vboxCmd.Source
    } else {
        $defaultVBoxPath = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
        if (Test-Path -LiteralPath $defaultVBoxPath) {
            $VBoxManage = $defaultVBoxPath
        }
    }
    if (-not $VBoxManage) {
        throw 'No se encontro VBoxManage.exe en el PATH ni en C:\Program Files\Oracle\VirtualBox\VBoxManage.exe.'
    }
    Write-Host "      -> $VBoxManage"

    function Invoke-VBoxManage {
        param(
            [Parameter(Mandatory)]
            [string[]]$Arguments
        )
        & $VBoxManage @Arguments
        if ($LASTEXITCODE -ne 0) {
            throw "VBoxManage fallo (codigo $LASTEXITCODE): $($Arguments -join ' ')"
        }
    }

    Write-Host '[2/7] Buscando ISO de Windows Server en el Escritorio...' -ForegroundColor Cyan
    $DesktopPath = Join-Path $env:USERPROFILE 'Desktop'
    $IsoFile = Get-ChildItem -Path $DesktopPath -Filter '*.iso' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'server|windows' } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if (-not $IsoFile) {
        $IsoFile = Get-ChildItem -Path $DesktopPath -Filter '*.iso' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
    }
    if (-not $IsoFile) {
        throw "No se encontro ninguna ISO de Windows Server en '$DesktopPath'."
    }
    $IsoPath = $IsoFile.FullName
    Write-Host "      -> $IsoPath"

    Write-Host '[3/7] Detectando adaptador de red fisico activo (Bridged)...' -ForegroundColor Cyan
    $bridgedOutput = & $VBoxManage list bridgedifs
    if ($LASTEXITCODE -ne 0) {
        throw 'No se pudieron listar los adaptadores puente de VirtualBox.'
    }

    $vboxBridged = @()
    $current = @{}
    foreach ($line in $bridgedOutput) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($current.Count -gt 0) {
                $vboxBridged += [pscustomobject]$current
                $current = @{}
            }
            continue
        }
        if ($line -match '^(Name|Status):\s*(.+)$') {
            $current[$matches[1]] = $matches[2].Trim()
        }
    }
    if ($current.Count -gt 0) {
        $vboxBridged += [pscustomobject]$current
    }

    $activePhysical = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' }

    $BridgeAdapter = $null
    if ($activePhysical) {
        foreach ($nic in $activePhysical) {
            $match = $vboxBridged |
                Where-Object { $_.Name -eq $nic.InterfaceDescription -and $_.Status -eq 'Up' } |
                Select-Object -First 1
            if ($match) {
                $BridgeAdapter = $match.Name
                break
            }
        }
        if (-not $BridgeAdapter) {
            $BridgeAdapter = ($activePhysical | Select-Object -First 1).InterfaceDescription
        }
    }
    if (-not $BridgeAdapter) {
        $fallbackNic = $vboxBridged | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
        if ($fallbackNic) {
            $BridgeAdapter = $fallbackNic.Name
        }
    }
    if (-not $BridgeAdapter) {
        throw 'No se detecto ningun adaptador de red fisico activo para modo Puente (Bridged).'
    }
    Write-Host "      -> $BridgeAdapter"

    Write-Host '[4/7] Analizando ediciones e idioma de la ISO...' -ForegroundColor Cyan
    $ImageIndex = 1
    $DetectedOsType = $null
    $InstallLanguage = $DesiredLanguage

    $detectOut = & $VBoxManage unattended detect "--iso=$IsoPath" 2>&1
    $foundCoreImage = $false
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in $detectOut) {
            if ($line -match 'OS TypeId\s*=\s*(\S+)') {
                $DetectedOsType = $matches[1].Trim()
            } elseif ($line -match 'OS Languages\s*=\s*(.+)$') {
                $langs = $matches[1].Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                if ($langs.Count -gt 0 -and ($DesiredLanguage -notin $langs)) {
                    $InstallLanguage = $langs[0]
                    Write-Host "      -> Aviso: la ISO solo incluye idioma '$InstallLanguage'; se usara para UILanguage y '$Locale' para configuracion regional." -ForegroundColor Yellow
                }
            } elseif (-not $foundCoreImage -and $line -match 'Image #(\d+)\s*=\s*(.+)$') {
                $idx = [int]$matches[1]
                $name = $matches[2]
                if ($name -match 'Standard' -and $name -notmatch 'Desktop Experience|Experiencia de escritorio') {
                    $ImageIndex = $idx
                    $foundCoreImage = $true
                }
            }
        }
    }

    $existingVms = & $VBoxManage list vms
    if ($LASTEXITCODE -eq 0 -and ($existingVms -match "^`"$([regex]::Escape($VmName))`"")) {
        throw "Ya existe una maquina virtual llamada '$VmName'."
    }

    $osTypesOut = & $VBoxManage list ostypes
    $availableOsTypes = @()
    foreach ($line in $osTypesOut) {
        if ($line -match '^(?:ID|ID / Description):\s*(\S+)') {
            $availableOsTypes += $matches[1]
        }
    }

    $preferredOsTypes = @()
    if ($DetectedOsType) { $preferredOsTypes += $DetectedOsType }
    if ($IsoFile.Name -match '2025') {
        $preferredOsTypes += @('Windows2025_64', 'Windows2022_64', 'Windows2019_64', 'Windows2016_64')
    } elseif ($IsoFile.Name -match '2019') {
        $preferredOsTypes += @('Windows2019_64', 'Windows2022_64', 'Windows2016_64')
    } elseif ($IsoFile.Name -match '2016') {
        $preferredOsTypes += @('Windows2016_64', 'Windows2019_64', 'Windows2022_64')
    } else {
        $preferredOsTypes += @('Windows2022_64', 'Windows2025_64', 'Windows2019_64', 'Windows2016_64')
    }

    $OsType = $preferredOsTypes | Where-Object { $_ -in $availableOsTypes } | Select-Object -First 1
    if (-not $OsType) {
        $OsType = 'Windows2022_64'
    }
    Write-Host "      -> OSType: $OsType | ImageIndex (Server Core): $ImageIndex | UILanguage: $InstallLanguage"

    Write-Host "[5/7] Creando VM '$VmName' y disco VDI dinamico de 60 GB..." -ForegroundColor Cyan
    Invoke-VBoxManage @('createvm', '--name', $VmName, '--ostype', $OsType, '--register')

    $vmInfo = & $VBoxManage showvminfo $VmName --machinereadable
    if ($LASTEXITCODE -ne 0) {
        throw "No se pudo leer la configuracion de '$VmName'."
    }
    $cfgLine = $vmInfo | Where-Object { $_ -match '^CfgFile="(.+)"$' } | Select-Object -First 1
    if (-not $cfgLine -or $cfgLine -notmatch '^CfgFile="(.+)"$') {
        throw "No se pudo determinar la carpeta de '$VmName'."
    }
    $VmDir = Split-Path -Path $matches[1] -Parent
    $VdiPath = Join-Path $VmDir "$VmName.vdi"

    Invoke-VBoxManage @(
        'modifyvm', $VmName,
        '--memory', $RamMB.ToString(),
        '--cpus', $CpuCount.ToString(),
        '--firmware', 'efi',
        '--ioapic', 'on',
        '--large-pages', 'off',
        '--x86-pae', 'off',
        '--graphicscontroller', 'vboxsvga',
        '--vram', '128',
        '--boot1', 'dvd',
        '--boot2', 'disk',
        '--boot3', 'none',
        '--boot4', 'none',
        '--nic1', 'bridged',
        '--bridgeadapter1', $BridgeAdapter
    )

    Invoke-VBoxManage @(
        'createmedium', 'disk',
        '--filename', $VdiPath,
        '--size', $DiskSizeMB.ToString(),
        '--format', 'VDI',
        '--variant', 'Standard'
    )

    Invoke-VBoxManage @(
        'storagectl', $VmName,
        '--name', 'SATA Controller',
        '--add', 'sata',
        '--controller', 'IntelAhci',
        '--portcount', '4',
        '--bootable', 'on'
    )

    Invoke-VBoxManage @(
        'storageattach', $VmName,
        '--storagectl', 'SATA Controller',
        '--port', '0',
        '--device', '0',
        '--type', 'hdd',
        '--medium', $VdiPath
    )

    Invoke-VBoxManage @(
        'storageattach', $VmName,
        '--storagectl', 'SATA Controller',
        '--port', '1',
        '--device', '0',
        '--type', 'dvddrive',
        '--medium', 'emptydrive'
    )

    Write-Host '[6/7] Configurando instalacion desatendida (Server Core)...' -ForegroundColor Cyan
    Invoke-VBoxManage @(
        'unattended', 'install', $VmName,
        "--iso=$IsoPath",
        "--user=$AdminUser",
        "--user-password=$AdminPassword",
        "--admin-password=$AdminPassword",
        "--full-user-name=$AdminUser",
        "--locale=$Locale",
        "--language=$InstallLanguage",
        "--country=$Country",
        "--time-zone=$TimeZone",
        "--image-index=$ImageIndex",
        "--hostname=$VmName.local"
    )

    Write-Host "[7/7] Arrancando '$VmName'..." -ForegroundColor Cyan
    Invoke-VBoxManage @('startvm', $VmName, '--type', 'gui')

    Write-Host "`nListo: '$VmName' iniciada con instalacion desatendida." -ForegroundColor Green
} catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
} finally {
    Read-Host "`nPulsa Enter para cerrar"
}
