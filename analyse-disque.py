#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
analyse-disque.py  --  Analyse d'espace disque pour Android / Termux
--------------------------------------------------------------------
Scanne le stockage partage, puis ouvre un rapport HTML interactif
(FR / EN / ES) servi par un mini serveur local. La suppression est
reelle : par defaut les elements sont deplaces dans un dossier
corbeille, la suppression definitive reste possible.

Prerequis (une seule fois) :
    pkg install python
    termux-setup-storage

Utilisation :
    python analyse-disque.py
    python analyse-disque.py ~/storage/dcim ~/storage/downloads
    python analyse-disque.py --min 20 --lang en --port 8765
"""

import os
import sys
import json
import time
import shutil
import secrets
import argparse
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MB = 1024 * 1024

# --------------------------------------------------------------- parametres
ap = argparse.ArgumentParser(add_help=True)
ap.add_argument('paths', nargs='*', help="dossiers a analyser (defaut: stockage partage)")
ap.add_argument('--min', type=float, default=2, help="taille plancher collectee, en Mo (defaut 2)")
ap.add_argument('--lang', choices=['fr', 'en', 'es'], default='fr')
ap.add_argument('--port', type=int, default=8765)
ap.add_argument('--trash', default=None, help="dossier corbeille (defaut: <racine>/_Corbeille_Analyse)")
ap.add_argument('--max-files', type=int, default=3000)
ap.add_argument('--max-dirs', type=int, default=800)
args = ap.parse_args()

HOME = os.path.expanduser('~')
DEFAULT_ROOTS = [
    os.path.join(HOME, 'storage', 'shared'),
    '/storage/emulated/0',
]

if args.paths:
    ROOTS = [os.path.abspath(os.path.expanduser(p)) for p in args.paths]
else:
    ROOTS = []
    for c in DEFAULT_ROOTS:
        if os.path.isdir(c):
            ROOTS = [c]
            break

if not ROOTS:
    print("Aucun stockage accessible.")
    print("Lance d'abord :  termux-setup-storage   puis autorise l'acces.")
    sys.exit(1)

for r in ROOTS:
    if not os.path.isdir(r):
        print("Dossier introuvable : %s" % r)
        sys.exit(1)

TRASH = args.trash or os.path.join(ROOTS[0], '_Corbeille_Analyse')
MIN_BYTES = int(args.min * MB)
TOKEN = secrets.token_urlsafe(16)

# --------------------------------------------------------------- analyse
def human(n):
    u = ['o', 'Ko', 'Mo', 'Go', 'To']
    i = 0
    x = float(n)
    while x >= 1024 and i < 4:
        x /= 1024.0
        i += 1
    return "%.1f %s" % (x, u[i])


def scan():
    files = []
    own = {}
    n_files = 0
    n_dirs = 0
    total = 0
    t0 = time.time()

    for root in ROOTS:
        stack = [root]
        while stack:
            d = stack.pop()
            n_dirs += 1
            if n_dirs % 200 == 0:
                sys.stdout.write("\r  %d dossiers / %d fichiers ..." % (n_dirs, n_files))
                sys.stdout.flush()
            size_here = 0
            try:
                with os.scandir(d) as it:
                    for e in it:
                        try:
                            if e.is_symlink():
                                continue
                            if e.is_dir(follow_symlinks=False):
                                stack.append(e.path)
                            elif e.is_file(follow_symlinks=False):
                                st = e.stat(follow_symlinks=False)
                                size_here += st.st_size
                                n_files += 1
                                if st.st_size >= MIN_BYTES:
                                    files.append({
                                        'n': e.name,
                                        'p': e.path,
                                        's': st.st_size,
                                        'd': time.strftime('%Y-%m-%d', time.localtime(st.st_mtime)),
                                    })
                        except OSError:
                            continue
            except OSError:
                pass
            own[d] = size_here
            total += size_here

    # cumul vers les parents : les chemins les plus longs sont les plus profonds
    cumul = dict(own)
    for d in sorted(own.keys(), key=len, reverse=True):
        parent = os.path.dirname(d)
        if parent in cumul and parent != d:
            cumul[parent] += cumul[d]

    dirs = [{'p': k, 's': v} for k, v in cumul.items() if v >= MIN_BYTES]
    dirs.sort(key=lambda r: r['s'], reverse=True)
    files.sort(key=lambda r: r['s'], reverse=True)

    sys.stdout.write("\r" + " " * 60 + "\r")
    print("  %d dossiers / %d fichiers / %s  en %.0f s"
          % (n_dirs, n_files, human(total), time.time() - t0))

    return {
        'files': files[:args.max_files],
        'dirs': dirs[:args.max_dirs],
        'roots': ROOTS,
        'trash': TRASH,
        'total': total,
        'nFiles': n_files,
        'nDirs': n_dirs,
        'date': time.strftime('%Y-%m-%d %H:%M'),
    }


# --------------------------------------------------------------- suppression
def check_path(p):
    """Verifie qu'un chemin est supprimable. Retourne (ok, motif)."""
    rp = os.path.realpath(p)
    for r in ROOTS:
        rr = os.path.realpath(r)
        if rp == rr:
            return False, 'root'
    inside = any(rp.startswith(os.path.realpath(r) + os.sep) for r in ROOTS)
    if not inside:
        return False, 'outside'
    # le dossier corbeille lui-meme est protege, son contenu reste supprimable
    if rp == os.path.realpath(TRASH):
        return False, 'trash'
    return True, ''


