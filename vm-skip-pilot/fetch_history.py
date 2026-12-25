"""Anonymous read-only commit-object fetch over git smart HTTP, stdlib only, no VCS binary."""
import urllib.request, zlib, hashlib, json, sys, re
url, sha, depth, out = sys.argv[1:5]
def pkt(s): b=s.encode(); return b"%04x"%(len(b)+4)+b
body = pkt(f"want {sha} side-band-64k ofs-delta filter agent=anon-history\n")+pkt(f"deepen {depth}")+pkt("filter tree:0")+b"0000"+pkt("done\n")
r = urllib.request.urlopen(urllib.request.Request(url+"/git-upload-pack", body, {"Content-Type":"application/x-git-upload-pack-request","User-Agent":"git/2.40"}), timeout=120).read()
pack=b""; i=0
while i < len(r):
    n=int(r[i:i+4],16)
    if n==0: i+=4; continue
    d=r[i+4:i+n]; i+=n
    if d[:1]==b"\1": pack+=d[1:]
    elif d[:1]==b"\3": sys.exit(d)
assert pack[:4]==b"PACK"; cnt=int.from_bytes(pack[8:12],"big"); p=12; res={}
objs={}; byhash={}
def apply(src,d):
    i=0
    def size():
        nonlocal i
        v=k=0
        while True:
            c=d[i]; i+=1; v|=(c&127)<<k; k+=7
            if c<128: return v
    size(); n=size(); out=b""
    while i<len(d):
        c=d[i]; i+=1
        if c&128:
            o=l=0
            for k in range(4):
                if c>>k&1: o|=d[i]<<8*k; i+=1
            for k in range(3):
                if c>>(4+k)&1: l|=d[i]<<8*k; i+=1
            l=l or 65536; out+=src[o:o+l]
        else: out+=d[i:i+c]; i+=c
    assert len(out)==n; return out
for _ in range(cnt):
    at=p; c=pack[p]; p+=1; t=(c>>4)&7
    while c&128: c=pack[p]; p+=1
    base=None
    if t==6:
        c=pack[p]; p+=1; o=c&127
        while c&128: c=pack[p]; p+=1; o=((o+1)<<7)|(c&127)
        base=objs[at-o]
    elif t==7: base=byhash[pack[p:p+20].hex()]; p+=20
    z=zlib.decompressobj(); d=z.decompress(pack[p:]); p=len(pack)-len(z.unused_data)
    if base: t,d=base[0],apply(base[1],d)
    objs[at]=(t,d)
    if t!=1: continue
    h=hashlib.sha1(b"commit %d\0"%len(d)+d).hexdigest(); byhash[h]=(t,d)
    head,_,msg=d.decode("utf8","replace").partition("\n\n")
    res[h]={"parents":re.findall(r"^parent (\w+)",head,re.M),"author":re.search(r"^author (.*?) <",head,re.M)[1],"time":int(re.search(r"^committer .*> (\d+)",head,re.M)[1]),"signed":"gpgsig" in head,"subject":msg.split("\n")[0]}
chain=[]; s=sha
while s in res: chain.append({"sha":s,**res[s]}); s=(res[s]["parents"] or [None])[0]
json.dump(chain,open(out,"w"),indent=1); print(cnt,len(chain))
