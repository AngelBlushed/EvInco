<# :
@echo off
setlocal
title EvInco
set "SELF=%~f0"
set "GEN=%TEMP%\EvInco.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -Command "[IO.File]::WriteAllText($env:GEN,[IO.File]::ReadAllText($env:SELF,[Text.Encoding]::UTF8),(New-Object Text.UTF8Encoding $true))"
if not exist "%GEN%" (
  echo Impossible de preparer le script. PowerShell est-il present ?
  pause
  exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -STA -File "%GEN%"
set "CODE=%ERRORLEVEL%"
del "%GEN%" >nul 2>&1
if not "%CODE%"=="0" (
  echo.
  echo L interface s est arretee. Voir le message ci-dessus.
  pause
)
exit /b %CODE%
#>
<#
    EvInco — installation en deux clics.

    Crée un compte Windows standard et isolé pour y faire tourner les logiciels
    auxquels on ne fait pas entièrement confiance, puis ferme l'accès de ce
    compte aux dossiers personnels choisis.

    Le compte administrateur courant DOIT avoir un mot de passe : sans lui,
    n'importe quelle demande d'élévation venant du bac à sable se valide avec
    une simple touche Entrée, et tout le cloisonnement tombe. C'est vérifié
    avant même de demander l'élévation.

    Steam est la seule exception au cloisonnement : il reste à son emplacement
    standard et le bac à sable y reçoit une autorisation explicite, sinon les
    outils qui passent par steamapps ne trouvent plus rien.

    Identifiants en anglais, commentaires en français.
#>

param(
    [string]$Worker = ''
)

$ErrorActionPreference = 'Stop'

$script:AppTitle = 'EvInco'
$script:BaseDir  = Join-Path $env:ProgramData 'EvInco'
$script:StateFile = Join-Path $script:BaseDir 'installation.json'
$script:SteamUrl   = 'https://cdn.akamai.steamstatic.com/client/installer/SteamSetup.exe'
$script:DiscordUrl = 'https://discord.com/api/download?platform=win'

# Dossiers que l'on ne propose jamais de bloquer : Windows s'en sert pour
# démarrer les programmes. Les fermer rendrait le compte inutilisable.
$script:LockedNames = @(
    'Windows', 'Program Files', 'Program Files (x86)', 'ProgramData',
    'Users', 'Utilisateurs', 'PerfLogs', 'Recovery', 'Documents and Settings',
    '$Recycle.Bin', '$WinREAgent', '$SysReset', '$GetCurrent', 'OneDriveTemp',
    'System Volume Information', 'MSOCache', 'Config.Msi', 'System', 'System64'
)

# Pilotes et redistribuables : un jeu peut en avoir besoin à l'installation.
# Proposés, mais décochés par défaut.
$script:OffByDefault = @(
    'AMD', 'Intel', 'NVIDIA', 'DirectXRedist', 'GameInputRedist', 'Drivers', 'NVIDIA Corporation'
)

function Get-AceSid {
    # Traduit l'identite d'une ACE en SID : le nom affiche depend de la langue
    # de Windows, le SID non.
    param($Ace)
    try { return $Ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value }
    catch { return $Ace.IdentityReference.Value }
}

function Test-CanElevate {
    # L'interface tourne volontairement SANS elevation : c'est ce qui permet au
    # verrou du mot de passe de tomber AVANT l'UAC. On ne regarde donc pas si le
    # processus est deja eleve, mais si l'utilisateur PEUT elever, c'est-a-dire
    # s'il appartient au groupe Administrateurs. Sous UAC ce groupe figure dans
    # le jeton filtre (en refus seul), il y reste donc visible.
    $admins = 'S-1-5-32-544'
    try {
        foreach ($g in [Security.Principal.WindowsIdentity]::GetCurrent().Groups) {
            if ($g.Value -eq $admins) { return $true }
            try {
                if ($g.Translate([Security.Principal.SecurityIdentifier]).Value -eq $admins) { return $true }
            } catch { }
        }
    } catch { }
    # filet de secours : appartenance declaree dans la base locale des comptes
    try {
        $moi = "$env:COMPUTERNAME\$env:USERNAME"
        foreach ($m in (Get-LocalGroupMember -SID $admins -ErrorAction Stop)) {
            if ($m.Name -ieq $moi) { return $true }
        }
    } catch { }
    return $false
}

<#
    État du mot de passe du compte qui lance l'installeur.
    Renvoie Ok = $false uniquement quand on est certain qu'il n'y en a pas :
    un compte Microsoft ou un compte de domaine n'apparaît pas dans
    Get-LocalUser, et on ne le bloque pas sur un doute.
#>
function Get-PasswordState {
    $name = $env:USERNAME
    try {
        $u = Get-LocalUser -Name $name -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Ok = $true; Local = $false
            Message = "Compte « $name » non local (Microsoft ou domaine) : protégé par son propre mot de passe." }
    }
    if ($null -eq $u.PasswordLastSet) {
        return [pscustomobject]@{ Ok = $false; Local = $true
            Message = "Le compte « $name » n'a aucun mot de passe." }
    }
    return [pscustomobject]@{ Ok = $true; Local = $true
        Message = "Mot de passe defini le $($u.PasswordLastSet.ToString('dd/MM/yyyy a HH:mm'))." }
}

<#
    Emplacement de Steam. On prefere celui declare dans le registre s'il existe
    deja, sinon l'emplacement standard — jamais un dossier maison : les outils
    qui passent par steamapps (Lua, SteamTools) ne cherchent qu'aux endroits
    connus.
#>
function Get-SteamInstallDir {
    $candidats = @()
    foreach ($k in @('HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam')) {
        try {
            $p = (Get-ItemProperty -Path $k -Name InstallPath -ErrorAction Stop).InstallPath
            if ($p) { $candidats += $p }
        } catch { }
    }
    $candidats += "${env:ProgramFiles(x86)}\Steam"
    $candidats += "$env:ProgramFiles\Steam"
    foreach ($d in $candidats) { if ($d -and (Test-Path -LiteralPath $d)) { return $d } }
    return "${env:ProgramFiles(x86)}\Steam"
}

<#
    Dossiers que l'on peut proposer de fermer au bac à sable.
    Tout est coché par défaut, sauf les redistribuables.
