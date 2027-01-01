#!/usr/bin/env python3
"""ext.py LO HI : functions in [LO,HI) called (or referenced) from outside that range"""
import struct,collections,sys
lo,hi=int(sys.argv[1],16),int(sys.argv[2],16)
b=open('gamedata/SLES_541.88','rb').read()[0x80:0x80+0x3c8400];B=0x100000
W=struct.unpack('<%dI'%(len(b)//4),b); c=collections.defaultdict(list)
for i in range((0x44b700-B)//4):
    a=B+i*4;w=W[i]
    if w>>26 in(2,3):
        t=(w&0x3ffffff)<<2
        if lo<=t<hi and not lo<=a<hi: c[t].append(a)
for t in sorted(c): print('%x<-%s'%(t,','.join('%x'%x for x in c[t][:5])))
