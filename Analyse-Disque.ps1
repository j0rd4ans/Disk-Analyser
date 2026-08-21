<#
    Analyse-Disque-Live.ps1
    -----------------------
    Meme analyse que Analyse-Disque.ps1, mais le script reste ouvert et sert
    le rapport sur 127.0.0.1 : le bouton Supprimer agit immediatement, sans
    copier-coller de commande.

    Le rapport est disponible tant que la fenetre PowerShell reste ouverte.
    Ctrl+C pour arreter le serveur.

    Exemples :
      .\Analyse-Disque-Live.ps1
      .\Analyse-Disque-Live.ps1 -Path "D:\" -Lang en
      .\Analyse-Disque-Live.ps1 -Path "D:\Videos" -CollectMinMB 50 -Port 8800
#>

[CmdletBinding()]
param(
    [string[]]$Path,

    [ValidateSet('auto','fr','en','es')]
    [string]$Lang = 'auto',

    [double]$CollectMinMB = 10,

    [int]$Port = 8765,

    [int]$MaxFichiers = 3000,
    [int]$MaxDossiers = 800,

    [switch]$NoOpen
)

$SEP = [System.IO.Path]::DirectorySeparatorChar

# ---------------------------------------------------------------- langue console
if ($Lang -eq 'auto') {
    $culture = (Get-Culture).TwoLetterISOLanguageName
    $Lang = if ($culture -in @('fr','en','es')) { $culture } else { 'en' }
}

$L = @{
    fr = @{ scan='Analyse de'; prog='Analyse du disque'; dirs='dossiers'; fls='fichiers'
            miss='Chemin introuvable, ignore :'; none="Aucun dossier lisible n'a ete analyse."
            done='Analyse terminee en {0:n0} s : {1:n0} fichiers / {2:n0} dossiers / {3:n1} Go'
            serv='Rapport disponible sur'; keep='Laisse cette fenetre ouverte. Touche Q (ou Ctrl+C) pour arreter.'
            del='Suppression demandee ({0}) : {1} element(s)'; stop='Serveur arrete.' }
    en = @{ scan='Scanning'; prog='Disk scan'; dirs='folders'; fls='files'
            miss='Path not found, skipped:'; none='No readable folder was scanned.'
            done='Scan finished in {0:n0} s: {1:n0} files / {2:n0} folders / {3:n1} GB'
            serv='Report available at'; keep='Keep this window open. Press Q (or Ctrl+C) to stop.'
            del='Deletion requested ({0}): {1} item(s)'; stop='Server stopped.' }
    es = @{ scan='Analizando'; prog='Analisis del disco'; dirs='carpetas'; fls='archivos'
            miss='Ruta no encontrada, omitida:'; none='No se ha analizado ninguna carpeta legible.'
            done='Analisis completado en {0:n0} s: {1:n0} archivos / {2:n0} carpetas / {3:n1} GB'
            serv='Informe disponible en'; keep='Deja esta ventana abierta. Pulsa Q (o Ctrl+C) para detener.'
            del='Eliminacion solicitada ({0}): {1} elemento(s)'; stop='Servidor detenido.' }
}[$Lang]

# ---------------------------------------------------------------- racines
if (-not $Path -or $Path.Count -eq 0) {
    $Path = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
            ForEach-Object { $_.RootDirectory.FullName }
}
$Roots = @()
foreach ($p in $Path) {
    if (Test-Path -LiteralPath $p) { $Roots += (Convert-Path -LiteralPath $p) }
    else { Write-Warning "$($L.miss) $p" }
}
if ($Roots.Count -eq 0) { throw $L.none }

$MinBytes = [int64]($CollectMinMB * 1MB)
$Token = [guid]::NewGuid().ToString('N')

$VBOK = $false
try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop; $VBOK = $true } catch { }

