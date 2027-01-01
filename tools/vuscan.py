#!/usr/bin/env python3
"""Collect the material VU1 programs embedded in the game's archives: vuscan.py GAMEDATA -> build/vu_assets.bin"""
import os,sys,struct,re,collections,zlib
sys.path.insert(0,os.path.dirname(__file__)); import vudis
def entries(b,o):
    nt,n=struct.unpack_from('<2I',b,o+16)
    for k in range(n):
        no,off,size,full=struct.unpack_from('<4I',b,o+24+16*k); s=o+nt+no
        yield b[s:b.index(b'\0',s)].decode('latin1'),o+off,size,full
def assets(root):  # the .rsc and .rcb files of every archive, each only once
    seen=set()
    for f in sorted(x for x in os.listdir(root) if x.endswith('.PAK')):
        b=open(os.path.join(root,f),'rb').read()
        for _,off,_,_ in entries(b,0):
            if b[off:off+4]!=b'kcap': continue
            for name,o,size,full in entries(b,off):
                if not name.lower().endswith(('.rsc','.rcb')): continue
                d=b[o:o+size]
                if size!=full and full: d=zlib.decompress(d)
                if hash(d) not in seen: seen.add(hash(d)); yield f+':'+name,d
root=sys.argv[1]; ok={}
def good(l,u):
    k=(l,u)
    if k not in ok: ok[k]=vudis.upname(u) is not None and (u>>31 or vudis.loname(l) is not None) and (u>>25&3)==0
    return ok[k]
progs=collections.OrderedDict(); files=0; rejects=collections.Counter(); rx=re.compile(rb'\x00\x00(.)\x4a',re.S)
for name,b in assets(root):
        files+=1
        for m in rx.finditer(b):
            o=m.start(); code=b''; at=o; dest=0
            while True:  # long programs continue with further MPGs
                w=struct.unpack_from('<I',b,at)[0]
                if w>>24!=0x4a or (w&0xffff)!=dest: break
                n=(w>>16&255) or 256; part=b[at+4:at+4+n*8]
                if len(part)<n*8: code=b''; break
                code+=part; dest+=n; at+=4+n*8
                if n<256 or at+4>len(b): break
                while b[at:at+4]==bytes(4): at+=4
            if len(code)<64: continue
            pr=[struct.unpack_from('<II',code,i) for i in range(0,len(code),8)]
            bad=sum(not good(*p) for p in pr)
            if bad:
                if bad<len(pr)*.2: rejects[(len(pr),bad)]+=1
                continue
            if not any(u>>30&1 for l,u in pr): continue
            p=progs.setdefault(code,[0,name]); p[0]+=1
print('files',files,'unique programs',len(progs),'near misses',dict(rejects))
with open(os.path.join(os.path.dirname(__file__),'../build/vu_assets.bin'),'wb') as f:
    for c in progs: f.write(struct.pack('<I',len(c))+c)
print('pairs',sum(len(c)//8 for c in progs)); cu=collections.Counter(); cl=collections.Counter()
for c in progs:
    for i in range(0,len(c),8):
        l,u=struct.unpack_from('<II',c,i); cu[vudis.upname(u)]+=1; cl['loi' if u>>31 else vudis.loname(l)]+=1
print(dict(cu)); print(dict(cl))
for c,(n,f) in list(progs.items())[:200:10]: print(len(c)//8,n,f)