#>
function Get-BlockableTargets {
    $out = New-Object System.Collections.Generic.List[object]

    foreach ($d in (Get-ChildItem 'C:\' -Directory -Force -ErrorAction SilentlyContinue)) {
        if ($script:LockedNames -contains $d.Name) { continue }
        $out.Add([pscustomobject]@{
            Path     = $d.FullName
            Label    = $d.FullName
            Note     = ''
            Checked  = (-not ($script:OffByDefault -contains $d.Name))
            Enabled  = $true
        })
    }

    # Les autres disques fixes sont proposés en entier.
    foreach ($v in (Get-Volume -ErrorAction SilentlyContinue |
                    Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.DriveLetter -ne 'C' })) {
        $root = "$($v.DriveLetter):\"
        $out.Add([pscustomobject]@{
            Path    = $root
            Label   = "$root  (disque entier)"
            Note    = $(if ($v.FileSystemLabel) { $v.FileSystemLabel } else { '' })
            Checked = $true
            Enabled = $true
        })
    }

    # Dossiers de Program Files ouverts en ecriture a tout le monde : ce sont
    # eux qui permettent de remplacer un executable que l'administrateur
    # lancera ensuite. Fortement recommandes.
    # Steam est ecarte : il recoit une autorisation explicite, et un refus pose
    # sur le meme dossier passerait devant (les refus explicites sont evalues
    # avant les autorisations explicites). Le fermer casserait le partage.
    $steamExclu = Get-SteamInstallDir
    foreach ($root in @("$env:ProgramFiles", "${env:ProgramFiles(x86)}")) {
        if (-not (Test-Path $root)) { continue }
        foreach ($d in (Get-ChildItem $root -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($d.FullName -ieq $steamExclu) { continue }
            $acc = try { (Get-Acl $d.FullName).Access } catch { @() }
            # Par SID, et non par nom : S-1-5-32-545 = Utilisateurs,
            # S-1-5-11 = Utilisateurs authentifies, S-1-1-0 = Tout le monde.
            # Ces trois groupes incluent le compte du bac a sable, et leurs noms
            # changent avec la langue de Windows.
            $groupesLarges = @('S-1-5-32-545', 'S-1-5-11', 'S-1-1-0')
            $writable = $acc | Where-Object {
                $_.AccessControlType -eq 'Allow' -and
                ($_.FileSystemRights -match 'FullControl|Modify|Write') -and
                ($groupesLarges -contains (Get-AceSid $_))
            }
            if ($writable) {
                $out.Add([pscustomobject]@{
                    Path    = $d.FullName
                    Label   = $d.FullName
                    Note    = 'modifiable par tout utilisateur - recommande'
                    Checked = $true
                    Enabled = $true
                })
            }
        }
    }

    $out | Sort-Object Path
}

# ============================================================================
#  MOTEUR  (execute en administrateur, sans interface, pilote par un JSON)
# ============================================================================

$script:LogPath = ''

function Write-Log {
    param([string]$Message, [ValidateSet('info','ok','warn','err','head')][string]$Kind = 'info')
    $line = switch ($Kind) {
        'ok'   { "   [ok]    $Message" }
        'warn' { "   [!]     $Message" }
        'err'  { "   [ECHEC] $Message" }
        'head' { "`r`n== $Message ==" }
        default { "           $Message" }
    }
    if ($script:LogPath) { Add-Content -Path $script:LogPath -Value $line -Encoding UTF8 }
}

<#
    Autorise le bac a sable sur un dossier qu'on veut PARTAGER avec lui (Steam et
    ses bibliotheques). L'autorisation explicite l'emporte sur le refus herite
    d'un disque entier : c'est exactement ce qui permet de laisser passer Steam
    sans rouvrir le reste du disque.
    Renvoie $true si l'acces est en place (pose ou deja present).
#>
function Grant-SandboxAccess {
    param([string]$Path, $Sid)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $acl    = Get-Acl -LiteralPath $Path
    $sidStr = $Sid.Value
    foreach ($ace in $acl.Access) {
        if ($ace.AccessControlType -ne 'Allow') { continue }
        $ref = try { $ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value }
               catch { $ace.IdentityReference.Value }
        if ($ref -ne $sidStr) { continue }
        if ($ace.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ContainerInherit) { return $true }
    }
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $Sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $Path -AclObject $acl
    return $true
}

<#
    Tous les dossiers Steam a partager : l'installation elle-meme, les
    bibliotheques declarees dans libraryfolders.vdf, et celles trouvees sur les
    disques fixes. Sans ca, un jeu installe sur D: resterait invisible au bac a
    sable des que D: est ferme.
#>
function Get-SteamLibraryPaths {
    param([string]$SteamDir)
    $out = New-Object System.Collections.Generic.List[string]
    if ($SteamDir) { $out.Add($SteamDir) }

    $vdf = Join-Path $SteamDir 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        $raw = Get-Content -LiteralPath $vdf -Raw -ErrorAction SilentlyContinue
        if ($raw) {
            foreach ($m in [regex]::Matches($raw, '"([A-Za-z]:\\\\[^"]*)"')) {
                $p = $m.Groups[1].Value -replace '\\\\', '\'
                if (Test-Path -LiteralPath $p) { $out.Add($p) }
            }
        }
    }
    foreach ($v in (Get-Volume -ErrorAction SilentlyContinue |
                    Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' })) {
        $c = "$($v.DriveLetter):\SteamLibrary"
        if (Test-Path -LiteralPath $c) { $out.Add($c) }
    }
    $out | Select-Object -Unique
}

<#
    Script joue a la premiere ouverture de session du bac a sable, sous son
    identite et sans droits administrateur. Discord s installe dans le profil
    utilisateur, donc c est le bon moment et le bon contexte.
#>
function Write-BootstrapScript {
    param([string]$Path, [object[]]$Shortcuts, [bool]$WithDiscord)

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('$ErrorActionPreference = ''SilentlyContinue''')
    $lines.Add('$bureau = [Environment]::GetFolderPath(''Desktop'')')
    $lines.Add('$ws = New-Object -ComObject WScript.Shell')
    $lines.Add('$journal = Join-Path $env:TEMP ''evinco-premier-demarrage.log''')
    $lines.Add('function Note($m) { Add-Content $journal ((Get-Date -Format ''HH:mm:ss'') + ''  '' + $m) }')
    $lines.Add('Note ''--- premier demarrage ---''')

    foreach ($s in $Shortcuts) {
        $n = $s.Name -replace "'", "''"
        $t = $s.Target -replace "'", "''"
        $lines.Add("if (Test-Path '$t') { `$l = `$ws.CreateShortcut((Join-Path `$bureau '$n.lnk')); `$l.TargetPath = '$t'; `$l.WorkingDirectory = (Split-Path '$t'); `$l.Save(); Note 'raccourci $n' }")
    }

    if ($WithDiscord) {
        $lines.Add('Note ''telechargement de Discord...''')
        $lines.Add('$d = Join-Path $env:TEMP ''DiscordSetup.exe''')
        $lines.Add('try {')
        $lines.Add('    Invoke-WebRequest -Uri ''https://discord.com/api/download?platform=win'' -OutFile $d -UseBasicParsing -TimeoutSec 300')
        $lines.Add('    Note (''recu : '' + [math]::Round((Get-Item $d).Length/1MB,1) + '' Mo'')')
        $lines.Add('    Start-Process $d -ArgumentList ''-s'' -Wait')
        $lines.Add('    Note ''Discord installe''')
        $lines.Add('    Remove-Item $d -Force')
        $lines.Add('} catch { Note (''Discord a echoue : '' + $_.Exception.Message) }')
    }

    # la tache ne doit jouer qu une fois
    $lines.Add('Unregister-ScheduledTask -TaskName ''EvInco-PremierDemarrage'' -Confirm:$false')
    $lines.Add('Note ''--- termine ---''')

    Set-Content -Path $Path -Value ($lines -join "`r`n") -Encoding UTF8
}

