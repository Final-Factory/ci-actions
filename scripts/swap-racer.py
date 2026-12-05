# swap-racer.py FOLDER TARGET STOPFILE: for test-rust-cache-planted.sh (w8297). Until STOPFILE exists, atomically
# exchanges FOLDER (a real folder) with a symbolic link to TARGET and back: renameat2 RENAME_EXCHANGE on Linux,
# renamex_np RENAME_SWAP on macOS. An atomic swap leaves no moment with no FOLDER, so it races where mv and ln cannot
# (review w8297 round 3). Prints the number of swaps; exits 3 where neither call exists.
import ctypes
import os
import sys

folder, target, stop = sys.argv[1], sys.argv[2], sys.argv[3]
libc = ctypes.CDLL(None, use_errno=True)
lnk = folder + '.swap-link'
if os.path.lexists(lnk):
    os.unlink(lnk)
os.symlink(target, lnk)
a, b = folder.encode(), lnk.encode()
if hasattr(libc, 'renameat2'):
    def swap():
        return libc.renameat2(-100, a, -100, b, 2)
elif hasattr(libc, 'renamex_np'):
    def swap():
        return libc.renamex_np(a, b, 2)
else:
    print('no atomic swap here')
    sys.exit(3)
n = 0
while not os.path.exists(stop):
    if swap() != 0:
        print('swap failed: errno', ctypes.get_errno())
        sys.exit(4)
    swap()
    n += 1
if os.path.islink(folder):
    swap()
os.unlink(lnk)
print('swaps', n)