# ---------------------------------------------------------------- analyse
function Invoke-Scan {
    $files = New-Object System.Collections.Generic.List[object]
    $own   = New-Object 'System.Collections.Generic.Dictionary[string,long]'
    $nDirs = 0; $nFiles = 0; $totalBytes = 0L
    $chrono = [System.Diagnostics.Stopwatch]::StartNew()

    foreach ($root in $script:Roots) {
        Write-Host "$($script:L.scan) $root ..." -ForegroundColor Cyan
        $stack = New-Object System.Collections.Stack
        $stack.Push($root)

        while ($stack.Count -gt 0) {
            $dir = $stack.Pop()
            $nDirs++
            if ($nDirs % 200 -eq 0) {
                Write-Progress -Activity $script:L.prog `
                               -Status "$nDirs $($script:L.dirs) / $nFiles $($script:L.fls)" `
                               -CurrentOperation $dir
            }
            try {
                foreach ($sub in [System.IO.Directory]::EnumerateDirectories($dir)) {
                    try {
                        $attr = [System.IO.File]::GetAttributes($sub)
                        if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                    } catch { continue }
                    $stack.Push($sub)
                }
            } catch { }

            $sum = 0L
            try {
                foreach ($f in [System.IO.Directory]::EnumerateFiles($dir)) {
                    try { $fi = New-Object System.IO.FileInfo $f } catch { continue }
                    $len = $fi.Length
                    $sum += $len
                    $nFiles++
                    if ($len -ge $script:MinBytes) {
                        $files.Add([pscustomobject]@{
                            n = $fi.Name
                            p = $f
                            s = $len
                            d = $fi.LastWriteTime.ToString('yyyy-MM-dd')
                        })
                    }
                }
            } catch { }
            $own[$dir] = $sum
            $totalBytes += $sum
        }
    }
    Write-Progress -Activity $script:L.prog -Completed

    $total = New-Object 'System.Collections.Generic.Dictionary[string,long]'
    foreach ($k in $own.Keys) { $total[$k] = $own[$k] }
    foreach ($d in ($own.Keys | Sort-Object -Property Length -Descending)) {
        $parent = [System.IO.Path]::GetDirectoryName($d)
        if ($parent -and $total.ContainsKey($parent)) { $total[$parent] = $total[$parent] + $total[$d] }
    }

    $dirRows = $total.GetEnumerator() |
               Where-Object { $_.Value -ge $script:MinBytes } |
               Sort-Object Value -Descending |
               Select-Object -First $script:MaxDossiers |
               ForEach-Object { [pscustomobject]@{ p = $_.Key; s = $_.Value } }

    $fileRows = $files | Sort-Object s -Descending | Select-Object -First $script:MaxFichiers

    $chrono.Stop()
    Write-Host ($script:L.done -f $chrono.Elapsed.TotalSeconds, $nFiles, $nDirs, ($totalBytes / 1GB)) -ForegroundColor Green

    return [pscustomobject]@{
        files  = @($fileRows)
        dirs   = @($dirRows)
        roots  = @($script:Roots)
        total  = $totalBytes
        nFiles = $nFiles
        nDirs  = $nDirs
        date   = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    }
}

# ---------------------------------------------------------------- suppression
function Test-Deletable {
    param([string]$p)
    try { $full = [System.IO.Path]::GetFullPath($p) } catch { return @{ ok = $false; why = 'invalid' } }
    $cmp = [StringComparison]::OrdinalIgnoreCase
    foreach ($r in $script:Roots) {
        if ([string]::Equals($full.TrimEnd($script:SEP), $r.TrimEnd($script:SEP), $cmp)) {
            return @{ ok = $false; why = 'root' }
        }
    }
    $inside = $false
    foreach ($r in $script:Roots) {
        if ($full.StartsWith($r.TrimEnd($script:SEP) + $script:SEP, $cmp)) { $inside = $true }
    }
    if (-not $inside) { return @{ ok = $false; why = 'outside' } }
    return @{ ok = $true; why = '' }
}

function Invoke-Delete {
    param([string[]]$Items, [string]$Mode)

    $ok = 0; $fail = 0; $freed = 0L
    $results = New-Object System.Collections.Generic.List[object]

    # parents d'abord : evite de traiter un enfant deja parti avec son dossier
    foreach ($p in ($Items | Sort-Object -Property Length)) {
        $chk = Test-Deletable $p
        if (-not $chk.ok) {
            $results.Add(@{ p = $p; st = 'skip'; m = $chk.why }); $fail++
            continue
        }
        if (-not (Test-Path -LiteralPath $p)) {
            $results.Add(@{ p = $p; st = 'gone'; m = '' })
            continue
        }
        try {
            $item = Get-Item -LiteralPath $p -Force
            $useBin = ($Mode -ne 'perm')
            if ($useBin -and -not $script:VBOK) { throw 'Recycle Bin unavailable' }

            if ($item.PSIsContainer) {
                $sz = (Get-ChildItem -LiteralPath $p -Recurse -Force -File -ErrorAction SilentlyContinue |
                       Measure-Object -Property Length -Sum).Sum
                if ($useBin) {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($p, 'OnlyErrorDialogs', 'SendToRecycleBin')
                } else {
                    Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop
                }
            } else {
                $sz = $item.Length
                if ($useBin) {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($p, 'OnlyErrorDialogs', 'SendToRecycleBin')
                } else {
                    Remove-Item -LiteralPath $p -Force -ErrorAction Stop
                }
            }
            if (-not $sz) { $sz = 0 }
            $freed += [int64]$sz
            $ok++
            $results.Add(@{ p = $p; st = 'ok'; m = '' })
            Write-Host "  - $p" -ForegroundColor Green
        } catch {
            $fail++
            $results.Add(@{ p = $p; st = 'err'; m = $_.Exception.Message })
            Write-Host "  ! $p -> $($_.Exception.Message)" -ForegroundColor Red
        }
    }
    return @{ ok = $ok; fail = $fail; freed = $freed; results = $results.ToArray() }
}

# ---------------------------------------------------------------- serveur HTTP
function Find-Bytes {
    param([byte[]]$Haystack, [byte[]]$Needle, [int]$Count)
    $limit = $Count - $Needle.Length
    for ($i = 0; $i -le $limit; $i++) {
        $match = $true
        for ($j = 0; $j -lt $Needle.Length; $j++) {
            if ($Haystack[$i + $j] -ne $Needle[$j]) { $match = $false; break }
        }
        if ($match) { return $i }
    }
    return -1
}