def in_trash(p):
    tr = os.path.realpath(TRASH)
    return os.path.realpath(p).startswith(tr + os.sep)


def size_of(p):
    if os.path.isfile(p):
        try:
            return os.path.getsize(p)
        except OSError:
            return 0
    total = 0
    for dp, _, fn in os.walk(p, onerror=lambda e: None):
        for f in fn:
            try:
                total += os.path.getsize(os.path.join(dp, f))
            except OSError:
                pass
    return total


def unique_dest(folder, name):
    dest = os.path.join(folder, name)
    i = 1
    base, ext = os.path.splitext(name)
    while os.path.exists(dest):
        dest = os.path.join(folder, "%s_%d%s" % (base, i, ext))
        i += 1
    return dest


def delete_items(items, mode):
    results = []
    freed = 0
    ok = 0
    fail = 0
    # parents d'abord : evite de traiter un enfant deja parti avec son dossier
    for p in sorted(set(items), key=len):
        good, why = check_path(p)
        if not good:
            results.append({'p': p, 'st': 'skip', 'm': why})
            fail += 1
            continue
        if not os.path.exists(p):
            results.append({'p': p, 'st': 'gone', 'm': ''})
            continue
        # un element deja dans la corbeille ne peut etre que supprime definitivement
        item_mode = 'perm' if in_trash(p) else mode
        try:
            sz = size_of(p)
            if item_mode == 'perm':
                if os.path.isdir(p):
                    shutil.rmtree(p)
                else:
                    os.remove(p)
            else:
                os.makedirs(TRASH, exist_ok=True)
                shutil.move(p, unique_dest(TRASH, os.path.basename(p.rstrip('/'))))
            freed += sz
            ok += 1
            results.append({'p': p, 'st': 'ok', 'm': human(sz)})
            print("  supprime : %s (%s)" % (p, human(sz)))
        except Exception as ex:
            fail += 1
            results.append({'p': p, 'st': 'err', 'm': str(ex)})
            print("  ECHEC : %s -> %s" % (p, ex))
    return {'ok': ok, 'fail': fail, 'freed': freed, 'freedH': human(freed), 'results': results}


# --------------------------------------------------------------- serveur
DATA = None

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype='application/json; charset=utf-8'):
        raw = body.encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(raw)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path.startswith('/data'):
            self._send(200, json.dumps(DATA))
        elif self.path.startswith('/rescan'):
            globals()['DATA'] = scan()
            self._send(200, json.dumps(DATA))
        elif self.path in ('/', '/index.html'):
            page = (HTML
                    .replace('__DATA__', json.dumps(DATA))
                    .replace('__LANG__', args.lang)
                    .replace('__TOKEN__', TOKEN))
            self._send(200, page, 'text/html; charset=utf-8')
        else:
            self._send(404, '{}')

    def do_POST(self):
        if not self.path.startswith('/delete'):
            self._send(404, '{}')
            return
        if self.headers.get('X-Token') != TOKEN:
            self._send(403, json.dumps({'error': 'token'}))
            return
        n = int(self.headers.get('Content-Length', 0))
        try:
            payload = json.loads(self.rfile.read(n).decode('utf-8'))
        except Exception:
            self._send(400, json.dumps({'error': 'json'}))
            return
        items = [str(x) for x in payload.get('items', [])]
        mode = 'perm' if payload.get('mode') == 'perm' else 'trash'
        if not items:
            self._send(400, json.dumps({'error': 'empty'}))
            return
        print("\nSuppression demandee (%s) : %d element(s)" % (mode, len(items)))
        self._send(200, json.dumps(delete_items(items, mode)))


