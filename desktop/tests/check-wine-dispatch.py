#!/usr/bin/env python3
"""Check the two interrupted dispatch paths in the pinned Linux ARM64 Wine QA runtime."""
from pathlib import Path
import struct
import sys

code = Path(sys.argv[1]).read_bytes()
# mov sp,x10 / bti c / mov x22,sp (syscall) or mov x19,sp (Unix call).
for name, target in (("syscall", 22), ("unix-call", 19)):
    sequence = struct.pack("<III", 0x9100015F, 0xD503245F, 0x910003E0 | target)
    if code.count(sequence) != 1:
        raise SystemExit(f"Missing unique Wine ARM64 {name} BTI resume entry")
print("PASS Wine ARM64 BTI dispatch resume entries")