function Read-HttpRequest {
    param($Stream)
    $ms  = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 4096
    $sep = [byte[]](13, 10, 13, 10)
    $idx = -1

    while ($true) {
        $n = $Stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { return $null }
        $ms.Write($buf, 0, $n)
        $arr = $ms.GetBuffer()
        $idx = Find-Bytes $arr $sep ([int]$ms.Length)
        if ($idx -ge 0) { break }
        if ($ms.Length -gt 65536) { return $null }
    }

    $arr  = $ms.ToArray()
    $head = [System.Text.Encoding]::ASCII.GetString($arr, 0, $idx)
    $bodyStart = $idx + 4
    $lines = $head -split "`r`n"
    $len = 0; $token = ''
    foreach ($l in $lines) {
        if ($l -match '(?i)^content-length:\s*(\d+)') { $len = [int]$Matches[1] }
        if ($l -match '(?i)^x-token:\s*(\S+)')        { $token = $Matches[1] }
    }

    $body = ''
    if ($len -gt 0) {
        $bytes = New-Object byte[] $len
        $have = [Math]::Min($arr.Length - $bodyStart, $len)
        if ($have -gt 0) { [Array]::Copy($arr, $bodyStart, $bytes, 0, $have) }
        $off = $have
        while ($off -lt $len) {
            $n = $Stream.Read($bytes, $off, $len - $off)
            if ($n -le 0) { break }
            $off += $n
        }
        $body = [System.Text.Encoding]::UTF8.GetString($bytes)
    }
    return @{ Line = $lines[0]; Token = $token; Body = $body }
}

function Send-HttpResponse {
    param($Stream, [int]$Code, [string]$ContentType, [string]$Text)
    $status = switch ($Code) { 200 { 'OK' } 400 { 'Bad Request' } 403 { 'Forbidden' } default { 'Not Found' } }
    $body = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $head = "HTTP/1.1 $Code $status`r`n" +
            "Content-Type: $ContentType`r`n" +
            "Content-Length: $($body.Length)`r`n" +
            "Cache-Control: no-store`r`n" +
            "Connection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($hb, 0, $hb.Length)
    $Stream.Write($body, 0, $body.Length)
    $Stream.Flush()
}

