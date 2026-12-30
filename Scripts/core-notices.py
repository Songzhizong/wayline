"""Keep Go and dependency notices in the app when distributing source separately."""
from pathlib import PurePosixPath
import sys
import tarfile

with tarfile.open(sys.argv[1], "r:gz") as archive:
    for entry in archive:
        path = PurePosixPath(entry.name).relative_to("WaylineCore-source")
        if not entry.isfile():
            continue
        if path != PurePosixPath("WaylineCore/Go-LICENSE"):
            if path.parts[:2] != ("WaylineCore", "vendor") or not path.name.lower().startswith(
                ("license", "licence", "copying", "copyright", "notice", "patents", "authors")
            ):
                continue
        sys.stdout.buffer.write(f"\n--- {path} ---\n\n".encode())
        sys.stdout.buffer.write(archive.extractfile(entry).read() + b"\n")
