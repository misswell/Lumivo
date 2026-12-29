"""Start only disposable loopback cameras and compare the CLI output to local originals."""
import hashlib,json,subprocess,tempfile,sys
from pathlib import Path
from contextlib import contextmanager
from threading import Thread

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'Tools/mock-camera'))
from mock import CameraServer

pkg=Path('Packages/LumivoCore')
samples=pkg/'Sources/CameraSimulator/Samples'
binary=Path(subprocess.check_output(['swift','build','--package-path',str(pkg),'--show-bin-path'],text=True).strip())/'LumivoProbe'
@contextmanager
def fixture(mode):
    # Binding is synchronous. Each case owns its ephemeral port and state.
    with CameraServer(fault=mode) as server:
        thread = Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
        thread.start()
        try:
            yield str(server.server_port)
        finally:
            server.shutdown()
            thread.join()

count=0
def run(mode,cmd,expected='',ok=True,extra=()):
    global count
    with fixture(mode) as port,tempfile.TemporaryDirectory() as tmp:
        folder=Path(tmp)
        report=folder/'out.json'
        manifest=folder/'manifest.json'
        manifest.write_text(json.dumps([{'id':'0','variant':'originalJPEG','sha256':hashlib.sha256((samples/'frame1.jpg').read_bytes()).hexdigest()},{'id':'1','variant':'originalVideo','sha256':hashlib.sha256((samples/'clip.mp4').read_bytes()).hexdigest()}]))
        p=subprocess.run([str(binary),cmd,'--host','127.0.0.1','--port',port,'--asset-id','0','--limit','2','--manifest',str(manifest),'--report',str(report),'--output',tmp,*extra],capture_output=True,text=True,timeout=20)
        assert p.returncode==(0 if ok else 1) and expected in p.stdout,(mode,p.returncode,p.stdout,p.stderr)
        assert 'fixture-v1' not in p.stdout and 'rev=' not in p.stdout
        if ok and cmd=='fetch':
            assert next(folder.glob('*/*.jpg')).read_bytes()==(samples/'frame1.jpg').read_bytes()
        if ok and cmd=='benchmark':
            assert json.loads(report.read_text())['verifiedAgainstManifest']
        if not ok:assert not list(folder.glob('*/*.jpg'))
        count+=1
        print('PASS',mode,cmd)
run('none','inspect','authorization=ok')
run('denied','inspect','denied',False)
run('busy','inspect','busy',False)
run('folder','list','originalRAW=7004')
run('evil','list','unsafeURL',False)
run('none','probe-range','HTTP 206')
run('ignore','probe-range','HTTP 200')
run('badRange','probe-range','bytes 2-')
run('huge','list','4294967419')
run('huge','probe-range','bytes 4294967296-4294967418/4294967419',extra=['--offset','4294967296'])
run('none','probe-range','HTTP 416',extra=['--offset','66848'])
for fault in ['html','500','redirect','truncated','drop']:run(fault,'fetch',ok=False)
for fault in ['unknown','slow','none']:run(fault,'fetch')
run('none','benchmark')
run('none','benchmark','unsupported',False,['--concurrency','2'])
print(count,'loopback checks passed')
