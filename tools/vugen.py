#!/usr/bin/env python3
"""Translate the game's VU0/VU1 microprograms to C++ (generated_vu/vu_programs.cpp).

The VU pipeline is resolved at translation time: a code version is one (pc, pipeline state) pair, where the state holds
the remaining latency of every pending register, of the divider and of the clip flag. Each version becomes one label.
Status flags are never read by the microcode. MAC flags are read by a few FMANDs: a first pass over the version graph
finds the FMAC instructions whose flags an FMAND can see, and only those compute them (zero and sign bits).
"""
import sys,os,struct
sys.path.insert(0,os.path.dirname(__file__))
import vudis as D
OUT=os.path.join(os.path.dirname(__file__),'../generated_vu/vu_programs.cpp')
COMP='xyzw'
def lane(c): return 8>>c
def lanes(m): return [c for c in range(4) if m&lane(c)]

def decode(l,u):
    """-> dict: upper name, lower name, VF reads {(reg,lane)}, VF writes, VI reads/writes with latency"""
    r=dict(l=l,u=u,I=u>>31&1,E=u>>30&1,rd=set(),vird=set(),uw=None,lw=None,viw=None,fdiv=0,waitq=0)
    un=D.upname(u); assert un,hex(u); m=u>>21&15; ft,fs,fd=D.fields(u); r['un']=un; r['um']=m
    base=un.rstrip('xyzwqi') if un not in('maxi','mini','minii') else {'maxi':'max','mini':'mini','minii':'mini'}[un]
    def rv(reg,mask): r['rd'].update((reg,c) for c in lanes(mask) if reg)
    if un!='nop':
        if un=='clip': rv(fs,14); rv(ft,1)
        elif un[:4] in('itof','ftoi') or un=='abs': rv(fs,m); r['uw']=(ft,m)
        else:
            o=u&63; s=o if o<0x3c else D.sp(u); rv(fs,m if un not in('opmsub','opmula') else 14)
            if s<=0x1b: rv(ft,lane(s&3))
            elif s>=0x28: rv(ft,14 if un in('opmsub','opmula') else m)
            r['uw']=('acc',m) if o>=0x3c else (fd,m)
    r['fmac']=bool(r['uw'] and m and un[:3] in('add','sub','mul','mad','msu','opm'))
    if r['uw'] and r['uw'][0]==0:                                   # only the MAC flags change
        r['uw']=None
        if not r['fmac']: r['un']='nop'
    if r['I']: r['ln']='loi'; return r
    ln=D.loname(l); assert ln,hex(l); r['ln']=ln; t,s,d=D.fields(l); m=l>>21&15; fsf=l>>21&3; ftf=l>>23&3
    vi=lambda *a: r['vird'].update(x for x in a if x)
    def w(reg,lat,delay=0): r['viw']=(reg,lat,delay) if reg else None
    if ln=='nop': pass
    elif ln=='lq': vi(s); r['lw']=(t,m)
    elif ln=='sq': vi(t); rv(s,m)
    elif ln=='ilw': vi(s); w(t,4)
    elif ln=='isw': vi(s,t)
    elif ln in('iaddiu','isubiu','iaddi'): vi(s); w(t,1,1)
    elif ln in('iadd','isub','iand','ior'): vi(s,t); w(d,1,1)
    elif ln=='fcand': w(1,1)
    elif ln=='fmand': vi(s); w(t,1)
    elif ln=='fcset': pass
    elif ln=='b': pass
    elif ln in('ibeq','ibne'): vi(s,t)
    elif ln[:2]=='ib': vi(s)
    elif ln=='move': rv(s,m); r['lw']=(t,m)
    elif ln=='mr32': rv(s,15); r['lw']=(t,m)
    elif ln in('lqi','lqd'): vi(s); w(s,1,1); r['lw']=(t,m)
    elif ln in('sqi','sqd'): vi(t); w(t,1,1); rv(s,m)
    elif ln=='div': rv(s,lane(fsf)); rv(t,lane(ftf)); r['fdiv']=7
    elif ln=='sqrt': rv(t,lane(ftf)); r['fdiv']=7
    elif ln=='rsqrt': rv(s,lane(fsf)); rv(t,lane(ftf)); r['fdiv']=13
    elif ln=='waitq': r['waitq']=1
    elif ln=='mtir': rv(s,lane(fsf)); w(t,1,1)
    elif ln=='mfir': vi(s); r['lw']=(t,m)
    elif ln in('xtop','xitop'): w(t,1)
    elif ln=='xgkick': vi(s)
    else: raise SystemExit('unsupported lower instruction '+ln)
    if r['lw'] and (r['lw'][0]==0 or r['uw'] and r['uw'][0]==r['lw'][0]): r['lw']=None
    return r

