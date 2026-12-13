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
  if [ "$a" = "-K" ]; then cat >> "{stdin_cap}"; fi
done
case "$url" in
  *upload.gofile.io*)
    printf '%s' '{{"status":"ok","data":{{"id":"file-uuid","name":"x","parentFolder":"11111111-2222-3333-4444-555555555555","parentFolderCode":"AbC12345","downloadPage":"https://gofile.io/d/AbC12345","guestToken":"guest-secret-123"}}}}' > "$out"
    printf '200' ;;
  *pixeldrain.com/api/file/*)
    if [ "${{MOCK_FAIL:-}}" = "pixeldrain" ]; then
      printf '%s' '{{"success":false,"value":"authentication_failed","message":"bad key"}}' > "$out"
      printf '401'
    else
      printf '%s' '{{"success":true,"id":"XyZ789"}}' > "$out"
      printf '201'
    fi ;;
  *) printf '404' ;;
esac
''')
fake.chmod(0o755)

env = dict(os.environ)
env.update(HOME=str(home), PATH=f"{bindir}:{env['PATH']}",
           UPFILE_CONFIG_DIR=str(tmp/'config'), UPFILE_DATA_DIR=str(tmp/'data'),
           UPFILE_CACHE_DIR=str(tmp/'cache'), PIXELDRAIN_API_KEY='fake-pixel-key-999',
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
r=run([], inp='5\n4\n0\n0\n')
assert r.returncode==0 and 'Trạng thái cấu hình' in r.stdout
assert 'fake-pixel-key-999' not in r.stdout and 'guest-secret-123' not in r.stdout
print('Menu/settings OK')

# Picker flow (gofile, token now saved from guest)
capture.write_text('')
r=run([], inp='1\nc\n1\n\n\n0\n')
print(r.stdout[-800:])
assert 'https://gofile.io/d/AbC12345' in r.stdout
print('Picker OK')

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
        data=b'{"success":true,"id":"Local123"}'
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
print('ALL TESTS PASSED, tmp=',tmp)
