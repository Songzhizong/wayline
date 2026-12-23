"""Local verification never reads the user's T1/T2 file or starts the field build."""
from pathlib import Path
import subprocess
import json
import os
import tempfile
os.umask(0o077)
root=Path(__file__).resolve().parent.parent
os.chdir(root)
lab=str(root/'.build/debug/network-lab')

def run(args, data='', expected=0, cwd=root):
    p=subprocess.run(args,input=data,text=True,capture_output=True,timeout=20,cwd=cwd)
    if p.returncode!=expected:
        raise SystemExit('failed: '+args[0]+' '+args[1])
    return p.stdout

with tempfile.TemporaryDirectory(dir=root/'.build/phase3') as directory:
    tmp=Path(directory)
    (tmp/'Sources/NetworkLab').mkdir(parents=True)
    (tmp/'Sources/NetworkLab/Snapshot.swift').touch()
    (tmp/'Phase3').symlink_to(root/'Phase3')
    (tmp/'GoProbe').symlink_to(root/'GoProbe')
    run([lab,'targets','init'],cwd=tmp)
    private=tmp/'.private/targets.conf'
    assert private.stat().st_mode&0o777 == 0o600
    sample='T1 - 0\nT2 192.0.2.7 7443\n'
    private.write_text(sample)
    summary=run([lab,'targets','init'],cwd=tmp)
    assert private.read_text()==sample and '192.0.2' not in summary and '7443' not in summary
    run([lab,'path-session','T2','--approved-connect-only'],expected=2,cwd=tmp)
    assert 'prefix match' in run([lab,'loop-route'],cwd=tmp)

wrapper='GoProbe/run-local'
assert 'NW loopback accepted' in run([wrapper,'nw'])
native=[json.loads(l) for l in run([wrapper,'native']).splitlines()]
assert len(native)==3 and all(r['Pass'] for r in native)
modes=['go','adapter','socks','http','go-lo','adapter-lo']
modes+=['connect-'+m for m in modes[:4]]
commands=['candidate']+modes+['epoch','epoch','adapter','socks','http']
def session():
    rows=[json.loads(l) for l in run([wrapper,'paths'],'\n'.join(commands)+'\n').splitlines()]
    assert len(rows)==len(commands)
    epoch=0
    for cmd,r in zip(commands,rows):
        if cmd=='candidate':
            assert r['prefixMatchesLoopback']
        elif cmd=='epoch':
            epoch+=1
            assert r['Epoch']==epoch
        else:
            assert r['Mode']==cmd and r['Epoch']==epoch
            assert r['Source']=='loopback' and r['DialCalls']==1 and r['EndpointConfirmed']
            assert r['Bound']==('loopback' if cmd=='go-lo' else 'none')
            assert r['Direct']==(cmd not in ('go','connect-go','go-lo'))
    return rows
sessions=[session(),session()]
udp=[json.loads(run([wrapper,'probe',case])) for case in ['D06','D07']]
assert all(r['Pass'] and r['Events'][0]['Via']=='UDP' for r in udp)
out=root/'Reports/phase3-local.json'
out.parent.mkdir(exist_ok=True)
out.write_text(json.dumps(dict(scope='loopback-only',native=native,udp=udp,nwAccepted=True,sessions=sessions),indent=2)+'\n')
print('Local verification passed: two workers, 26 TCP checks; no T1/T2 probes')
