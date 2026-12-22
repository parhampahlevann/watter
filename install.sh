#!/usr/bin/env bash
# Linux/systemd. Run with Bash. Interactive installation requires a terminal.
# bash install.sh test     (offline checks without root)
# sudo bash install.sh    (interactive installer)
# Health uses base TCP between hosts and loopback port 19099 on each host.
# HTTP/WS and Mux do not encrypt payloads. Protect application traffic.
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
command -v python3 >/dev/null || { echo "Install Python 3.8+ first"; exit 1; }
# Keep program bytes separate from menu input, including bash -s and /dev/fd paths.
exec python3 -I -u -c '
import sys, os
PROGRAM=sys.stdin.buffer.read()
if not PROGRAM.rstrip().endswith(b"# END OF WATERWALL MANAGER"):
    sys.exit("Incomplete installer. Download the raw install.sh again.")
os.dup2(3,0)
os.close(3)
sys.stdin=open(0,"r",closefd=False)
if len(sys.argv)==1 and not sys.stdin.isatty():
    try:
        terminal=os.open("/dev/tty",os.O_RDONLY)
        os.dup2(terminal,0)
        os.close(terminal)
    except OSError:
        sys.exit("Interactive terminal required. Save install.sh, then run sudo bash install.sh in an SSH terminal.")
exec(compile(PROGRAM,"install.sh","exec"))
' "$@" 3<&0 <<'PY'
import os,sys,shutil,json,ipaddress,hashlib,zipfile,platform,subprocess as sp
import tempfile,time,socket,threading,fcntl,secrets,datetime,re
from pathlib import Path as P

ROOT=P('/etc/waterwall')
HOME=ROOT/'managed-v2'
LIVE=HOME/'current'
UNITS=P('/etc/systemd/system')
WW='waterwall.service'
WD='waterwall-watch.service'
VER='v1.6.4'
LO='127.0.0.1'
def require(ok,msg):
    if not ok: raise ValueError(msg)
def run(*a,check=True):
    return sp.run(a,check=check,timeout=60)
def ctl(*a,check=True): return run('systemctl',*a,check=check).returncode==0
def active(unit): return ctl('is-active','--quiet',unit,check=False)
def ask(label,default=''):
    return input(label+(' ['+str(default)+']' if default!='' else '')+' > ').strip() or str(default)
def number(v,hi=65535):
    require(re.fullmatch('[0-9]{1,5}',str(v)) and 1<=int(v)<=hi,'Invalid number '+str(v))
    return int(v)
def ports(s):
    a=list(dict.fromkeys(number(x.strip()) for x in s.split(',')))
    require(1<=len(a)<=400,'Expected 1..400 ports')
    return a
def settings(role,mode,raw,base,peer,udp,transport,probe,workers,spare,bind):
    require(role in ('iran','foreign') and mode in ('reverse','direct'),'Invalid role/mode')
    require(transport in ('tcp','mux','http1','http2','ws','preconnect') and udp in ('y','n'),'Invalid transport/UDP')
    require(mode=='direct' or transport in ('tcp','mux','http1','http2','ws'),'PreConnect requires Direct here')
    ip=ipaddress.ip_address(peer)
    require(not ip.is_unspecified and not ip.is_multicast and '%' not in peer,'Use a unicast peer IP')
    bind=str(ipaddress.ip_address(bind))
    a=ports(raw)
    base,probe=number(base),number(probe)
    extra=500 if udp=='y' and mode=='reverse' else 0
    require(base+len(a)+extra<=65535,'Tunnel range exceeds 65535')
    ts=set(range(base,base+len(a)+1))
    if extra: ts.update(range(base+501,base+501+len(a)))
    require(not ts.intersection(a+[probe]) and probe not in a,'Forward, tunnel and health ports must be separate')
    return dict(role=role,mode=mode,ports=a,base=base,peer=str(ip),udp=udp=='y',transport=transport,
        probe=probe,workers=number(workers,32),spare=number(spare,64),bind=bind,extra=extra,version=VER)
