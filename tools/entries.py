#!/usr/bin/env python3
"""Find callable code addresses the recompiler missed; write them to config/avatar.toml entry_points."""
import struct,re,sys
b=open('gamedata/SLES_541.88','rb').read()[0x80:0x80+0x3c8400];B=0x100000;TE=0x44b700
W=struct.unpack('<%dI'%(len(b)//4),b); n=(TE-B)//4
have=set(int(x,16) for x in re.findall(r'// 0x([0-9a-f]+)',open('generated/register_functions.cpp').read()))
JRRA=0x03e00008
# linear sweep: an address starts a function if, skipping nops, the previous code ended with jr $ra / j / b + delay slot
def starts(a):
    i=(a-B)//4-1
    while i>0 and W[i]==0: i-=1
    def term(k): return k>=0 and (W[k]==JRRA or W[k]>>26==2 or W[k]>>16==0x1000 or (W[k]>>26==0 and W[k]&63==8) or W[k]==0x42000018)
    return term(i-1) or term(i) or i<=0
refs={}
for i in range(n,len(W)):
    t=W[i]
    if B<=t<TE and t%4==0: refs.setdefault(t,'data')
hi={}
for i in range(n):
    w=W[i];op=w>>26;rs=w>>21&31;rt=w>>16&31
    if op==15: hi[rt]=((w&0xffff)<<16,i)
    elif op==9 and rs in hi and i-hi[rs][1]<64:
        t=(hi[rs][0]+((w&0xffff)-((w&0x8000)<<1)))&0xffffffff
        if B<=t<TE and t%4==0: refs.setdefault(t,'code')
# uncovered gaps: function-looking starts after a return that nothing registers
gap=set()
for i in range(2,n):
    if W[i-2]==JRRA:
        j=i
        while j<n and W[j]==0: j+=1
        a=B+j*4
        if a not in have: gap.add(a)
miss=sorted(t for t in refs if t not in have and starts(t) and W[(t-B)//4]!=0)
odd=sorted(t for t in refs if t not in have and not starts(t))
print('registered',len(have),'refs',len(refs),'missing starts',len(miss),'mid-function refs',len(odd),'gap starts',len(gap), 'union',len(set(miss)|gap))
allm=sorted(set(miss)|gap)
if '-w' in sys.argv:
    p='config/avatar.toml'; s=open(p).read()
    old=set(int(x,16) for x in re.findall(r'0x([0-9a-f]+)',re.search(r'entry_points = \[(.*?)\]',s,re.S).group(1)))
    al=sorted(old|set(allm)); s=re.sub(r'entry_points = \[.*?\]','entry_points = [\n'+''.join('  "0x%x",\n'%a for a in al)+']',s,flags=re.S); open(p,'w').write(s); print('wrote',len(al))
else: print([hex(x) for x in miss[:20]],[hex(x) for x in odd[:12]])
