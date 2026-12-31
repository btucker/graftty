"""Temporary probe: what does each kind of process launch cost on this runner?"""
import concurrent.futures as cf, os, random, shutil, statistics as st, subprocess, tempfile, time
q = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
d = tempfile.mkdtemp()
real = subprocess.check_output(["xcrun", "--find", "git"], text=True).strip()
fixture = {"PATH": "/usr/bin:/bin:/usr/local/bin", "HOME": os.environ["HOME"]}
n = 0
def fresh(shared=None):
    global n
    n += 1
    p = f"{d}/f{n}"
    if shared:
        os.link(shared, p)
    else:
        open(p, "w").write(f"#!/bin/sh\n# {n} {time.time()}\nexit 0\n"); os.chmod(p, 0o755)
    return p
shared = fresh(); subprocess.run([shared], **q)
arms = {
    "true": lambda: (["/usr/bin/true"], None),
    "fresh script": lambda: ([fresh()], None),
    "hard link to run script": lambda: ([fresh(shared)], None),
    "/usr/bin/git, fixture env": lambda: (["/usr/bin/git", "--version"], fixture),
    "/usr/bin/git, full env": lambda: (["/usr/bin/git", "--version"], dict(os.environ)),
    "homebrew git": lambda: (["/opt/homebrew/bin/git", "--version"], fixture),
    "xcode git": lambda: ([real, "--version"], fixture),
    "/usr/bin/python3": lambda: (["/usr/bin/python3", "-c", "0"], None),
    "PATH python3": lambda: ([shutil.which("python3"), "-c", "0"], None),
}
print("cpus", os.cpu_count(), "git", shutil.which("git"), real, "python", shutil.which("python3"), flush=True)
def bench(workers, count):
    R = {k: [] for k in arms}
    jobs = [k for k in arms for _ in range(count)]; random.shuffle(jobs)
    def one(k):
        cmd, env = arms[k](); a = time.perf_counter(); subprocess.run(cmd, env=env, **q)
        R[k].append((time.perf_counter() - a) * 1e3)
    with cf.ThreadPoolExecutor(workers) as e: list(e.map(one, jobs))
    for k, v in R.items(): print(f"{workers}w {k:28s} median {st.median(v):7.1f}  p90 {sorted(v)[int(len(v)*.9)]:7.1f}  max {max(v):7.1f} ms", flush=True)
bench(1, 15); bench(4, 15)
script = ("git init -q -b main r && cd r && printf a > a && git add a && git commit -qm x && git branch b "
          "&& cd .. && git clone -q r c && rm -rf r c")
who = {f"GIT_{a}_{b}": "t@t" for a in ("AUTHOR", "COMMITTER") for b in ("NAME", "EMAIL")}
for name, path in (("shim", "/usr/bin:/bin"), ("homebrew", "/opt/homebrew/bin:/usr/bin:/bin"), ("xcode", os.path.dirname(real) + ":/usr/bin:/bin")):
    v = []
    for i in range(10):
        w = tempfile.mkdtemp(dir=d); a = time.perf_counter()
        subprocess.run(["/bin/sh", "-c", script], cwd=w, env={**fixture, **who, "PATH": path}, check=True)
        v.append((time.perf_counter() - a) * 1e3)
    print(f"5-git fixture via {name:9s} median {st.median(v):7.1f} max {max(v):7.1f} ms", flush=True)
