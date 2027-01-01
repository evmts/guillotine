"""Materialise one commit archive into the fixed worktree and build guillotine-bench-blocks. No VCS, no deletes."""
import hashlib, io, json, os, pathlib, subprocess, sys, tarfile, time, urllib.request
W=pathlib.Path(sys.argv[1]); sha=sys.argv[2]; wt=W/"wt"
SKIP=(".claude/","docs/","verify/",".smithers/","blood/","evals/","skills/",".agents/")
INPUT=("src/","lib/","bench/","zig-pkg/","build.zig","build.zig.zon","Cargo.toml","Cargo.lock")
PATCHES=[("build.zig","    if (target.query.isNative()) {\n        // Benchmarks","    if (true) {\n        // Benchmarks"),
 ("lib/foundry.zig","createCargoBuildStep(b, requested, optimize, null)",'createCargoBuildStep(b, requested, optimize, "bn254_wrapper")'),
 ("lib/foundry.zig","if (target.query.isNativeTriple()) return null;","if (true) return null;")]
tgz=W/"dl"/f"{sha}.tgz"
if not tgz.exists():
    with urllib.request.urlopen(f"https://codeload.github.com/evmts/guillotine/tar.gz/{sha}",timeout=300) as r: data=r.read()
    tgz.write_bytes(data)
files={}; modes={}
with tarfile.open(tgz) as t:
    assert t.pax_headers.get("comment",sha)==sha, "archive is for another commit"
    for m in t:
        rel=m.name.partition("/")[2]
        if not rel or rel.startswith(SKIP): continue
        if m.isfile(): files[rel]=t.extractfile(m).read(); modes[rel]=0o755 if m.mode&0o100 else 0o644
h=hashlib.sha256()
for rel in sorted(files):
    if rel.startswith(INPUT): h.update(rel.encode()+b"\0"+hashlib.sha256(files[rel]).digest())
applied=[]
for f,a,b in PATCHES:
    s=files.get(f,b"").decode()
    if s.count(a)==1: files[f]=s.replace(a,b).encode(); applied.append(f)
info={"sha":sha,"input_digest":h.hexdigest(),"harness_patches":applied}
out=W/"out"/sha; res=out/"build.json"
if "--digest-only" in sys.argv: print(json.dumps(info)); sys.exit()
stale=W/"stale"/str(time.time_ns())
for p in [p for p in wt.rglob("*") if p.is_file()] if wt.exists() else []:
    rel=str(p.relative_to(wt))
    if rel not in files and not rel.startswith("target/"):
        d=stale/rel; d.parent.mkdir(parents=True,exist_ok=True); p.rename(d)
for rel,data in files.items():
    p=wt/rel
    if p.exists():
        if p.read_bytes()==data and bool(p.stat().st_mode&0o100)==bool(modes[rel]&0o100): continue
        d=stale/rel; d.parent.mkdir(parents=True,exist_ok=True); p.rename(d)
    p.parent.mkdir(parents=True,exist_ok=True)
    with os.fdopen(os.open(p,os.O_WRONLY|os.O_CREAT|os.O_EXCL,modes[rel]),"wb") as f: f.write(data)
env=dict(os.environ,ZIG_GLOBAL_CACHE_DIR=str(W/"cache/zig"),CARGO_HOME=str(W/"cache/cargo"),CARGO_BUILD_JOBS="2",TMPDIR=str(W/"t"),CARGO_TARGET_DIR=str(W/"cache/target"),RUSTFLAGS="-C target-cpu=x86-64-v3")
cmd=[str(W/"zig/ziglang/zig"),"build","bench-blocks-build","-j2","-Doptimize=ReleaseFast","-Dcpu=x86_64_v3+adx","--prefix",str(out),"--cache-dir",str(W/"cache/local")]
if "bench-blocks-minimal" in files["build.zig"].decode(): cmd.append("-Dbench-blocks-minimal"); info["minimal"]=True
out.mkdir(parents=True,exist_ok=True); t0=time.time()
with open(out/"build.log","w") as log: rc=subprocess.run(cmd,cwd=wt,env=env,stdout=log,stderr=subprocess.STDOUT,timeout=3000).returncode
b=out/"bin/guillotine-bench-blocks"
info.update(rc=rc,seconds=round(time.time()-t0),binary_sha256=hashlib.sha256(b.read_bytes()).hexdigest() if rc==0 and b.exists() else None)
res.write_text(json.dumps(info)); print(json.dumps(info))
