"""Generate test-only replacements locally. No writes to the module cache."""
import json, pathlib, subprocess, sys
root=pathlib.Path(subprocess.check_output(['go','list','-mod=readonly','-f','{{.Dir}}','github.com/metacubex/mihomo/dns'],text=True).strip())
out=pathlib.Path(sys.argv[1]).resolve()
if out != pathlib.Path('../.build/phase2').resolve() or root.parent.name!='mihomo@v1.19.35':
    raise SystemExit('unexpected module or output directory')
import shutil
dest=out/'mihomo'
if dest.exists(): shutil.rmtree(dest)
shutil.copytree(root.parent,dest,copy_function=shutil.copyfile)
for d in [dest,*dest.rglob('*')]:
    if d.is_dir(): d.chmod(0o700)
root=dest/'dns'
shutil.copyfile('go.sum',out/'test.sum')
(out/'test.mod').write_text(pathlib.Path('go.mod').read_text()+'\nreplace github.com/metacubex/mihomo => '+json.dumps(str(dest))+'\n')
replace={}
for name in ('system_posix.go','system_common.go','system.go'):
    src=root/name
    code=src.read_text()
    if name=='system_posix.go':
        code='''package dns
import ("errors";"os")
func dnsReadConfig() ([]string,error) {
 switch os.Getenv("SYNTHETIC_DNS"){
 case "empty":return nil,nil
 case "failure":return nil,errors.New("synthetic")
 case "A":return []string{"127.0.0.1"},nil
 case "B":return []string{"::1"},nil
 }
 panic("unconfigured")
}
func labEndpoint(addr string) string {
 if addr=="127.0.0.1" {return os.Getenv("FIX_A")}
 if addr=="::1" {return os.Getenv("FIX_B")}
 panic("invalid")
}
'''
    elif name=='system_common.go':
        assert code.count('net.JoinHostPort(addr, "53")')==1
        code=code.replace('"net"','').replace('net.JoinHostPort(addr, "53")','labEndpoint(addr)')
    else:
        # No external fallback IP is left in the generated test source.
        import re
        roles=iter('CD')
        code,n=re.subn(r'\{Addr: "(?:[0-9]+\.){3}[0-9]+:53"\}',lambda _: '{Addr: os.Getenv("FIX_'+next(roles)+'")}',code)
        assert n==2
        code=code.replace('import (','import (\n "os"')
    (out/name).write_text(code)
    replace[str(src)]=str(out/name)
(out/'overlay.json').write_text(json.dumps({'Replace':replace}))