def build(c):
    iran=c['role']=='iran'
    rev=c['mode']=='reverse'
    listen=iran==rev
    tr=c['transport']
    acl=[str(ipaddress.ip_network(c['peer'],strict=False))]
    family=ipaddress.ip_address(c['peer']).version
    files={}; sockets=[]; links=[]
    def endpoint(proto,addr,p,incoming,restricted=False):
        if incoming: sockets.append([proto.lower(),p,addr,restricted])
        s=dict(address=addr,port=p)
        if proto=='Tcp': s['nodelay']=True
        if restricted:s['whitelist']=acl
        return (proto+('Listener' if incoming else 'Connector'),s)
    for i,p in enumerate([c['probe']]+c['ports']):
      for udp in ([False,True] if i and c['udp'] else [False]):
        t=c['base']+i+(c['extra'] if udp else 0)
        proto='Udp' if udp else 'Tcp'
        carrier='Udp' if udp and not rev else 'Tcp'
        app=endpoint(proto,c['bind'] if iran and i else LO,p,iran)
        wire=endpoint(carrier,('::' if family==6 else '0.0.0.0') if listen else c['peer'],t,listen,listen)
        if rev and not iran: links.append(t)
        nodes=[]
        def chain(prefix,seq):
            for j,(kind,s) in enumerate(seq):
                node=dict(name=prefix+str(j),type=kind,settings=s)
                if j+1<len(seq):node['next']=prefix+str(j+1)
                nodes.append(node)
        enc=[];dec=[]
        if not udp or rev:
            if tr=='mux':
                enc=[('MuxClient',{'mode':'counter','connection-capacity':32,'flow-control':'credit'})]
                dec=[('MuxServer',{'flow-control':'credit'})]
            elif tr in ('http1','http2','ws'):
                opts={'http-version':2 if tr=='http2' else 1,'host':'waterwall.local','path':'/','websocket':tr=='ws','method':'GET' if tr=='ws' else 'POST'}
                enc=[('HttpClient',dict(opts,scheme='http',port=t))];dec=[('HttpServer',opts)]
            elif tr=='preconnect':
                enc=[('PreConnectClient',{'minimum-unused':c['spare']})];dec=[('PreConnectServer',{})]
        if not rev:
            chain('d',[app]+enc+[wire] if iran else [wire]+dec+[app])
        else:
            left=('Bridge',{'pair':'b0'})
            right=('Bridge',{'pair':'a0' if not iran else 'a'+str(1+int(udp))})
            if iran:
                chain('a',[app]+([('UdpOverTcpClient',{})] if udp else [])+[left])
                chain('b',[right])
                chain('r',[wire]+dec+[('ReverseServer',{})])
                nodes[-1]['next']='b0'
            else:
                chain('a',[left]+([('UdpOverTcpServer',{})] if udp else [])+[app])
                chain('b',[right,('ReverseClient',{'minimum-unused':c['spare']})]+enc+[wire])
        name=proto.lower()+'_'+str(p)
        files[name+'.json']={'name':name,'config-version':1,'nodes':nodes}
    c.update(sockets=sockets,links=links)
    files['core.json']={'configs':list(files),'misc':{'workers':c['workers'],'ram-profile':'client',
        'libs-path':'libs/','try-enabling-bbr':False},'dns':{},
        'log':{'path':'log/',**{k:dict(loglevel='INFO' if k=='core' else 'ERROR',file=k+'.log',console=True)
        for k in ('core','network','dns','internal')}}}
    return files

