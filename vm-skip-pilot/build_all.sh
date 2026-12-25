#!/bin/bash
# usage: build_all.sh W FROM TO ; builds each distinct input digest once, newest first
W=$1; export TMPDIR=$W/t
python3 -I - "$W" "$2" "$3" <<'P' | while read -r s; do [ -s "$W/out/$s/build.json" ] || nice -n 5 python3 -I "$W/tools/build_commit.py" "$W" "$s"; done
import json,sys
W,a,b=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]); seen=set()
for l in list(open(W+"/dl/inputs.jsonl"))[a:b]:
    r=json.loads(l)
    if r["input_digest"] not in seen: seen.add(r["input_digest"]); print(r["sha"])
P
