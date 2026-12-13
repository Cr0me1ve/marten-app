#!/usr/bin/env python3
# Usage: sign_macos_release.py Marten.app SIGNING_IDENTITY Release.entitlements
import pathlib,plistlib,subprocess,sys
app=pathlib.Path(sys.argv[1]).resolve()
identity=sys.argv[2]
entitlements=pathlib.Path(sys.argv[3]).resolve()
assert app.suffix=='.app' and app.is_dir()
with (app/'Contents/Info.plist').open('rb') as f:
 main_executable=app/'Contents/MacOS'/plistlib.load(f)['CFBundleExecutable']
magic={bytes.fromhex(x) for x in ('feedface','cefaedfe','feedfacf','cffaedfe','cafebabe','bebafeca')}
def sign(p,ent=None):
 cmd=['codesign','--force','--sign',identity,'--options','runtime','--timestamp']
 if p.name == 'MartenTunHelper': cmd+=['--identifier','app.marten.client.tun-helper']
 if ent: cmd+=['--entitlements',str(ent)]
 subprocess.run(cmd+[str(p)],check=True)
for p in sorted(app.rglob('*')):
 if p.is_file() and not p.is_symlink():
  if p == main_executable: continue # Signed with its complete bundle last.
  with p.open('rb') as f: iscode=f.read(4) in magic
  if iscode:
   if p.name in ('marten-core.dylib','marten-tun-helper.dylib'):
    subprocess.run(['codesign','--remove-signature',str(p)],check=True)
   sign(p)
containers=[p for p in app.rglob('*') if p.is_dir() and not p.is_symlink() and p.suffix in ('.framework','.app','.xpc')]
for p in sorted(containers,key=lambda p:len(p.parts),reverse=True): sign(p)
sign(app,entitlements)
subprocess.run(['codesign','--verify','--deep','--strict','--verbose=2',str(app)],check=True)
