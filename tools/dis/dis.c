// EE disassembler / xref tool for the game executable.
// dis ADDR [COUNT|end ADDR]   disassemble;  dis -x ADDR  find jal/j callers + lui/addiu refs;  dis -s TEXT find string refs
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "instructions/RabbitizerInstructionR5900.h"
#define BASE 0x100000u
#define SIZE 0x3C8400u
static uint8_t mem[SIZE];
static uint32_t W(uint32_t a){uint32_t v;memcpy(&v,mem+a-BASE,4);return v;}
static int in(uint32_t a){return a>=BASE&&a<BASE+SIZE;}
static uint32_t hi[32];static int hv[32];
static void line(uint32_t a){
  RabbitizerInstruction I;char b[256];uint32_t w=W(a);
  RabbitizerInstructionR5900_init(&I,w,a);RabbitizerInstructionR5900_processUniqueId(&I);
  size_t n=RabbitizerInstruction_disassemble(&I,b,NULL,0,0);b[n]=0;RabbitizerInstructionR5900_destroy(&I);
  printf("%06x: %08x  %s",a,w,b);
  uint32_t op=w>>26,rs=w>>21&31,rt=w>>16&31;int16_t im=w;uint32_t t=0;
  if(op==15){hi[rt]=(uint32_t)im<<16;hv[rt]=1;}
  else if((op==9||op==13||op>=32)&&hv[rs]){t=op==13?hi[rs]|(uint16_t)im:hi[rs]+im;printf("   # %x",t);
    if(in(t)&&op==9){uint8_t*s=mem+t-BASE;int k=0;while(k<60&&s[k]>=32&&s[k]<127)k++;if(k>3)printf(" \"%.*s\"",k,s);}
    if(op<32||op==35){hv[rt]=0;}}
  else if(op<32&&op!=4&&op!=5&&rt)hv[op==0?(w>>11&31):rt]=0;
  puts("");}
static void xref(uint32_t t){
  static uint32_t h[32];static uint32_t ha[32];memset(ha,0,sizeof ha);
  for(uint32_t a=BASE;a<0x44b700;a+=4){uint32_t w=W(a),op=w>>26,rs=w>>21&31,rt=w>>16&31;int16_t im=w;
    if((op==2||op==3)&&((w&0x3ffffff)<<2)==t)printf("%06x %s\n",a,op==3?"jal":"j");
    if(op==15){h[rt]=(uint32_t)im<<16;ha[rt]=a;}
    else if((op==9||op==13||op>=32)&&ha[rs]&&a-ha[rs]<256){uint32_t x=op==13?h[rs]|(uint16_t)im:h[rs]+im;if(x==t)printf("%06x ref(op%u)\n",a,op);}
  }
  for(uint32_t a=BASE;a<BASE+SIZE;a+=4)if(W(a)==t)printf("%06x data word\n",a);}
int main(int c,char**v){
  const char*p=getenv("ELF");FILE*f=fopen(p?p:"gamedata/SLES_541.88","rb");if(!f)return perror("elf"),1;
  fseek(f,0x80,0);if(fread(mem,1,SIZE,f)!=SIZE)return 1;fclose(f);
  for(int i=1;i<c;i++){
    if(!strcmp(v[i],"-x")){uint32_t t=strtoul(v[++i],0,16);printf("== xref %x\n",t);xref(t);}
    else if(!strcmp(v[i],"-s")){char*s=v[++i];size_t n=strlen(s);for(uint32_t o=0;o+n<SIZE;o++)if(!memcmp(mem+o,s,n)){uint32_t b=o;while(b&&mem[b-1])b--;printf("== \"%s\" at %x\n",(char*)mem+b,b+BASE);xref(b+BASE);}}
    else if(!strcmp(v[i],"-d")){uint32_t t=strtoul(v[++i],0,16);int n=atoi(v[++i]);for(int k=0;k<n;k++){if(k%4==0)printf("%s%06x:",k?"\n":"",t+k*4);printf(" %08x",W(t+k*4));}puts("");}
    else{uint32_t a=strtoul(v[i],0,16)&~3u;int n=0;if(i+1<c&&v[i+1][0]!='-')n=atoi(v[++i]);printf("== %x\n",a);memset(hv,0,sizeof hv);
      for(int k=0;n?k<n:k<600;k++,a+=4){line(a);if(!n&&W(a-4)==0x03e00008&&k)break;}}
  }return 0;}
