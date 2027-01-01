import struct,re,collections
b=open('gamedata/SLES_541.88','rb').read()[0x80:0x80+0x3c8400];B=0x100000;TE=0x44b700
W=struct.unpack('<%dI'%(len(b)//4),b)
S={}
for m in re.finditer(rb'[\x20-\x7e\n]{6,}\0',b):
    t=m.group()[:-1].decode()
    if 'FMOD function' in t or 'FMUSIC' in t or 'FSOUND' in t: S[B+m.start()]=t
hi={};refs=[]
for i in range((TE-B)//4):
    w=W[i];op=w>>26;rs=w>>21&31;rt=w>>16&31
    if op==15: hi[rt]=((w&0xffff)<<16,i)
    elif op==9 and rs in hi and i-hi[rs][1]<40:
        t=(hi[rs][0]+((w&0xffff)-((w&0x8000)<<1)))&0xffffffff
        if t in S: refs.append((B+i*4,S[t]))
for a,t in refs:
    prev=[]
    i=(a-B)//4
    for k in range(i-1,i-45,-1):
        if W[k]>>26==3: prev.append('%x'%((W[k]&0x3ffffff)<<2))
        if W[k]==0x03e00008: break
    print('%x'%a,re.sub(r'.*FMOD function "(\w+)".*',r'\1',t.strip())[:80],prev[:7])
