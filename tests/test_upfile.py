import os, subprocess, tempfile, pathlib, stat, threading, json
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT = pathlib.Path(__file__).resolve().parent.parent
script = ROOT/'upfile.sh'
tmp = pathlib.Path(tempfile.mkdtemp(prefix='upfile-test-'))
home = tmp/'home'; (home/'storage/downloads').mkdir(parents=True)
bindir = tmp/'bin'; bindir.mkdir()
capture = tmp/'capture.txt'; stdin_cap = tmp/'stdin.txt'
fake = bindir/'curl'
fake.write_text(f'''#!/bin/bash
printf 'ARGS:' >> "{capture}"
for a in "$@"; do printf ' <%s>' "$a" >> "{capture}"; done
printf '\\n' >> "{capture}"
out=""; url=""; prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  case "$a" in http*) url="$a";; esac
  prev="$a"
done
for a in "$@"; do
  if [ "$a" = "-K" ] || [ "$a" = "--data-binary" ]; then cat >> "{stdin_cap}"; fi
done
has_T=0
for a in "$@"; do [ "$a" = "-T" ] && has_T=1; done
case "$url" in
  *vexfile.com/api/upload/handle)
    printf '%s' '{{"id":124,"file":"example.zip","url":"https://vexfile.com/download/example124"}}' > "$out"
    printf '200' ;;
  *api.gofile.io/accounts)
    printf '%s' '{{"status":"ok","data":{{"token":"guest-dl-token-456"}}}}' > "$out"
    printf '200' ;;
  *gofile.io/js/wt.obf.js)
    printf '%s' 'globalThis.generateWT = function(t) {{ return "wt-for-" + t; }};' > "$out"
    printf '200' ;;
  *api.gofile.io/contents/*)
    printf '%s' '{{"status":"ok","data":{{"canAccess":true,"children":{{"id1":{{"id":"id1","type":"file","name":"gofile one.apk","size":16,"link":"https://store.example/gofile-one.apk"}},"id2":{{"id":"id2","type":"file","name":"gofile-two.zip","size":16,"link":"https://store.example/gofile-two.zip"}}}}}}}}' > "$out"
    printf '200' ;;
  *store.example/*)
    printf '%s' 'gofile-download!' > "$out"
    printf '200' ;;
  *pixeldrain.com/api/file/*/info)
    printf '%s' '{{"id":"XyZ789","name":"pixel file.apk","size":17,"can_download":true}}' > "$out"
    printf '200' ;;
  *example.com/*)
    printf '%s' 'direct-download!' > "$out"
    printf '200' ;;
  *upload.gofile.io*)
    printf '%s' '{{"status":"ok","data":{{"id":"file-uuid","name":"x","parentFolder":"11111111-2222-3333-4444-555555555555","parentFolderCode":"AbC12345","downloadPage":"https://gofile.io/d/AbC12345","guestToken":"guest-secret-123"}}}}' > "$out"
    printf '200' ;;
  *pixeldrain.com/api/file/*)
    if [ "$has_T" = "0" ]; then
      printf '%s' 'pixel-downloaded!' > "$out"
      printf '200'
    elif [ "${{MOCK_FAIL:-}}" = "pixeldrain" ]; then
      printf '%s' '{{"success":false,"value":"authentication_failed","message":"bad key"}}' > "$out"
      printf '401'
    else
      printf '%s' '{{"id":"XyZ789","name":"x.apk","size":9,"can_download":true}}' > "$out"
      printf '201'
    fi ;;
  *) printf '404' ;;
esac
''')
fake.chmod(0o755)

env = dict(os.environ)
env.update(HOME=str(home), PATH=f"{bindir}:{env['PATH']}",
           UPFILE_CONFIG_DIR=str(tmp/'config'), UPFILE_DATA_DIR=str(tmp/'data'),
           UPFILE_CACHE_DIR=str(tmp/'cache'), PIXELDRAIN_API_KEY='fake-pixel-key-999', VEXFILE_API_KEY='fake-vex-key-777',
           NO_COLOR='1')