def core(dest):
    arch=platform.machine()
    if arch in ('x86_64','amd64') and 'avx2' in P('/proc/cpuinfo').read_text().split():
        name='Waterwall-linux-clang-x64.zip'
        digest='5a75f4c002b98b72e75f0c6ca15d8c1847799b3d8633d30b8e97fb5580a369fd'
    elif arch in ('aarch64','arm64'):
        name='Waterwall-linux-gcc-arm64-old-cpu.zip'
        digest='020e18d963e1175943b43557b2ced18c8083b73f692987841807db7ce04fd3dd'
    else:
        name=digest=''
    path=ask('Offline ZIP path (Enter for GitHub '+VER+' '+name+')')
    if not name:
        require(path,'Provide compatible offline ZIP for this CPU')
        digest=ask('Trusted SHA256 of compatible '+VER+' ZIP').lower()
    archive=dest/'core.zip'
    if path: shutil.copyfile(path,archive)
    else:
        sp.run(['curl','-fL','--proto','=https','--proto-redir','=https','--retry','2','--max-time','120',
          '-o',str(archive),'https://github.com/radkesvat/WaterWall/releases/download/'+VER+'/'+name],check=True)
    require(hashlib.sha256(archive.read_bytes()).hexdigest()==digest,'ZIP checksum mismatch')
    with zipfile.ZipFile(archive) as z:
        bins=[n for n in z.namelist() if P(n).name.lower()=='waterwall' and not n.endswith('/')]
        require(len(bins)==1,'Expected one Waterwall executable')
        binary=z.read(bins[0]);require(binary.startswith(b'\x7fELF'),'Expected Linux ELF')
        target=dest/'Waterwall';target.write_bytes(binary);target.chmod(0o755)
        for n in z.namelist():
            q=P(n)
            if 'libs' in q.parts and not n.endswith('/'):
                require(not q.is_absolute() and '..' not in q.parts,'Invalid ZIP path')
                out=dest.joinpath(*q.parts[q.parts.index('libs'):])
                out.parent.mkdir(parents=True,exist_ok=True);out.write_bytes(z.read(n))
    archive.unlink()
def unit(watch):
    # The root watchdog can access the private directory. Give the
    # unprivileged core a read-only mount of the active release only.
    work=LIVE if watch else P('/run/ww-managed-core-v2')
    mount='' if watch else f'BindReadOnlyPaths={LIVE}:{work}'
    extra='' if watch else '''DynamicUser=yes
User=wwmanaged
LogsDirectory=waterwall-v2
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
'''
    cmd='/usr/bin/python3 -I -u '+str(LIVE)+'/manager.py watch' if watch else str(work)+'/Waterwall'
    return f"""[Unit]
Description=WaterWall {'watchdog' if watch else 'tunnel'}
After=network-online.target {'waterwall.service' if watch else ''}
Wants=network-online.target
StartLimitIntervalSec=0
[Service]
Type=simple
{mount}
WorkingDirectory={work}
ExecStart={cmd}
Restart=always
RestartSec=2
TimeoutStopSec=5
LimitNOFILE=262144
NoNewPrivileges=yes
{extra}
[Install]
WantedBy=multi-user.target
"""
def pid(service=WW):
    return sp.check_output(['systemctl','show','-p','MainPID','--value',service],text=True,timeout=5).strip()
def rows(args):
    data=sp.check_output(['ss','-HnOp'+args],text=True,timeout=8)
    return [s.split() for s in data.splitlines() if s.strip()]
def port(a):return a.rsplit(':',1)[-1]
def missing(c):
    proc=pid()
    if not proc.isdigit() or proc=='0':return ['no process']
    have={(r[0],port(r[4])) for r in rows('ltu') if len(r)>5 and 'pid='+proc+',' in ' '.join(r[6:])}
    return [k+'/'+str(p) for k,p,*_ in c['sockets'] if (k,str(p)) not in have]
def absent_links(c):
    if not c['links']:return []
    proc=pid()
    found=set()
    for r in rows('t'):
        # TCP only: ss omits the Netid column on some distributions.
        if r[0]=='tcp':r=r[1:]
        if len(r)>=6 and r[0]=='ESTAB' and 'pid='+proc+',' in ' '.join(r[5:]):
            host,_,p=r[4].rpartition(':')
            if re.sub('^::ffff:', '', host.strip('[]'))==c['peer']:found.add(p)
    return [t for t in c['links'] if str(t) not in found]
