#!/usr/bin/env python3
"""VU microcode loader/disassembler. Usage: vudis.py [PROGRAM_INDEX]  (no index: feature survey)"""
import struct,sys,collections,os
ELF=os.path.join(os.path.dirname(__file__),'../gamedata/SLES_541.88'); BASE=0x100000-0x80
# (name, unit, [(elf address of first instruction, pairs)]) - consecutive MPG uploads
CHUNKS=[('a',1,[(0x44b710,50)]),('b',1,[(0x44b8c0,58)]),('c',1,[(0x44bbb0,48)]),('d',1,[(0x44bc50,38)]),('e',1,[(0x44bda0,52)]),
 ('f',1,[(0x44bf60,256),(0x44c768,27)]),('g',1,[(0x44c860,256),(0x44d068,256),(0x44d870,256),(0x44e078,201)]),('vu0',0,[(0x44e6e0,88)])]
CHUNKS[2]=('c',1,[(0x44bab0,48)])
def programs():
    d=open(ELF,'rb').read(); out=[]
    for n,u,cs in CHUNKS:
        b=b''.join(d[a-BASE:a-BASE+k*8] for a,k in cs)
        out.append((n,u,[struct.unpack_from('<II',b,i) for i in range(0,len(b),8)]))
    return out
def sx(v,b): return v-(1<<b) if v>>(b-1)&1 else v
def dst(i): m=i>>21&15; return ''.join(c for c,b in zip('xyzw',(8,4,2,1)) if m&b)
UP={0x1c:'mulq',0x1d:'maxi',0x1e:'muli',0x1f:'minii',0x20:'addq',0x21:'maddq',0x22:'addi',0x23:'maddi',0x24:'subq',0x25:'msubq',0x26:'subi',0x27:'msubi',0x28:'add',0x29:'madd',0x2a:'mul',0x2b:'max',0x2c:'sub',0x2d:'msub',0x2e:'opmsub',0x2f:'mini'}
for k,n in enumerate(('add','sub','madd','msub','max','mini','mul')):
    for b in range(4): UP[k*4+b]=n+'xyzw'[b]
US={0x10:'itof0',0x11:'itof4',0x12:'itof12',0x13:'itof15',0x14:'ftoi0',0x15:'ftoi4',0x16:'ftoi12',0x17:'ftoi15',0x1c:'mulaq',0x1d:'abs',0x1e:'mulai',0x1f:'clip',0x20:'addaq',0x21:'maddaq',0x22:'addai',0x23:'maddai',0x24:'subaq',0x25:'msubaq',0x26:'subai',0x27:'msubai',0x28:'adda',0x29:'madda',0x2a:'mula',0x2c:'suba',0x2d:'msuba',0x2e:'opmula',0x2f:'nop',0x30:'nop'}
for k,n in ((0,'adda'),(1,'suba'),(2,'madda'),(3,'msuba'),(6,'mula')):
    for b in range(4): US[k*4+b]=n+'xyzw'[b]
LO={0:'lq',1:'sq',4:'ilw',5:'isw',8:'iaddiu',9:'isubiu',0x10:'fceq',0x11:'fcset',0x12:'fcand',0x13:'fcor',0x14:'fseq',0x15:'fsset',0x16:'fsand',0x17:'fsor',0x18:'fmeq',0x1a:'fmand',0x1b:'fmor',0x1c:'fcget',0x20:'b',0x21:'bal',0x24:'jr',0x25:'jalr',0x28:'ibeq',0x29:'ibne',0x2c:'ibltz',0x2d:'ibgtz',0x2e:'iblez',0x2f:'ibgez'}
LD={0x30:'iadd',0x31:'isub',0x32:'iaddi',0x34:'iand',0x35:'ior'}
LS={0x30:'move',0x31:'mr32',0x34:'lqi',0x35:'sqi',0x36:'lqd',0x37:'sqd',0x38:'div',0x39:'sqrt',0x3a:'rsqrt',0x3b:'waitq',0x3c:'mtir',0x3d:'mfir',0x3e:'ilwr',0x3f:'iswr',0x40:'rnext',0x41:'rget',0x42:'rinit',0x43:'rxor',0x64:'mfp',0x68:'xtop',0x69:'xitop',0x6c:'xgkick',0x70:'esadd',0x71:'ersadd',0x72:'eleng',0x73:'erleng',0x74:'eatanxy',0x75:'eatanxz',0x76:'esum',0x78:'esqrt',0x79:'ersqrt',0x7a:'ercpr',0x7b:'waitp',0x7c:'esin',0x7d:'eatan',0x7e:'eexp'}
def sp(i): return i&3|i>>4&0x7c
def upname(u): o=u&63; return UP.get(o) if o<0x3c else US.get(sp(u))
def loname(l):
    if l in(0,0x8000033c): return 'nop'
    h=l>>25&0x7f
    if h!=0x40: return LO.get(h)
    o=l&63
    return LD.get(o) if o<0x3c else LS.get(sp(l))
def fields(i): return i>>16&31,i>>11&31,i>>6&31
def text(pc,l,u):
    un=upname(u) or '???'; ft,fs,fd=fields(u); f=''.join(c for c,b in (('I',31),('E',30),('M',29),('D',28),('T',27)) if u>>b&1)
    us='nop' if un=='nop' else f'{un}.{dst(u)} d{fd} s{fs} t{ft}'
    if u>>31: ls='loi %g'%struct.unpack('<f',struct.pack('<I',l))
    else:
        ln=loname(l) or '???'; t,s,d=fields(l); im=sx(l&0x7ff,11)
        if ln in('lq','sq','ilw','isw'): ls=f'{ln}.{dst(l)} t{t} s{s} {im}'
        elif ln in('iaddiu','isubiu'): ls=f'{ln} vi{t} vi{s} {l&0x7ff|l>>10&0x7800}'
        elif ln=='iaddi': ls=f'{ln} vi{t} vi{s} {sx(d,5)}'
        elif ln[0]=='f': ls=f'{ln} t{t} s{s} {l&0xffffff:x}'
        elif ln in('b','bal') or ln[:2]=='ib': ls=f'{ln} vi{t} vi{s} -> {pc+8+im*8:x}'
        elif ln=='nop': ls=ln
        else: ls=f'{ln}.{dst(l)} t{t} s{s} d{d} fsf{l>>21&3} ftf{l>>23&3}'
    return f'{pc:4x}: {f:2} {us:28} {ls}'
if __name__=='__main__':
    P=programs()
    if len(sys.argv)>1:
        n,un,c=P[int(sys.argv[1])]
        for k,(l,u) in enumerate(c): print(text(k*8,l,u))
    else:
        for n,un,c in P:
            cu=collections.Counter(upname(u) or '???%x'%u for l,u in c); cl=collections.Counter('loi' if u>>31 else loname(l) or '???%x'%l for l,u in c)
            print('==',n,un,len(c),'E at',[hex(k*8) for k,(l,u) in enumerate(c) if u>>30&1],'M/D/T',sum(1 for l,u in c if u>>27&7))
            print('  U',dict(cu)); print('  L',dict(cl))
