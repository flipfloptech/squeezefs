# The lock rows of the smoke (smoke.zig): run in a directory of the mount.
# `basic`, `long` and `many 80` (no wait refused) hold on any POSIX filesystem; ext4 is the reference.
import ctypes, fcntl, os, sys, time, signal, struct, errno
libc = ctypes.CDLL(None)
K = {}
def ofd(fd, cmd, typ): 
    return fcntl.fcntl(fd, cmd, struct.pack('hhqqi4x', typ, 0, 0, 0, 0))
class Flock:
    name='flock'
    def op(fd, ex, wait): fcntl.flock(fd, (fcntl.LOCK_EX if ex else fcntl.LOCK_SH)|(0 if wait else fcntl.LOCK_NB))
    def un(fd): fcntl.flock(fd, fcntl.LOCK_UN)
class Posix:
    name='posix'
    def op(fd, ex, wait): fcntl.lockf(fd, (fcntl.LOCK_EX if ex else fcntl.LOCK_SH)|(0 if wait else fcntl.LOCK_NB))
    def un(fd): fcntl.lockf(fd, fcntl.LOCK_UN)
class Ofd:
    name='ofd'
    def op(fd, ex, wait): ofd(fd, fcntl.F_OFD_SETLKW if wait else fcntl.F_OFD_SETLK, fcntl.F_WRLCK if ex else fcntl.F_RDLCK)
    def un(fd): ofd(fd, fcntl.F_OFD_SETLK, fcntl.F_UNLCK)
ALL=(Flock,Posix,Ofd)
def rw(p): return os.open(p, os.O_RDWR|os.O_CREAT, 0o644)
def busy(k, fd, ex=True):
    try: k.op(fd, ex, False); return False
    except OSError as e:
        assert e.errno in (errno.EAGAIN, errno.EACCES), e; return True
def child(f):
    pid=os.fork()
    if pid==0:
        libc.prctl(1, signal.SIGKILL)    # PR_SET_PDEATHSIG: a failed parent leaves nobody holding its stdout
        c=1
        try: f(); c=0
        except BaseException as e: print('child:', repr(e), file=sys.stderr, flush=True)
        os._exit(c)
    return pid
def ok(pid): 
    _,s=os.waitpid(pid,0); assert s==0, s
def counter(k, n=8, rounds=60):
    p='cnt.'+k.name; fd=rw(p); os.pwrite(fd,b'0'.ljust(16),0); os.close(fd)
    def w():
        for i in range(rounds):
            fd=rw(p); k.op(fd,True,True)
            v=int(os.pread(fd,16,0)); os.pwrite(fd,str(v+1).encode().ljust(16),0)
            if i%3==0: k.un(fd)
            os.close(fd)
    for c in [child(w) for _ in range(n)]: ok(c)
    fd=rw(p); assert int(os.pread(fd,16,0))==n*rounds, (k.name, os.pread(fd,16,0)); os.close(fd)
def closes(k, n=300):
    p='close.'+k.name
    r1,w1=os.pipe(); r2,w2=os.pipe()
    def peer():                      # locks, and closes when told
        for i in range(n):
            fd=rw(p); k.op(fd,True,False)
            os.write(w1,b'x'); os.read(r2,1)
            os.close(fd)
            os.write(w1,b'c'); os.read(r2,1)
    c=child(peer)
    for i in range(n):
        assert os.read(r1,1)==b'x'
        fd=rw(p); assert busy(k,fd), (k.name,'not exclusive')
        os.write(w2,b'g'); assert os.read(r1,1)==b'c'
        assert not busy(k,fd), (k.name,'held after close',i)   # one try, no retry
        k.un(fd); os.close(fd); os.write(w2,b'g')
    ok(c)
def kill9(k, n=40):
    p='kill.'+k.name; r,w=os.pipe()
    for i in range(n):
        def h():
            fd=rw(p); k.op(fd,True,False); os.write(w,b'x'); signal.pause()
        c=child(h); os.read(r,1); fd=rw(p); assert busy(k,fd)
        os.kill(c,9); os.waitpid(c,0)
        assert not busy(k,fd), (k.name,'held after kill',i); os.close(fd)
def dups():
    a=rw('dup'); b=os.dup(a); o=rw('dup')
    fcntl.flock(a,fcntl.LOCK_EX); os.close(a); assert busy(Flock,o); os.close(b); assert not busy(Flock,o); os.close(o)
    # any close of the file ends the process's POSIX locks, and only those
    a=rw('dup'); x=rw('dup'); Posix.op(a,True,False)
    def t(want):
        def f():
            fd=rw('dup'); assert busy(Posix,fd)==want, want
        ok(child(f))
    t(True); os.close(x); t(False)
    x=rw('dup'); Ofd.op(a,True,False); os.close(x); t(True); os.close(a); t(False)