env.pop('GOFILE_TOKEN', None); env.pop('GOFILE_FOLDER_ID', None)

f1 = home/'storage/downloads'/'bài test #1.apk'; f1.write_bytes(b'hello apk')
f2 = home/'storage/downloads'/'second file.zip'; f2.write_bytes(b'zipdata')

def run(args, inp=None, extra_env=None):
    e=dict(env); e.update(extra_env or {})
    return subprocess.run(['bash',str(script)]+args, input=inp, text=True,
                          capture_output=True, env=e, timeout=30)

# CLI both, 2 files
r = run(['both', str(f1), str(f2)])
print(r.stdout); print(r.stderr)
assert r.returncode==0, r.returncode
assert 'https://gofile.io/d/AbC12345' in r.stdout
assert 'https://pixeldrain.com/u/XyZ789' in r.stdout
hist=(tmp/'data/history.tsv').read_text().strip().splitlines()
assert len(hist)==4, hist
cfg=(tmp/'config/config').read_text()
assert 'GOFILE_TOKEN=guest-secret-123' in cfg, cfg
assert oct((tmp/'config/config').stat().st_mode)[-3:]=='600'
cap=capture.read_text(); std=stdin_cap.read_text()
assert 'folderId=11111111-2222-3333-4444-555555555555' in cap, cap  # 2nd gofile same folder
assert 'fake-pixel-key-999' not in cap, 'key leaked into argv'
assert 'Authorization: Bearer fake-pixel-key-999' in std, std
assert '%23' in cap and '%20' in cap, cap  # # and space encoded
assert 'b%C3%A0i' in cap, cap  # UTF-8 à encoded
print('CLI both OK')

# Menu exit + settings/status, key not printed
r=run([], inp='5\n5\n0\n0\n')
assert r.returncode==0 and 'Trạng thái cấu hình' in r.stdout
assert 'fake-pixel-key-999' not in r.stdout and 'guest-secret-123' not in r.stdout and 'fake-vex-key-777' not in r.stdout
print('Menu/settings OK')

# Picker flow (gofile, token now saved from guest)
capture.write_text('')
r=run([], inp='1\nc\n1\n\n\n0\n')
print(r.stdout[-800:])
assert 'https://gofile.io/d/AbC12345' in r.stdout
print('Picker OK')

# Scan-folder picker: recursive + extension filter + multi-select by number
import os as _os, time as _time
sub = home/'storage/downloads/sub'; sub.mkdir(exist_ok=True)
inner = sub/'inner.apk'; inner.write_bytes(b'inner apk')
now = _time.time()
_os.utime(inner,(now,now)); _os.utime(f1,(now-100,now-100)); _os.utime(f2,(now-200,now-200))
hist_before = len((tmp/'data/history.tsv').read_text().strip().splitlines())
r=run([], inp='1\n1\n1\n2\napk\n1,2\n\n\n0\n')
print(r.stdout[-1200:])
assert r.returncode==0 and 'inner.apk' in r.stdout and 'bài test #1.apk' in r.stdout
assert 'Kết quả quét' in r.stdout
hist_after = len((tmp/'data/history.tsv').read_text().strip().splitlines())
assert hist_after == hist_before + 2, (hist_before,hist_after)
print('Scan folder multi-select OK')

# Pagination: 25 txt files, page 2, pick number 21 (f05, newest first)
many = home/'storage/downloads/many'; many.mkdir(exist_ok=True)
for i in range(1,26):
    fp = many/f'f{i:02d}.txt'; fp.write_bytes(b'x')
    _os.utime(fp,(now-1000+i,now-1000+i))
r=run([], inp='1\n1\n1\n2\ntxt\nn\n21\n\n\n0\n')
print(r.stdout[-800:])
assert r.returncode==0 and 'f05.txt' in r.stdout and 'trang 2/2' in r.stdout
print('Scan pagination OK')