def echo_server(sock):
    while True:
        with sock.accept()[0] as conn:
            try:
                conn.settimeout(2)
                b=conn.recv(16,socket.MSG_WAITALL)
                if len(b)==16:conn.sendall(b)
            except OSError:pass
def probe(p):
    try:
        with socket.create_connection((LO,p),timeout=2) as s:
            data=secrets.token_bytes(16);s.sendall(data)
            buf=b'';deadline=time.monotonic()+2
            while len(buf)<16:
                s.settimeout(max(.01,deadline-time.monotonic()))
                chunk=s.recv(16-len(buf))
                if not chunk:return False
                buf+=chunk
            return buf==data
    except OSError:return False
class Recovery:
    def __init__(self):
        self.fail=0;self.next=0;self.delay=30;self.good=0
    def step(self,bad,now):
        if not bad:
            self.fail=0;self.good+=1
            if self.good>=6:self.delay=30;self.next=0
            return False
        self.good=0;self.fail+=1
        if self.fail<3 or now<self.next:return False
        self.next=now+self.delay;self.delay=min(300,self.delay*2);self.fail=0
        return True
def watch(c):
    if c['role']=='foreign':
        sock=socket.socket();sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
        sock.bind((LO,c['probe']));sock.listen(8)
        thread=threading.Thread(target=echo_server,args=(sock,),daemon=True);thread.start()
    policy=Recovery();last=None;seen_probe=False
    while True:
        time.sleep(5)
        if c['role']=='foreign':require(thread.is_alive(),'Health responder failed')
        if not active(WW):continue # systemd handles crashes and honors intentional stops
        problem=missing(c)
        if not problem and c['role']=='iran':
            if probe(c['probe']):seen_probe=True
            elif not seen_probe:
                # A peer not yet installed or a closed health port must not
                # cause a restart loop during commissioning.
                if last!='waiting':print('Waiting for first health reply. Check peer and TCP',c['base'])
                last='waiting'
                policy.step(False,time.monotonic())
                continue
            else:problem=['probe timeout']
        if not problem:
            absent=absent_links(c)
            if absent and len(absent)<len(c['links']):
                # Do not destroy healthy streams for a single blocked tunnel port.
                if last!=absent:print('Partially disconnected, core will retry',absent[:8])
                last=absent
                policy.step(False,time.monotonic())
                continue
            problem=absent
        if problem!=last:
            print('Health',problem[:8] or 'OK');last=problem
        if policy.step(bool(problem),time.monotonic()):
            print('Restart after repeated failures',problem[:8])
            ctl('try-restart',WW,check=False)

def show(c):
    print(c['role'],c['mode'],c['transport'],c['version'],'ports',c['ports'],'UDP',c['udp'])
    print('Peer',c['peer'],'workers',c['workers'],'spares',c['spare'],'health loopback',c['probe'])
    for k in ('tcp','udp'):
        for private in (True,False):
            a=[str(p) for proto,p,addr,restricted in c['sockets'] if proto==k and restricted==private and addr!=LO]
            if a:print(k,'from '+c['peer'] if private else 'public',','.join(a))
    print('Health uses TCP',c['base'],'between hosts. Use identical port order, mode, transport, base and UDP setting.')
    print('No tunnel encryption. Use application TLS for private traffic.')
    print('Firewall unchanged. Permit the listed inbound ports in host and provider firewalls.')
def legacy():
    path=ROOT/'tunnel.env'
    if not path.exists():return {}
    return dict(x.split('=',1) for x in path.read_text().splitlines() if '=' in x)
