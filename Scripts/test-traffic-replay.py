"""Run the isolated network analytics disk replay. Writes a CSV to stdout."""
import argparse
import os
from pathlib import Path
import random
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--release", action="store_true")
args = parser.parse_args()
rng = random.Random(140)
with tempfile.TemporaryDirectory() as directory:
    fixture = Path(directory) / "input"
    fixture.write_bytes(b"".join(rng.randrange(65536).to_bytes(2, "big") for _ in range(100_000)))
    result = subprocess.run(
        ["./Scripts/test.sh", "--filter", "trafficDiskReplay", "-c", "release" if args.release else "debug"], cwd=Path(__file__).resolve().parents[1],
        env={**os.environ, "WAYLINE_TRAFFIC_REPLAY": str(fixture)}, stdout=subprocess.PIPE, text=True, check=True,
    )
    rows = [line.split()[1:] for line in result.stdout.splitlines() if line.startswith("REPLAY ")]
    if len(rows) != 24:
        raise RuntimeError("Incomplete replay")
    print("mode,seconds,connections,commits,joint_rows,write_bytes,peak_bytes,final_bytes")
    for row in rows:
        print(",".join(row))