function Invoke-Install {
    param($Cfg)

    New-Item -ItemType Directory -Path $script:BaseDir -Force | Out-Null

    # ------------------------------------------------------------------ 1
    Write-Log 'Compte bac a sable' 'head'
    $userName = $Cfg.UserName
    $existing = Get-LocalUser -Name $userName -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Log "Le compte « $userName » existe deja, il est reutilise." 'warn'
    } else {
        New-LocalUser -Name $userName -NoPassword -FullName $userName `
            -Description 'Compte isole' -AccountNeverExpires -ErrorAction Stop | Out-Null
        Set-LocalUser -Name $userName -PasswordNeverExpires $true -ErrorAction SilentlyContinue
        Write-Log "Compte « $userName » cree." 'ok'
    }

    # groupe Utilisateurs par SID : insensible a la langue de Windows
    try {
        Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $userName -ErrorAction Stop
        Write-Log 'Ajoute au groupe Utilisateurs (standard, pas administrateur).' 'ok'
    } catch { Write-Log 'Deja membre du groupe Utilisateurs.' }

    $sid = (Get-LocalUser -Name $userName).SID
    $nt  = $sid.Translate([System.Security.Principal.NTAccount])
    Write-Log "SID : $($sid.Value)"

    # garde-fou : un bac a sable administrateur n aurait aucun sens
    $admins = @((Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue).SID.Value)
    if ($admins -contains $sid.Value) {
        Write-Log "« $userName » est administrateur : le cloisonnement serait inutile. Arret." 'err'
        return
    }

    # ------------------------------------------------------------------ 2
    Write-Log 'Fermeture des dossiers' 'head'
    $applied = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Cfg.Paths) {
        if (-not (Test-Path -LiteralPath $p)) { Write-Log "absent, ignore : $p" 'warn'; continue }
        try {
            $acl = Get-Acl -LiteralPath $p
            $deja = $acl.Access | Where-Object {
                $_.AccessControlType -eq 'Deny' -and $_.IdentityReference.Value -eq $nt.Value }
            if ($deja) { Write-Log "deja ferme : $p"; $applied.Add($p); continue }
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Deny')))
            # Windows recopie le refus sur chaque sous-dossier et chaque fichier :
            # sur une bibliotheque de jeux cela prend plusieurs minutes. On annonce
            # donc le dossier AVANT, sinon l'interface parait figee.
            Write-Log "en cours : $p"
            Set-Acl -LiteralPath $p -AclObject $acl -ErrorAction Stop
            $applied.Add($p)
            Write-Log "ferme : $p" 'ok'
        } catch { Write-Log "$p -> $($_.Exception.Message)" 'err' }
    }
    Write-Log "$($applied.Count) dossier(s) ferme(s) sur $(@($Cfg.Paths).Count)."

    # ------------------------------------------------------------------ 3
    Write-Log 'Applications' 'head'
    $shortcuts = New-Object System.Collections.Generic.List[object]

    # Steam est la seule exception au cloisonnement : emplacement standard, et
    # autorisation explicite pour le bac a sable sur le dossier et les
    # bibliotheques. Les deux comptes voient donc la meme installation.
    $granted       = New-Object System.Collections.Generic.List[string]
    $steamDirFinal = ''

    if ($Cfg.InstallSteam) {
        $steamDir = Get-SteamInstallDir
        try {
            if (Test-Path (Join-Path $steamDir 'steam.exe')) {
                Write-Log "Steam deja installe dans $steamDir, reutilise." 'ok'
            } else {
                $setup = Join-Path $env:TEMP 'SteamSetup.exe'
                Write-Log 'Telechargement de Steam (source officielle Valve)...'
                Invoke-WebRequest -Uri $script:SteamUrl -OutFile $setup -UseBasicParsing -TimeoutSec 300
                Write-Log "recu : $([math]::Round((Get-Item $setup).Length/1MB,1)) Mo" 'ok'
                Write-Log 'Installation silencieuse a l emplacement standard...'
                # sans /D : Steam choisit son dossier par defaut, celui que les
                # outils savent trouver
                Start-Process $setup -ArgumentList '/S' -Wait -ErrorAction Stop
                Remove-Item $setup -Force -ErrorAction SilentlyContinue
            }

            if (Test-Path (Join-Path $steamDir 'steam.exe')) {
                $steamDirFinal = $steamDir
                $shortcuts.Add(@{ Name = 'Steam'; Target = (Join-Path $steamDir 'steam.exe') })
                foreach ($p in (Get-SteamLibraryPaths -SteamDir $steamDir)) {
                    if (Grant-SandboxAccess -Path $p -Sid $sid) {
                        $granted.Add($p)
                        Write-Log "acces partage : $p" 'ok'
                    } else {
                        Write-Log "acces partage impossible (absent) : $p" 'warn'
                    }
                }
                Write-Log 'Steam partage entre les deux comptes. Une bibliotheque ajoutee plus tard devra etre autorisee de la meme facon.' 'warn'

                # Le partage ouvre tout le dossier Steam, jetons de session
                # compris : config\loginusers.vdf et config\config.vdf
                # suffisent a entrer sur un compte sans mot de passe ni 2FA.
                # On repose donc un refus explicite sur config et userdata.
                # Un refus explicite l'emporte sur l'autorisation ci-dessus :
                # les jeux restent partages, les identifiants non.
                foreach ($prive in @('config', 'userdata')) {
                    $cible = Join-Path $steamDir $prive
                    if (-not (Test-Path -LiteralPath $cible)) { continue }
                    try {
                        $aclP = Get-Acl -LiteralPath $cible
                        $dejaRefuse = $aclP.Access | Where-Object {
                            $_.AccessControlType -eq 'Deny' -and $_.IdentityReference.Value -eq $nt.Value }
                        if (-not $dejaRefuse) {
                            $aclP.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                                $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Deny')))
                            Set-Acl -LiteralPath $cible -AclObject $aclP -ErrorAction Stop
                        }
                        # ajoute aux chemins suivis : l'annulation les rouvrira
                        $applied.Add($cible)
                        Write-Log "identifiants Steam proteges : $prive" 'ok'
                    } catch { Write-Log "protection de $cible : $($_.Exception.Message)" 'err' }
                }

            } else {
                Write-Log 'Steam : steam.exe introuvable apres installation.' 'err'
            }
        } catch { Write-Log "Steam : $($_.Exception.Message)" 'err' }
    }

    if ($Cfg.InstallZen) {
        $zenExe = Join-Path $env:ProgramFiles 'Zen Browser\zen.exe'
        if (Test-Path $zenExe) {
            $shortcuts.Add(@{ Name = 'Zen'; Target = $zenExe })
            Write-Log 'Zen Browser deja present sur la machine, raccourci ajoute.' 'ok'
        } else {
            try {
                $setup = Join-Path $env:TEMP 'zen-installer.exe'
                Write-Log 'Telechargement de Zen Browser (depot officiel GitHub)...'
                Invoke-WebRequest -UseBasicParsing -TimeoutSec 300 -OutFile $setup `
                    -Uri 'https://github.com/zen-browser/desktop/releases/latest/download/zen.installer.exe'
                Write-Log "recu : $([math]::Round((Get-Item $setup).Length/1MB,1)) Mo" 'ok'
                Start-Process $setup -ArgumentList '/S' -Wait -ErrorAction Stop
                if (Test-Path $zenExe) {
                    $shortcuts.Add(@{ Name = 'Zen'; Target = $zenExe })
                    Write-Log 'Zen Browser installe.' 'ok'
                } else { Write-Log 'Zen : binaire introuvable apres installation.' 'warn' }
                Remove-Item $setup -Force -ErrorAction SilentlyContinue
            } catch { Write-Log "Zen : $($_.Exception.Message)" 'err' }
        }
    }

    # ------------------------------------------------------------------ 4
    # Discord s installe dans le profil utilisateur et ne demande aucun droit
    # administrateur : on le laisse se poser a la premiere ouverture de session
    # du bac a sable, ou il atterrira au bon endroit.
    Write-Log 'Premiere ouverture de session' 'head'
    $bootstrap = Join-Path $script:BaseDir 'premier-demarrage.ps1'
    Write-BootstrapScript -Path $bootstrap -Shortcuts $shortcuts.ToArray() -WithDiscord ([bool]$Cfg.InstallDiscord)
    try {
        $a = New-ScheduledTaskAction -Execute 'powershell.exe' `
             -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $bootstrap + '"')
        $p = New-ScheduledTaskPrincipal -UserId $nt.Value -LogonType Interactive -RunLevel Limited
        $t = New-ScheduledTaskTrigger -AtLogOn -User $nt.Value
        $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
             -ExecutionTimeLimit ([TimeSpan]::FromHours(2)) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName 'EvInco-PremierDemarrage' -Action $a -Principal $p `
             -Trigger $t -Settings $s -Force -ErrorAction Stop | Out-Null
        Write-Log 'Tache de premiere ouverture enregistree (Discord + raccourcis).' 'ok'
    } catch { Write-Log "Tache de demarrage : $($_.Exception.Message)" 'err' }

    # ------------------------------------------------------------------ 5
    $moved = New-Object System.Collections.Generic.List[object]
    if ($Cfg.MoveShortcuts) {
        Write-Log 'Bureau public' 'head'
        $pub  = Join-Path $env:PUBLIC 'Desktop'
        $mine = Join-Path $env:USERPROFILE 'Desktop'
        foreach ($f in (Get-ChildItem $pub -Filter '*.lnk' -Force -ErrorAction SilentlyContinue)) {
            $dest = Join-Path $mine $f.Name
            try {
                if (Test-Path $dest) {
                    # vous aviez deja ce raccourci : on retire seulement la copie publique
                    Remove-Item $f.FullName -Force -ErrorAction Stop
                    $moved.Add(@{ From = $f.FullName; To = $dest; Kind = 'doublon' })
                } else {
                    Move-Item $f.FullName $dest -Force -ErrorAction Stop
                    $moved.Add(@{ From = $f.FullName; To = $dest; Kind = 'deplacement' })
                }
            } catch { Write-Log "$($f.Name) : $($_.Exception.Message)" 'warn' }
        }
        Write-Log "$($moved.Count) raccourci(s) deplace(s) vers votre bureau." 'ok'
    }

    # ---------------------------------------------------------------- 5 bis
    # Dossier de partage : la seule passerelle entre les deux comptes.
    # Deux sens separes, volontairement. Si le bac a sable pouvait ecrire la ou
    # VOUS deposez, il y planterait un executable que vous lanceriez ensuite
    # avec vos droits d'administrateur : tout le cloisonnement tomberait.
    Write-Log 'Dossier de partage' 'head'
    $partage = New-Object System.Collections.Generic.List[string]
    $racineP = Join-Path $env:SystemDrive 'Partage'
    $vers    = Join-Path $racineP "Vers-$userName"
    $depuis  = Join-Path $racineP "Depuis-$userName"
    try {
        foreach ($d in @($racineP, $vers, $depuis)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        $moi = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        foreach ($couple in @(@($racineP, 'ReadAndExecute'), @($vers, 'ReadAndExecute'), @($depuis, 'Modify'))) {
            $aclP = Get-Acl -LiteralPath $couple[0]
            $aclP.SetAccessRuleProtection($true, $false)      # on coupe l heritage de C:\
            foreach ($a in @($aclP.Access)) { [void]$aclP.RemoveAccessRule($a) }
            foreach ($s in @('S-1-5-18', 'S-1-5-32-544')) {
                $aclP.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier $s), 'FullControl',
                    'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            }
            $aclP.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $moi, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            $aclP.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $sid, $couple[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            Set-Acl -LiteralPath $couple[0] -AclObject $aclP -ErrorAction Stop
            $partage.Add($couple[0])
        }
        $notice = "DOSSIER DE PARTAGE`r`n==================`r`n`r`n" +
                  "Vers-$userName : vous y deposez, $userName peut seulement LIRE et copier.`r`n" +
                  "Il ne peut rien y ecrire, donc il ne peut pas y laisser un programme`r`n" +
                  "piege que vous lanceriez avec vos droits.`r`n`r`n" +
                  "Depuis-$userName : $userName y depose, vous recuperez.`r`n" +
                  "Ne lancez JAMAIS un executable depuis ce dossier avec votre session :`r`n" +
                  "c est le seul endroit ou il peut ecrire chez vous."
        Set-Content -Path (Join-Path $racineP 'A-LIRE.txt') -Value $notice -Encoding UTF8
        Write-Log "vous deposez dans $vers, il y lit seulement" 'ok'
        Write-Log "il depose dans $depuis, vous y lisez" 'ok'
        try {
            $wsP = New-Object -ComObject WScript.Shell
            $lnkP = $wsP.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) "Partage $userName.lnk"))
            $lnkP.TargetPath = $vers; $lnkP.IconLocation = 'shell32.dll,146'; $lnkP.Save()
        } catch { }
    } catch { Write-Log "partage : $($_.Exception.Message)" 'err' }

    # ------------------------------------------------------------------ 6
    Write-Log 'Trace de l installation' 'head'

    # Qui a cree ce compte ? Si une trace precedente dit que c'est cet outil, on
    # le retient : sinon, relancer l'installeur une deuxieme fois lui ferait
    # oublier qu'il a le droit de supprimer le compte a la desinstallation.
    $creeParOutil = (-not $existing)
    if (-not $creeParOutil -and (Test-Path $script:StateFile)) {
        try {
            $ancien = Get-Content $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if (($ancien.UserName -ieq $userName) -and $ancien.UserCreated) {
                $creeParOutil = $true
                Write-Log 'Une trace precedente indique que ce compte a ete cree par cet outil.'
            }
        } catch { }
    }

    $state = [ordered]@{
        Date        = (Get-Date).ToString('o')
        UserName    = $userName
        UserSid     = $sid.Value
        UserCreated = $creeParOutil
        # .ToArray() et non @(...) : sur PowerShell 5.1, @() applique a une
        # List[object] contenant des tables de hachage leve
        # « Les types des arguments ne correspondent pas ».
        Paths       = $applied.ToArray()
        MovedLinks  = $moved.ToArray()
        Granted     = $granted.ToArray()
        Partage     = $partage.ToArray()
        SteamDir    = $steamDirFinal
        Tasks       = @('EvInco-PremierDemarrage')
    }
    $state | ConvertTo-Json -Depth 6 | Set-Content -Path $script:StateFile -Encoding UTF8
    Write-Log "Ecrite dans $script:StateFile" 'ok'

    Write-Log 'TERMINE' 'head'
    Write-Log "Deconnectez-vous, puis ouvrez une session « $userName »."
    if ($Cfg.InstallDiscord) { Write-Log 'Discord s installera tout seul a cette premiere ouverture.' }
}

