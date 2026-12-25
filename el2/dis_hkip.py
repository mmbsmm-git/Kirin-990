import struct, sys
from capstone import *
from capstone.arm64 import *

BASE = 0xffffffc010000000
img = open('Image','rb').read()
syms = []
for ln in open('kallsyms.txt'):
    p = ln.split()
    if len(p) >= 3:
        try: syms.append((int(p[0],16), p[1], p[2]))
        except: pass
syms.sort()
byaddr = {}
for a,t,n in syms: byaddr.setdefault(a, []).append(n)

def fileoff(va): return va - BASE
def nextaddr(va):
    for a,_,_ in syms:
        if a > va: return a
    return va + 0x400

md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
md.detail = True

def dump(name, maxbytes=0x800):
    hits = [(a,t,n) for a,t,n in syms if n == name]
    if not hits: return '## %s : NOT FOUND\n' % name
    out = []
    for a,t,n in hits:
        off = fileoff(a); end = min(fileoff(nextaddr(a)), off+maxbytes, len(img))
        out.append('## %s  @ 0x%x  file[0x%x:0x%x]  type=%s\n' % (n, a, off, end, t))
        for i in md.disasm(img[off:end], a):
            s = '%08x  %-10s %s' % (i.address - BASE, i.mnemonic, i.op_str)
            # highlight interesting
            tag = ''
            if i.mnemonic in ('hvc','smc','brk','movz','movk','orr','cbz','cbnz','mrs','msr') or 'bl' == i.mnemonic: tag = '  <<'
            out.append('    ' + s + tag + '\n')
        out.append('\n')
    return ''.join(out)

targets = sys.argv[1:] or ['hkip_hvc4','hkip_update_xid_root','hkip_check_xid_root','hkip_check_uid_root','hkip_check_gid_root','hkip_register_rowm','hkip_hvc_dispatch','commit_creds','remove_waiter']
res = ''.join(dump(t) for t in targets)
open('hkip_disasm.txt','w').write(res)
print(res[:12000])
