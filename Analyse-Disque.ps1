<#
    Analyse-Disque.ps1
    ------------------
    Analyse la taille des fichiers et des dossiers, puis genere un rapport HTML
    interactif multilingue (FR / EN / ES).

    Fonctions du rapport :
      - filtre par taille (champ + unite + raccourcis), recherche, tri
      - onglets Fichiers / Dossiers (taille cumulee)
      - selection par cases a cocher, puis generation d'une commande de
        suppression PowerShell (corbeille par defaut, ou definitive)

    Exemples :
      .\Analyse-Disque.ps1
      .\Analyse-Disque.ps1 -Path "D:\" -Lang en
      .\Analyse-Disque.ps1 -Path "D:\Videos" -CollectMinMB 50 -Lang es
#>

[CmdletBinding()]
param(
    # Dossiers ou lecteurs a analyser. Par defaut : tous les disques locaux fixes.
    [string[]]$Path,

    # Langue affichee a l'ouverture du rapport (modifiable ensuite dans le rapport).
    [ValidateSet('auto','fr','en','es')]
    [string]$Lang = 'auto',

    # Taille plancher des fichiers collectes (Mo). Plus c'est bas, plus le rapport est lourd.
    [double]$CollectMinMB = 10,

    # Chemin du rapport HTML genere.
    [string]$Output,

    # Nombre max de lignes conservees dans le rapport.
    [int]$MaxFichiers = 3000,
    [int]$MaxDossiers = 800,

    # Ne pas ouvrir le rapport automatiquement.
    [switch]$NoOpen
)

# ---------------------------------------------------------------- preparation
if ($Lang -eq 'auto') {
    $culture = (Get-Culture).TwoLetterISOLanguageName
    $Lang = if ($culture -in @('fr','en','es')) { $culture } else { 'en' }
}

$L = @{
    fr = @{ scan='Analyse de'; prog='Analyse du disque'; dirs='dossiers'; fls='fichiers';
            miss='Chemin introuvable, ignore :'; none="Aucun dossier lisible n'a ete analyse.";
            done='Termine en {0:n0} s : {1:n0} fichiers / {2:n0} dossiers / {3:n1} Go'; rep='Rapport :' }
    en = @{ scan='Scanning'; prog='Disk scan'; dirs='folders'; fls='files';
            miss='Path not found, skipped:'; none='No readable folder was scanned.';
            done='Done in {0:n0} s: {1:n0} files / {2:n0} folders / {3:n1} GB'; rep='Report:' }
    es = @{ scan='Analizando'; prog='Analisis del disco'; dirs='carpetas'; fls='archivos';
            miss='Ruta no encontrada, omitida:'; none='No se ha analizado ninguna carpeta legible.';
            done='Completado en {0:n0} s: {1:n0} archivos / {2:n0} carpetas / {3:n1} GB'; rep='Informe:' }
}[$Lang]

if (-not $Path -or $Path.Count -eq 0) {
    $Path = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
            ForEach-Object { $_.RootDirectory.FullName }
}
if (-not $Output) {
    $Output = Join-Path ([Environment]::GetFolderPath('Desktop')) 'rapport-disque.html'
}

$minBytes   = [int64]($CollectMinMB * 1MB)
$files      = New-Object System.Collections.Generic.List[object]
$own        = New-Object 'System.Collections.Generic.Dictionary[string,long]'
$nDirs      = 0
$nFiles     = 0
$totalBytes = 0L
$chrono     = [System.Diagnostics.Stopwatch]::StartNew()

# ---------------------------------------------------------------- exploration
foreach ($root in $Path) {
    if (-not (Test-Path -LiteralPath $root)) {
        Write-Warning "$($L.miss) $root"
        continue
    }
    Write-Host "$($L.scan) $root ..." -ForegroundColor Cyan

    $stack = New-Object System.Collections.Stack
    $stack.Push((Convert-Path -LiteralPath $root))

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $nDirs++
        if ($nDirs % 200 -eq 0) {
            Write-Progress -Activity $L.prog `
                           -Status "$nDirs $($L.dirs) / $nFiles $($L.fls)" `
                           -CurrentOperation $dir
        }

        # sous-dossiers (on ignore les liens symboliques / points de jonction)
        try {
            foreach ($sub in [System.IO.Directory]::EnumerateDirectories($dir)) {
                try {
                    $attr = [System.IO.File]::GetAttributes($sub)
                    if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                } catch { continue }
                $stack.Push($sub)
            }
        } catch { }

        # fichiers du dossier courant
        $sum = 0L
        try {
            foreach ($f in [System.IO.Directory]::EnumerateFiles($dir)) {
                try { $fi = New-Object System.IO.FileInfo $f } catch { continue }
                $len = $fi.Length
                $sum += $len
                $nFiles++
                if ($len -ge $minBytes) {
                    $files.Add([pscustomobject]@{
                        n = $fi.Name
                        p = $f
                        s = $len
                        d = $fi.LastWriteTime.ToString('yyyy-MM-dd')
                    })
                }
            }
        } catch { }

        $own[$dir]   = $sum
        $totalBytes += $sum
    }
}
Write-Progress -Activity $L.prog -Completed

