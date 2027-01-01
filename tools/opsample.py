#!/usr/bin/env python3
"""tools/opsample.py REGEX  - print one generated C++ translation per distinct mnemonic matching REGEX"""
import re,glob,sys
rx=re.compile(sys.argv[1]); seen={}
pat=re.compile(r'^\s*// 0x([0-9a-f]+): 0x([0-9a-f]+)\s+(\S+)\s*(.*)$')
for f in sorted(glob.glob('generated/*.cpp')):
    if 'register' in f: continue
    L=open(f).read().split('\n')
    for i,l in enumerate(L):
        m=pat.match(l)
        if not m or int(m[1],16)>=0x44b700: continue
        op=m[3]
        if op in seen or not rx.fullmatch(op): continue
        body=[]
        for k in L[i+1:i+40]:
            if pat.match(k) or k.startswith('label_') or k.strip()=='}' and not l.startswith('      '): break
            if 'ctx->pc =' in k and len(k.strip())<26: continue
            body.append(k.strip())
        seen[op]=(m[1],m[4],' '.join(body))
for op in sorted(seen): print(f'{op} {seen[op][1]}  =>  {seen[op][2]}'[:int(sys.argv[2]) if len(sys.argv)>2 else 900])