# ---------------------------------------------------------------- page HTML
$HtmlTemplate = @'
<!DOCTYPE html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Disk</title>
<style>
:root{--bg:#0f1115;--panel:#171a21;--line:#252a34;--txt:#e6e9ef;--mut:#8b93a3;--acc:#4f9cf9;--dgr:#e5484d;}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--txt);font:14px/1.45 "Segoe UI",system-ui,sans-serif}
.wrap{max-width:1100px;margin:0 auto;padding:22px 20px 100px}
h1{font-size:19px;margin:0 0 4px}
#meta{color:var(--mut);font-size:12px;margin-bottom:16px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:11px;padding:13px;margin-bottom:14px}
.ctrl{display:flex;flex-wrap:wrap;gap:14px;align-items:flex-end}
label{display:flex;flex-direction:column;gap:5px;font-size:11px;color:var(--mut)}
input,select,button{font-size:14px;font-family:inherit}
input,select{background:#0f1218;color:var(--txt);border:1px solid var(--line);border-radius:7px;padding:8px 10px;outline:none}
input:focus,select:focus{border-color:var(--acc)}
input[type=number]{width:95px}
#q{width:230px}
input[type=checkbox]{width:18px;height:18px;accent-color:var(--acc);padding:0}
.grp{display:flex;gap:6px}
.pill{display:flex;gap:6px;flex-wrap:wrap}
.pill button{background:#0f1218;border:1px solid var(--line);color:var(--mut);border-radius:7px;padding:8px 12px;cursor:pointer}
.pill button:hover{border-color:var(--acc);color:var(--txt)}
.pill button.on{background:var(--acc);border-color:var(--acc);color:#06101d;font-weight:600}
#sum{color:var(--mut);font-size:12px}
#sum b{color:var(--txt)}
.row{display:flex;align-items:center;gap:12px;padding:8px 4px;border-bottom:1px solid #1c202a;cursor:pointer}
.row:hover{background:#1b2029;border-radius:7px}
.row.sel{background:#1d2733;border-radius:7px}
.row .mid{flex:1;min-width:0}
.nm{font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.pt{color:var(--mut);font-size:11px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.bar{height:5px;border-radius:3px;background:linear-gradient(90deg,var(--acc),#7bd4ff);margin-top:5px;min-width:3px}
.right{text-align:right;flex:none;min-width:100px}
.sz{font-weight:700;white-space:nowrap}
.dt{color:var(--mut);font-size:11px}
.empty{color:var(--mut);padding:26px;text-align:center}
#toast{position:fixed;left:50%;transform:translateX(-50%);bottom:90px;background:var(--acc);color:#06101d;padding:10px 18px;border-radius:8px;font-weight:600;opacity:0;pointer-events:none;transition:opacity .2s;z-index:60}
#toast.on{opacity:1}
#actbar{position:fixed;left:0;right:0;bottom:0;background:#12161d;border-top:1px solid var(--line);padding:11px 20px;display:none;z-index:40}
#actbar.on{display:block}
.actin{max-width:1100px;margin:0 auto;display:flex;align-items:center;gap:12px}
#selinfo{flex:1;font-size:13px;color:var(--mut)}
#selinfo b{color:var(--txt)}
.bdel{background:var(--dgr);border:1px solid var(--dgr);color:#fff;border-radius:8px;padding:10px 18px;font-weight:700;cursor:pointer}
.bdel:hover{filter:brightness(1.12)}
.bgh{background:transparent;border:1px solid var(--line);color:var(--mut);border-radius:8px;padding:10px 14px;cursor:pointer}
.bgh:hover{color:var(--txt);border-color:var(--acc)}
#ovl{position:fixed;inset:0;background:rgba(4,6,10,.75);display:none;align-items:flex-start;justify-content:center;padding:36px 16px;overflow:auto;z-index:50}
#ovl.on{display:flex}
.modal{background:var(--panel);border:1px solid var(--line);border-radius:13px;max-width:640px;width:100%;padding:18px}
.modal h2{margin:0 0 10px;font-size:16px}
.warnbox{background:#2a1d1e;border:1px solid #5b2b2e;color:#ffb4b6;border-radius:8px;padding:10px;font-size:13px;margin-bottom:12px}
.lst{background:#0f1218;border:1px solid var(--line);border-radius:8px;padding:9px;max-height:200px;overflow:auto;font-size:12px;margin-bottom:12px}
.lst div{padding:3px 0;color:var(--mut);word-break:break-all}
.lst b{color:var(--txt)}
.modes{display:flex;flex-direction:column;gap:9px;margin-bottom:12px}
.modes label{flex-direction:row;align-items:center;gap:9px;font-size:14px;color:var(--txt);cursor:pointer}
.modes input[type=radio]{width:17px;height:17px;accent-color:var(--acc)}
.hint{color:var(--mut);font-size:12px;margin-bottom:12px}
.mrow{display:flex;gap:10px}
.mrow button{flex:1;padding:11px;border-radius:8px;font-weight:700;cursor:pointer;border:1px solid var(--line)}
#bGo{background:var(--dgr);border-color:var(--dgr);color:#fff}
#bCancel{background:transparent;color:var(--mut)}
#bRescan{background:#0f1218;border:1px solid var(--line);color:var(--mut);border-radius:7px;padding:8px 12px;cursor:pointer;font-size:12px}
</style>
</head>
<body>
<div class="wrap">
  <h1 id="h1"></h1>
  <div id="meta"></div>

  <div class="card ctrl">
    <label><span id="lbLang"></span>
      <select id="lang">
        <option value="fr">Fran&ccedil;ais</option>
        <option value="en">English</option>
        <option value="es">Espa&ntilde;ol</option>
      </select>
    </label>
    <label><span id="lbMin"></span>
      <div class="grp">
        <input type="number" id="thr" value="100" min="0" step="10">
        <select id="unit">
          <option value="1024"></option>
          <option value="1048576" selected></option>
          <option value="1073741824"></option>
        </select>
      </div>
    </label>
    <label><span id="lbShort"></span>
      <div class="pill" id="presets">
        <button data-mb="100"></button>
        <button data-mb="500"></button>
        <button data-mb="1024"></button>
        <button data-mb="5120"></button>
      </div>
    </label>
    <label><span id="lbSearch"></span><input id="q"></label>
    <label><span id="lbSort"></span>
      <select id="sort">
        <option value="s"></option>
        <option value="d"></option>
        <option value="n"></option>
      </select>
    </label>
    <label><span id="lbShow"></span>
      <div class="pill" id="tabs">
        <button data-v="files" class="on"></button>
        <button data-v="dirs"></button>
      </div>
    </label>
    <label style="margin-left:auto"><span>&nbsp;</span><button id="bRescan"></button></label>
  </div>

  <div class="card">
    <div style="display:flex;align-items:center;gap:10px;margin-bottom:8px">
      <input type="checkbox" id="ckAll">
      <div id="sum"></div>
    </div>
    <div id="tbl"></div>
  </div>
</div>

<div id="actbar"><div class="actin">
  <span id="selinfo"></span>
  <button class="bgh" id="bClear"></button>
  <button class="bdel" id="bDel"></button>
</div></div>

<div id="ovl"><div class="modal">
  <h2 id="mTitle"></h2>
  <div class="warnbox" id="mWarn"></div>
  <div class="lst" id="mList"></div>
  <div class="modes">
    <label><input type="radio" name="mode" value="bin" checked><span id="mBin"></span></label>
    <label><input type="radio" name="mode" value="perm"><span id="mPerm"></span></label>
  </div>
  <div class="hint" id="mNote"></div>
  <div class="mrow">
    <button id="bCancel"></button>
    <button id="bGo"></button>
  </div>
</div></div>

<div id="toast"></div>

<script>
var D = __DATA__;
var LANG = '__LANG__';
var TOKEN = '__TOKEN__';
var view = 'files';
var LIMIT = 400;
var sel = {};
var busy = false;

var T = {
  fr: {
    loc:'fr-FR', dec:',', units:['o','Ko','Mo','Go','To'],
    title:"Analyse d'espace disque", lang:'Langue', min:'Taille minimum', shortcuts:'Raccourcis',
    search:'Recherche', ph:'nom, extension ou chemin', sort:'Trier par', size:'Taille',
    date:'Date de modification', name:'Nom', show:'Afficher', files:'Fichiers', dirs:'Dossiers',
    rescan:'R\u00e9analyser', scanning:'Analyse en cours\u2026',
    meta:function(d,r,nf,nd,s){return 'Analyse du '+d+'  \u00b7  '+r+'  \u00b7  '+nf+' fichiers dans '+nd+' dossiers  \u00b7  '+s+' occup\u00e9s';},
    sum:function(n,u,s){return '<b>'+n+'</b> '+u+' au-dessus du seuil \u00b7 <b>'+s+'</b> \u00b7 cliquez une ligne pour la s\u00e9lectionner';},
    fileU:'fichier(s)', dirU:'dossier(s)',
    empty:'Aucun r\u00e9sultat pour ce seuil.',
    selInfo:function(n,s){return '<b>'+n+'</b> \u00e9l\u00e9ment(s) s\u00e9lectionn\u00e9(s) \u00b7 <b>'+s+'</b>';},
    bClear:'Tout d\u00e9s\u00e9lectionner', bDel:'Supprimer\u2026',
    mTitle:'Confirmer la suppression',
    mWarn:'Les dossiers seront supprim\u00e9s avec la totalit\u00e9 de leur contenu. V\u00e9rifiez la liste avant de continuer.',
    mBin:'Corbeille Windows (r\u00e9cup\u00e9rable)', mPerm:'Suppression d\u00e9finitive (irr\u00e9versible)',
    mNote:'La suppression est ex\u00e9cut\u00e9e par le script PowerShell rest\u00e9 ouvert. Les chiffres se mettent \u00e0 jour aussit\u00f4t.',
    bCancel:'Annuler', bGo:'Supprimer maintenant', working:'Suppression\u2026',
    more:function(n){return '\u2026 et '+n+' autre(s)';},
    okMsg:function(n,s,f){return n+' supprim\u00e9(s), '+s+' lib\u00e9r\u00e9s'+(f?', '+f+' \u00e9chec(s)':'');},
    errNet:'Erreur : le script PowerShell ne r\u00e9pond plus. La fen\u00eatre est-elle encore ouverte ?'
  },
  en: {
    loc:'en-US', dec:'.', units:['B','KB','MB','GB','TB'],
    title:'Disk space analysis', lang:'Language', min:'Minimum size', shortcuts:'Shortcuts',
    search:'Search', ph:'name, extension or path', sort:'Sort by', size:'Size',
    date:'Last modified', name:'Name', show:'Show', files:'Files', dirs:'Folders',
    rescan:'Rescan', scanning:'Scanning\u2026',
    meta:function(d,r,nf,nd,s){return 'Scan of '+d+'  \u00b7  '+r+'  \u00b7  '+nf+' files in '+nd+' folders  \u00b7  '+s+' used';},
    sum:function(n,u,s){return '<b>'+n+'</b> '+u+' above the threshold \u00b7 <b>'+s+'</b> \u00b7 click a row to select it';},
    fileU:'file(s)', dirU:'folder(s)',
    empty:'No result for this threshold.',
    selInfo:function(n,s){return '<b>'+n+'</b> item(s) selected \u00b7 <b>'+s+'</b>';},
    bClear:'Clear selection', bDel:'Delete\u2026',
    mTitle:'Confirm deletion',
    mWarn:'Folders will be deleted with all their contents. Check the list before continuing.',
    mBin:'Windows Recycle Bin (recoverable)', mPerm:'Permanent deletion (irreversible)',
    mNote:'Deletion is performed by the PowerShell script left running. Figures update immediately.',
    bCancel:'Cancel', bGo:'Delete now', working:'Deleting\u2026',
    more:function(n){return '\u2026 and '+n+' more';},
    okMsg:function(n,s,f){return n+' deleted, '+s+' freed'+(f?', '+f+' failed':'');},
    errNet:'Error: the PowerShell script is no longer responding. Is the window still open?'
  },
  es: {
    loc:'es-ES', dec:',', units:['B','KB','MB','GB','TB'],
    title:'An\u00e1lisis del espacio en disco', lang:'Idioma', min:'Tama\u00f1o m\u00ednimo', shortcuts:'Atajos',
    search:'B\u00fasqueda', ph:'nombre, extensi\u00f3n o ruta', sort:'Ordenar por', size:'Tama\u00f1o',
    date:'Fecha de modificaci\u00f3n', name:'Nombre', show:'Mostrar', files:'Archivos', dirs:'Carpetas',
    rescan:'Reanalizar', scanning:'Analizando\u2026',
    meta:function(d,r,nf,nd,s){return 'An\u00e1lisis del '+d+'  \u00b7  '+r+'  \u00b7  '+nf+' archivos en '+nd+' carpetas  \u00b7  '+s+' ocupados';},
    sum:function(n,u,s){return '<b>'+n+'</b> '+u+' por encima del umbral \u00b7 <b>'+s+'</b> \u00b7 haga clic en una fila para seleccionarla';},
    fileU:'archivo(s)', dirU:'carpeta(s)',
    empty:'Ning\u00fan resultado para este umbral.',
    selInfo:function(n,s){return '<b>'+n+'</b> elemento(s) seleccionado(s) \u00b7 <b>'+s+'</b>';},
    bClear:'Anular selecci\u00f3n', bDel:'Eliminar\u2026',
    mTitle:'Confirmar la eliminaci\u00f3n',
    mWarn:'Las carpetas se eliminar\u00e1n con todo su contenido. Revise la lista antes de continuar.',
    mBin:'Papelera de Windows (recuperable)', mPerm:'Eliminaci\u00f3n definitiva (irreversible)',
    mNote:'La eliminaci\u00f3n la ejecuta el script de PowerShell abierto. Las cifras se actualizan al instante.',
    bCancel:'Cancelar', bGo:'Eliminar ahora', working:'Eliminando\u2026',
    more:function(n){return '\u2026 y '+n+' m\u00e1s';},
    okMsg:function(n,s,f){return n+' eliminado(s), '+s+' liberados'+(f?', '+f+' error(es)':'');},
    errNet:'Error: el script de PowerShell ya no responde. \u00bfSigue abierta la ventana?'
  }
};

function $(s){ return document.querySelector(s); }
function t(){ return T[LANG]; }
function isRoot(p){ return D.roots.indexOf(p) >= 0; }

function fmt(b){
  var u = t().units, i = 0, n = b;
  while (n >= 1024 && i < 4) { n /= 1024; i++; }
  return n.toFixed(i >= 2 && n < 100 ? 1 : 0).replace('.', t().dec) + ' ' + u[i];
}
function num(n){ return n.toLocaleString(t().loc); }
function esc(s){
  return String(s).replace(/[&<>"]/g, function(c){
    return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];
  });
}
function nom(r){
  if (r.n) return r.n;
  var p = r.p.replace(/[\\\/]+$/, '');
  var i = Math.max(p.lastIndexOf('\\'), p.lastIndexOf('/'));
  return i >= 0 ? (p.slice(i + 1) || r.p) : r.p;
}
function seuil(){ return (parseFloat($('#thr').value) || 0) * parseFloat($('#unit').value); }

/* retire les elements deja contenus dans un dossier selectionne */
function prune(ps){
  return ps.filter(function(p){
    var lp = p.replace(/[\\\/]+$/, '').toLowerCase();
    return !ps.some(function(o){
      var lo = o.replace(/[\\\/]+$/, '').toLowerCase();
      if (lo === lp) return false;
      return lp.indexOf(lo + '\\') === 0 || lp.indexOf(lo + '/') === 0;
    });
  });
}

function applyLang(){
  var x = t();
  document.documentElement.lang = LANG;
  document.title = x.title;
  $('#h1').textContent = x.title;
  $('#lbLang').textContent = x.lang;
  $('#lbMin').textContent = x.min;
  $('#lbShort').textContent = x.shortcuts;
  $('#lbSearch').textContent = x.search;
  $('#lbSort').textContent = x.sort;
  $('#lbShow').textContent = x.show;
  $('#q').placeholder = x.ph;
  $('#lang').value = LANG;
  $('#bRescan').textContent = x.rescan;

  var uo = $('#unit').options;
  uo[0].textContent = x.units[1]; uo[1].textContent = x.units[2]; uo[2].textContent = x.units[3];
  var so = $('#sort').options;
  so[0].textContent = x.size; so[1].textContent = x.date; so[2].textContent = x.name;
  var tb = document.querySelectorAll('#tabs button[data-v]');
  tb[0].textContent = x.files; tb[1].textContent = x.dirs;
  var pb = document.querySelectorAll('#presets button');
  for (var i = 0; i < pb.length; i++) {
    var mb = parseFloat(pb[i].getAttribute('data-mb'));
    pb[i].textContent = (mb >= 1024 && mb % 1024 === 0) ? (mb/1024) + ' ' + x.units[3] : mb + ' ' + x.units[2];
  }

  $('#bClear').textContent = x.bClear;
  $('#bDel').textContent = x.bDel;
  $('#mTitle').textContent = x.mTitle;
  $('#mWarn').textContent = x.mWarn;
  $('#mBin').textContent = x.mBin;
  $('#mPerm').textContent = x.mPerm;
  $('#mNote').textContent = x.mNote;
  $('#bCancel').textContent = x.bCancel;
  $('#bGo').textContent = x.bGo;

  $('#meta').textContent = x.meta(D.date, D.roots.join('  '), num(D.nFiles), num(D.nDirs), fmt(D.total));
  render();
  refreshBar();
}

function current(){
  var x = t(), seu = seuil(), q = $('#q').value.toLowerCase().trim(), tri = $('#sort').value;
  var rows = (view === 'files' ? D.files : D.dirs).filter(function(r){
    return r.s >= seu && (!q || r.p.toLowerCase().indexOf(q) >= 0);
  });
  rows.sort(function(a, b){
    if (tri === 's') return b.s - a.s;
    if (tri === 'd') return String(b.d || '').localeCompare(String(a.d || ''));
    return nom(a).localeCompare(nom(b), x.loc);
  });
  return rows;
}

function render(){
  var x = t();
  var rows = current();
  var somme = rows.reduce(function(a, r){ return a + r.s; }, 0);
  $('#sum').innerHTML = x.sum(num(rows.length), view === 'files' ? x.fileU : x.dirU, fmt(somme));

  var vis = rows.slice(0, LIMIT);
  if (!vis.length) { $('#tbl').innerHTML = '<div class="empty">' + x.empty + '</div>'; return; }
  var max = vis[0].s;
  for (var i = 0; i < vis.length; i++) if (vis[i].s > max) max = vis[i].s;

  var h = '';
  vis.forEach(function(r){
    var pct = Math.max(3, Math.round(r.s / max * 100));
    var on = !!sel[r.p];
    h += '<div class="row' + (on ? ' sel' : '') + '" data-p="' + esc(r.p) + '">' +
         '<input type="checkbox" class="ck" data-p="' + esc(r.p) + '" data-s="' + r.s + '"' +
           (on ? ' checked' : '') + (isRoot(r.p) ? ' disabled' : '') + '>' +
         '<div class="mid"><div class="nm">' + esc(nom(r)) + '</div>' +
         '<div class="pt">' + esc(r.p) + '</div>' +
         '<div class="bar" style="width:' + pct + '%"></div></div>' +
         '<div class="right"><div class="sz">' + fmt(r.s) + '</div>' +
         '<div class="dt">' + (r.d || '') + '</div></div></div>';
  });
  $('#tbl').innerHTML = h;
  $('#ckAll').checked = false;
}

function refreshBar(){
  var k = Object.keys(sel), tot = 0;
  k.forEach(function(p){ tot += sel[p]; });
  $('#actbar').classList.toggle('on', k.length > 0);
  $('#selinfo').innerHTML = t().selInfo(num(k.length), fmt(tot));
}

function toast(msg, ms){
  var el = $('#toast');
  el.textContent = msg;
  el.classList.add('on');
  clearTimeout(el._t);
  el._t = setTimeout(function(){ el.classList.remove('on'); }, ms || 2800);
}

document.addEventListener('change', function(e){
  if (e.target.id === 'ckAll') {
    var on = e.target.checked;
    [].forEach.call(document.querySelectorAll('#tbl .ck:not([disabled])'), function(c){
      c.checked = on;
      if (on) sel[c.getAttribute('data-p')] = parseFloat(c.getAttribute('data-s'));
      else delete sel[c.getAttribute('data-p')];
      c.parentNode.classList.toggle('sel', on);
    });
    refreshBar();
    return;
  }
  if (e.target.classList.contains('ck')) {
    var p = e.target.getAttribute('data-p');
    if (e.target.checked) sel[p] = parseFloat(e.target.getAttribute('data-s'));
    else delete sel[p];
    e.target.parentNode.classList.toggle('sel', e.target.checked);
    refreshBar();
  }
});

$('#tbl').addEventListener('click', function(e){
  if (e.target.classList.contains('ck')) return;
  var row = e.target.closest('.row');
  if (!row) return;
  var ck = row.querySelector('.ck');
  if (!ck || ck.disabled) return;
  ck.checked = !ck.checked;
  ck.dispatchEvent(new Event('change', { bubbles: true }));
});

function openModal(){
  var x = t();
  var all = Object.keys(sel);
  if (!all.length) return;
  var paths = prune(all);
  paths.sort(function(a, b){ return sel[b] - sel[a]; });
  var h = '';
  paths.slice(0, 25).forEach(function(p){
    h += '<div><b>' + fmt(sel[p]) + '</b> &nbsp;' + esc(p) + '</div>';
  });
  if (paths.length > 25) h += '<div>' + x.more(paths.length - 25) + '</div>';
  $('#mList').innerHTML = h;
  $('#ovl').classList.add('on');
}
function closeModal(){ $('#ovl').classList.remove('on'); }

function dropPaths(paths){
  function gone(p){
    var lp = p.toLowerCase();
    return paths.some(function(o){
      var lo = o.toLowerCase();
      return lp === lo || lp.indexOf(lo + '\\') === 0 || lp.indexOf(lo + '/') === 0;
    });
  }
  D.files = D.files.filter(function(r){ return !gone(r.p); });
  D.dirs  = D.dirs.filter(function(r){ return !gone(r.p); });
}

function doDelete(){
  if (busy) return;
  var x = t();
  var m = document.querySelector('input[name=mode]:checked').value;
  var items = prune(Object.keys(sel));
  busy = true;
  $('#bGo').textContent = x.working;
  fetch('/delete', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Token': TOKEN },
    body: JSON.stringify({ items: items, mode: m })
  }).then(function(r){ return r.json(); }).then(function(res){
    busy = false;
    $('#bGo').textContent = x.bGo;
    closeModal();
    var done = res.results.filter(function(r){ return r.st === 'ok' || r.st === 'gone'; })
                          .map(function(r){ return r.p; });
    D.total -= res.freed;
    dropPaths(done);
    sel = {};
    applyLang();
    toast(x.okMsg(res.ok, fmt(res.freed), res.fail), 3500);
  }).catch(function(){
    busy = false;
    $('#bGo').textContent = x.bGo;
    toast(x.errNet, 5000);
  });
}

$('#bDel').addEventListener('click', openModal);
$('#bCancel').addEventListener('click', closeModal);
$('#bGo').addEventListener('click', doDelete);
$('#ovl').addEventListener('click', function(e){ if (e.target.id === 'ovl') closeModal(); });
document.addEventListener('keydown', function(e){ if (e.key === 'Escape') closeModal(); });
$('#bClear').addEventListener('click', function(){ sel = {}; render(); refreshBar(); });

$('#bRescan').addEventListener('click', function(){
  if (busy) return;
  busy = true;
  toast(t().scanning, 120000);
  fetch('/rescan').then(function(r){ return r.json(); }).then(function(d){
    D = d; sel = {}; busy = false;
    applyLang();
    toast(t().rescan + ' \u2713');
  }).catch(function(){ busy = false; toast(t().errNet, 5000); });
});

$('#lang').addEventListener('change', function(){
  LANG = this.value;
  try { localStorage.setItem('diskLang', LANG); } catch (e) {}
  applyLang();
});

$('#presets').addEventListener('click', function(e){
  var b = e.target.closest('button');
  if (!b) return;
  var mb = parseFloat(b.getAttribute('data-mb'));
  if (mb >= 1024 && mb % 1024 === 0) { $('#thr').value = mb / 1024; $('#unit').value = '1073741824'; }
  else { $('#thr').value = mb; $('#unit').value = '1048576'; }
  render();
});

$('#tabs').addEventListener('click', function(e){
  var b = e.target.closest('button[data-v]');
  if (!b) return;
  view = b.getAttribute('data-v');
  [].forEach.call(document.querySelectorAll('#tabs button[data-v]'), function(z){ z.classList.remove('on'); });
  b.classList.add('on');
  render();
});

['#thr', '#unit', '#q', '#sort'].forEach(function(s){
  $(s).addEventListener('input', render);
  $(s).addEventListener('change', render);
});

try { var sv = localStorage.getItem('diskLang'); if (sv && T[sv]) LANG = sv; } catch (e) {}
if (!T[LANG]) LANG = 'en';
applyLang();
</script>
</body>
</html>
'@

# ---------------------------------------------------------------- demarrage
$Data = Invoke-Scan

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
try {
    $listener.Start()
} catch {
    throw "Port $Port indisponible. Relance avec -Port 8800 par exemple."
}

$url = "http://127.0.0.1:$Port/"
Write-Host ""
Write-Host "$($L.serv) $url" -ForegroundColor Green
Write-Host $L.keep -ForegroundColor Yellow
Write-Host ""

if (-not $NoOpen) { Start-Process $url }

$stop = $false
try {
    while (-not $stop) {
        # AcceptTcpClient() est bloquant : PowerShell ne traiterait plus Ctrl+C.
        # On sonde le listener, et on surveille le clavier entre deux requetes.
        if (-not $listener.Pending()) {
            Start-Sleep -Milliseconds 150
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq 'Q' -or $k.Key -eq 'Escape') { $stop = $true }
                }
            } catch { }
            continue
        }
        $client = $listener.AcceptTcpClient()
        try {
            $client.ReceiveTimeout = 8000
            $client.SendTimeout = 20000
            $stream = $client.GetStream()
            $req = Read-HttpRequest $stream
            if ($null -eq $req) { continue }

            $parts = $req.Line -split ' '
            $method = $parts[0]
            $route  = $parts[1]

            if ($method -eq 'GET' -and ($route -eq '/' -or $route -like '/index*')) {
                $json = $Data | ConvertTo-Json -Depth 3 -Compress
                $page = $HtmlTemplate.Replace('__DATA__', $json).Replace('__LANG__', $Lang).Replace('__TOKEN__', $Token)
                Send-HttpResponse $stream 200 'text/html; charset=utf-8' $page
            }
            elseif ($method -eq 'GET' -and $route -like '/data*') {
                Send-HttpResponse $stream 200 'application/json; charset=utf-8' ($Data | ConvertTo-Json -Depth 3 -Compress)
            }
            elseif ($method -eq 'GET' -and $route -like '/rescan*') {
                $Data = Invoke-Scan
                Send-HttpResponse $stream 200 'application/json; charset=utf-8' ($Data | ConvertTo-Json -Depth 3 -Compress)
            }
            elseif ($method -eq 'POST' -and $route -like '/delete*') {
                if ($req.Token -ne $Token) {
                    Send-HttpResponse $stream 403 'application/json; charset=utf-8' '{"error":"token"}'
                } else {
                    $payload = $null
                    try { $payload = $req.Body | ConvertFrom-Json } catch { }
                    if ($null -eq $payload -or $null -eq $payload.items -or @($payload.items).Count -eq 0) {
                        Send-HttpResponse $stream 400 'application/json; charset=utf-8' '{"error":"empty"}'
                    } else {
                        $items = @($payload.items | ForEach-Object { [string]$_ })
                        $mode  = if ($payload.mode -eq 'perm') { 'perm' } else { 'bin' }
                        Write-Host ""
                        Write-Host ($L.del -f $mode, $items.Count) -ForegroundColor Yellow
                        $res = Invoke-Delete -Items $items -Mode $mode
                        Send-HttpResponse $stream 200 'application/json; charset=utf-8' ($res | ConvertTo-Json -Depth 4 -Compress)
                    }
                }
            }
            elseif ($method -eq 'GET' -and $route -like '/stop*') {
                Send-HttpResponse $stream 200 'application/json; charset=utf-8' '{"stopped":true}'
                $stop = $true
            }
            else {
                Send-HttpResponse $stream 404 'application/json; charset=utf-8' '{}'
            }
        } catch {
            Write-Verbose $_.Exception.Message
        } finally {
            $client.Close()
        }
    }
} finally {
    $listener.Stop()
    Write-Host ""
    Write-Host $L.stop -ForegroundColor Yellow
}
