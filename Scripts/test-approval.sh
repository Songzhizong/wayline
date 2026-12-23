#!/bin/bash
# Check the production permission boundary without invoking authorization.
set -euo pipefail
cd "$(dirname "$0")/.."
if grep -ERn 'sfltool|dumpbtm|resetbtm|launchctl (enable|disable)|SMAppService\.daemon' \
    Wayline/App Packages/WaylineKit/Sources/Wayline{SystemProxy,Helper} Scripts/check-uninstall.sh; then
    echo "Unexpected background management command" >&2
    exit 1
fi
python3 -I - <<'PY'
import plistlib, pathlib
name = 'local.wayline.helper'
with open('Configuration/'+name+'.plist','rb') as f:
    job=plistlib.load(f)
assert job['ProgramArguments']==['/Library/Wayline/WaylineHelper']
assert job['Label']==name and 'BundleProgram' not in job
assert job['MachServices']=={name+'.proxy':True}
assert job['AssociatedBundleIdentifiers']==['local.wayline.app']
assert job['RunAtLoad'] and job['KeepAlive']=={'SuccessfulExit':False}
dev=name+'.dev'
with open('Configuration/'+dev+'.plist','rb') as f:
    jobDev=plistlib.load(f)
assert jobDev==dict(job, Label=dev, ProgramArguments=['/Library/WaylineDev/WaylineDevSvc'],
                    AssociatedBundleIdentifiers=['local.wayline.app.dev'], MachServices={dev+'.proxy':True})
source=pathlib.Path('Wayline/App/AppInstallation.swift').read_text()
watch=source.split('func awaitApprovalIfNeeded(',1)[1].split('func setNotifications(',1)[0]
assert 'capture.refreshApproval()' in watch
for forbidden in ['.register(', '.repair(', '.manage(', 'authorize(', 'Process(', 'ServiceInstaller']:
    assert forbidden not in watch
print("PASS daemon manifest and passive observation boundary")
PY
