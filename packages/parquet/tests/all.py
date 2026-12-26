"""Runs the independent parts side by side and shows their output in turn. Names
of parts choose some of them."""

import subprocess
import sys
from pathlib import Path

here = Path(__file__).parent
parts = {"read": ["interop.py"], "write": ["writer.py", "details", "random"], "sizes": ["writer.py", "sizes"]}
running = [
    subprocess.Popen([sys.executable, here / name, *arguments], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    for name, *arguments in (parts[p] for p in sys.argv[1:] or parts)
]
for process in running:
    print(process.communicate()[0], end="", flush=True)
sys.exit(any(process.returncode for process in running))