if ($own.Count -eq 0) { throw $L.none }

# ------------------------------------------- cumul des tailles par arborescence
$total = New-Object 'System.Collections.Generic.Dictionary[string,long]'
foreach ($k in $own.Keys) { $total[$k] = $own[$k] }

# les chemins les plus longs sont forcement les plus profonds : on remonte vers les parents
foreach ($d in ($own.Keys | Sort-Object -Property Length -Descending)) {
    $parent = [System.IO.Path]::GetDirectoryName($d)
    if ($parent -and $total.ContainsKey($parent)) {
        $total[$parent] = $total[$parent] + $total[$d]
    }
}

$dirRows = $total.GetEnumerator() |
           Where-Object { $_.Value -ge $minBytes } |
           Sort-Object Value -Descending |
           Select-Object -First $MaxDossiers |
           ForEach-Object { [pscustomobject]@{ p = $_.Key; s = $_.Value } }

$fileRows = $files | Sort-Object s -Descending | Select-Object -First $MaxFichiers

$json = [pscustomobject]@{
    files  = @($fileRows)
    dirs   = @($dirRows)
    roots  = @($Path)
    total  = $totalBytes
    nFiles = $nFiles
    nDirs  = $nDirs
    date   = (Get-Date).ToString('yyyy-MM-dd HH:mm')
} | ConvertTo-Json -Depth 3 -Compress

