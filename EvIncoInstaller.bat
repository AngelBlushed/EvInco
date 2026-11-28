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
    foreach ($root in @("$env:ProgramFiles", "${env:ProgramFiles(x86)}")) {
        if (-not (Test-Path $root)) { continue }
        foreach ($d in (Get-ChildItem $root -Directory -Force -ErrorAction SilentlyContinue)) {
            $acc = try { (Get-Acl $d.FullName).Access } catch { @() }
            $writable = $acc | Where-Object {
                $_.AccessControlType -eq 'Allow' -and
                ($_.IdentityReference.Value.EndsWith('\Utilisateurs') -or $_.IdentityReference.Value.EndsWith('\Users')) -and
                ($_.FileSystemRights -match 'FullControl|Modify|Write')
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

# Donne au compte bac a sable les pleins droits sur un dossier qui lui est propre.
function Grant-SandboxAccess {
    param([string]$Path, $Sid)
    $acl = Get-Acl -LiteralPath $Path
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $Sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $Path -AclObject $acl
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

    if ($Cfg.InstallSteam) {
        # Steam a part, volontairement : une installation neuve, sans aucun
        # fichier de session de l administrateur.
        $steamDir = Join-Path $script:BaseDir "Steam-$userName"
        try {
            $setup = Join-Path $env:TEMP 'SteamSetup.exe'
            Write-Log 'Telechargement de Steam (source officielle Valve)...'
            Invoke-WebRequest -Uri $script:SteamUrl -OutFile $setup -UseBasicParsing -TimeoutSec 300
            Write-Log "recu : $([math]::Round((Get-Item $setup).Length/1MB,1)) Mo" 'ok'
            Write-Log 'Installation silencieuse...'
            Start-Process $setup -ArgumentList @('/S', "/D=$steamDir") -Wait -ErrorAction Stop
            if (Test-Path (Join-Path $steamDir 'steam.exe')) {
                Grant-SandboxAccess -Path $steamDir -Sid $sid
                $shortcuts.Add(@{ Name = 'Steam'; Target = (Join-Path $steamDir 'steam.exe') })
                Write-Log "Steam installe dans $steamDir" 'ok'
            } else {
                Write-Log 'Steam : steam.exe introuvable apres installation.' 'err'
            }
            Remove-Item $setup -Force -ErrorAction SilentlyContinue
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
        Tasks       = @('EvInco-PremierDemarrage')
        SteamDir    = $(if ($Cfg.InstallSteam) { Join-Path $script:BaseDir "Steam-$userName" } else { '' })
    }
    $state | ConvertTo-Json -Depth 6 | Set-Content -Path $script:StateFile -Encoding UTF8
    Write-Log "Ecrite dans $script:StateFile" 'ok'

    Write-Log 'TERMINE' 'head'
    Write-Log "Deconnectez-vous, puis ouvrez une session « $userName »."
    if ($Cfg.InstallDiscord) { Write-Log 'Discord s installera tout seul a cette premiere ouverture.' }
}

<#
    Annulation : retire les refus poses, les taches, le compte si nous l avons
    cree, et remet les raccourcis du bureau public la ou ils etaient.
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
                  <TextBlock Style="{StaticResource SousTitre}" Text="Windows, Program Files et les dossiers système ne sont pas proposés : les fermer rendrait le compte inutilisable."/>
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
              <CheckBox x:Name="OptSteam"   IsChecked="True" Content="Steam — installation neuve et séparée, sans vos comptes ni vos sessions"/>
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