def configure(role,old):
    mode=ask('Mode reverse/direct',old.get('MODE','reverse'))
    raw=ask('Ordered ports, comma-separated',old.get('PORTS','443'))
    udp=ask('Also UDP y/n','y' if old.get('UDP')=='1' else 'n')
    base=ask('Base (reserved for health, data starts at base+1)',old.get('BASE',20000))
    peer=ask('Other host IP (required)',old.get('PEER',''))
    tr=ask('Transport tcp/mux/http1/http2/ws'+('/preconnect' if mode=='direct' else ''),'tcp')
    if tr=='preconnect':print('Client must send first. Avoid SSH/SMTP.')
    probeport=ask('Local health port on both hosts',19099)
    bind=ask('Public bind IPv4 or IPv6','0.0.0.0') if role=='iran' else LO
    return settings(role,mode,raw,base,peer,udp,tr,probeport,ask('Workers',1),
        ask('Spare links per pool',4) if mode=='reverse' or tr=='preconnect' else 4,bind)
def readstate():return json.loads((LIVE/'state.json').read_text())
def write(p,b):
    with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as tmp:
        f=P(tmp.name)
        try:
            tmp.write(b);tmp.flush();os.fsync(tmp.fileno())
            f.chmod(0o644);os.replace(f,p)
        finally:f.unlink(missing_ok=True)
def switch(target):
    tmp=HOME/'next'
    tmp.unlink(missing_ok=True)
    if target:
        tmp.symlink_to(target);os.replace(tmp,LIVE)
    else:LIVE.unlink(missing_ok=True)
def check_binds(c):
    # Check every local endpoint after the old units have released their ports.
    endpoints=list(c['sockets'])
    if c['role']=='foreign':endpoints.append(['tcp',c['probe'],LO,False])
    for proto,p,addr,_ in endpoints:
        family=socket.AF_INET6 if ':' in addr else socket.AF_INET
        kind=socket.SOCK_STREAM if proto=='tcp' else socket.SOCK_DGRAM
        try:
            with socket.socket(family,kind) as sock:
                if proto=='tcp':sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
                sock.bind((addr,p))
                if proto=='tcp':sock.listen(1)
        except OSError as e:
            raise ValueError(f'Cannot bind {proto} {addr} port {p}: {e}') from e
def install(c,reuse=False):
    files=build(c);show(c)
    if c['role']=='foreign':
        for k in ('tcp','udp'):
            if k=='udp' and not c['udp']:continue
            local={int(port(r[4])) for r in rows('ltu') if r[0]==k and port(r[4]).isdigit()}
            absent=set(c['ports'])-local
            if absent:print('Backend not currently listening',k,sorted(absent))
    require(ask('Apply and restart? type YES')=='YES','Cancelled')
    previous=LIVE.resolve() if LIVE.is_symlink() else None
    units=[WW,WD]
    before={}
    for u in units:
        path=UNITS/u
        require(not path.is_symlink(),'Unit is a symlink, inspect '+u)
        before[u]=(path.read_bytes() if path.exists() else None,active(u),ctl('is-enabled','--quiet',u,check=False))
        if previous and before[u][0]:
            require(str(LIVE).encode() in before[u][0],'Unexpected unit '+u)
        if before[u][0] and not previous:
            require(u==WW and (ROOT/'tunnel.env').is_file() and b'/etc/waterwall/Waterwall' in before[u][0],'Unmanaged unit '+u)
    stage=P(tempfile.mkdtemp(dir=HOME,prefix='release-'))
    try:
        (stage/'libs').mkdir()
        if reuse:
            shutil.copy2(LIVE/'Waterwall',stage/'Waterwall')
            shutil.copytree(LIVE/'libs',stage/'libs',dirs_exist_ok=True)
        else:core(stage)
        for k,v in files.items():(stage/k).write_text(json.dumps(v,indent=2))
        c['installed']=datetime.datetime.now().astimezone().isoformat()
        (stage/'state.json').write_text(json.dumps(c))
        (stage/'manager.py').write_bytes(PROGRAM)
        (stage/'log').symlink_to('/var/log/waterwall-v2')
        for f in stage.rglob('*'):
            if not f.is_symlink():f.chmod(0o755 if f.is_dir() or f.name=='Waterwall' else 0o644)
        (stage/'state.json').chmod(0o600)
        (stage/'manager.py').chmod(0o600)
        stage.chmod(0o755)
        if before[WW][0] and not previous:
            write(stage/'legacy.service',before[WW][0])
            (stage/'legacy.service').chmod(0o600)
        try:
            for u in reversed(units):
                if before[u][1] or before[u][0]:ctl('stop',u)
            check_binds(c)
            switch(stage)
            for u in units:write(UNITS/u,unit(u==WD).encode())
            ctl('daemon-reload');ctl('enable',*units)
            for u in units:ctl('start',u)
            first=pid();watchpid=pid(WD);time.sleep(3)
            require(active(WW) and first==pid() and first!='0' and not missing(c),'Core failed or missing listeners')
            require(active(WD) and watchpid!='0' and watchpid==pid(WD),'Watchdog failed')
            if c['role']=='foreign':require(probe(c['probe']),'Local echo failed')
        except BaseException:
            print('Restoring previous installation. Check journalctl -u waterwall -u waterwall-watch')
            for u in reversed(units):ctl('disable','--now',u,check=False)
            switch(previous)
            for u,(data,_,_) in before.items():
                if data is None:(UNITS/u).unlink(missing_ok=True)
                else:write(UNITS/u,data)
            ctl('daemon-reload')
            for u,(_,was,on) in before.items():
                if on:ctl('enable',u)
                if was:ctl('start',u)
            raise
        print('Local startup passed. Configure both hosts and check status.')
    finally:
        if LIVE.resolve()!=stage:shutil.rmtree(stage,ignore_errors=True)