HTML = r'''<!DOCTYPE html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Disk</title>
<style>
:root{--bg:#0f1115;--panel:#171a21;--line:#252a34;--txt:#e6e9ef;--mut:#8b93a3;--acc:#4f9cf9;--dgr:#e5484d;}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{margin:0;background:var(--bg);color:var(--txt);font:15px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif}
.wrap{max-width:900px;margin:0 auto;padding:16px 14px 110px}
h1{font-size:18px;margin:0 0 4px}
#meta{color:var(--mut);font-size:12px;margin-bottom:14px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:12px;margin-bottom:14px}
.ctrl{display:flex;flex-wrap:wrap;gap:12px}
label{display:flex;flex-direction:column;gap:5px;font-size:11px;color:var(--mut);flex:1 1 auto}
input,select,button{font-size:15px;font-family:inherit}
input,select{background:#0f1218;color:var(--txt);border:1px solid var(--line);border-radius:8px;padding:9px 10px;outline:none;width:100%}
input:focus,select:focus{border-color:var(--acc)}
input[type=checkbox]{width:22px;height:22px;accent-color:var(--acc);flex:none;padding:0}
.grp{display:flex;gap:6px}
.grp input[type=number]{flex:1}
.grp select{width:auto}
.pill{display:flex;gap:6px;flex-wrap:wrap}
.pill button{background:#0f1218;border:1px solid var(--line);color:var(--mut);border-radius:8px;padding:9px 12px;cursor:pointer}
.pill button.on{background:var(--acc);border-color:var(--acc);color:#06101d;font-weight:600}
#sum{color:var(--mut);font-size:12px;margin-bottom:10px}
#sum b{color:var(--txt)}
.row{display:flex;align-items:center;gap:10px;padding:10px 4px;border-bottom:1px solid #1c202a}
.row.sel{background:#1d2733;border-radius:8px}
.row .mid{flex:1;min-width:0}
.nm{font-weight:600;font-size:14px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.pt{color:var(--mut);font-size:11px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;direction:rtl;text-align:left}
.bar{height:4px;border-radius:2px;background:linear-gradient(90deg,var(--acc),#7bd4ff);margin-top:5px;min-width:3px}
.right{text-align:right;flex:none}
.sz{font-weight:700;font-size:14px;white-space:nowrap}
.dt{color:var(--mut);font-size:11px}
.empty{color:var(--mut);padding:26px;text-align:center}
#toast{position:fixed;left:12px;right:12px;bottom:96px;background:var(--acc);color:#06101d;padding:11px 14px;border-radius:10px;font-weight:600;text-align:center;opacity:0;pointer-events:none;transition:opacity .2s;z-index:60}
#toast.on{opacity:1}
#actbar{position:fixed;left:0;right:0;bottom:0;background:#12161d;border-top:1px solid var(--line);padding:10px 14px;display:none;z-index:40}
#actbar.on{display:block}
.actin{max-width:900px;margin:0 auto;display:flex;align-items:center;gap:10px}
#selinfo{flex:1;font-size:13px;color:var(--mut)}
#selinfo b{color:var(--txt)}
.bdel{background:var(--dgr);border:1px solid var(--dgr);color:#fff;border-radius:8px;padding:11px 16px;font-weight:700;cursor:pointer}
.bgh{background:transparent;border:1px solid var(--line);color:var(--mut);border-radius:8px;padding:11px 13px;cursor:pointer}
#ovl{position:fixed;inset:0;background:rgba(4,6,10,.75);display:none;align-items:flex-start;justify-content:center;padding:16px;overflow:auto;z-index:50}
#ovl.on{display:flex}
.modal{background:var(--panel);border:1px solid var(--line);border-radius:14px;max-width:620px;width:100%;padding:16px}
.modal h2{margin:0 0 10px;font-size:16px}
.warnbox{background:#2a1d1e;border:1px solid #5b2b2e;color:#ffb4b6;border-radius:8px;padding:10px;font-size:13px;margin-bottom:12px}
.lst{background:#0f1218;border:1px solid var(--line);border-radius:8px;padding:8px;max-height:180px;overflow:auto;font-size:12px;margin-bottom:12px}
.lst div{padding:3px 0;color:var(--mut);word-break:break-all}
.lst b{color:var(--txt)}
.modes{display:flex;flex-direction:column;gap:10px;margin-bottom:12px}
.modes label{flex-direction:row;align-items:center;gap:10px;font-size:14px;color:var(--txt)}
.modes input[type=radio]{width:20px;height:20px;accent-color:var(--acc);flex:none}
.hint{color:var(--mut);font-size:12px;margin-bottom:12px}
.mrow{display:flex;gap:10px}
.mrow button{flex:1;padding:12px;border-radius:8px;font-weight:700;cursor:pointer;border:1px solid var(--line)}
#bGo{background:var(--dgr);border-color:var(--dgr);color:#fff}
#bCancel{background:transparent;color:var(--mut)}
#bRescan{background:#0f1218;border:1px solid var(--line);color:var(--mut);border-radius:8px;padding:8px 12px;cursor:pointer;font-size:12px}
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
        <input type="number" id="thr" value="50" min="0" step="10">
        <select id="unit">
          <option value="1048576" selected></option>
          <option value="1073741824"></option>
        </select>
      </div>
    </label>
    <label style="flex-basis:100%"><span id="lbShort"></span>
      <div class="pill" id="presets">
        <button data-mb="20"></button>
        <button data-mb="50"></button>
        <button data-mb="100"></button>
        <button data-mb="500"></button>
        <button data-mb="1024"></button>
      </div>
    </label>
    <label style="flex-basis:100%"><span id="lbSearch"></span><input id="q"></label>
    <label><span id="lbSort"></span>
      <select id="sort">
        <option value="s"></option>
        <option value="d"></option>
        <option value="n"></option>
      </select>
    </label>
    <label style="flex-basis:100%"><span id="lbShow"></span>
      <div class="pill" id="tabs">
        <button data-v="files" class="on"></button>
        <button data-v="dirs"></button>
        <button id="bRescan" style="margin-left:auto"></button>
      </div>
    </label>
  </div>

  <div class="card">
    <div style="display:flex;align-items:center;gap:10px;margin-bottom:8px">
      <input type="checkbox" id="ckAll">
      <div id="sum" style="margin:0"></div>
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
    <label><input type="radio" name="mode" value="trash" checked><span id="mTrash"></span></label>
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
var LIMIT = 300;
var sel = {};
var busy = false;

var T = {
  fr: {
    loc:'fr-FR', dec:',', units:['o','Ko','Mo','Go','To'],
    title:"Analyse d'espace", lang:'Langue', min:'Taille minimum', shortcuts:'Raccourcis',
    search:'Recherche', ph:'nom, extension ou chemin', sort:'Trier par', size:'Taille',
    date:'Date', name:'Nom', show:'Afficher', files:'Fichiers', dirs:'Dossiers',
    rescan:'R\u00e9analyser', scanning:'Analyse en cours\u2026',
    meta:function(d,r,nf,nd,s){return d+' \u00b7 '+r+' \u00b7 '+nf+' fichiers, '+nd+' dossiers \u00b7 '+s+' occup\u00e9s';},
    sum:function(n,u,s){return '<b>'+n+'</b> '+u+' \u00b7 <b>'+s+'</b>';},
    fileU:'fichier(s)', dirU:'dossier(s)',
    empty:'Aucun r\u00e9sultat pour ce seuil.',
    selInfo:function(n,s){return '<b>'+n+'</b> s\u00e9lectionn\u00e9(s) \u00b7 <b>'+s+'</b>';},
    bClear:'Vider', bDel:'Supprimer',
    mTitle:'Confirmer la suppression',
    mWarn:'Les dossiers seront supprim\u00e9s avec la totalit\u00e9 de leur contenu.',
    mTrash:'D\u00e9placer vers la corbeille du script', mPerm:'Supprimer d\u00e9finitivement',
    mNote:function(t){return 'Android n\'a pas de corbeille syst\u00e8me. La corbeille du script est un simple dossier : '+t+' \u2014 videz-le vous-m\u00eame quand vous \u00eates s\u00fbr.';},
    bCancel:'Annuler', bGo:'Supprimer maintenant', working:'Suppression\u2026',
    more:function(n){return '\u2026 et '+n+' autre(s)';},
    okMsg:function(n,s,f){return n+' supprim\u00e9(s), '+s+' lib\u00e9r\u00e9s'+(f?', '+f+' \u00e9chec(s)':'');},
    errNet:'Erreur : le script Termux ne r\u00e9pond plus.'
  },
  en: {
    loc:'en-US', dec:'.', units:['B','KB','MB','GB','TB'],
    title:'Storage analysis', lang:'Language', min:'Minimum size', shortcuts:'Shortcuts',
    search:'Search', ph:'name, extension or path', sort:'Sort by', size:'Size',
    date:'Date', name:'Name', show:'Show', files:'Files', dirs:'Folders',
    rescan:'Rescan', scanning:'Scanning\u2026',
    meta:function(d,r,nf,nd,s){return d+' \u00b7 '+r+' \u00b7 '+nf+' files, '+nd+' folders \u00b7 '+s+' used';},
    sum:function(n,u,s){return '<b>'+n+'</b> '+u+' \u00b7 <b>'+s+'</b>';},
    fileU:'file(s)', dirU:'folder(s)',
    empty:'No result for this threshold.',
    selInfo:function(n,s){return '<b>'+n+'</b> selected \u00b7 <b>'+s+'</b>';},
    bClear:'Clear', bDel:'Delete',
    mTitle:'Confirm deletion',
    mWarn:'Folders will be deleted with all their contents.',
    mTrash:'Move to the script trash folder', mPerm:'Delete permanently',
    mNote:function(t){return 'Android has no system recycle bin. The script trash is a plain folder: '+t+' \u2014 empty it yourself once you are sure.';},
    bCancel:'Cancel', bGo:'Delete now', working:'Deleting\u2026',
    more:function(n){return '\u2026 and '+n+' more';},
    okMsg:function(n,s,f){return n+' deleted, '+s+' freed'+(f?', '+f+' failed':'');},
    errNet:'Error: the Termux script is no longer responding.'
  },
  es: {
    loc:'es-ES', dec:',', units:['B','KB','MB','GB','TB'],
    title:'An\u00e1lisis de espacio', lang:'Idioma', min:'Tama\u00f1o m\u00ednimo', shortcuts:'Atajos',
    search:'B\u00fasqueda', ph:'nombre, extensi\u00f3n o ruta', sort:'Ordenar por', size:'Tama\u00f1o',
    date:'Fecha', name:'Nombre', show:'Mostrar', files:'Archivos', dirs:'Carpetas',
    rescan:'Reanalizar', scanning:'Analizando\u2026',
    meta:function(d,r,nf,nd,s){return d+' \u00b7 '+r+' \u00b7 '+nf+' archivos, '+nd+' carpetas \u00b7 '+s+' ocupados';},
    sum:function(n,u,s){return '<b>'+n+'</b> '+u+' \u00b7 <b>'+s+'</b>';},
    fileU:'archivo(s)', dirU:'carpeta(s)',
    empty:'Ning\u00fan resultado para este umbral.',
    selInfo:function(n,s){return '<b>'+n+'</b> seleccionado(s) \u00b7 <b>'+s+'</b>';},
    bClear:'Vaciar', bDel:'Eliminar',
    mTitle:'Confirmar la eliminaci\u00f3n',
    mWarn:'Las carpetas se eliminar\u00e1n con todo su contenido.',
    mTrash:'Mover a la papelera del script', mPerm:'Eliminar definitivamente',
    mNote:function(t){return 'Android no tiene papelera del sistema. La papelera del script es una carpeta normal: '+t+' \u2014 vac\u00edela usted mismo cuando est\u00e9 seguro.';},
    bCancel:'Cancelar', bGo:'Eliminar ahora', working:'Eliminando\u2026',
    more:function(n){return '\u2026 y '+n+' m\u00e1s';},
    okMsg:function(n,s,f){return n+' eliminado(s), '+s+' liberados'+(f?', '+f+' error(es)':'');},
    errNet:'Error: el script de Termux ya no responde.'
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
  var p = r.p.replace(/\/+$/, '');
  var i = p.lastIndexOf('/');
  return i >= 0 ? (p.slice(i + 1) || r.p) : r.p;
}
function seuil(){ return (parseFloat($('#thr').value) || 0) * parseFloat($('#unit').value); }

/* retire les elements deja contenus dans un dossier selectionne */
function prune(ps){
  return ps.filter(function(p){
    var lp = p.replace(/\/+$/, '');
    return !ps.some(function(o){
      var lo = o.replace(/\/+$/, '');
      return lo !== lp && lp.indexOf(lo + '/') === 0;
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

  $('#unit').options[0].textContent = x.units[2];
  $('#unit').options[1].textContent = x.units[3];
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
  $('#mTrash').textContent = x.mTrash;
  $('#mPerm').textContent = x.mPerm;
  $('#mNote').textContent = x.mNote(D.trash);
  $('#bCancel').textContent = x.bCancel;
  $('#bGo').textContent = x.bGo;

  $('#meta').textContent = x.meta(D.date, D.roots.join(' '), num(D.nFiles), num(D.nDirs), fmt(D.total));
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
  el._t = setTimeout(function(){ el.classList.remove('on'); }, ms || 2600);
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

/* taper la ligne coche/decoche : plus simple au doigt */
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
  paths.slice(0, 20).forEach(function(p){
    h += '<div><b>' + fmt(sel[p]) + '</b> &nbsp;' + esc(p) + '</div>';
  });
  if (paths.length > 20) h += '<div>' + x.more(paths.length - 20) + '</div>';
  $('#mList').innerHTML = h;
  $('#ovl').classList.add('on');
}

function closeModal(){ $('#ovl').classList.remove('on'); }

function doDelete(){
  if (busy) return;
  var x = t();
  var mode = document.querySelector('input[name=mode]:checked').value;
  var items = prune(Object.keys(sel));
  busy = true;
  $('#bGo').textContent = x.working;
  fetch('/delete', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Token': TOKEN },
    body: JSON.stringify({ items: items, mode: mode })
  }).then(function(r){ return r.json(); }).then(function(res){
    busy = false;
    $('#bGo').textContent = x.bGo;
    closeModal();
    var done = res.results.filter(function(r){ return r.st === 'ok' || r.st === 'gone'; })
                          .map(function(r){ return r.p; });
    dropPaths(done);
    sel = {};
    render();
    refreshBar();
    toast(x.okMsg(res.ok, fmt(res.freed), res.fail));
  }).catch(function(){
    busy = false;
    $('#bGo').textContent = x.bGo;
    toast(x.errNet, 4000);
  });
}

function dropPaths(paths){
  function gone(p){
    return paths.some(function(o){ return p === o || p.indexOf(o + '/') === 0; });
  }
  D.files = D.files.filter(function(r){ return !gone(r.p); });
  D.dirs  = D.dirs.filter(function(r){ return !gone(r.p); });
}

$('#bDel').addEventListener('click', openModal);
$('#bCancel').addEventListener('click', closeModal);
$('#bGo').addEventListener('click', doDelete);
$('#ovl').addEventListener('click', function(e){ if (e.target.id === 'ovl') closeModal(); });
$('#bClear').addEventListener('click', function(){ sel = {}; render(); refreshBar(); });

$('#bRescan').addEventListener('click', function(){
  if (busy) return;
  busy = true;
  toast(t().scanning, 60000);
  fetch('/rescan').then(function(r){ return r.json(); }).then(function(d){
    D = d; sel = {}; busy = false;
    applyLang();
    toast(t().rescan + ' \u2713');
  }).catch(function(){ busy = false; toast(t().errNet, 4000); });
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
'''

# --------------------------------------------------------------- demarrage
def main():
    global DATA
    print("Analyse : %s" % ", ".join(ROOTS))
    print("Corbeille : %s" % TRASH)
    DATA = scan()

    url = "http://127.0.0.1:%d/" % args.port
    srv = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    print("\nRapport : %s" % url)
    print("Laisse Termux ouvert. Ctrl+C pour arreter.\n")
    try:
        subprocess.run(['termux-open-url', url], timeout=5,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        print("(ouvre l'adresse ci-dessus dans ton navigateur)")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\nArrete.")


if __name__ == '__main__':
    main()