<#
    Annulation : retire les refus poses, les partages, les taches, le compte si
    nous l avons cree, et remet les raccourcis du bureau public la ou ils etaient.
#>
function Invoke-Revert {
    param($Cfg)

    if (-not (Test-Path $script:StateFile)) {
        Write-Log "Aucune trace d installation ($script:StateFile). Rien a annuler." 'err'
        return
    }
    $st = Get-Content $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json

    Write-Log 'Reouverture des dossiers' 'head'
    $sid = New-Object System.Security.Principal.SecurityIdentifier $st.UserSid
    foreach ($p in $st.Paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try {
            $acl = Get-Acl -LiteralPath $p
            $n = 0
            foreach ($ace in @($acl.Access)) {
                if ($ace.AccessControlType -eq 'Deny' -and $ace.IdentityReference.Value -match $st.UserName) {
                    [void]$acl.RemoveAccessRule($ace); $n++
                }
            }
            if ($n) { Set-Acl -LiteralPath $p -AclObject $acl -ErrorAction Stop; Write-Log "rouvert : $p" 'ok' }
        } catch { Write-Log "$p -> $($_.Exception.Message)" 'err' }
    }

    Write-Log 'Acces partages (Steam)' 'head'
    foreach ($p in @($st.Granted)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        try {
            $acl = Get-Acl -LiteralPath $p
            # retire d'un coup toutes les autorisations explicites du bac a sable
            $acl.PurgeAccessRules($sid)
            Set-Acl -LiteralPath $p -AclObject $acl -ErrorAction Stop
            Write-Log "partage retire : $p" 'ok'
        } catch { Write-Log "$p -> $($_.Exception.Message)" 'err' }
    }

    Write-Log 'Dossier de partage' 'head'
    # du plus profond vers la racine, sinon un dossier parent n'est jamais vide
    foreach ($p in (@($st.Partage) | Sort-Object -Property Length -Descending)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        try {
            $reste = Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -ne 'A-LIRE.txt' }
            if (-not $reste) {
                Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop
                Write-Log "supprime : $p" 'ok'
            } else {
                $aclP = Get-Acl -LiteralPath $p
                $aclP.PurgeAccessRules($sid)
                Set-Acl -LiteralPath $p -AclObject $aclP -ErrorAction Stop
                Write-Log "conserve, il contient vos fichiers ; acces retire : $p" 'warn'
            }
        } catch { Write-Log "$p -> $($_.Exception.Message)" 'warn' }
    }

    Write-Log 'Raccourcis du bureau public' 'head'
    foreach ($m in $st.MovedLinks) {
        try {
            if ((Test-Path $m.To) -and -not (Test-Path $m.From)) {
                if ($m.Kind -eq 'doublon') {
                    # le fichier public avait ete supprime, pas deplace : on le recree
                    Copy-Item $m.To $m.From -Force -ErrorAction Stop
                    Write-Log "recree : $(Split-Path $m.From -Leaf)" 'ok'
                } else {
                    Move-Item $m.To $m.From -Force -ErrorAction Stop
                    Write-Log "remis : $(Split-Path $m.From -Leaf)" 'ok'
                }
            }
        } catch { Write-Log "$($m.From) -> $($_.Exception.Message)" 'warn' }
    }

    Write-Log 'Taches planifiees' 'head'
    foreach ($t in $st.Tasks) {
        try { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction Stop; Write-Log "supprimee : $t" 'ok' }
        catch { Write-Log "$t : deja absente." }
    }

    if ($Cfg.RemoveAccount) {
        Write-Log 'Compte' 'head'
        if ($st.UserCreated) {
            try {
                Remove-LocalUser -Name $st.UserName -ErrorAction Stop
                Write-Log "Compte « $($st.UserName) » supprime." 'ok'
                Write-Log "Son profil reste sur le disque : C:\Users\$($st.UserName)" 'warn'
            } catch { Write-Log "Suppression du compte : $($_.Exception.Message)" 'err' }
        } else {
            Write-Log 'Le compte existait avant l installation, il est conserve.' 'warn'
        }
    }

    Remove-Item $script:StateFile -Force -ErrorAction SilentlyContinue
    Write-Log 'ANNULATION TERMINEE' 'head'
}