def status():
    c=readstate();show(c)
    print('Installed',c['installed'],'service',active(WW),'watchdog',active(WD))
    print('Missing listeners',missing(c),'missing reverse links',absent_links(c))
    start=time.monotonic()
    print('Tunnel probe' if c['role']=='iran' else 'Local echo', 'OK' if probe(c['probe']) else 'FAIL',
        round((time.monotonic()-start)*1000),'ms')
    run('journalctl','--no-pager','-u',WW,'-u',WD,'-n','16',check=False)
def remove():
    require(LIVE.is_symlink() and LIVE.resolve().parent==HOME,'No managed installation')
    require(ask('Remove managed releases and services? type REMOVE')=='REMOVE','Cancelled')
    for u in (WD,WW):
        require(str(LIVE) in (UNITS/u).read_text(),'Unexpected unit '+u)
    for u in (WD,WW):
        ctl('disable','--now',u);(UNITS/u).unlink()
    ctl('daemon-reload');shutil.rmtree(HOME)
    print('Removed. Legacy files, logs, sysctl and firewall rules preserved.')
def tests():
    n=0
    for role in ('iran','foreign'):
      for mode in ('reverse','direct'):
       for tr in (['tcp','mux','http1','http2','ws'] if mode=='reverse' else ['tcp','mux','http1','http2','ws','preconnect']):
        for udp in ('y','n'):
         for peer in ('192.0.2.1','2001:db8::1'):
            c=settings(role,mode,'443, 00443,8080',20000,peer,udp,tr,19099,1,4,'0.0.0.0')
            fs=json.loads(json.dumps(build(c)))
            assert len(fs['core.json']['configs'])==(5 if udp=='y' else 3)
            for k in fs['core.json']['configs']:
                nodes=fs[k]['nodes'];d={x['name']:x for x in nodes}
                assert len(nodes)==len(d)
                for x in nodes:
                    if 'next' in x:assert x['next'] in d
                    if x['type']=='Bridge':assert d[x['settings']['pair']]['settings']['pair']==x['name']
            assert len({(a,b) for a,b,*_ in c['sockets']})==len(c['sockets'])
            n+=1
    for raw in ('-1','65536','80,,90','08x','20000','20501','19099','0','1+2',','.join(map(str,range(1,402)))):
        try:settings('iran','reverse',raw,20000,'192.0.2.1','y','tcp',19099,1,4,LO)
        except ValueError:continue
        raise AssertionError(raw)
    with socket.socket() as held:
        held.bind((LO,0));held.listen(1)
        try:check_binds(dict(role='iran',sockets=[['tcp',held.getsockname()[1],LO,False]]))
        except ValueError:pass
        else:raise AssertionError('Busy port was accepted')
    r=Recovery()
    assert [t for t in range(0,110,5) if r.step(True,t)]==[10,40,100]
    for i in range(6):r.step(False,110+i)
    assert r.delay==30 and not r.fail
    assert 'BindReadOnlyPaths='+str(LIVE)+':/run/ww-managed-core-v2' in unit(False)
    assert 'ExecStart=/run/ww-managed-core-v2/Waterwall' in unit(False)
    assert 'BindReadOnlyPaths=' not in unit(True)
    print(n,'configuration cases, invalid inputs and recovery policy passed')
