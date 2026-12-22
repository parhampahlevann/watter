#!/usr/bin/env bash
# Linux/systemd. Run with Bash. Interactive installation requires a terminal.
# bash install.sh test     (offline checks without root)
# sudo bash install.sh    (interactive installer)
# Select the protocol after choosing the mode. Status > p changes it in place.
# Numbering: 1 TCP, 2 Credit Mux, 3 WebSocket, 4 HTTP/1.1, 5 HTTP/2, 6 Direct PreConnect.
# WORKERS=1 MIN_UNUSED=4 WW_LISTEN_ADDR=:: WW_HEALTH_PORT=19099
# Both hosts use the same transport, port order, mode, UDP setting and base.
# Health uses base TCP between hosts and a free loopback port on each host.
# Option 5 reuses the saved parameters and accepts environment overrides.
# HTTP/WS and Mux do not encrypt payloads. Protect application traffic.
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if [[ ! -x /usr/bin/python3 && $EUID -eq 0 && $# -eq 0 ]]; then
  if command -v apt-get >/dev/null; then
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y python3
  elif command -v dnf >/dev/null; then dnf install -y python3
  elif command -v yum >/dev/null; then yum install -y python3
  fi
fi
[[ -x /usr/bin/python3 ]] || { echo "Install Python 3.8+ first"; exit 1; }
# Keep program bytes separate from menu input, including bash -s and /dev/fd paths.
exec /usr/bin/python3 -I -u -c '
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
VER='unknown'
LO='127.0.0.1'
def require(ok,msg):
    if not ok: raise ValueError(msg)
def run(*a,check=True):
    return sp.run(a,check=check,timeout=60)
def ctl(*a,check=True): return run('systemctl',*a,check=check).returncode==0
def active(unit): return ctl('is-active','--quiet',unit,check=False)
def ask(label,default=''):
    return input(label+(' ['+str(default)+']' if default!='' else '')+': ').strip() or str(default)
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
    optional=(role=='iran')==(mode=='reverse')
    require(peer or optional,'Missing peer IP')
    ip=ipaddress.ip_address(peer or '127.0.0.1')
    require(not ip.is_unspecified and not ip.is_multicast and '%' not in peer,'Use a unicast peer IP')
    bind=str(ipaddress.ip_address(bind))
    a=ports(raw)
    base,probe=number(base),number(probe)
    extra=500 if udp=='y' and mode=='reverse' else 0
    require(base+len(a)+extra<=65535,'Tunnel range exceeds 65535')
    ts=set(range(base,base+len(a)+1))
    if extra: ts.update(range(base+501,base+501+len(a)))
    require(not ts.intersection(a+[probe]) and probe not in a,'Forward, tunnel and health ports must be separate')
    return dict(role=role,mode=mode,ports=a,base=base,peer=str(ip) if peer else "",udp=udp=='y',transport=transport,
        probe=probe,workers=number(workers,32),spare=number(spare,64),bind=bind,extra=extra,version=VER)
def build(c):
    iran=c['role']=='iran'
    rev=c['mode']=='reverse'
    listen=iran==rev
    tr=c['transport']
    acl=[str(ipaddress.ip_network(c['peer'],strict=False))] if c['peer'] else []
    family=ipaddress.ip_address(c['peer'] or c['bind']).version
    files={}; sockets=[]; links=[]
    def endpoint(proto,addr,p,incoming,restricted=False):
        if incoming: sockets.append([proto.lower(),p,addr,restricted])
        s=dict(address=addr,port=p)
        if proto=='Tcp': s['nodelay']=True
        if restricted and acl:s['whitelist']=acl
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
        spare=c['spare'] if i else 1
        if not udp or rev:
            if tr=='mux':
                enc=[('MuxClient',{'mode':'counter','connection-capacity':32,'flow-control':'credit'})]
                dec=[('MuxServer',{'flow-control':'credit'})]
            elif tr in ('http1','http2','ws'):
                opts={'http-version':2 if tr=='http2' else 1,'host':'waterwall.local','path':'/','websocket':tr=='ws','method':'GET' if tr=='ws' else 'POST'}
                enc=[('HttpClient',dict(opts,scheme='http',port=t))];dec=[('HttpServer',opts)]
            elif tr=='preconnect':
                enc=[('PreConnectClient',{'minimum-unused':spare})];dec=[('PreConnectServer',{})]
        if not rev and not udp and tr in ('ws','http1','http2'):
            # Warm the TCP carrier only. The HTTP handshake still belongs to each user.
            enc.append(('PreConnectClient',{'minimum-unused':spare,'unused-timeout-ms':40000}))
            dec.insert(0,('PreConnectServer',{}))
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
                chain('b',[right,('ReverseClient',{'minimum-unused':spare})]+enc+[wire])
        name='config_'+proto.lower()+'_'+str(p)
        files[name+'.json']={'name':name,'config-version':1,'nodes':nodes}
    c.update(sockets=sockets,links=links)
    files['core.json']={'configs':list(files),'misc':{'workers':c['workers'],'ram-profile':'client',
        'libs-path':'libs/','try-enabling-bbr':False},'dns':{},
        'log':{'path':'log/',**{k:dict(loglevel='INFO' if k=='core' else 'ERROR',file=k+'.log',console=True)
        for k in ('core','network','dns','internal')}}}
    return files

def dependency(cmd,deb,rpm):
    if shutil.which(cmd):return
    if shutil.which('apt-get'):
        sp.run(['apt-get','update'],check=True)
        sp.run(['apt-get','install','-y',deb],env=dict(os.environ,DEBIAN_FRONTEND='noninteractive'),check=True)
    else:
        tool=shutil.which('dnf') or shutil.which('yum')
        require(tool,'Install '+rpm+' manually')
        sp.run([tool,'install','-y',rpm],check=True)
    require(shutil.which(cmd),'Missing '+cmd)
def yn(label,default=False):
    answer=input(label+(' [Y/n]: ' if default else ' [y/N]: ')).strip().lower()
    return answer.startswith('y') if answer else default
def core(dest):
    archive=dest/'core.zip'
    offline=yn('Do you already have the WaterWall zip file on this server (offline install)?')
    digest=os.getenv('WW_SHA256','').lower()
    tag='manual'
    if offline:
        path=ask('Full path of the zip file')
        require(P(path).is_file(),'File not found: '+path)
        shutil.copyfile(path,archive)
        if not digest:print('Using local ZIP. Only use trusted files. WW_SHA256 enables verification.')
    else:
        dependency('curl','curl','curl')
        arch=platform.machine()
        if arch in ('x86_64','amd64'):
            names=['Waterwall-linux-gcc-x64-old-cpu.zip','Waterwall-linux-clang-x64-old-cpu.zip']
            if 'avx2' in P('/proc/cpuinfo').read_text().split():
                names=['Waterwall-linux-clang-x64.zip','Waterwall-linux-gcc-x64.zip']+names
        elif arch in ('aarch64','arm64'):
            names=['Waterwall-linux-gcc-arm64.zip','Waterwall-linux-clang-arm64.zip','Waterwall-linux-gcc-arm64-old-cpu.zip']
        else:raise ValueError('Unsupported architecture '+arch)
        curl=['curl','-fsSL','--proto','=https','--proto-redir','=https']
        try:
            release=json.loads(sp.check_output(curl+['--max-time','25','https://api.github.com/repos/radkesvat/WaterWall/releases/latest']))
            tag=release['tag_name']
            assets={a['name']:a for a in release['assets']}
            name=next((x for x in names if x in assets),None)
            require(name,'No compatible asset. Use a compatible offline ZIP.')
            require(re.fullmatch(r'[A-Za-z0-9._-]+',tag),'Invalid release tag')
            digest=digest or (assets[name].get('digest') or '').partition(':')[2]
            url='download/'+tag+'/'+name
        except (sp.CalledProcessError,KeyError,json.JSONDecodeError):
            tag='latest';url='latest/download/'+names[0]
            print('GitHub API unavailable. Using latest download URL.')
        print('Downloading WaterWall',tag)
        sp.run(curl+['--retry','3','--max-time','300','-o',str(archive),
            'https://github.com/radkesvat/WaterWall/releases/'+url],check=True)
    if digest:require(hashlib.sha256(archive.read_bytes()).hexdigest()==digest,'ZIP checksum mismatch')
    (dest/'VERSION').write_text(tag)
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
def rows(args,*filters):
    data=sp.check_output(['ss','-HnOp'+args,*filters],text=True,timeout=8)
    return [s.split() for s in data.splitlines() if s.strip()]
def port(a):return a.rsplit(':',1)[-1]
def missing(c):
    proc=pid()
    if not proc.isdigit() or proc=='0':return ['no process']
    if not c['sockets']:return []
    have={(r[0],port(r[4])) for r in rows('ltu') if len(r)>5 and 'pid='+proc+',' in ' '.join(r[6:])}
    return [k+'/'+str(p) for k,p,*_ in c['sockets'] if (k,str(p)) not in have]
def absent_links(c):
    if not c['links']:return []
    proc=pid()
    found=set()
    for r in rows('t','dst',c['peer']):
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
                b=b''
                deadline=time.monotonic()+2
                while len(b)<16 and time.monotonic()<deadline:
                    conn.settimeout(max(.01,deadline-time.monotonic()))
                    part=conn.recv(16-len(b))
                    if not part:break
                    b+=part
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
    policy=Recovery();last=None;due=time.monotonic()
    while True:
        due=max(due+5,time.monotonic())
        time.sleep(max(0,due-time.monotonic()))
        if c['role']=='foreign':require(thread.is_alive(),'Health responder failed')
        if not active(WW):continue # systemd handles crashes and honors intentional stops
        problem=missing(c)
        if not problem and c['role']=='iran':
            if not probe(c['probe']):problem=['probe timeout']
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
    print('Bind',c['bind'],'Peer',c['peer'] or 'any','workers',c['workers'],'spares',c['spare'],'health loopback',c['probe'])
    for k in ('tcp','udp'):
        for private in (True,False):
            a=[str(p) for proto,p,addr,restricted in c['sockets'] if proto==k and restricted==private and addr!=LO]
            if a:print(k,'from '+(c['peer'] or 'any') if private else 'public',','.join(a))
    print('Health uses TCP',c['base'],'between hosts. Use identical port order, mode, transport, base and UDP setting.')
    print('No tunnel encryption. Use application TLS for private traffic.')
    print('Check the provider firewall as well.')
def legacy():
    path=ROOT/'tunnel.env'
    if not path.exists():return {}
    return dict(x.split('=',1) for x in path.read_text().splitlines() if '=' in x)
def firewall(c):
    if not shutil.which('ufw'):return
    env=dict(os.environ,LC_ALL='C')
    try:
        if 'Status: active' not in sp.check_output(['ufw','status'],text=True,env=env,timeout=10):return
        for proto,p,addr,wire in c['sockets']:
            if ipaddress.ip_address(addr).is_loopback:continue
            rule=['from',c['peer'],'to','any','port',str(p),'proto',proto] if wire and c['peer'] else [str(p)+'/'+proto]
            result=sp.run(['ufw','allow']+rule,env=env,stdout=sp.DEVNULL,timeout=20)
            if result.returncode:print('Check UFW rule',rule)
        if c['bind']=='::' and P('/etc/default/ufw').exists() and 'IPV6=no' in P('/etc/default/ufw').read_text():
            print('Warning: UFW IPv6 is disabled')
    except (OSError,sp.SubprocessError) as e:print('Check firewall manually:',e)
def clear():
    if sys.stdout.isatty():print('\033[2J\033[H',end='')
def auto_bind():
    try:
        with socket.socket(socket.AF_INET6,socket.SOCK_STREAM) as s:
            s.bind(('::',0))
            if not s.getsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY):return '::'
    except OSError:pass
    return '0.0.0.0'
PROTOCOLS=(('tcp','TCP'),('mux','Mux (Credit)'),('ws','WebSocket'),('http1','HTTP/1.1'),
           ('http2','HTTP/2'),('preconnect','TCP + PreConnect (client sends first, not SSH/SMTP)'))
def choose_protocol(mode,current='tcp',changing=False):
    choices=PROTOCOLS if mode=='direct' else PROTOCOLS[:-1]
    default=next((i for i,(name,_) in enumerate(choices,1) if name==current),1)
    print('\nTunnel protocol ('+mode.title()+'):')
    for i,(name,label) in enumerate(choices,1):
        print(f'  {i}) {label}'+('  [current]' if changing and name==current else ''))
    if changing:print('  0) Back')
    print('Use the same protocol number on BOTH hosts.')
    while True:
        n=ask('Select protocol',default)
        if changing and n=='0':return None
        if n in [str(i) for i in range(1,len(choices)+1)]:return choices[int(n)-1][0]
        print('Invalid protocol number.')
def change_protocol():
    managed=LIVE.is_symlink()
    if managed:
        c=readstate()
    else:
        o=legacy()
        require(o.get('ROLE') in ('server','client') and o.get('UDP') in ('0','1'),'Invalid saved state')
        c=configured('iran' if o['ROLE']=='server' else 'foreign',o['MODE'],o['PORTS'],o['BASE'],o.get('PEER',''),'y' if o['UDP']=='1' else 'n',transport='tcp')
        c['version']=version()
    tr=choose_protocol(c['mode'],c['transport'],True)
    if not tr or tr==c['transport']:
        print('No changes.');return
    print(c['role'],c['mode'],c['transport'],'->',tr,'ports',c['ports'])
    print('Existing connections will close. Change BOTH hosts. Service resumes when the protocols match.')
    if not yn('Change protocol and restart this host?'):return
    c['transport']=tr
    install(c,True,switch_only=managed)
    print('Local protocol changed to',tr,'. Match the other host and check Status on Iran.')
def configured(role,mode,raw,base,peer,udp,old=None,transport=None):
    old=old or {}
    tr=transport or old.get('transport','tcp')
    tr={'websocket':'ws','http/1.1':'http1','http/2':'http2'}.get(tr,tr)
    bind=os.getenv('WW_LISTEN_ADDR',old.get('bind',auto_bind()))
    spare=os.getenv('MIN_UNUSED',old.get('spare',4))
    workers=os.getenv('WORKERS',old.get('workers',1))
    probeport=os.getenv('WW_HEALTH_PORT',old.get('probe'))
    if probeport is None:
        a=ports(raw);busy=set(a)|set(range(int(base),int(base)+len(a)+1))
        if mode=='reverse' and udp=='y':busy.update(range(int(base)+501,int(base)+501+len(a)))
        for p in range(19099,65536):
            if p in busy:continue
            try:
                with socket.socket() as sock:
                    sock.bind((LO,p))
                probeport=p;break
            except OSError:continue
    c=settings(role,mode,raw,base,peer,udp,tr,probeport,workers,spare,bind)
    c['version']=old.get('version','unknown')
    if tr=='preconnect':print('PreConnect needs client-first application data. Avoid for SSH/SMTP.')
    if not peer:print('Warning: tunnel ports accept any peer. Restrict access at the provider firewall.')
    return c
def existing():
    return LIVE.is_symlink() or (ROOT/'tunnel.env').is_file()
def version():
    if LIVE.is_symlink():return readstate()['version']
    f=ROOT/'VERSION'
    return f.read_text().strip() if f.exists() else 'unknown'
def configure(role):
    server=role=='iran'
    clear();print('=== Install SERVER (Iran) ===' if server else '=== Install CLIENT (Kharej) ===')
    if existing():
        print('A tunnel is already installed on this server.')
        if not yn('Overwrite it with a new configuration?'):return
    print('\nTunnel mode:\n  1) Reverse  (Kharej connects to Iran)  [recommended]\n  2) Direct   (Iran connects to Kharej)')
    mode='direct' if ask('Select',1)=='2' else 'reverse'
    transport=choose_protocol(mode)
    if not server:print('Use EXACTLY the same mode, ports (same order), UDP option and base port as the Iran server.')
    while True:
        raw=ask('Ports to forward, comma separated (e.g. 443,8080,2053)')
        try:a=ports(raw);break
        except ValueError as e:print(e)
    udp='y' if yn('Forward UDP on these ports too?',True) else 'n'
    while True:
        try:
            base=number(ask('Tunnel base port (port #i uses BASE+i)',20000))
            used=set(range(base,base+len(a)+1))
            if mode=='reverse' and udp=='y':used.update(range(base+501,base+501+len(a)))
            require(max(used)<=65535 and not used.intersection(a),'Tunnel port overflow or collision')
            break
        except ValueError as e:print(e)
    optional=server==(mode=='reverse')
    while True:
        peer=ask(('Kharej' if server else 'Iran')+' server IP'+(' (for whitelist, empty = allow all)' if optional else ''))
        if not peer and optional:break
        try:
            ip=ipaddress.ip_address(peer)
            if not ip.is_unspecified and not ip.is_multicast and '%' not in peer:break
        except ValueError:pass
        print('Invalid IP address.')
    c=configured(role,mode,raw,base,peer,udp,transport=transport)
    if server:
        proc=pid() if active(WW) else '0'
        conflicts=[r[4] for r in rows('ltu') if len(r)>5 and port(r[4]) in set(map(str,a))
                   and (r[0]=='tcp' or udp=='y') and 'pid='+proc+',' not in ' '.join(r)]
        if conflicts:
            print('Already in use:',conflicts)
            if not yn('Continue anyway?'):return
    src=LIVE if LIVE.is_symlink() else ROOT
    reuse=os.access(src/'Waterwall',os.X_OK) and not yn('Core already exists ('+version()+'). Re-download latest?')
    if reuse:c['version']=version()
    install(c,reuse)
    print('================ Summary ================')
    show(c)
    print('Service: running')
    if server:print('Now run this script on the Kharej server and choose Install Client with the same values.')
    else:print('Your service must listen on 127.0.0.1 (or 0.0.0.0) on ports:',a)
def optimize():
    clear();print('=== Optimize Existing Tunnel ===')
    if not existing():print('No tunnel installed.');return
    if LIVE.is_symlink():
        old=readstate()
        c=configured(old['role'],old['mode'],','.join(map(str,old['ports'])),old['base'],old['peer'],'y' if old['udp'] else 'n',old)
    else:
        o=legacy()
        require(o.get('ROLE') in ('server','client') and o.get('UDP') in ('0','1'),'Invalid saved state')
        c=configured('iran' if o['ROLE']=='server' else 'foreign',o['MODE'],o['PORTS'],o['BASE'],o.get('PEER',''),'y' if o['UDP']=='1' else 'n')
        c['version']=version()
    install(c,True)
    show(c)
    print('Tunnel restarted with optimized settings. Run this option on BOTH servers.')
def show_status():
    clear();print('=== Tunnel Status ===')
    if not existing():print('No tunnel installed.');return
    if LIVE.is_symlink():status()
    else:
        o=legacy()
        for key in ('ROLE','MODE','PORTS','UDP','IPV6','BASE','PEER','INSTALLED'):print(key,o.get(key,''))
        print('Core',version(),'Service',active(WW))
        run('journalctl','-u',WW,'-n','15','--no-pager',check=False)
    print('Listening sockets (Waterwall):')
    proc=pid()
    for r in rows('ltu'):
        if 'pid='+proc+',' in ' '.join(r):print(' '.join(r))
    print('Established tunnel connections:',sum('pid='+proc+',' in ' '.join(r) and 'ESTAB' in r for r in rows('t')))
    print('  p) Change protocol (no reinstall)')
    print('  r) Restart service   l) Live log   Enter) Back')
    key=input('> ').strip().lower()
    if key=='p':
        change_protocol()
        input('Press Enter to continue...')
        return
    if key=='r':
        ctl('restart',*([WW,WD] if LIVE.is_symlink() else [WW]))
        print('Restarted.')
    if key=='l':
        try:sp.run(['journalctl','-u',WW,'-u',WD,'-f'])
        except KeyboardInterrupt:pass
def uninstall():
    clear();print('=== Remove & Uninstall Tunnel ===')
    if not existing() and not (UNITS/WW).is_file():print('Nothing to remove.');return
    if not yn('This stops the tunnel and deletes '+str(ROOT)+' and the service. Continue?'):return
    if LIVE.is_symlink():remove()
    elif (UNITS/WW).exists():
        require(b'/etc/waterwall/Waterwall' in (UNITS/WW).read_bytes(),'Unexpected service')
        ctl('disable','--now',WW);(UNITS/WW).unlink();ctl('daemon-reload')
    require(ROOT==P('/etc/waterwall') and not ROOT.is_symlink(),'Unsafe directory')
    shutil.rmtree(ROOT)
    for path in ('/etc/sysctl.d/99-waterwall.conf','/etc/modules-load.d/waterwall-bbr.conf'):
        P(path).unlink(missing_ok=True)
    print('Tunnel removed and WaterWall uninstalled.')
def main_menu():
    while True:
        clear()
        st='not installed' if not existing() else ('running' if active(WW) else 'stopped')
        cyan,bold,end=('\033[0;36m','\033[1m','\033[0m') if sys.stdout.isatty() else ('','','')
        if end:st={'running':'\033[0;32m','stopped':'\033[1;33m','not installed':'\033[0;31m'}[st]+st+end
        print(cyan+'╔══════════════════════════════════════════╗'+end)
        print(cyan+'║'+end+bold+'        WaterWall Tunnel Manager          '+end+cyan+'║'+end)
        print(cyan+'╚══════════════════════════════════════════╝'+end)
        print('  Tunnel: '+st+'\n')
        print('  1) Install Server  (Iran)')
        print('  2) Install Client  (Kharej)')
        print('  3) Status')
        print('  4) Remove & Uninstall Tunnel')
        print('  5) Optimize Existing Tunnel (speed fix, no reinstall)')
        print('  0) Exit\n')
        op=input('Select an option: ').strip()
        try:
            if op=='0':return
            if op=='1':configure('iran')
            elif op=='2':configure('foreign')
            elif op=='3':show_status();continue
            elif op=='4':
                uninstall()

            elif op=='5':optimize()
            else:print('Invalid option');time.sleep(1);continue
        except (ValueError,OSError,KeyError,sp.SubprocessError,zipfile.BadZipFile) as e:print('Error:',e)
        input('\nPress Enter to continue...')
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
def install(c,reuse=False,switch_only=False):
    prepare_dirs()
    files=build(c)
    if c['role']=='foreign':
        for k in ('tcp','udp'):
            if k=='udp' and not c['udp']:continue
            local={int(port(r[4])) for r in rows('ltu') if r[0]==k and port(r[4]).isdigit()}
            absent=set(c['ports'])-local
            if absent:print('Backend not currently listening',k,sorted(absent))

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
            src=LIVE if previous else ROOT
            if switch_only:
                require(previous and previous.parent==HOME and (src/'Waterwall').is_file(),'Invalid existing release')
                os.link(src/'Waterwall',stage/'Waterwall')
            else:shutil.copy2(src/'Waterwall',stage/'Waterwall')
            if (src/'libs').is_dir():shutil.copytree(src/'libs',stage/'libs',dirs_exist_ok=True)
            (stage/'VERSION').write_text(c['version'])
        else:
            core(stage);c['version']=(stage/'VERSION').read_text().strip()
        for k,v in files.items():(stage/k).write_text(json.dumps(v,indent=2))
        c['updated']=datetime.datetime.now().astimezone().isoformat()
        if not switch_only:c['installed']=c['updated']
        (stage/'state.json').write_text(json.dumps(c))
        (stage/'manager.py').write_bytes(PROGRAM)
        (stage/'log').symlink_to('/var/log/waterwall-v2')
        for f in stage.rglob('*'):
            if switch_only and f==stage/'Waterwall':continue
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
            ctl('daemon-reload')
            if not switch_only:ctl('enable',*units)
            for u in units:ctl('start',u)
            first=pid();watchpid=pid(WD);time.sleep(3)
            deadline=time.monotonic()+12
            while first!='0' and first==pid() and missing(c) and time.monotonic()<deadline:time.sleep(.4)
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
        if not switch_only:firewall(c)
        if previous and previous.parent==HOME and previous.name.startswith('release-'):
            for old in HOME.glob('release-*'):
                if old not in (previous,stage) and old.is_dir() and not old.is_symlink():
                    shutil.rmtree(old,ignore_errors=True)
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

    for u in (WD,WW):
        require(str(LIVE) in (UNITS/u).read_text(),'Unexpected unit '+u)
    for u in (WD,WW):
        ctl('disable','--now',u);(UNITS/u).unlink()
    ctl('daemon-reload');shutil.rmtree(HOME)
    print('Managed units removed. Firewall rules are unchanged.')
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
    dependency('ss','iproute2','iproute')
    require(os.access('/usr/bin/python3',os.X_OK),'Missing /usr/bin/python3 for watchdog')
    os.umask(0o022)
    lock=P('/run/waterwall-manager.lock').open('a')
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    if ROOT.exists() or ROOT.is_symlink():prepare_dirs()
    main_menu()
if __name__=='__main__':
    try:main()
    except (KeyboardInterrupt,EOFError):sys.exit(130)
    except Exception as e:sys.exit(str(e))
# END OF WATERWALL MANAGER
PY
