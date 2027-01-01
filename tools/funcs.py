#!/usr/bin/env python3
"""Summarise functions in a range: callers, callees, syscalls, strings. usage: funcs.py START END"""
import struct,sys,os,bisect,collections
b=open('gamedata/SLES_541.88','rb').read()[0x80:0x80+0x3c8400]; B=0x100000; TE=0x44b700
W=struct.unpack('<%dI'%(len(b)//4),b)
st=sorted(int(f[4:12],16) for f in os.listdir('generated') if f.startswith('sub_')); st=[a for a in st if a<TE]+[TE]
def s16(x): return (x&0xffff)-((x&0x8000)<<1)
def cstr(a):
    o=a-B
    if not 0<=o<len(b): return None
    e=b.find(b'\0',o,o+70); e=o+50 if e<0 else e
    t=b[o:e]
    return t.decode() if len(t)>3 and all(32<=c<127 or c in(10,9) for c in t) else None
callers=collections.defaultdict(set)
for i in range((TE-B)//4):
    if W[i]>>26==3: callers[(W[i]&0x3ffffff)<<2].add(st[bisect.bisect_right(st,B+i*4)-1])
def info(a,e):
    calls=[];sysc=[];strs=[];hi={};v1=None;io=[]
    for p in range(a,e,4):
        w=W[(p-B)//4];op=w>>26;rs=w>>21&31;rt=w>>16&31
        if op==3 or op==2:
            t=(w&0x3ffffff)<<2
            if op==3 or not a<=t<e: calls.append(t)
        if op==15: hi[rt]=(w&0xffff)<<16
        elif op in(9,13) or op>=32:
            if op==9 and rs==0 and rt==3: v1=s16(w)
            if rs in hi:
                x=(hi[rs]+s16(w))&0xffffffff if op!=13 else hi[rs]|(w&0xffff)
                if op==9 and cstr(x): strs.append(cstr(x).strip())
                if 0x10000000<=x<0x10010000 or 0x12000000<=x<0x12002000: io.append(x)
        if op==0 and w&63==12: sysc.append(v1)
    return calls,sysc,strs,io
if __name__=='__main__':
    lo,hi_=int(sys.argv[1],16),int(sys.argv[2],16)
    for i,a in enumerate(st[:-1]):
        if lo<=a<hi_:
            e=st[i+1];c,s,t,io=info(a,e)
            print('%06x %4d cl=%d'%(a,(e-a)//4,len(callers[a])),('sys=%s'%s[:3] if s else ''),' '.join('%x'%x for x in dict.fromkeys(c))[:60],[x[:44] for x in t[:3]] or '',' '.join(hex(x) for x in dict.fromkeys(io))[:40])