# Download: Pixeldrain link, Gofile folder link, direct link, menu download
dl_dir = tmp/'downloads'; dl_dir.mkdir(exist_ok=True)
capture.write_text(''); stdin_cap.write_text('')
r=run(['download','-d',str(dl_dir),'https://pixeldrain.com/u/XyZ789'])
print(r.stdout); print(r.stderr)
assert r.returncode==0, r.returncode
assert (dl_dir/'pixel file.apk').read_bytes()==b'pixel-downloaded!'
assert not (dl_dir/'pixel file.apk.part').exists()
cap=capture.read_text()
assert '/api/file/XyZ789/info' in cap and '?download' in cap and '<-C>' in cap, cap
assert 'fake-pixel-key-999' not in cap, 'key leaked into argv'
print('Download Pixeldrain OK')

r=run(['download','-d',str(dl_dir),'https://gofile.io/d/AbC12345'], extra_env={'UPFILE_CONFIG_DIR':str(tmp/'config-dl')})
print(r.stdout); print(r.stderr)
assert r.returncode==0, r.returncode
assert (dl_dir/'gofile one.apk').read_bytes()==b'gofile-download!'
assert (dl_dir/'gofile-two.zip').read_bytes()==b'gofile-download!'
cap=capture.read_text(); std=stdin_cap.read_text()
assert 'X-Website-Token: wt-for-guest-dl-token-456' in cap, cap
assert 'Cookie: accountToken=guest-dl-token-456' in std, std
assert 'accountToken=guest-dl-token-456' not in cap and 'Bearer guest-dl-token-456' not in cap, 'gofile token leaked into argv'
print('Download Gofile OK')

r=run(['download','-d',str(dl_dir),'https://example.com/files/direct%20file.zip?x=1'])
print(r.stdout); print(r.stderr)
assert r.returncode==0 and (dl_dir/'direct file.zip').read_bytes()==b'direct-download!'
hist=(tmp/'data/history.tsv').read_text()
assert 'pixeldrain-dl' in hist and 'gofile-dl' in hist and 'direct-dl' in hist, hist
print('Download direct OK')

# CLI download without -d: default = ~/storage/downloads/UpfileTermux (auto-created)
r=run(['download','https://example.com/files/default-dir.txt'])
print(r.stdout); print(r.stderr)
assert r.returncode==0
assert (home/'storage/downloads/UpfileTermux/default-dir.txt').read_bytes()==b'direct-download!'
print('Download default dir OK')

# Menu download (item 9): Enter = Download/UpfileTermux
r=run([], inp='9\nhttps://pixeldrain.com/u/XyZ789\n\n\n0\n')
print(r.stdout[-1000:])
assert r.returncode==0 and 'Tải xong' in r.stdout
assert (home/'storage/downloads/UpfileTermux'/'pixel file.apk').read_bytes()==b'pixel-downloaded!'
print('Menu download OK')


# VexFile upload: remote URL, local file via Pixeldrain, menu 10
capture.write_text(''); stdin_cap.write_text('')
r=run(['vexfile','https://example.com/files/example.zip'])
print(r.stdout); print(r.stderr)
assert r.returncode==0, r.returncode
assert 'https://vexfile.com/download/example124' in r.stdout
cap=capture.read_text(); std=stdin_cap.read_text()
assert 'vexfile.com/api/upload/handle' in cap, cap
assert '"token":"fake-vex-key-777"' in std and '"url":"https://example.com/files/example.zip"' in std, std
assert '"name":"example.zip"' in std, std
assert 'fake-vex-key-777' not in cap, 'vexfile key leaked into argv'
print('VexFile URL upload OK')

