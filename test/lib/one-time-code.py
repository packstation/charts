"""Prints the code that an authenticator app shows now: python3 one-time-code.py SECRET"""

import base64
import hmac
import struct
import sys
import time

key = base64.b32decode(sys.argv[1].replace(" ", ""))
step = int(time.time()) // 30
digest = hmac.digest(key, struct.pack(">Q", step), "sha1")

# RFC 4226: the last byte says where the 4 bytes for the code start.
start = digest[19] & 15
number = int.from_bytes(digest[start : start + 4], "big") & 0x7FFFFFFF
print(f"{number % 10**6:06d}")
