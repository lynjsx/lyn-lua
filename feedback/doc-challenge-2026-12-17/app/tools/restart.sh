#!/bin/sh
D=/private/tmp/claude-501/s/977337805110/scratchpad/doc-challenge
P=$1; shift
for pid in $(lsof -tnP -iTCP:$P -sTCP:LISTEN); do
  ps -p $pid -o command= | grep -q 'lynlua serve lyn-lua-app' && kill $pid
done
sleep 1
cd $D && ./lyn-lua-wt/bin/lynlua serve lyn-lua-app --port=$P "$@" > $D/srv-$P.log 2>&1 &
echo $! > $D/srv-$P.pid
sleep 1.5