capture.write_text(''); stdin_cap.write_text('')
r=run(['vexfile', str(f2)])
print(r.stdout); print(r.stderr)
assert r.returncode==0, r.returncode
std=stdin_cap.read_text()
assert 'https://pixeldrain.com/api/file/XyZ789?download' in std, std
assert '"name":"second file.zip"' in std, std
hist=(tmp/'data/history.tsv').read_text()
assert 'vexfile' in hist, hist
print('VexFile local file via Pixeldrain OK')

r=run([], inp='10\n1\nhttps://example.com/menu.zip\n\n0\n')
print(r.stdout[-800:])
assert r.returncode==0 and 'https://vexfile.com/download/example124' in r.stdout
print('Menu VexFile OK')


# Logo + clear screen: pipe has logo, no clear codes; PTY clears old content
r=run([], inp='7\n\n0\n')
assert '╔' in r.stdout and 'UPFILE' not in r.stdout.splitlines()[0]
assert r.stdout.count('Gofile • Pixeldrain • VexFile') >= 2, 'logo should redraw on item screen'
assert 'Mục 7: Hướng dẫn' in r.stdout
assert '\x1b[2J' not in r.stdout, 'pipe output must not contain clear codes'
import pty as _pty, os as _os, select as _sel
_m,_s=_pty.openpty()
_pid=_os.fork()
if _pid==0:
    _os.setsid(); _os.dup2(_s,0); _os.dup2(_s,1); _os.dup2(_s,2)
    _env=dict(env); _env['COLUMNS']='80'
    _os.execve('/bin/bash',['bash',str(script)],_env)
_os.close(_s)
_out=b''
def _drain():
    global _out
    while True:
        _r,_,_=_sel.select([_m],[],[],2)
        if not _r: break
        try: _d=_os.read(_m,65536)
        except OSError: break
        if not _d: break
        _out+=_d
_drain(); _os.write(_m,b'7\n'); _drain(); _os.write(_m,b'\n'); _drain(); _os.write(_m,b'0\n'); _drain()
_os.waitpid(_pid,0)
assert b'\x1b[2J' in _out and b'\x1b[3J' in _out, 'PTY menu must clear old content'
assert 'Mục 7'.encode() in _out
print('Logo + clear screen OK')

# Pixeldrain auth error
r=run(['pixeldrain', str(f1)], extra_env={'MOCK_FAIL':'pixeldrain'})
assert r.returncode==1 and 'authentication_failed' in r.stderr
assert (tmp/'cache/last_error_pixeldrain.json').exists()
print('Error handling OK')

# Config special chars via menu (fresh config dir, no env key)
env2=dict(env); env2.pop('PIXELDRAIN_API_KEY'); env2['UPFILE_CONFIG_DIR']=str(tmp/'config2')
r=subprocess.run(['bash',str(script)], input='5\n1\nkey/with|special&chars=ok\n0\n0\n',
                 text=True, capture_output=True, env=env2, timeout=30)
cfg2=(tmp/'config2/config').read_text()
assert 'PIXELDRAIN_API_KEY=key/with|special&chars=ok' in cfg2, cfg2
assert 'key/with|special' not in r.stdout
print('Config special chars OK')

# Real curl against local server: multipart filename with ; , space + PUT raw body
seen={}
class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def do_POST(self):
        body=self.rfile.read(int(self.headers['Content-Length']))
        seen['post_path']=self.path; seen['post_body']=body
        seen['post_auth']=self.headers.get('Authorization')
        data=b'{"status":"ok","data":{"parentFolder":"pf-1","parentFolderCode":"ZZ123456","downloadPage":"https://gofile.io/d/ZZ123456"}}'
        self.send_response(200); self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_PUT(self):
        body=self.rfile.read(int(self.headers['Content-Length']))
        seen['put_path']=self.path; seen['put_body']=body
        seen['put_auth']=self.headers.get('Authorization')
        data=b'{"id":"Local123","name":"a.txt","size":12,"can_download":true}'
        self.send_response(201); self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(data))); self.end_headers(); self.wfile.write(data)