# ------------------------------------------------------------ rapport HTML
$template = @'
<!DOCTYPE html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Disk</title>
<style>
:root{--bg:#0f1115;--panel:#171a21;--line:#252a34;--txt:#e6e9ef;--mut:#8b93a3;--acc:#4f9cf9;--dgr:#e5484d;--warn:#f5a623;}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--txt);font:14px/1.45 "Segoe UI",system-ui,sans-serif}
.wrap{max-width:1240px;margin:0 auto;padding:24px 24px 90px}
h1{font-size:20px;margin:0 0 4px}
#meta{color:var(--mut);font-size:13px;margin-bottom:18px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:14px;margin-bottom:16px}
.ctrl{display:flex;flex-wrap:wrap;gap:16px;align-items:flex-end}
label{display:flex;flex-direction:column;gap:6px;font-size:12px;color:var(--mut)}
input,select,textarea{background:#0f1218;color:var(--txt);border:1px solid var(--line);border-radius:6px;padding:7px 9px;font-size:14px;outline:none}
input:focus,select:focus{border-color:var(--acc)}
input[type=number]{width:100px}
input[type=checkbox]{width:16px;height:16px;accent-color:var(--acc);cursor:pointer}
#q{width:240px}
.grp{display:flex;gap:6px}
.grp button{background:#0f1218;border:1px solid var(--line);color:var(--mut);border-radius:6px;padding:7px 11px;cursor:pointer;font-size:13px}
.grp button:hover{border-color:var(--acc);color:var(--txt)}
.grp button.on{background:var(--acc);border-color:var(--acc);color:#06101d;font-weight:600}
#sum{color:var(--mut);font-size:13px;margin-bottom:10px}
#sum b{color:var(--txt)}
table{width:100%;border-collapse:collapse}
th{text-align:left;font-size:12px;color:var(--mut);font-weight:600;padding:6px 8px;border-bottom:1px solid var(--line)}
td{padding:7px 8px;border-bottom:1px solid #1c202a}
tr.row{cursor:pointer}
tr.row:hover td{background:#1b2029}
tr.sel td{background:#1d2733}
.ckc{width:34px;text-align:center}
.nm{font-weight:600}
.pt{color:var(--mut);font-size:12px;word-break:break-all}
.sz{text-align:right;white-space:nowrap;font-variant-numeric:tabular-nums;font-weight:600}
.dt{color:var(--mut);white-space:nowrap;font-size:12px}
.rk{color:var(--mut);font-size:12px;width:38px}
.barc{width:150px}
.bar{height:8px;border-radius:4px;background:linear-gradient(90deg,var(--acc),#7bd4ff);min-width:2px}
.empty{color:var(--mut);padding:28px;text-align:center}
#toast{position:fixed;left:50%;bottom:100px;transform:translateX(-50%);background:var(--acc);color:#06101d;padding:9px 16px;border-radius:6px;font-weight:600;opacity:0;pointer-events:none;transition:opacity .2s;z-index:60}
#toast.on{opacity:1}
#actbar{position:fixed;left:0;right:0;bottom:0;background:#12161d;border-top:1px solid var(--line);padding:12px 24px;display:none;z-index:40}
#actbar.on{display:block}
.actin{max-width:1240px;margin:0 auto;display:flex;align-items:center;gap:14px;flex-wrap:wrap}
#selinfo{flex:1;font-size:13px}
#selinfo b{color:var(--txt)}
.bdel{background:var(--dgr);border:1px solid var(--dgr);color:#fff;border-radius:6px;padding:9px 16px;font-size:14px;font-weight:600;cursor:pointer}
.bdel:hover{filter:brightness(1.12)}
.bgh{background:transparent;border:1px solid var(--line);color:var(--mut);border-radius:6px;padding:9px 14px;font-size:13px;cursor:pointer}
.bgh:hover{color:var(--txt);border-color:var(--acc)}
#ovl{position:fixed;inset:0;background:rgba(4,6,10,.72);display:none;align-items:flex-start;justify-content:center;padding:40px 16px;overflow:auto;z-index:50}
#ovl.on{display:flex}
.modal{background:var(--panel);border:1px solid var(--line);border-radius:12px;max-width:760px;width:100%;padding:20px}
.modal h2{margin:0 0 12px;font-size:17px}
.warnbox{background:#2a1d1e;border:1px solid #5b2b2e;color:#ffb4b6;border-radius:8px;padding:10px 12px;font-size:13px;margin-bottom:14px}
.lst{background:#0f1218;border:1px solid var(--line);border-radius:8px;padding:10px;max-height:190px;overflow:auto;font-size:12px;margin-bottom:14px}
.lst div{padding:2px 0;word-break:break-all;color:var(--mut)}
.lst .big{color:var(--txt)}
.modes{display:flex;flex-direction:row;gap:18px;margin-bottom:14px;flex-wrap:wrap}
.modes label{flex-direction:row;align-items:center;gap:8px;font-size:14px;color:var(--txt);cursor:pointer}
.hint{color:var(--mut);font-size:12px;margin-bottom:12px}
#cmd{width:100%;height:150px;font:12px/1.4 Consolas,monospace;white-space:pre;overflow:auto;margin-bottom:12px}
.mrow{display:flex;gap:10px;flex-wrap:wrap;align-items:center}
.badge{background:var(--acc);color:#06101d;border:none;border-radius:6px;padding:9px 14px;font-size:13px;font-weight:600;cursor:pointer}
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
      <div class="grp" id="presets">
        <button data-mb="100"></button>
        <button data-mb="500"></button>
        <button data-mb="1024"></button>
        <button data-mb="5120"></button>
      </div>
    </label>
    <label><span id="lbSearch"></span>
      <input id="q">
    </label>
    <label><span id="lbSort"></span>
      <select id="sort">
        <option value="s"></option>
        <option value="d"></option>
        <option value="n"></option>
      </select>
    </label>
    <label><span id="lbShow"></span>
      <div class="grp" id="tabs">
        <button data-v="files" class="on"></button>
        <button data-v="dirs"></button>
      </div>
    </label>
  </div>

  <div class="card">
    <div id="sum"></div>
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
  <div class="hint" id="mHow"></div>
  <textarea id="cmd" readonly spellcheck="false"></textarea>
  <div class="mrow">
    <button class="badge" id="bCopy"></button>
    <button class="bgh" id="bDl"></button>
    <button class="bgh" id="bClose"></button>
  </div>
  <div class="hint" id="mNote" style="margin-top:12px;margin-bottom:0"></div>
</div></div>

<div id="toast"></div>

<script>
var D = __DATA__;
var LANG = '__LANG__';
var view = 'files';
var LIMIT = 500;
var sel = {};

var T = {
  fr: {
    loc:'fr-FR', dec:',', units:['o','Ko','Mo','Go','To'],
    title:"Analyse d'espace disque", lang:'Langue', min:'Taille minimum',
    shortcuts:'Raccourcis', search:'Recherche', ph:'nom, extension ou chemin',
    sort:'Trier par', size:'Taille', date:'Date de modification', name:'Nom',
    show:'Afficher', files:'Fichiers', dirs:'Dossiers', modified:'Modifi\u00e9',
    fileU:'fichier(s)', dirU:'dossier(s)',
    meta:function(d,r,nf,nd,s){return 'Analyse du '+d+'  |  '+r+'  |  '+nf+' fichiers dans '+nd+' dossiers  |  '+s+' occup\u00e9s';},
    above:' au-dessus du seuil, soit ',
    top:function(n){return ' \u2014 les '+n+' plus gros sont affich\u00e9s';},
    click:' \u2014 cochez pour s\u00e9lectionner, cliquez sur la ligne pour copier le chemin.',
    empty:'Aucun r\u00e9sultat pour ce seuil.', copied:'Chemin copi\u00e9',
    selInfo:function(n,s){return '<b>'+n+'</b> \u00e9l\u00e9ment(s) s\u00e9lectionn\u00e9(s) \u2014 <b>'+s+'</b>';},
    bClear:'Tout d\u00e9s\u00e9lectionner', bDel:'Supprimer\u2026',
    mTitle:'Confirmer la suppression',
    mWarn:'Attention : les dossiers seront supprim\u00e9s avec la totalit\u00e9 de leur contenu. V\u00e9rifiez la liste ci-dessous avant de continuer.',
    mBin:'Corbeille (r\u00e9cup\u00e9rable)', mPerm:'Suppression d\u00e9finitive (irr\u00e9versible)',
    mHow:'Un navigateur ne peut pas supprimer de fichiers. Copiez la commande ci-dessous et collez-la dans une fen\u00eatre PowerShell ouverte en administrateur, ou t\u00e9l\u00e9chargez le script. Une confirmation vous sera redemand\u00e9e dans PowerShell.',
    bCopy:'Copier la commande', bDl:'T\u00e9l\u00e9charger .ps1', bClose:'Annuler',
    mNote:'Apr\u00e8s suppression, relancez Analyse-Disque.ps1 pour mettre le rapport \u00e0 jour.',
    merged:function(n){return n+' \u00e9l\u00e9ment(s) d\u00e9j\u00e0 contenu(s) dans un dossier s\u00e9lectionn\u00e9 ont \u00e9t\u00e9 retir\u00e9s de la liste.';},
    more:function(n){return '\u2026 et '+n+' autre(s)';},
    copiedCmd:'Commande copi\u00e9e \u2014 collez-la dans PowerShell',
    rootLock:'Racine de disque : suppression interdite',
    gen:{ h:'Elements a supprimer :', c:'Confirmer la suppression ? (O/N)', a:'Annule.',
          ok:'Supprime :', ko:'Echec :', nf:'Introuvable :', rt:'Racine de disque ignoree :',
          end:'Termine : {0} supprime(s), {1} echec(s), {2:n2} Go liberes.' }
  },
  en: {
    loc:'en-US', dec:'.', units:['B','KB','MB','GB','TB'],
    title:'Disk space analysis', lang:'Language', min:'Minimum size',
    shortcuts:'Shortcuts', search:'Search', ph:'name, extension or path',
    sort:'Sort by', size:'Size', date:'Last modified', name:'Name',
    show:'Show', files:'Files', dirs:'Folders', modified:'Modified',
    fileU:'file(s)', dirU:'folder(s)',
    meta:function(d,r,nf,nd,s){return 'Scan of '+d+'  |  '+r+'  |  '+nf+' files in '+nd+' folders  |  '+s+' used';},
    above:' above the threshold, totalling ',
    top:function(n){return ' \u2014 showing the '+n+' largest';},
    click:' \u2014 tick to select, click the row to copy the path.',
    empty:'No result for this threshold.', copied:'Path copied',
    selInfo:function(n,s){return '<b>'+n+'</b> item(s) selected \u2014 <b>'+s+'</b>';},
    bClear:'Clear selection', bDel:'Delete\u2026',
    mTitle:'Confirm deletion',
    mWarn:'Warning: folders will be deleted with all their contents. Check the list below before continuing.',
    mBin:'Recycle Bin (recoverable)', mPerm:'Permanent deletion (irreversible)',
    mHow:'A browser cannot delete files. Copy the command below and paste it into a PowerShell window running as administrator, or download the script. PowerShell will ask for confirmation again.',
    bCopy:'Copy command', bDl:'Download .ps1', bClose:'Cancel',
    mNote:'After deleting, run Analyse-Disque.ps1 again to refresh the report.',
    merged:function(n){return n+' item(s) already inside a selected folder were removed from the list.';},
    more:function(n){return '\u2026 and '+n+' more';},
    copiedCmd:'Command copied \u2014 paste it into PowerShell',
    rootLock:'Drive root: deletion not allowed',
    gen:{ h:'Items to delete:', c:'Confirm deletion? (Y/N)', a:'Cancelled.',
          ok:'Deleted:', ko:'Failed:', nf:'Not found:', rt:'Drive root skipped:',
          end:'Done: {0} deleted, {1} failed, {2:n2} GB freed.' }
  },
  es: {
    loc:'es-ES', dec:',', units:['B','KB','MB','GB','TB'],
    title:'An\u00e1lisis del espacio en disco', lang:'Idioma', min:'Tama\u00f1o m\u00ednimo',
    shortcuts:'Atajos', search:'B\u00fasqueda', ph:'nombre, extensi\u00f3n o ruta',
    sort:'Ordenar por', size:'Tama\u00f1o', date:'Fecha de modificaci\u00f3n', name:'Nombre',
    show:'Mostrar', files:'Archivos', dirs:'Carpetas', modified:'Modificado',
    fileU:'archivo(s)', dirU:'carpeta(s)',
    meta:function(d,r,nf,nd,s){return 'An\u00e1lisis del '+d+'  |  '+r+'  |  '+nf+' archivos en '+nd+' carpetas  |  '+s+' ocupados';},
    above:' por encima del umbral, en total ',
    top:function(n){return ' \u2014 se muestran los '+n+' m\u00e1s grandes';},
    click:' \u2014 marque para seleccionar, haga clic en la fila para copiar la ruta.',
    empty:'Ning\u00fan resultado para este umbral.', copied:'Ruta copiada',
    selInfo:function(n,s){return '<b>'+n+'</b> elemento(s) seleccionado(s) \u2014 <b>'+s+'</b>';},
    bClear:'Anular selecci\u00f3n', bDel:'Eliminar\u2026',
    mTitle:'Confirmar la eliminaci\u00f3n',
    mWarn:'Atenci\u00f3n: las carpetas se eliminar\u00e1n con todo su contenido. Revise la lista antes de continuar.',
    mBin:'Papelera (recuperable)', mPerm:'Eliminaci\u00f3n definitiva (irreversible)',
    mHow:'Un navegador no puede eliminar archivos. Copie el comando y p\u00e9guelo en una ventana de PowerShell abierta como administrador, o descargue el script. PowerShell volver\u00e1 a pedir confirmaci\u00f3n.',
    bCopy:'Copiar comando', bDl:'Descargar .ps1', bClose:'Cancelar',
    mNote:'Despu\u00e9s de eliminar, vuelva a ejecutar Analyse-Disque.ps1 para actualizar el informe.',
    merged:function(n){return n+' elemento(s) ya incluidos en una carpeta seleccionada se han quitado de la lista.';},
    more:function(n){return '\u2026 y '+n+' m\u00e1s';},
    copiedCmd:'Comando copiado \u2014 p\u00e9guelo en PowerShell',
    rootLock:'Ra\u00edz del disco: eliminaci\u00f3n no permitida',
    gen:{ h:'Elementos a eliminar:', c:'Confirmar la eliminacion? (S/N)', a:'Cancelado.',
          ok:'Eliminado:', ko:'Error:', nf:'No encontrado:', rt:'Raiz del disco omitida:',
          end:'Completado: {0} eliminado(s), {1} error(es), {2:n2} GB liberados.' }
  }
};

function $(s){ return document.querySelector(s); }
function t(){ return T[LANG]; }
function isRoot(p){ return /^[a-zA-Z]:\\?$/.test(p); }

/* retire les elements deja contenus dans un dossier selectionne */
function prune(ps){
  return ps.filter(function(p){
    var lp = p.replace(/\\+$/, '').toLowerCase();
    return !ps.some(function(o){
      var lo = o.replace(/\\+$/, '').toLowerCase();
      return lo !== lp && lp.indexOf(lo + '\\') === 0;
    });
  });
}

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
  var p = r.p.replace(/\\+$/, '');
  var i = p.lastIndexOf('\\');
  return i >= 0 ? (p.slice(i + 1) || r.p) : r.p;
}
function seuil(){
  return (parseFloat($('#thr').value) || 0) * parseFloat($('#unit').value);
}

/* ---------------------------------------------------------- traduction */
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

  var uo = $('#unit').options;
  uo[0].textContent = x.units[1];
  uo[1].textContent = x.units[2];
  uo[2].textContent = x.units[3];

  var so = $('#sort').options;
  so[0].textContent = x.size;
  so[1].textContent = x.date;
  so[2].textContent = x.name;

  var tb = document.querySelectorAll('#tabs button');
  tb[0].textContent = x.files;
  tb[1].textContent = x.dirs;

  var pb = document.querySelectorAll('#presets button');
  for (var i = 0; i < pb.length; i++) {
    var mb = parseFloat(pb[i].getAttribute('data-mb'));
    pb[i].textContent = (mb >= 1024 && mb % 1024 === 0)
      ? (mb / 1024) + ' ' + x.units[3]
      : mb + ' ' + x.units[2];
  }

  $('#bClear').textContent = x.bClear;
  $('#bDel').textContent = x.bDel;
  $('#mTitle').textContent = x.mTitle;
  $('#mWarn').textContent = x.mWarn;
  $('#mBin').textContent = x.mBin;
  $('#mPerm').textContent = x.mPerm;
  $('#mHow').textContent = x.mHow;
  $('#bCopy').textContent = x.bCopy;
  $('#bDl').textContent = x.bDl;
  $('#bClose').textContent = x.bClose;
  $('#mNote').textContent = x.mNote;

  $('#meta').textContent = x.meta(D.date, D.roots.join('  '), num(D.nFiles), num(D.nDirs), fmt(D.total));
  render();
  refreshBar();
  if ($('#ovl').classList.contains('on')) { openModal(); }
}

/* ---------------------------------------------------------- tableau */
function render(){
  var x = t();
  var seu = seuil();
  var q = $('#q').value.toLowerCase().trim();
  var tri = $('#sort').value;
  var src = (view === 'files') ? D.files : D.dirs;

  var rows = src.filter(function(r){
    return r.s >= seu && (!q || r.p.toLowerCase().indexOf(q) >= 0);
  });

  rows.sort(function(a, b){
    if (tri === 's') return b.s - a.s;
    if (tri === 'd') return String(b.d || '').localeCompare(String(a.d || ''));
    return nom(a).localeCompare(nom(b), x.loc);
  });

  var somme = rows.reduce(function(acc, r){ return acc + r.s; }, 0);
  $('#sum').innerHTML = '<b>' + num(rows.length) + '</b> ' +
    (view === 'files' ? x.fileU : x.dirU) + x.above + '<b>' + fmt(somme) + '</b>' +
    (rows.length > LIMIT ? x.top(LIMIT) : '') + x.click;

  var vis = rows.slice(0, LIMIT);
  if (!vis.length) {
    $('#tbl').innerHTML = '<div class="empty">' + x.empty + '</div>';
    return;
  }

  var max = vis[0].s;
  for (var i = 0; i < vis.length; i++) if (vis[i].s > max) max = vis[i].s;

  var h = '<table><thead><tr><th class="ckc"><input type="checkbox" id="ckAll"></th>' +
          '<th></th><th>' + x.name + '</th><th></th>' +
          '<th class="sz">' + x.size + '</th><th>' + x.modified + '</th></tr></thead><tbody>';
  vis.forEach(function(r, i){
    var pct = Math.max(2, Math.round(r.s / max * 100));
    var root = isRoot(r.p);
    var on = !!sel[r.p];
    h += '<tr class="row' + (on ? ' sel' : '') + '" data-p="' + esc(r.p) + '">' +
         '<td class="ckc"><input type="checkbox" class="ck" data-p="' + esc(r.p) + '" data-s="' + r.s + '"' +
             (on ? ' checked' : '') + (root ? ' disabled title="' + esc(x.rootLock) + '"' : '') + '></td>' +
         '<td class="rk">' + (i + 1) + '</td>' +
         '<td><div class="nm">' + esc(nom(r)) + '</div><div class="pt">' + esc(r.p) + '</div></td>' +
         '<td class="barc"><div class="bar" style="width:' + pct + '%"></div></td>' +
         '<td class="sz">' + fmt(r.s) + '</td>' +
         '<td class="dt">' + (r.d || '&mdash;') + '</td></tr>';
  });
  $('#tbl').innerHTML = h + '</tbody></table>';
}

/* ---------------------------------------------------------- selection */
function refreshBar(){
  var k = Object.keys(sel);
  var tot = 0;
  k.forEach(function(p){ tot += sel[p]; });
  $('#actbar').classList.toggle('on', k.length > 0);
  $('#selinfo').innerHTML = t().selInfo(num(k.length), fmt(tot));
}

document.addEventListener('change', function(e){
  if (e.target.id === 'ckAll') {
    var on = e.target.checked;
    [].forEach.call(document.querySelectorAll('#tbl .ck:not([disabled])'), function(c){
      c.checked = on;
      if (on) { sel[c.getAttribute('data-p')] = parseFloat(c.getAttribute('data-s')); }
      else { delete sel[c.getAttribute('data-p')]; }
      c.closest('tr').classList.toggle('sel', on);
    });
    refreshBar();
    return;
  }
  if (e.target.classList.contains('ck')) {
    var p = e.target.getAttribute('data-p');
    if (e.target.checked) { sel[p] = parseFloat(e.target.getAttribute('data-s')); }
    else { delete sel[p]; }
    e.target.closest('tr').classList.toggle('sel', e.target.checked);
    refreshBar();
  }
});

/* clic sur la ligne = copie du chemin (hors case a cocher) */
document.addEventListener('click', function(e){
  if (e.target.tagName === 'INPUT' || e.target.tagName === 'BUTTON') return;
  var tr = e.target.closest ? e.target.closest('tr.row') : null;
  if (!tr) return;
  copyText(tr.getAttribute('data-p'), t().copied);
});

function copyText(txt, msg){
  var ta = document.createElement('textarea');
  ta.value = txt;
  document.body.appendChild(ta);
  ta.select();
  try { document.execCommand('copy'); toast(msg); } catch (err) { toast('!'); }
  document.body.removeChild(ta);
}

function toast(msg){
  var el = $('#toast');
  el.textContent = msg;
  el.classList.add('on');
  setTimeout(function(){ el.classList.remove('on'); }, 1800);
}

/* ---------------------------------------------------------- suppression */
function mode(){
  var r = document.querySelector('input[name=mode]:checked');
  return r ? r.value : 'bin';
}

function buildScript(){
  var g = t().gen;
  var m = mode();
  var paths = prune(Object.keys(sel));
  var list = paths.map(function(p){ return "'" + p.replace(/'/g, "''") + "'"; }).join(",\n");
  var s = '';
  s += "# " + t().title + " - " + (m === 'bin' ? t().mBin : t().mPerm) + "\n";
  s += "Add-Type -AssemblyName Microsoft.VisualBasic\n";
  s += "$mode = '" + m + "'\n";
  s += "$items = @(\n" + list + "\n)\n";
  s += "Write-Host '" + g.h + "' -ForegroundColor Yellow\n";
  s += "$items | ForEach-Object { Write-Host \"  - $_\" }\n";
  s += "if ((Read-Host '" + g.c + "') -match '^[oOyYsS]') {\n";
  s += "  $ok=0; $ko=0; $freed=0L\n";
  s += "  foreach ($i in $items) {\n";
  s += "    if ($i -match '^[a-zA-Z]:\\\\?$') { Write-Warning \"" + g.rt + " $i\"; continue }\n";
  s += "    if (-not (Test-Path -LiteralPath $i)) { Write-Warning \"" + g.nf + " $i\"; $ko++; continue }\n";
  s += "    try {\n";
  s += "      $it = Get-Item -LiteralPath $i -Force\n";
  s += "      if ($it.PSIsContainer) {\n";
  s += "        $sz = (Get-ChildItem -LiteralPath $i -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum\n";
  s += "        if ($mode -eq 'bin') { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($i,'OnlyErrorDialogs','SendToRecycleBin') }\n";
  s += "        else { Remove-Item -LiteralPath $i -Recurse -Force -ErrorAction Stop }\n";
  s += "      } else {\n";
  s += "        $sz = $it.Length\n";
  s += "        if ($mode -eq 'bin') { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($i,'OnlyErrorDialogs','SendToRecycleBin') }\n";
  s += "        else { Remove-Item -LiteralPath $i -Force -ErrorAction Stop }\n";
  s += "      }\n";
  s += "      $ok++; $freed += [int64]$sz\n";
  s += "      Write-Host \"" + g.ok + " $i\" -ForegroundColor Green\n";
  s += "    } catch { $ko++; Write-Warning \"" + g.ko + " $i -> $($_.Exception.Message)\" }\n";
  s += "  }\n";
  s += "  Write-Host ('" + g.end + "' -f $ok,$ko,($freed/1GB)) -ForegroundColor Cyan\n";
  s += "} else { Write-Host '" + g.a + "' }\n";
  return s;
}

function openModal(){
  var x = t();
  var all = Object.keys(sel);
  if (!all.length) return;
  var paths = prune(all);
  var removed = all.length - paths.length;
  $('#mNote').textContent = (removed ? x.merged(removed) + ' ' : '') + x.mNote;
  paths.sort(function(a, b){ return sel[b] - sel[a]; });
  var h = '';
  paths.slice(0, 25).forEach(function(p){
    h += '<div><span class="big">' + fmt(sel[p]) + '</span> &nbsp; ' + esc(p) + '</div>';
  });
  if (paths.length > 25) { h += '<div>' + x.more(paths.length - 25) + '</div>'; }
  $('#mList').innerHTML = h;
  $('#cmd').value = buildScript();
  $('#ovl').classList.add('on');
}

$('#bDel').addEventListener('click', openModal);
$('#bClose').addEventListener('click', function(){ $('#ovl').classList.remove('on'); });
$('#ovl').addEventListener('click', function(e){ if (e.target.id === 'ovl') { $('#ovl').classList.remove('on'); } });
document.addEventListener('keydown', function(e){ if (e.key === 'Escape') { $('#ovl').classList.remove('on'); } });

[].forEach.call(document.querySelectorAll('input[name=mode]'), function(r){
  r.addEventListener('change', function(){ $('#cmd').value = buildScript(); });
});

$('#bCopy').addEventListener('click', function(){ copyText($('#cmd').value, t().copiedCmd); });

$('#bDl').addEventListener('click', function(){
  var blob = new Blob(['\ufeff' + $('#cmd').value], { type: 'text/plain;charset=utf-8' });
  var a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = 'supprimer-selection.ps1';
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(function(){ URL.revokeObjectURL(a.href); }, 3000);
});

$('#bClear').addEventListener('click', function(){
  sel = {};
  render();
  refreshBar();
});

/* ---------------------------------------------------------- controles */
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
  var b = e.target.closest('button');
  if (!b) return;
  view = b.getAttribute('data-v');
  [].forEach.call(document.querySelectorAll('#tabs button'), function(x){ x.classList.remove('on'); });
  b.classList.add('on');
  render();
});

['#thr', '#unit', '#q', '#sort'].forEach(function(s){
  $(s).addEventListener('input', render);
  $(s).addEventListener('change', render);
});

try {
  var saved = localStorage.getItem('diskLang');
  if (saved && T[saved]) { LANG = saved; }
} catch (e) {}
if (!T[LANG]) { LANG = 'en'; }
applyLang();
</script>
</body>
</html>
'@

$html = $template.Replace('__DATA__', $json).Replace('__LANG__', $Lang)
$dossierSortie = Split-Path -Parent $Output
if ($dossierSortie -and -not (Test-Path -LiteralPath $dossierSortie)) {
    New-Item -ItemType Directory -Path $dossierSortie -Force | Out-Null
}
Set-Content -LiteralPath $Output -Value $html -Encoding UTF8

$chrono.Stop()
Write-Host ""
Write-Host ($L.done -f $chrono.Elapsed.TotalSeconds, $nFiles, $nDirs, ($totalBytes / 1GB)) -ForegroundColor Green
Write-Host "$($L.rep) $Output" -ForegroundColor Green

if (-not $NoOpen) { Start-Process $Output }