function Invoke-Worker {
    param([string]$ConfigPath)
    $cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:LogPath = $cfg.LogPath
    try {
        if ($cfg.Action -eq 'revert') { Invoke-Revert -Cfg $cfg } else { Invoke-Install -Cfg $cfg }
    } catch {
        Write-Log $_.Exception.Message 'err'
    } finally {
        Add-Content -Path $script:LogPath -Value '::FIN::' -Encoding UTF8
    }
}

# ============================================================================
#  INTERFACE  (non elevee : le verrou du mot de passe doit tomber avant l UAC)
# ============================================================================

function Show-Interface {

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$xamlText = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="EvInco" Width="980" Height="750"
        WindowStartupLocation="CenterScreen" ResizeMode="CanResize"
        Background="#0D1117" FontFamily="Segoe UI"
        TextOptions.TextFormattingMode="Display" UseLayoutRounding="True">
  <Window.Resources>
    <SolidColorBrush x:Key="Carte"  Color="#161B22"/>
    <SolidColorBrush x:Key="Trait"  Color="#272E3A"/>
    <SolidColorBrush x:Key="Texte"  Color="#E6EDF3"/>
    <SolidColorBrush x:Key="Doux"   Color="#8B949E"/>
    <SolidColorBrush x:Key="Accent" Color="#7C5CFF"/>

    <Style TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Texte}"/>
      <Setter Property="FontSize" Value="13"/>
    </Style>

    <Style x:Key="Titre" TargetType="TextBlock">
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="{StaticResource Texte}"/>
      <Setter Property="Margin" Value="0,0,0,2"/>
    </Style>

    <Style x:Key="SousTitre" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{StaticResource Doux}"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="0,0,0,10"/>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{StaticResource Texte}"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Margin" Value="0,4,0,4"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>

    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{StaticResource Texte}"/>
      <Setter Property="Background" Value="#21262D"/>
      <Setter Property="BorderBrush" Value="{StaticResource Trait}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="16,9"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding Border***Brush}" BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#2D333B"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.4"/>
                <Setter Property="Cursor" Value="Arrow"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Principal" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#7C5CFF"/>
      <Setter Property="BorderBrush" Value="#8B6EFF"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="26,10"/>
    </Style>
  </Window.Resources>

  <Grid>
    <!-- ============== VUE 1 : REGLAGES ============== -->
    <Grid x:Name="VueReglages">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <!-- en-tete -->
      <Border Grid.Row="0" Background="#11161D" BorderBrush="{StaticResource Trait}" BorderThickness="0,0,0,1" Padding="26,20">
        <StackPanel>
          <TextBlock Text="EvInco" FontSize="21" FontWeight="SemiBold"/>
          <TextBlock Style="{StaticResource SousTitre}" Margin="0,4,0,0"
                     Text="Crée un second compte Windows, sans droits d'administrateur, pour y faire tourner ce en quoi vous n'avez pas confiance. Ce compte ne pourra pas lire vos fichiers, vos mots de passe ni vos sessions."/>
        </StackPanel>
      </Border>

      <!-- verrou mot de passe -->
      <Border x:Name="Banniere" Grid.Row="1" Margin="26,18,26,0" CornerRadius="10" Padding="18,14"
              Background="#2A1215" BorderBrush="#F85149" BorderThickness="1">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <StackPanel Grid.Column="0">
            <TextBlock x:Name="BanniereTitre" Text="Votre compte n'a pas de mot de passe" FontWeight="SemiBold" FontSize="14"/>
            <TextBlock x:Name="BanniereTexte" Style="{StaticResource SousTitre}" Margin="0,5,14,0" Text="..."/>
          </StackPanel>
          <Button x:Name="BtnRecheck" Grid.Column="1" Content="Revérifier" VerticalAlignment="Center"/>
        </Grid>
      </Border>

      <!-- corps -->
      <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" Margin="26,18,26,0" Padding="0,0,10,0">
        <StackPanel>

          <Border Background="{StaticResource Carte}" BorderBrush="{StaticResource Trait}" BorderThickness="1" CornerRadius="10" Padding="18" Margin="0,0,0,14">
            <StackPanel>
              <TextBlock Style="{StaticResource Titre}" Text="Nom du compte"/>
              <TextBlock Style="{StaticResource SousTitre}" Text="Il sera créé sans mot de passe et sans droits d'administrateur."/>
              <TextBox x:Name="ChampNom" Text="JeuTest" Background="#0A0E14" Foreground="#E6EDF3"
                       BorderBrush="{StaticResource Trait}" BorderThickness="1" Padding="10,8" FontSize="13" Width="260" HorizontalAlignment="Left"/>
            </StackPanel>
          </Border>

          <Border Background="{StaticResource Carte}" BorderBrush="{StaticResource Trait}" BorderThickness="1" CornerRadius="10" Padding="18" Margin="0,0,0,14">
            <StackPanel>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                  <TextBlock Style="{StaticResource Titre}" Text="Dossiers à fermer au bac à sable"/>
                  <TextBlock Style="{StaticResource SousTitre}" Text="Windows, Program Files et les dossiers système ne sont pas proposés : les fermer rendrait le compte inutilisable. Steam est traité à part."/>
                </StackPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Top">
                  <Button x:Name="BtnTout" Content="Tout cocher" Padding="12,6" Margin="0,0,8,0"/>
                  <Button x:Name="BtnRien" Content="Tout décocher" Padding="12,6"/>
                </StackPanel>
              </Grid>
              <Border Background="#0A0E14" BorderBrush="{StaticResource Trait}" BorderThickness="1" CornerRadius="8" Padding="12" MaxHeight="260">
                <ScrollViewer VerticalScrollBarVisibility="Auto">
                  <StackPanel x:Name="ListeDossiers"/>
                </ScrollViewer>
              </Border>
            </StackPanel>
          </Border>

          <Border Background="{StaticResource Carte}" BorderBrush="{StaticResource Trait}" BorderThickness="1" CornerRadius="10" Padding="18" Margin="0,0,0,14">
            <StackPanel>
              <TextBlock Style="{StaticResource Titre}" Text="Applications à installer dans le bac à sable"/>
              <TextBlock Style="{StaticResource SousTitre}" Text="Téléchargées depuis leurs sites officiels au moment de l'installation."/>
              <CheckBox x:Name="OptSteam"   IsChecked="True" Content="Steam — à l'emplacement standard, partagé entre les deux comptes"/>
              <TextBlock Style="{StaticResource SousTitre}" Margin="26,2,0,8"
                         Text="Seule exception au cloisonnement : Steam et ses dossiers de jeux restent accessibles au bac à sable, même sur un disque fermé. Sans cela, les outils qui passent par steamapps ne trouvent plus rien."/>
              <CheckBox x:Name="OptDiscord" IsChecked="True" Content="Discord — posé à la première ouverture de la session"/>
              <CheckBox x:Name="OptZen"     IsChecked="True" Content="Zen Browser — téléchargé depuis le dépôt officiel, ou réutilisé s'il est déjà sur la machine"/>
            </StackPanel>
          </Border>

          <Border Background="{StaticResource Carte}" BorderBrush="{StaticResource Trait}" BorderThickness="1" CornerRadius="10" Padding="18" Margin="0,0,0,18">
            <StackPanel>
              <TextBlock Style="{StaticResource Titre}" Text="Options"/>
              <CheckBox x:Name="OptRaccourcis" IsChecked="True"
                        Content="Déplacer les raccourcis du bureau public vers mon bureau"/>
              <TextBlock Style="{StaticResource SousTitre}" Margin="26,2,0,0"
                         Text="Ces raccourcis s'affichent dans tous les comptes. Les déplacer chez vous les retire du bac à sable sans rien vous faire perdre."/>
            </StackPanel>
          </Border>

        </StackPanel>
      </ScrollViewer>

      <!-- pied -->
      <Border Grid.Row="3" Background="#11161D" BorderBrush="{StaticResource Trait}" BorderThickness="0,1,0,0" Padding="26,16">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBlock x:Name="Etat" Grid.Column="0" VerticalAlignment="Center" Foreground="#8B949E" Text=""/>
          <StackPanel Grid.Column="1" Orientation="Horizontal">
            <Button x:Name="BtnAnnulerInstall" Content="Tout désinstaller" Margin="0,0,10,0"/>
            <Button x:Name="BtnQuitter" Content="Fermer" Margin="0,0,10,0"/>
            <Button x:Name="BtnInstaller" Content="Installer" Style="{StaticResource Principal}"/>
          </StackPanel>
        </Grid>
      </Border>
    </Grid>

    <!-- ============== VUE 2 : PROGRESSION ============== -->
    <Grid x:Name="VueProgression" Visibility="Collapsed" Background="#0D1117">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <Border Grid.Row="0" Background="#11161D" BorderBrush="{StaticResource Trait}" BorderThickness="0,0,0,1" Padding="26,20">
        <StackPanel>
          <TextBlock x:Name="ProgTitre" Text="Installation en cours" FontSize="19" FontWeight="SemiBold"/>
          <TextBlock x:Name="ProgSous" Style="{StaticResource SousTitre}" Margin="0,4,0,0"
                     Text="Acceptez la fenêtre de Windows qui demande l'autorisation. Le téléchargement peut prendre quelques minutes."/>
          <StackPanel x:Name="BlocAttente" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,2,0,0">
            <Grid Width="17" Height="17" Margin="0,0,10,0" RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <RotateTransform x:Name="Rotation" Angle="0"/>
              </Grid.RenderTransform>
              <Grid.Triggers>
                <EventTrigger RoutedEvent="Grid.Loaded">
                  <BeginStoryboard>
                    <Storyboard RepeatBehavior="Forever">
                      <DoubleAnimation Storyboard.TargetName="Rotation" Storyboard.TargetProperty="Angle"
                                       From="0" To="360" Duration="0:0:1.1"/>
                    </Storyboard>
                  </BeginStoryboard>
                </EventTrigger>
              </Grid.Triggers>
              <Ellipse Stroke="#272E3A" StrokeThickness="2.5"/>
              <Ellipse Stroke="#7C5CFF" StrokeThickness="2.5" StrokeDashArray="5 11" StrokeDashCap="Round"/>
            </Grid>
            <TextBlock x:Name="TexteAttente" Text="Veuillez patienter…" Foreground="#C9D1D9"
                       FontWeight="SemiBold" VerticalAlignment="Center"/>
          </StackPanel>
        </StackPanel>
      </Border>
      <Border Grid.Row="1" Margin="26,18" Background="#0A0E14" BorderBrush="{StaticResource Trait}" BorderThickness="1" CornerRadius="10">
        <ScrollViewer x:Name="ZoneDefilement" VerticalScrollBarVisibility="Auto" Padding="14">
          <TextBlock x:Name="Journal" FontFamily="Consolas" FontSize="12.5" Foreground="#C9D1D9" TextWrapping="NoWrap" Text=""/>
        </ScrollViewer>
      </Border>
      <Border Grid.Row="2" Background="#11161D" BorderBrush="{StaticResource Trait}" BorderThickness="0,1,0,0" Padding="26,16">
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
          <Button x:Name="BtnFini" Content="Terminer" Style="{StaticResource Principal}" IsEnabled="False"/>
        </StackPanel>
      </Border>
    </Grid>
  </Grid>