srv=HTTPServer(('127.0.0.1',0),H); port=srv.server_address[1]
threading.Thread(target=srv.serve_forever,daemon=True).start()
env3=dict(env); env3['PATH']=os.environ['PATH']  # real curl
env3['UPFILE_GOFILE_URL']=f'http://127.0.0.1:{port}/uploadfile'
env3['UPFILE_PIXELDRAIN_BASE']=f'http://127.0.0.1:{port}'
env3['GOFILE_TOKEN']='real-curl-token'
f3=tmp/'a;b,c d.txt'; f3.write_bytes(b'raw-body-123')
r=subprocess.run(['bash',str(script),'both',str(f3)],text=True,capture_output=True,env=env3,timeout=30)
print(r.stdout); print(r.stderr)
assert r.returncode==0
assert b'filename="a;b,c d.txt"' in seen['post_body'], seen['post_body'][:400]
assert b'raw-body-123' in seen['post_body']
assert seen['post_auth']=='Bearer real-curl-token'
assert seen['put_path']=='/api/file/a%3Bb%2Cc%20d.txt', seen['put_path']
assert seen['put_body']==b'raw-body-123'
assert seen['put_auth']=='Bearer fake-pixel-key-999'
srv.shutdown()
print('Real curl local server OK')
# Self-update against a local server serving VERSION + a newer script
import shutil
class U(BaseHTTPRequestHandler):
    version='9.9.9'
    def log_message(self,*a): pass
    def do_GET(self):
        if self.path.startswith('/VERSION'):
            data=(U.version+'\n').encode()
        elif self.path.startswith('/upfile.sh'):
            import re as _re; data=_re.sub(rb'APP_VERSION="[^"]+"', f'APP_VERSION="{U.version}"'.encode(), script.read_bytes(), count=1)
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header('Content-Length',str(len(data)))
        self.end_headers(); self.wfile.write(data)
srv2=HTTPServer(('127.0.0.1',0),U); port2=srv2.server_address[1]
threading.Thread(target=srv2.serve_forever,daemon=True).start()
env4=dict(env); env4['PATH']=os.environ['PATH']
env4['UPFILE_UPDATE_BASE']=f'http://127.0.0.1:{port2}'
copy1=tmp/'upfile-copy'; shutil.copy(script,copy1)
r=subprocess.run(['bash',str(copy1),'check-update'],text=True,capture_output=True,env=env4,timeout=30)
assert r.returncode==0 and '9.9.9' in r.stdout and 'Có bản mới' in r.stdout, r.stdout+r.stderr
r=subprocess.run(['bash',str(copy1),'update'],text=True,capture_output=True,env=env4,timeout=30)
print(r.stdout); print(r.stderr)
assert r.returncode==0 and 'APP_VERSION="9.9.9"' in copy1.read_text()
assert list((tmp/'cache').glob('upfile-*.bak')), 'backup missing'
# Menu update flow: 8 -> y -> exec new menu -> 0 exits
U.version='9.9.10'
copy2=tmp/'upfile-copy2'; shutil.copy(script,copy2)
r=subprocess.run(['bash',str(copy2)],input='8\ny\n0\n',text=True,capture_output=True,env=env4,timeout=30)
print(r.stdout[-600:])
assert r.returncode==0 and 'APP_VERSION="9.9.10"' in copy2.read_text()
assert 'UPFILE' in r.stdout or '_   _ ____' in r.stdout  # logo shown
# No downgrade
U.version='0.0.1'
r=subprocess.run(['bash',str(copy2),'update'],text=True,capture_output=True,env=env4,timeout=30)
assert 'không hạ cấp' in (r.stdout+r.stderr) and 'APP_VERSION="9.9.10"' in copy2.read_text()
srv2.shutdown()
print('Self-update OK')
print('ALL TESTS PASSED, tmp=',tmp)
