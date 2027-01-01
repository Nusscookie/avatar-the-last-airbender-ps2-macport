#!/bin/zsh
# Hidden, muted endurance tests of the finished app (about four minutes, in parallel).
cd "$(dirname "$0")/.."; R=$PWD
PLAY="5:x 14:start 18:x 20:down 21:down 22:x 26:x 30:x" # loads the saved game in build/saves
export AVATAR_DEFAULTS=avatar.test
A="$R/Avatar The Legend of Aang.app/Contents/MacOS/Avatar"
monkey() { python3 - $1 $2 <<'P'
import random,sys
r=random.Random(int(sys.argv[1]));t=92.0;o=[]
while t<float(sys.argv[2]):
    k=r.choices(['lup','ldown','lleft','lright','lup,lleft','ldown,lright','sq','x','o','tri','r1','l1','l2','r2'],[5,5,5,5,3,3,7,5,3,2,2,2,1,1])[0]
    d=r.uniform(1,4) if k[0]=='l' and len(k)>2 else r.uniform(.08,.3)
    o.append(f'{t:.1f}:{k}/{d:.2f}');t+=d+r.uniform(.1,.6)
print(' '.join(o))
P
}
run() { # tag seconds
  rm -rf build/shots$1; mkdir -p build/shots$1
  AVATAR_HIDDEN=1 AVATAR_SHOTS=$R/build/shots$1 PS2X_PERF_LOG=1 perl -e 'alarm shift; exec { $ARGV[0] } @ARGV' $2 "$A" > build/run$1.log 2>&1 < /dev/null
  echo "$1 exit $? (142 = stopped by the timer)"
}
rm -rf build/savesA build/savesB build/appsaves; cp -R build/saves build/savesA; cp -R build/saves build/savesB; mkdir -p build/appsaves
( export AVATAR_NOMOVIES=1 AVATAR_SPEED=4 AVATAR_MON=2 AVATAR_SAVES=$R/build/appsaves; export AVATAR_INPUT="5:x 14:start 18:x 22:x 26:x 30:x"; run s1 16; export AVATAR_INPUT="5:x 14:start 18:down 20:x 26:x 31:x 36:x"; run s2 14 ) 2>/dev/null &
( export AVATAR_NOMOVIES=1 AVATAR_SPEED=4 AVATAR_MON=10 AVATAR_SAVES=$R/build/savesA AVATAR_INPUT="$PLAY $(monkey 1 900)"; run r1 230 ) 2>/dev/null &
( export AVATAR_NOMOVIES=1 AVATAR_MON=8 AVATAR_SAVES=$R/build/savesB AVATAR_INPUT="$PLAY $(monkey 2 900)"; run r2 230 ) 2>/dev/null &
( export AVATAR_SNDLOG=1 AVATAR_MON=4 AVATAR_SPEED=3 AVATAR_SAVES=$R/build/saves AVATAR_INPUT="5:x 46:start 50:down 52:x 58:x 63:x 68:x 72:down 73:down 75:x 78:down 79:down 81:x 85:x"; run t1 75 ) 2>/dev/null &
wait
for t in s1 s2 r1 r2 t1; do echo "== $t"; grep -a "perf" build/run$t.log | sed 's/.*guest_vps=\([0-9.]*\).*/\1/' | tr '\n' ' '; grep -a -i "error\|missing\|not supported\|unimpl\|crash\|unknown\|assert" build/run$t.log | sort | uniq -c | sort -rn | head -6; done
grep -a bink build/runt1.log