# pipeline state: (vf ((reg,lane),rem)..., vi (reg,rem)..., q rem, clip rems oldest first, branch backup reg,
#                  pending mac flags (rem, writer) oldest first, writer of the visible mac flags [analysis pass only])
EMPTY=((),(),0,(),0,(),None)
class Prog:
    def __init__(s,name,unit,code):
        s.name,s.unit=name,unit; s.code=code; s.dec=[decode(*c) for c in code]; s.ids={}; s.todo=[]; s.body={}; s.succ={}; s.regs=set(); s.vis=set(); s.macw=None; s.need=set()
    def ver(s,pc,st):
        k=(pc,st)
        if k not in s.ids: s.ids[k]=len(s.ids); s.todo.append(k)
        return s.ids[k]
    def step(s,pc,st,o):
        """emit one pair; returns (new state, condition expression or None, branch target)"""
        d=s.dec[pc//8]; vf=dict(st[0]); vi=dict(st[1]); q=st[2]; clip=list(st[3]); bk=st[4]; mac=list(st[5]); vism=st[6]; c=0
        for x in d['rd']: c=max(c,vf.get(x,0))
        for x in d['vird']: c=max(c,vi.get(x,0))
        if d['fdiv'] or d['waitq']: c=max(c,q)
        o.append(('pc',pc,d,c))
        if q and q<=c: o.append('q=qn;'); q=0
        elif q: q-=c
        while clip and clip[0]<=c:
            o.append('clip=k0;'+''.join(f'k{i}=k{i+1};' for i in range(len(clip)-1))); clip.pop(0)
        clip=[x-c for x in clip]
        def retire(dt):
            nonlocal mac,vism
            mac=[(x-dt,w) for x,w in mac]
            while mac and mac[0][0]<=0: o.append('mac=m0;'+''.join(f'm{i}=m{i+1};' for i in range(len(mac)-1))); w=mac.pop(0)[1]; vism=w if s.macw is None else None
        retire(c)
        if d['ln']=='fmand' and s.macw is None: assert vism is not None,'fmand sees flags from before the program'; s.need.add(vism)
        d['macslot']=None
        if d['fmac'] and (s.macw is None or pc in s.macw): d['macslot']=len(mac); mac.append((4,pc if s.macw is None else 0)); assert len(mac)<=5
        vf={k:v-c for k,v in vf.items() if v>c}; vi={k:v-c for k,v in vi.items() if v>c}
        cond,target=s.emit(pc,d,o,clip,bk)
        for w,lat in((d['lw'],4),(d['uw'],4)):
            if w and w[0]!='acc':
                for x in lanes(w[1]): vf[(w[0],x)]=lat
        nb=0
        if d['viw']: vi[d['viw'][0]]=d['viw'][1]; nb=d['viw'][0] if d['viw'][2] else 0
        if d['fdiv']: q=d['fdiv']
        # one cycle passes
        vf={k:v-1 for k,v in vf.items() if v>1}; vi={k:v-1 for k,v in vi.items() if v>1}
        if q:
            q-=1
            if q==0: o.append('q=qn;')
        retire(1)
        clip=[x-1 for x in clip]
        while clip and clip[0]<=0: o.append('clip=k0;'+''.join(f'k{i}=k{i+1};' for i in range(len(clip)-1))); clip.pop(0)
        return (tuple(sorted(vf.items())),tuple(sorted(vi.items())),q,tuple(clip),nb,tuple(mac),vism),cond,target
    def emit(s,pc,d,o,clip,bk):
        l,u=d['l'],d['u']; un=d['un']; ft,fs,fd=D.fields(u); cond=target=None
        V=lambda r:(s.regs.add(r),f'v{r}')[1]
        I=lambda r:(s.vis.add(r),f'i{r}')[1] if r else '0'
        F=lambda r:('fin',r)     # operand that must be finite; resolved after the data-flow pass
        m=d['um']
        if un!='nop' and (d['uw'] or un=='clip' or d['macslot'] is not None):
            if un=='clip': o.append(f'work=(work<<6|vclip({V(fs)},{V(ft)}))&0xffffff;'); pushed=True
            else:
                so=u&63; sel=so if so<0x3c else D.sp(u); V(fs)
                def rhs():
                    if un[-1] in 'q': return ['dup(q)']
                    if un in('maxi','minii') or (un[-1]=='i' and un!='mini'): return ['dup(imm)']
                    if sel<=0x1b: V(ft); return ['bc<',str(sel&3),'>(',F(ft),')']
                    V(ft); return [F(ft)]
                kind=un
                for p in('maddaq','msubaq'): pass
                root=un
                if un.startswith('itof'): e=[f'itof<{un[4:]}>({V(fs)})']
                elif un.startswith('ftoi'): e=[f'ftoi<{un[4:]}>(',F(fs),')']
                elif un=='abs': e=[f'vabsq_f32({V(fs)})']
                elif un in('opmula','opmsub'):
                    V(ft); p=['vmulq_f32(yzx(',F(fs),'),zxy(',F(ft),'))']
                    e=p if un=='opmula' else ['vsubq_f32(acc,']+p+[')']
                else:
                    for root in('madd','msub','add','sub','mul','max','mini'):
                        if un.startswith(root): break
                    if un in('maxi',) : root='max'
                    b=rhs()
                    if root in('max','mini'):
                        b=[f'bc<{sel&3}>({V(ft)})'] if sel<=0x17 else (b if b==['dup(imm)'] else [V(ft)])
                        e=[f'v{"max" if root=="max" else "min"}({V(fs)},']+b+[')']
                    elif root in('add','sub','mul'): e=[f'v{root}q_f32(',F(fs),',']+b+[')']
                    else: e=[f'v{root[1:]}q_f32(acc,vmulq_f32(',F(fs),',']+b+['))']
                o.append(['V4 up='] + e + [';'])
                if d['macslot'] is not None: o.append(f'm{d["macslot"]}=macflags<{m}>(up);')
        # ---- lower ----
        ln=d['ln']; t,sr,dd=D.fields(l); lm=l>>21&15; im=D.sx(l&0x7ff,11); fsf=l>>21&3; ftf=l>>23&3; after=[]
        def wv(r,mask,e): o.append(f'{V(r)}={e};' if mask==15 else f'{V(r)}=sel<{mask}>({V(r)},{e});')
        def wi(r,e):
            if r:
                if d['viw'][2]: o.append(f'ib={I(r)};')
                o.append(f'{I(r)}=(int16_t)({e});')
        B=lambda r:'ib' if r and r==bk else I(r)
        if ln=='loi': after.append(f'imm=lit(0x{l:08x}u);')
        elif ln=='lq':
            if d['lw']: wv(t,lm,f'load(mem,{I(sr)}+{im})')
        elif ln=='sq': o.append(f'store<{lm}>(mem,{I(t)}+{im},{V(sr)});')
        elif ln=='ilw': wi(t,f'loadi(mem,{I(sr)}+{im},{lanes(lm)[0]})')
        elif ln=='isw': o.append(f'storei<{lm}>(mem,{I(sr)}+{im},{I(t)});')
        elif ln=='iaddiu': wi(t,f'{I(sr)}+{l&0x7ff|l>>10&0x7800}')
        elif ln=='isubiu': wi(t,f'{I(sr)}-{l&0x7ff|l>>10&0x7800}')
        elif ln=='iaddi': wi(t,f'{I(sr)}+{D.sx(dd,5)}')
        elif ln in('iadd','isub','iand','ior'): wi(dd,f'{I(sr)}{dict(iadd="+",isub="-",iand="&",ior="|")[ln]}{I(t)}')
        elif ln=='fcand': wi(1,f'(clip&0x{l&0xffffff:x})!=0')
        elif ln=='fmand': wi(t,f'mac&{I(sr)}')
        elif ln=='fcset': o.append(f'work=0x{l&0xffffff:x};')
        elif ln=='b': cond='true'
        elif ln in('ibeq','ibne'): cond=f'{B(sr)}{"==" if ln=="ibeq" else "!="}{B(t)}'
        elif ln[:2]=='ib': cond=f'{B(sr)}{dict(ltz="<",gtz=">",lez="<=",gez=">=")[ln[2:]]}0'
        elif ln=='move':
            if d['lw']: wv(t,lm,V(sr))
        elif ln=='mr32':
            if d['lw']: wv(t,lm,f'yzwx({V(sr)})')
        elif ln=='lqi':
            if d['lw']: wv(t,lm,f'load(mem,{I(sr)})')
            wi(sr,f'{I(sr)}+1')
        elif ln=='lqd':
            wi(sr,f'{I(sr)}-1')
            if d['lw']: wv(t,lm,f'load(mem,{I(sr)})')
        elif ln=='sqi': o.append(f'store<{lm}>(mem,{I(t)},{V(sr)});'); wi(t,f'{I(t)}+1')
        elif ln=='sqd': wi(t,f'{I(t)}-1'); o.append(f'store<{lm}>(mem,{I(t)},{V(sr)});')
        elif ln=='div': V(sr);V(t); o.append([f'qn=vdiv(lanef<{fsf}>(',F(sr),f'),lanef<{ftf}>(',F(t),'));'])
        elif ln=='sqrt': V(t); o.append([f'qn=vsqrt(lanef<{ftf}>(',F(t),'));'])
        elif ln=='rsqrt': V(sr);V(t); o.append([f'qn=vrsqrt(lanef<{fsf}>(',F(sr),f'),lanef<{ftf}>(',F(t),'));'])
        elif ln=='mtir': wi(t,f'lanei<{fsf}>({V(sr)})')
        elif ln=='mfir':
            if d['lw']: wv(t,lm,f'dupi({I(sr)})')
        elif ln=='xtop': wi(t,'s.top&0x3ff')
        elif ln=='xitop': wi(t,'s.itop&0x3ff')
        elif ln=='xgkick': o.append(f'kick(ctx,mem,{I(sr)});')
        elif ln in('nop','waitq'): pass
        else: raise SystemExit(ln)
        if cond: target=(pc+8+im*8)&(0x3fff if s.unit else 0xfff)
        if un=='clip' or ln=='fcset': o.append(f'k{len(clip)}=work;'); clip.append(4); assert len(clip)<=6
        if d['uw']:
            r,mask=d['uw']; n='acc' if r=='acc' else V(r)
            o.append(f'{n}=up;' if mask==15 else f'{n}=sel<{mask}>({n},up);')
        o+=after
        return cond,target
    def build(s):
        if any(d['ln']=='fmand' for d in s.dec): s.explore(); s.macw=set(s.need); s.ids={}; s.body={}; s.succ={}; s.regs=set(); s.vis=set()
        else: s.macw=set()
        s.explore(); s.finite()
    def explore(s):
        n=len(s.code); ent={0}
        for i,d in enumerate(s.dec):
            if d['E'] or d['ln']=='b': ent.add((i+2)*8)
            if d['ln']=='b' or d['ln'][:2]=='ib': ent.add((i*8+8+D.sx(d['l']&0x7ff,11)*8))
        ent|={e for e in EXTRA.get(s.name,())}
        s.entries=sorted(e for e in ent if 0<=e<n*8)
        for e in s.entries: s.ver(e,EMPTY)
        while s.todo:
            k=s.todo.pop(); pc,st=k; o=[]; i=s.ids[k]
            if pc>=n*8: s.body[i]=[f'return badFlow(0x{pc:x});']; s.succ[i]=[]; continue
            st2,cond,tg=s.step(pc,st,o); d=s.dec[pc//8]
            if d['E'] or cond:
                assert not(d['E'] and cond)
                if cond: o.append(f'const bool take={cond};')
                if (pc+8)//8>=n: s.body[i]=[f'return badFlow(0x{pc:x});']; s.succ[i]=[]; continue
                d2=s.dec[pc//8+1]; assert not d2['ln'].startswith('ib') and d2['ln']!='b' ,hex(pc)
                if cond: assert not d2['E'],hex(pc)
                o.append('{'); st3,_,_=s.step(pc+8,st2,o); o.append('}')
                if d['E']:
                    if st3[2]: o.append('q=qn;')
                    o.append(f'pc=0x{pc+16:x}; goto done;'); s.succ[i]=[]
                elif cond=='true': a=s.ver(tg,st3); o.append(f'goto L{a};'); s.succ[i]=[a]
                else: a=s.ver(tg,st3); b=s.ver(pc+16,st3); o.append(f'if(take) goto L{a}; goto L{b};'); s.succ[i]=[a,b]
            else: a=s.ver(pc+8,st2); o.append(f'goto L{a};'); s.succ[i]=[a]
            s.body[i]=o
    def finite(s):
        """forward must-analysis: which VF lanes are known to hold finite floats; used to drop operand clamps"""
        import collections
        ALL={r:15 for r in range(32)}; inn={i:None for i in s.body}; work=collections.deque()
        for e in s.entries: i=s.ids[(e,EMPTY)]; inn[i]={0:15}; work.append(i)
        pcs={i:k for k,i in s.ids.items()}
        def flow(f,o,out=None):
            f=dict(f)
            for x in o:
                if isinstance(x,tuple): cur=x[2]; upd=s.fx(cur,f); pend=upd; 
                if isinstance(x,tuple):
                    if out is not None: out.append(dict(f))
                    f=upd
            return f
        s.flowf=flow
        while work:
            i=work.popleft(); f=flow(inn[i],s.body[i])
            for j in s.succ[i]:
                new=f if inn[j] is None else {r:inn[j].get(r,0)&f.get(r,0) for r in set(inn[j])&set(f)}
                new={r:m for r,m in new.items() if m}
                if new!=inn[j]: inn[j]=new; work.append(j)
        s.inn=inn
    def fx(s,d,f):
        f=dict(f); g=f.get
        def put(r,m,src):  # src: finite lane mask of the written value
            f[r]=(f.get(r,0)&~m)|(src&m)
        un=d['un']; ft,fs,fd=D.fields(d['u']); up=None
        if d['uw'] and d['uw'][0]!='acc':
            if un.startswith('ftoi'): up=0
            elif un=='abs': up=g(fs,0)
            elif un.startswith(('max','mini')):
                so=d['u']&63
                o2=15 if un in('maxi','minii') else (15 if g(ft,0)&lane(so&3) else 0) if so<=0x17 else g(ft,0)
                up=g(fs,0)&o2
            else: up=15
        t,sr,dd=D.fields(d['l'])
        low=None
        if d['lw']: low={'move':g(sr,0),'mr32':(g(sr,0)<<1&15)|(g(sr,0)>>3)}.get(d['ln'],0)
        if d['lw']: put(*d['lw'],low)
        if up is not None: put(*d['uw'],up)
        f[0]=15
        return f
    def cpp(s):
        L=[f'// program {s.name}: {len(s.code)} pairs, {len(s.ids)} code versions',
           f'static uint32_t prog_{s.name}(VuState &s, uint8_t *mem, uint32_t entry, void *ctx)','{']
        blocks=[]
        for i in sorted(s.body):
            o=s.body[i]; outs=[]
            if s.inn.get(i) is not None: s.flowf(s.inn[i],o,outs)
            f={}; n=0; b=[]
            for x in o:
                if isinstance(x,tuple):
                    f=outs[n] if n<len(outs) else {}; n+=1; _,pc,d,c=x
                    b.append(f'// {D.text(pc,d["l"],d["u"]).strip()}'+(f'   [stall {c}]' if c else ''))
                elif isinstance(x,list):
                    t=''
                    masks={}
                    for y in x:
                        t+=(y if isinstance(y,str) else (f'v{y[1]}' if f.get(y[1],0)==15 else f'fin(v{y[1]})'))
                    b.append(t)
                else: b.append(x)
            # braces only where a block declares locals
            blocks.append(f'L{i}: {{\n  '+'\n  '.join(b)+'\n}')
        rs=sorted(r for r in s.regs if r)
        L.append('  const V4 v0=vf0();')
        if rs: L.append('  V4 '+','.join(f'v{r}=s.vf[{r}]' for r in rs)+';')
        vs=sorted(s.vis)
        if vs: L.append('  int32_t '+','.join(f'i{r}=s.vi[{r}]' for r in vs)+';')
        L.append('  V4 acc=fin(s.acc); float q=finf(s.q),qn=q,imm=finf(s.i); uint32_t clip=s.clip,work=clip,k0=0,k1=0,k2=0,k3=0,k4=0,k5=0,mac=0,m0=0,m1=0,m2=0,m3=0,m4=0,pc=0; int32_t ib=0;')
        L.append('  (void)v0;(void)ib;(void)qn;(void)k1;(void)k2;(void)k3;(void)k4;(void)k5;(void)mac;(void)m0;(void)m1;(void)m2;(void)m3;(void)m4;(void)ctx;(void)mem;')
        L.append('  switch(entry) {'); L+= [f'    case 0x{e:x}: goto L{s.ids[(e,EMPTY)]};' for e in s.entries]; L+=['    default: return kNoEntry;','  }']
        L+=blocks
        L.append('done:'); L+= [f'  s.vf[{r}]=v{r};' for r in rs]; L+=[f'  s.vi[{r}]=i{r};' for r in vs]
        L.append('  s.acc=acc; s.q=q; s.i=imm; s.clip=work;\n  return pc;\n}\n')
        return '\n'.join(L)
EXTRA={}
if __name__=='__main__':
    out=['// Generated by tools/vugen.py from the game\'s VU microcode. Do not edit, do not publish.','#include "../src/vu_native.h"','using namespace vu;','']
    tab=[]
    progs=[(n,u,c) for n,u,c in D.programs()]
    a=open(os.path.join(os.path.dirname(__file__),'../build/vu_assets.bin'),'rb').read(); i=0
    while i<len(a):
        k=struct.unpack_from('<I',a,i)[0]; c=a[i+4:i+4+k]; i+=4+k
        progs.append((f'm{len(progs)-8}',1,[struct.unpack_from('<II',c,j) for j in range(0,k,8)]))
    for n,un,c in sorted(progs,key=lambda p:-len(p[2])):
        p=Prog(n,un,c); p.build(); out.append(p.cpp()); b=b''.join(struct.pack('<II',*x) for x in c)
        out.append(f'static const uint32_t code_{n}[] = {{'+','.join(hex(y) for x in c for y in x)+'};\n'); tab.append(f'  {{{un}, {len(b)}, code_{n}, prog_{n}, "{n}"}},'); print(n,len(c),'pairs ->',len(p.ids),'versions',len(p.entries),'entries, mac writers',[hex(x) for x in p.macw])
    out+=['const vu::Program vu::kPrograms[] = {']+tab+['};','const unsigned vu::kProgramCount = sizeof(vu::kPrograms) / sizeof(vu::kPrograms[0]);']
    open(OUT,'w').write('\n'.join(out)+'\n')