</Window>
'@

# le modele de bouton contient un marqueur pour eviter une collision de nom
$xamlText = $xamlText.Replace('Border***Brush', 'BorderBrush')

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xamlText)
$win = [Windows.Markup.XamlReader]::Load($reader)

# Icone de la fenetre et de la barre des taches, embarquee en base64 : un .bat
# ne peut pas porter d'icone de fichier, et on tient a rester sur un seul fichier.
$icoB64 = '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'
try {
    $tmpIco = Join-Path $env:TEMP 'EvInco.ico'
    [IO.File]::WriteAllBytes($tmpIco, [Convert]::FromBase64String($icoB64))
    $win.Icon = New-Object Windows.Media.Imaging.BitmapImage ([Uri]$tmpIco)
} catch { }

# --- recuperation des controles -------------------------------------------
$ctl = @{}
foreach ($n in @('VueReglages','VueProgression','Banniere','BanniereTitre','BanniereTexte','BtnRecheck',
                 'ChampNom','ListeDossiers','BtnTout','BtnRien','OptSteam','OptDiscord','OptZen',
                 'OptRaccourcis','Etat','BtnInstaller','BtnQuitter','BtnAnnulerInstall',
                 'ProgTitre','ProgSous','Journal','ZoneDefilement','BtnFini',
                 'BlocAttente','TexteAttente')) {
    $ctl[$n] = $win.FindName($n)
}

