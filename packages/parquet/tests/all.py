"""Runs the independent parts side by side and shows their output in turn."""

import subprocess
import sys
from pathlib import Path

here = Path(__file__).parent
parts = [["interop.py"], ["writer.py", "details", "random"], ["writer.py", "sizes"]]
running = [
    subprocess.Popen([sys.executable, here / name, *arguments], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    for name, *arguments in parts
]
for process in running:
    print(process.communicate()[0], end="", flush=True)
sys.exit(any(process.returncode for process in running))