def shared():
    for k in ALL:
        p='sh.'+k.name; a=rw(p); k.op(a,False,False)
        def f():
            fd=rw(p); assert not busy(k,fd,False); assert busy(k,fd,True)
        ok(child(f)); os.close(a)
def deadlock():
    a=rw('dl'); fcntl.lockf(a,fcntl.LOCK_EX,1,0)
    r,w=os.pipe()
    def f():
        fd=rw('dl'); fcntl.lockf(fd,fcntl.LOCK_EX,1,1); os.write(w,b'x'); fcntl.lockf(fd,fcntl.LOCK_EX,1,0)
    c=child(f); os.read(r,1); time.sleep(.3)
    try: fcntl.lockf(a,fcntl.LOCK_EX,1,1); raise SystemExit('no EDEADLK')
    except OSError as e: assert e.errno==errno.EDEADLK, e
    os.close(a); ok(c)
def signals(k):
    p='sig.'+k.name; a=rw(p); k.op(a,True,False)
    def f():
        class I(Exception): pass
        def h(*_): raise I()
        signal.signal(signal.SIGALRM,h); signal.setitimer(signal.ITIMER_REAL,.1)
        fd=rw(p)
        try: k.op(fd,True,True); raise SystemExit('granted')
        except I: pass
    t=time.time(); ok(child(f)); assert time.time()-t<2
    # a killed waiter leaves its place
    def g(): fd=rw(p); k.op(fd,True,True)
    c=child(g); time.sleep(.1); os.kill(c,9); os.waitpid(c,0); os.close(a)
    b=rw(p); assert not busy(k,b); os.close(b)
def long(secs):
    """waits past the request timeout, with nothing seen by the application"""
    fds=[]; cs=[]
    for k in ALL:
        p='long.'+k.name; a=rw(p); k.op(a,True,False); fds.append(a)
        def f():
            for x in fds: os.close(x)    # inherited: the parent's close must be the last
            hits=[]; signal.signal(signal.SIGUSR1,lambda *_:hits.append(1))
            fd=rw(p); t=time.time(); k.op(fd,True,True); assert time.time()-t>secs-1, time.time()-t; assert not hits
        cs.append(child(f))
    time.sleep(secs)
    for a in fds: os.close(a)
    for c in cs: ok(c)
def many(n):
    """n waiters on one CPU, with data moving past them"""
    cpu=min(os.sched_getaffinity(0)); a=rw('many'); fcntl.flock(a,fcntl.LOCK_EX); r,w=os.pipe()
    def f():
        os.close(a)                      # inherited: the parent's close must be the last
        os.sched_setaffinity(0,{cpu}); fd=rw('many'); os.write(w,b'x')
        try: fcntl.flock(fd,fcntl.LOCK_EX)
        except OSError as e: os._exit(3 if e.errno==errno.ENOLCK else 4)
    cs=[child(f) for _ in range(n)]
    for _ in cs: os.read(r,1)
    time.sleep(.5)
    def d():
        os.sched_setaffinity(0,{cpu}); fd=os.open('data',os.O_RDWR|os.O_CREAT,0o644)
        b=os.urandom(1<<20)
        for i in range(32): os.pwrite(fd,b,i<<20)
        os.fsync(fd); os.posix_fadvise(fd,0,0,os.POSIX_FADV_DONTNEED)
        for i in range(32): assert os.pread(fd,1<<20,i<<20)==b
    t=time.time(); ok(child(d)); dt=time.time()-t; os.close(a)
    st=[os.waitstatus_to_exitcode(os.waitpid(c,0)[1]) for c in cs]
    print('many: data %.2f s, granted %d, ENOLCK %d'%(dt,st.count(0),st.count(3))); assert st.count(0)+st.count(3)==n,st
    return st.count(3)
def nolck():
    for k in ALL:
        fd=rw('no')
        for wait in (0,1):
            try: k.op(fd,True,wait); raise SystemExit('granted')
            except OSError as e: assert e.errno==errno.ENOLCK, e
def timed(n,f,*a):
    t=time.time(); f(*a); print('%-16s %.2f s'%(n,time.time()-t),flush=True)
if __name__=='__main__':
    m=sys.argv[1]
    if m=='basic':
        for k in ALL: timed('counter.'+k.name,counter,k)
        for k in ALL: timed('closes.'+k.name,closes,k)
        for k in ALL: timed('kill.'+k.name,kill9,k)
        timed('dups',dups); timed('shared',shared); timed('deadlock',deadlock)
        for k in ALL: timed('signals.'+k.name,signals,k)
    elif m=='long': timed('long',long,float(sys.argv[2]))
    elif m=='many':
        entries=int(sys.argv[2]); assert many(48)==0; assert many(80)==max(0,80-entries)
    elif m=='nolck': nolck()
    print('ok')