# --- cases a cocher des dossiers ------------------------------------------
$cibles = @(Get-BlockableTargets)
$cases  = New-Object System.Collections.Generic.List[object]
foreach ($t in $cibles) {
    $cb = New-Object Windows.Controls.CheckBox
    $cb.IsChecked = $t.Checked
    $cb.Tag = $t.Path
    if ($t.Note) {
        $sp = New-Object Windows.Controls.StackPanel
        $sp.Orientation = 'Horizontal'
        $t1 = New-Object Windows.Controls.TextBlock
        $t1.Text = $t.Label
        $t2 = New-Object Windows.Controls.TextBlock
        $t2.Text = '   ' + $t.Note
        $t2.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0xD2,0x99,0x22))
        $t2.FontSize = 11.5
        [void]$sp.Children.Add($t1); [void]$sp.Children.Add($t2)
        $cb.Content = $sp
    } else {
        $cb.Content = $t.Label
    }
    [void]$ctl.ListeDossiers.Children.Add($cb)
    $cases.Add($cb)
}

# --- verrou du mot de passe -----------------------------------------------
$script:GateOk = $false

$majVerrou = {
    $admin = Test-CanElevate
    $pw    = Get-PasswordState
    $rouge = [Windows.Media.Color]::FromRgb(0xF8,0x51,0x49)
    $vert  = [Windows.Media.Color]::FromRgb(0x3F,0xB9,0x50)

    # les deux verdicts sont affiches en permanence, meme quand un seul bloque :
    # sinon on ne sait pas ce qui va et ce qui ne va pas.
    $ligneMdp = if ($pw.Ok) { "Mot de passe : present. $($pw.Message)" }
                else        { "Mot de passe : AUCUN sur le compte « $env:USERNAME »." }
    $ligneAdm = if ($admin) { "Droits d'administrateur : disponibles. Windows demandera l'autorisation au moment d'installer." }
                else        { "Droits d'administrateur : ce compte n'appartient pas au groupe Administrateurs." }

    $script:GateOk = ($pw.Ok -and $admin)

    if ($script:GateOk) {
        $ctl.Banniere.Background  = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0x0E,0x24,0x16))
        $ctl.Banniere.BorderBrush = New-Object Windows.Media.SolidColorBrush $vert
        $ctl.BanniereTitre.Text = 'Votre compte est protégé'
        $ctl.BanniereTexte.Text = "$ligneMdp`n$ligneAdm"
    }
    else {
        $ctl.Banniere.Background  = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0x2A,0x12,0x15))
        $ctl.Banniere.BorderBrush = New-Object Windows.Media.SolidColorBrush $rouge
        if (-not $pw.Ok) {
            $ctl.BanniereTitre.Text = "Impossible de continuer : votre compte n'a pas de mot de passe"
            $detail = "Sans mot de passe sur « $env:USERNAME », n'importe quel programme lancé depuis le bac à sable obtient les droits d'administrateur en appuyant sur Entrée, et tout le cloisonnement devient inutile.`n`nAppuyez sur Ctrl+Alt+Suppr, choisissez « Modifier un mot de passe », laissez l'ancien vide et saisissez-en un nouveau. Revenez ensuite ici et cliquez sur Revérifier.`n`nN'utilisez pas la ligne de commande : une réinitialisation par un administrateur peut rendre illisibles vos mots de passe enregistrés dans le navigateur."
        } else {
            $ctl.BanniereTitre.Text = "Impossible de continuer : ce compte ne peut pas obtenir les droits d'administrateur"
            $detail = "Créer un compte et modifier des permissions exige un compte membre du groupe Administrateurs. Ouvrez une session administrateur et relancez cet installeur."
        }
        $ctl.BanniereTexte.Text = "$ligneMdp`n$ligneAdm`n`n$detail"
    }

    $ctl.BtnInstaller.IsEnabled = $script:GateOk
    $ctl.BtnAnnulerInstall.IsEnabled = $script:GateOk
    $ctl.Etat.Text =
        if     ($script:GateOk) { "$($cases.Count) dossiers détectés." }
        elseif (-not $pw.Ok)    { "Installation bloquée : définissez un mot de passe, puis cliquez sur Revérifier." }
        else                    { "Installation bloquée : ce compte n'est pas administrateur." }
}
& $majVerrou

$ctl.BtnRecheck.Add_Click($majVerrou)
$ctl.BtnTout.Add_Click({ foreach ($c in $cases) { $c.IsChecked = $true } })
$ctl.BtnRien.Add_Click({ foreach ($c in $cases) { $c.IsChecked = $false } })
$ctl.BtnQuitter.Add_Click({ $win.Close() })
$ctl.BtnFini.Add_Click({ $win.Close() })

# --- lancement du moteur en administrateur, et suivi du journal ------------

$script:Timer = $null