def prepare_dirs():
    # Keep existing modes untouched. Never follow a symlink as a managed root.
    for d in (ROOT,HOME):
        d.mkdir(exist_ok=True,mode=0o700)
        require(not d.is_symlink() and d.is_dir() and d.stat().st_uid==0 and not d.stat().st_mode&0o022,'Unsafe directory '+str(d))
def main():
    arg=sys.argv[1] if len(sys.argv)>1 else ''
    require(sys.version_info>=(3,8),'Python 3.8+ required')
    if arg=='test':tests();return
    if arg=='doctor':
        print('Python',sys.version.split()[0], 'CPU',platform.machine())
        print('Root',os.geteuid()==0,'systemd running',P('/run/systemd/system').is_dir(),'Terminal',sys.stdin.isatty())
        for cmd in ('bash','python3','systemctl','ss','curl'):print(cmd,shutil.which(cmd) or 'missing')
        return
    require(arg in ('','watch'),'Usage: bash install.sh [test|doctor]')
    require(os.geteuid()==0,'Use sudo bash install.sh')
    if arg=='watch':watch(readstate());return
    require(P('/run/systemd/system').is_dir() and shutil.which('systemctl'),'systemd is not running on this host')
    require(shutil.which('ss'),'Missing ss. Install iproute2 first.')
    require(os.access('/usr/bin/python3',os.X_OK),'Missing /usr/bin/python3 for watchdog')
    os.umask(0o022)
    prepare_dirs()
    lock=P('/run/waterwall-manager.lock').open('a')
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    while True:
        print('\n1 Iran   2 Foreign   3 Status   4 Uninstall   5 Tune/migrate\n6 Restart   7 Live logs   8 Stop   0 Exit')
        op=ask('Select','0')
        try:
            if op=='0':return
            if op in ('1','2'):install(configure('iran' if op=='1' else 'foreign',{}))
            elif op=='5':
                if LIVE.is_symlink():
                    c=readstate()
                    c['workers']=number(ask('Workers',c['workers']),32)
                    c['spare']=number(ask('Spare links',c['spare']),64)
                    install(c,True)
                else:
                    old=legacy();require(old.get('ROLE') in ('server','client'),'No legacy state')
                    install(configure('iran' if old['ROLE']=='server' else 'foreign',old))
            elif op=='4':remove();return
            elif op=='7':
                try:sp.run(['journalctl','-fu',WW,'-u',WD])
                except KeyboardInterrupt:pass
            elif op in ('3','6','8'):
                require(LIVE.is_symlink(),'Migrate legacy installation with option 5 first')
                if op=='3':status()
                elif op=='6':ctl('restart',WW,WD)
                else:ctl('stop',WD,WW)
        except (ValueError,OSError,sp.SubprocessError,zipfile.BadZipFile) as e:print('Error',e)
if __name__=='__main__':
    try:main()
    except (KeyboardInterrupt,EOFError):sys.exit(130)
    except Exception as e:sys.exit(str(e))
# END OF WATERWALL MANAGER
PY