function Start-Engine {
    param([string]$Action, [bool]$RemoveAccount = $false)

    $nom = ($ctl.ChampNom.Text).Trim()
    if ($Action -eq 'install') {
        if (-not $nom) { [Windows.MessageBox]::Show('Donnez un nom au compte.', 'EvInco', 'OK', 'Warning') | Out-Null; return }
        if ($nom -notmatch '^[A-Za-z0-9_-]{1,20}$') {
            [Windows.MessageBox]::Show("Nom invalide : lettres, chiffres, tiret et souligné seulement, 20 caractères au plus.", 'EvInco', 'OK', 'Warning') | Out-Null; return
        }
        if ($nom -ieq $env:USERNAME) {
            [Windows.MessageBox]::Show("Ce nom est celui de votre propre compte. Choisissez-en un autre.", 'EvInco', 'OK', 'Warning') | Out-Null; return
        }
    }

    $chemins = @()
    foreach ($c in $cases) { if ($c.IsChecked) { $chemins += [string]$c.Tag } }

    if ($Action -eq 'install' -and $chemins.Count -eq 0) {
        $r = [Windows.MessageBox]::Show("Aucun dossier ne sera fermé. Le compte sera créé mais ne protégera rien. Continuer ?",
             'EvInco', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
    }

    $travail = Join-Path $env:TEMP ('evinco-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Path $travail -Force | Out-Null
    $journal = Join-Path $travail 'journal.log'
    $config  = Join-Path $travail 'config.json'
    Set-Content -Path $journal -Value '' -Encoding UTF8

    [ordered]@{
        Action         = $Action
        UserName       = $nom
        Paths          = $chemins
        InstallSteam   = [bool]$ctl.OptSteam.IsChecked
        InstallDiscord = [bool]$ctl.OptDiscord.IsChecked
        InstallZen     = [bool]$ctl.OptZen.IsChecked
        MoveShortcuts  = [bool]$ctl.OptRaccourcis.IsChecked
        RemoveAccount  = $RemoveAccount
        LogPath        = $journal
    } | ConvertTo-Json -Depth 5 | Set-Content -Path $config -Encoding UTF8

    # on bascule sur la vue de progression AVANT l UAC, pour que la fenetre
    # explique ce qui se passe pendant que Windows demande l autorisation
    $ctl.VueReglages.Visibility   = 'Collapsed'
    $ctl.VueProgression.Visibility = 'Visible'
    if ($Action -eq 'revert') {
        $ctl.ProgTitre.Text = 'Annulation en cours'
        $ctl.ProgSous.Text  = "Les dossiers vont être rouverts et les tâches supprimées. Acceptez la fenêtre d'autorisation de Windows."
    }
    $ctl.Journal.Text = "Demande d'autorisation à Windows..." + [Environment]::NewLine

    # ce fichier est un .bat qui contient aussi ce script : on depose une
    # copie .ps1 dans le dossier de travail pour la relancer en administrateur
    $moi = Join-Path $travail 'moteur.ps1'
    Copy-Item -LiteralPath $PSCommandPath -Destination $moi -Force
    try {
        $proc = Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop `
                -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', "`"$moi`"", '-Worker', "`"$config`"")
    } catch {
        $ctl.Journal.Text += [Environment]::NewLine + "Autorisation refusée. Rien n'a été modifié." + [Environment]::NewLine +
                             "Relancez l'installeur et acceptez la fenêtre de Windows."
        $ctl.BlocAttente.Visibility = 'Collapsed'
        $ctl.BtnFini.IsEnabled = $true
        $ctl.ProgTitre.Text = 'Interrompu'
        return
    }

    # Suivi du journal. ATTENTION : Start-Engine aura rendu la main avant le
    # premier tic, donc ses variables locales n existeront plus. Tout ce dont
    # le minuteur a besoin passe par la portee script, sinon il lit $null et
    # l affichage reste fige indefiniment.
    $script:WJournal = $journal
    $script:WProc    = $proc
    $script:WAction  = $Action
    $script:WNom     = $nom
    $script:WGrace   = 0
    $script:WStart   = Get-Date
    $ctl.BlocAttente.Visibility = 'Visible'

    $script:Timer = New-Object Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(400)
    $script:Timer.Add_Tick({
        $texte = ''
        try { $texte = [IO.File]::ReadAllText($script:WJournal) } catch { }
        $fini = $texte -match '::FIN::'
        if ($fini) { $texte = $texte -replace '::FIN::', '' }
        if ($texte.Trim()) {
            $ctl.Journal.Text = $texte.TrimEnd()
            $ctl.ZoneDefilement.ScrollToEnd()
        }

        if (-not $fini) {
            $e = (Get-Date) - $script:WStart
            $duree = if ($e.TotalMinutes -ge 1) { '{0} min {1:00} s' -f [int]$e.TotalMinutes, $e.Seconds }
                     else                       { '{0} s' -f [int]$e.TotalSeconds }
            $ctl.TexteAttente.Text = "Veuillez patienter…  ($duree)"
        }

        $mort = $false
        if (-not $fini -and $script:WProc.HasExited) {
            # quelques tics de grace, le temps que les dernieres lignes soient ecrites
            $script:WGrace++
            if ($script:WGrace -gt 6) { $mort = $true }
        }

        if ($fini -or $mort) {
            $script:Timer.Stop()
            $ctl.BlocAttente.Visibility = 'Collapsed'
            $ctl.BtnFini.IsEnabled = $true
            $echecs = ([regex]::Matches($texte, '\[ECHEC\]')).Count
            if ($mort) {
                $ctl.ProgTitre.Text = 'Le moteur s est arrete avant la fin'
                $ctl.ProgSous.Text  = "Code de sortie $($script:WProc.ExitCode). Rien n a forcement ete applique : lisez le journal ci-dessous."
                if (-not $texte.Trim()) { $ctl.Journal.Text = "Le moteur n a rien ecrit. Journal attendu :`n$($script:WJournal)" }
            }
            elseif ($script:WAction -eq 'revert') {
                $ctl.ProgTitre.Text = 'Annulation terminee'
                $ctl.ProgSous.Text  = 'Les refus ont ete retires.'
            }
            elseif ($echecs -gt 0) {
                $ctl.ProgTitre.Text = "Termine, avec $echecs erreur(s)"
                $ctl.ProgSous.Text  = 'Lisez le detail ci-dessous : le reste a bien ete applique.'
            }
            else {
                $ctl.ProgTitre.Text = 'Installation terminee'
                $ctl.ProgSous.Text  = "Deconnectez-vous, puis ouvrez une session « $($script:WNom) » pour finir la mise en place."
            }
        }
    })
    $script:Timer.Start()
}

$ctl.BtnInstaller.Add_Click({ Start-Engine -Action 'install' })

$ctl.BtnAnnulerInstall.Add_Click({
    $r = [Windows.MessageBox]::Show(
        "Retirer tous les blocages posés par cet outil et remettre les raccourcis du bureau public ?" + [Environment]::NewLine + [Environment]::NewLine +
        "Répondez Oui pour supprimer aussi le compte, Non pour le garder.",
        'Tout désinstaller', 'YesNoCancel', 'Question')
    if ($r -eq 'Cancel') { return }
    Start-Engine -Action 'revert' -RemoveAccount:($r -eq 'Yes')
})

[void]$win.ShowDialog()
}

# ============================================================================
#  POINT D ENTREE
# ============================================================================

if ($Worker) {
    Invoke-Worker -ConfigPath $Worker
} else {
    try {
        Show-Interface
    } catch {
        Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
        $m = "L'interface n'a pas pu démarrer." + [Environment]::NewLine + [Environment]::NewLine + $_.Exception.Message
        try { [Windows.MessageBox]::Show($m, 'EvInco', 'OK', 'Error') | Out-Null } catch { Write-Host $m }
        exit 1
    }
}