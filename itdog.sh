#!/usr/bin/env bash
set -euo pipefail
# Uninstall mode must never trigger installation.
if [[ $# -gt 0 ]] && [[ "$1" == "--uninstall" || "$1" == "--preview" ]]; then
  if (( EUID != 0 )); then echo "请使用原安装账户 root。"; exit 1; fi
  if [[ ! -d "$HOME/.local/share/itdog-route" ]]; then
    echo "未找到 ITDOG 专用环境，不改动系统软件包。"; exit 0
  fi
  /usr/bin/python3 -I - "$1" <<'ITDOG_REMOVE'
from pathlib import Path
import datetime, gzip, json, os, re, shutil, subprocess, sys, zipfile
home=Path.home()
root=home/'.local/share/itdog-route'
venv=root/'venv'
ready=root/'ready-v1'
cfg=venv/'pyvenv.cfg'
if root.resolve()!=root or venv.is_symlink() or not cfg.is_file() or cfg.is_symlink():
    sys.exit('安装路径异常，未执行清理。')
created=cfg.stat().st_mtime
done=ready.stat().st_mtime if ready.is_file() else created+900
def during(t):
    return created-1800 <= t <= done+120

def history():
    for f in Path('/var/log/apt').glob('history.log*'):
        if not re.fullmatch(r'history\.log(?:\.\d+\.gz)?',f.name):continue
        with (gzip.open if f.suffix=='.gz' else open)(f,'rt',errors='replace') as stream:
            for entry in stream.read().split('Start-Date:')[1:]:
                lines=entry.strip().splitlines()
                if not lines:continue
                try:t=datetime.datetime.strptime(lines[0].strip(),'%Y-%m-%d %H:%M:%S').timestamp()
                except ValueError:continue
                if not during(t):continue
                fields=dict(line.split(': ',1) for line in lines[1:] if ': ' in line)
                if 'End-Date' not in fields or 'Error' in fields:continue
                cmd=fields.get('Commandline','').split()
                if not cmd:continue
                cmd[0]=os.path.basename(cmd[0])
                basic=' '.join(cmd) in ('apt-get install -y python3 python3-venv ca-certificates',
                        'apt-get install -y python3 python3-venv ca-certificates libatomic1')
                browser=(cmd[:4]==['apt-get','install','-y','--no-install-recommends']
                         and {'libnss3','libx11-6','fonts-liberation','libxrandr2'}<=set(cmd)
                         and created-10<=t<=done)
                if basic or browser:
                    yield from re.findall(r'(?:^|, )([a-z0-9.+-]+:[a-z0-9-]+) \(([^,)]+)',fields.get('Install',''))

def plan():
    fmt='${Package}:${Architecture} ${Version} ${db:Status-Status}\\n'
    records=subprocess.check_output(['dpkg-query','-W','-f='+fmt],text=True)
    now={p:v for p,v,s in (line.split() for line in records.splitlines() if len(line.split())==3) if s=='installed'}
    pkgs=sorted({p for p,v in history() if now.get(p)==v and p.split(':')[0]!='ca-certificates'})
    if not pkgs:
        print("没有从 APT 历史确认可移除的新增依赖，保留系统包。")
        return []
    cmd=['apt-get','-o','APT::Get::Assume-Yes=false','-o','APT::Get::AutomaticRemove=false','purge',*pkgs]
    r=subprocess.run(cmd[:1]+['-s']+cmd[1:],env=dict(os.environ,LC_ALL='C'),text=True,stdout=subprocess.PIPE)
    changed=set(re.findall(r'^(?:Remv|Purg) ([^ :\n]+)',r.stdout,re.M))
    if r.returncode or changed!={p.split(':')[0] for p in pkgs} or re.search('^(Inst |Conf |WARNING:)',r.stdout,re.M):
        print("APT 模拟发现冲突或额外软件包变动，跳过系统包卸载。")
        return []
    print("APT 可卸载的新增依赖（%d 个）"%len(pkgs),' '.join(p.split(':')[0] for p in pkgs))
    return cmd

def reports():
    for folder in {home,Path.cwd()}:
        for f in folder.glob('itdog-*.json'):
            if f.is_symlink() or not f.is_file() or f.stat().st_size>10000000:continue
            m=re.fullmatch(r'itdog-([0-9.]+)-\d{16,21}\.json',f.name)
            if not m:continue
            try:obj=json.loads(f.read_text())
            except (ValueError,OSError):continue
            if isinstance(obj,dict) and obj.get('target')==m[1] and isinstance(obj.get('reports'),dict):
                yield f

def wheels():
    # Remove only pip wheel payloads matching the venv and installation window.
    for folder in ('http-v2','http'):
        yield from wheel_files(home/'.cache/pip'/folder)

def wheel_files(cache):
    if cache.resolve()!=cache:return
    for f in cache.rglob('*.body' if cache.name=='http-v2' else '*'):
        if f.is_symlink() or not f.is_file() or not during(f.stat().st_mtime):continue
        try:
            with zipfile.ZipFile(f) as z:
                info=next((n for n in z.namelist() if re.fullmatch(r'(playwright|greenlet|pyee|typing_extensions)-[\w.+-]+\.dist-info/METADATA',n)),None)
                if info and any(venv.glob('lib/python*/site-packages/'+info)):
                    yield f
                    meta=f.with_suffix('')
                    if meta!=f and meta.is_file() and not meta.is_symlink() and during(meta.stat().st_mtime):yield meta
        except (OSError,zipfile.BadZipFile):pass

files=list(reports())+list(wheels())
cmd=plan()
print('ITDOG 虚拟环境',root,'，报告与 pip 缓存文件共',len(files),'个',flush=True)
if sys.argv[1]=='--preview':sys.exit(0)
if list(venv.glob('lib/python*/site-packages/playwright')):
    subprocess.run([str(venv/'bin/python'),'-I','-m','playwright','uninstall'],check=True)
for f in files:f.unlink()
if ready.is_file():ready.unlink()
shutil.rmtree(venv)
try:root.rmdir()
except OSError:print('保留专用目录内的其他文件。')
print('ITDOG 专用环境清理完成。',flush=True)
if cmd:
    print('请核对 APT 清单，输入 y 继续卸载，输入 n 保留系统包。',flush=True)
    with open('/dev/tty') as tty:
        os.dup2(tty.fileno(),0)
    os.execvp(cmd[0],cmd)
ITDOG_REMOVE
  exit 0
fi

# Debian / Ubuntu. Cache the virtual environment across runs.
itdog_main() {
  local dir="$HOME/.local/share/itdog-route" py
  py="$dir/venv/bin/python"
  if [[ ! -f "$dir/ready-v1" || ! -x "$py" ]]; then
    if ! command -v apt-get >/dev/null || (( EUID != 0 )); then
      echo "首次安装请在 Debian 或 Ubuntu 使用 root 运行" >&2
      return 1
    fi
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y python3 python3-venv ca-certificates libatomic1
    mkdir -p "$dir"
    if [[ ! -x "$py" ]] || ! "$py" -m pip --version >/dev/null 2>&1; then
      python3 -m venv "$dir/venv"
    fi
    "$py" -m pip install 'playwright>=1.49,<2'
    "$py" -m playwright install --with-deps --only-shell chromium
    touch "$dir/ready-v1"
  fi
  "$py" -u - "$@" <<'ITDOG_PY'
#!/usr/bin/env python3
"""在自己的 VPS 上运行。通过 ITDOG 轮测北上广三网去程。
bash itdog.sh [本机公网IPv4] [--manual] [--one] 或 bash itdog.sh --read 报告.json
"""
import argparse, ipaddress, json, os, re, sys, time
from pathlib import Path
from urllib.request import urlopen


def public(s):
    a = ipaddress.IPv4Address(s.strip())
    if not a.is_global or a.is_multicast or a.is_reserved:
        raise ValueError("需要公网单播 IPv4")
    return str(a)

def target():
    for url in ("https://api.ipify.org", "https://ipv4.icanhazip.com"):
        try:
            with urlopen(url,timeout=7) as r:
                return public(r.read(64).decode())
        except (OSError,ValueError):
            pass
    raise ValueError("无法获取出口地址，请在命令后加上本机公网 IPv4")


def classify(rows):
    # 部分 59.43 路由接口的 BGP 起源与实际骨干网不同，保留两种证据。
    seq = [4809 if ip.startswith("59.43.") else 4134 if ip.startswith("202.97.") else a
           for ip,a,*_ in rows]
    labels = []
    if 4809 in seq:
        cn = [i for i,a in enumerate(seq) if a==4809]
        old = [i for i,(ip,*_) in enumerate(rows) if ip.startswith("202.97.")]
        if old and max(old)<cn[0] and len(cn)>=2:
            labels.append("163→CN2（疑似 CN2 GT）")
        elif old or 4134 in seq[cn[0]:]:
            labels.append("CN2/163 混合")
        elif len(cn)>=3 and sum(ip.startswith("59.43.") for ip,*_ in rows)>=2 and None not in seq[cn[0]:cn[-1]]:
            labels.append("CN2（疑似 CN2 GIA）")
        else:
            labels.append("CN2（GIA/GT 未定）")
    elif 4134 in seq:
        labels.append("电信 163" if any(ip.startswith("202.97.") for ip,*_ in rows) else "AS4134（可能仅接入段）")
    names = {4837:"联通 4837",9929:"联通 9929",10099:"联通国际 10099",58453:"移动 CMI",58807:"移动 CMIN2"}
    for a in seq:
        if a in names and names[a] not in labels:
            labels.append(names[a])
    return " + ".join(labels) or "未见可识别骨干"

NODES=[c+i for c in ('北京','上海','广州') for i in ('电信','联通','移动')]
URL="https://www.itdog.cn/traceroute/"

def choose(labels,name,strict):
    city,isp=name[:2],name[2:]
    options=[x for x in labels if isp in x]
    chosen=[x for x in options if city in x]
    if not chosen and city=="广州" and not strict:
        chosen=[x for x in options if x.startswith("广东")]
    return min(chosen,key=lambda x:("家庭" not in x,len(x),x)) if chosen else None

def read_rows(raw):
    result=[]
    for f in raw:
        if len(f)<11 or not f[0].isdigit(): continue
        ip=re.search(r'\b(?:\d{1,3}\.){3}\d{1,3}\b',f[1])
        a=re.search(r'\b(?:AS\s*)?(\d+)',f[4],re.I)
        result.append((ip[0] if ip else '???',int(a[1]) if a else None,f[10],f[5],f[6]))
    return result

def select_node(p,name,strict):
    labels=p.locator('select.node_select option').all_text_contents()
    label=choose(labels,name,strict)
    if not label:return None
    p.locator('.select2-selection').first.click()
    pattern=re.compile(r'^\s*'+re.escape(label.split()[0])+r'(?:\s|家庭|$)')
    p.locator('li[role=option]').filter(has_text=pattern).first.click()
    if p.locator('option:checked').first.text_content().split()[0]!=label.split()[0]:
        raise ValueError("节点选择未生效")
    return label.split()[0]

from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import secrets, threading, queue, base64

# No browser debugging port. Only the visible ITDOG verification widget is shared.
VIEW = b"""<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>ITDOG | Manual verification</title>
<style>body{background:#142030;color:white;text-align:center;font:17px system-ui;margin:7vh 12px}img{max-width:100%;cursor:crosshair}p{color:#a6dfdf}</style>
<h2>ITDOG</h2><p id=msg></p><img hidden alt="ITDOG">
<script>
const image=document.querySelector('img'),msg=document.querySelector('p');
let frame='',busy=false,tries=0;
async function poll(){
 if(!busy)try{
  const res=await fetch('view',{cache:'no-store'}), data=await res.json();
  tries=0; msg.textContent=data.text;
  if(frame!==data.id){frame=data.id;image.hidden=!frame;if(frame)image.src='data:image/png;base64,'+data.png}
 }catch(e){if(++tries>2){image.hidden=true;frame='';msg.textContent='Connection closed. Check SSH.'}}
 setTimeout(poll,650)
}
image.onclick=async e=>{
 if(busy||!frame)return;
 const b=image.getBoundingClientRect();busy=true;
 try{await fetch('click',{method:'POST',body:JSON.stringify([frame,(e.clientX-b.left)/b.width,(e.clientY-b.top)/b.height])})}
 finally{busy=false}
};poll()
</script>"""

class Manual:
    def __init__(self,port):
        host=f'127.0.0.1:{port}'
        prefix='/'+secrets.token_urlsafe(24)+'/'
        self.url='http://'+host+prefix
        self.clicks=queue.Queue(1)
        self.reset()
        state=self
        class Handler(BaseHTTPRequestHandler):
            def log_message(self,*a): pass
            def reply(self,code,kind='text/plain',body=b''):
                self.send_response(code)
                self.send_header('Content-Type',kind)
                self.send_header('Content-Length',str(len(body)))
                self.send_header('Cache-Control','no-store')
                self.send_header('Referrer-Policy','no-referrer')
                self.send_header('X-Frame-Options','DENY')
                self.end_headers()
                if body:self.wfile.write(body)
            def do_GET(self):
                if self.headers.get('Host')!=host:return self.reply(403)
                if self.path==prefix:return self.reply(200,'text/html',VIEW)
                if self.path==prefix+'view':
                    return self.reply(200,'application/json',json.dumps(state.view).encode())
                self.reply(404)
            def do_POST(self):
                if (self.path!=prefix+'click' or self.headers.get('Host')!=host or
                    self.headers.get('Origin')!='http://'+host):return self.reply(403)
                try:
                    n=int(self.headers.get('Content-Length','0'))
                    if not 0<n<=256:return self.reply(400)
                    key,x,y=json.loads(self.rfile.read(n))
                    if not key or key!=state.view['id'] or not (0<=x<1 and 0<=y<1):return self.reply(409)
                    state.clicks.put_nowait((key,x,y))
                except (TypeError,ValueError,queue.Full):return self.reply(400)
                self.reply(204)
        self.server=ThreadingHTTPServer(('127.0.0.1',port),Handler)
        threading.Thread(target=self.server.serve_forever,daemon=True).start()
    def reset(self):
        self.view={'id':'','text':'等待 ITDOG 验证提示，线路测试进度请看 SSH 终端。'}
    def close(self):
        self.server.shutdown()
        self.server.server_close()
    def wait(self,p,d):
        print('  请在 Mac 浏览器中打开下方临时地址，按 ITDOG 原图提示手动点选，保留页面即可。')
        print('  '+self.url,flush=True)
        box=p.locator('#clicaptcha-container').first
        end=time.monotonic()+180
        try:
            while time.monotonic()<end:
                if not box.is_visible():
                    print('  验证窗口已关闭，等待 ITDOG 返回路由。',flush=True)
                    return
                if urlsplit(p.url).hostname!='www.itdog.cn':break
                if box.locator('.clicaptcha-cooldown-text:visible').count():
                    stop(d,'验证码冷却',box.inner_text())
                try:
                    png=base64.b64encode(box.screenshot(timeout=2000)).decode()
                except Exception:
                    if not box.is_visible():return
                    raise
                if png!=self.view.get('png'):
                    self.view={'id':secrets.token_hex(8),'png':png,'text':'请按图中提示手动点击，每次点击后等画面更新。'}
                try:key,x,y=self.clicks.get(timeout=.35)
                except queue.Empty:continue
                if key!=self.view['id'] or not box.is_visible():continue
                size=box.bounding_box()
                if not size:continue
                # Forward only a user's click on the visible image or refresh button.
                pt=(size['x']+size['width']*x,size['y']+size['height']*y)
                valid=box.evaluate("""(b,[x,y])=>{const e=document.elementFromPoint(x,y);
                    return !!(e && b.contains(e) && e.closest('img.clicaptcha-img,button.clicaptcha-refresh-btn'))}""",pt)
                if valid:
                    p.mouse.click(*pt)
                    p.wait_for_timeout(400)
            stop(d,'人工验证未完成','等待上限 180 秒')
        finally:self.reset()

def clean(s):
    return re.sub(r'[\x00-\x1f\x7f-\x9f]+',' ',s).strip()[:120]

def stop(d,kind,msg):
    d['status']=kind+' | '+clean(msg)
    raise PermissionError(d['status'])

def watch(p,d):
    def on_response(r):
        if urlsplit(r.url).hostname not in ('www.itdog.cn','itdog.cn'):return
        if r.request.resource_type not in ('document','xhr','fetch'):return
        if r.status in (401,403,429) or r.status>=500:
            d['http']=r.status
            t=r.headers.get('retry-after','')
            if t.isdigit():d['retry_seconds']=t
    p.on('response',on_response)

def diagnose(p,d,args):
    status=d.get('http')
    if status==429:
        stop(d,'HTTP 429 限流','请等 '+d['retry_seconds']+' 秒后重试' if 'retry_seconds' in d else '请先暂停测试')
    box=p.locator('#clicaptcha-container:visible').first
    if box.is_visible():
        if box.locator('.clicaptcha-cooldown-text:visible').count():
            stop(d,'验证码冷却',box.inner_text())
        message=clean(box.inner_text()) or '出现点选窗口'
        d['verification']='可见 #clicaptcha-container'
        print('  检测到 ITDOG 点选验证码 |',message,flush=True)
        if args.manual is None:stop(d,'点选验证码（需 --manual）',message)
        args.manual.wait(p,d)
        return True
    if p.locator('.clicaptcha:visible, iframe[src*="captcha"]:visible').count():
        stop(d,'其他验证窗口','请在 ITDOG 网站查看')
    if status in (401,403):stop(d,f'HTTP {status}','ITDOG 拒绝访问，未发现点选弹窗')
    alerts=p.locator('[role=alert]:visible, [role=dialog]:visible, .layui-layer-content:visible, .toast:visible, .swal2-popup:visible, .ant-message:visible, .el-message:visible, .alert-danger:visible').all_inner_texts()
    for msg in alerts:
        if re.search('过于频繁|请求频繁|次数已达上限|访问频率',msg):stop(d,'网站提示限流',msg)
        if re.search('请先登录|登录后使用|需要登录',msg):stop(d,'要求登录',msg)
        if re.search('验证码|人机验证|请完成验证',msg):stop(d,'网站要求验证',msg)
        if msg.strip():d['notice']=clean(msg)
    return False


def measure(p,ip,name,args,d):
    watch(p,d)
    p.goto(URL,wait_until='domcontentloaded',timeout=30000)
    p.wait_for_timeout(1100)
    diagnose(p,d,args)
    p.locator('#host').fill(ip)
    label=select_node(p,name,args.strict)
    if not label:
        d['status']='无可用节点'
        return
    d['node']=label
    print("  实际节点",label,flush=True)
    p.locator('#keep_mode').click()
    end=time.monotonic()+args.timeout
    d['status']='超时，未获得匹配报告'
    while time.monotonic()<end:
        p.wait_for_timeout(1500)
        if diagnose(p,d,args):
            end=time.monotonic()+args.timeout
            continue
        data=p.evaluate("""() => Array.from(document.querySelectorAll('table.node_table'),t=>({
         heading:t.querySelector('.legacy-trace-summary')?.innerText||t.querySelector('thead')?.innerText||'',
         hops:Array.from(t.querySelectorAll('tbody tr'),r=>Array.from(r.cells,c=>c.textContent.trim()))
        }))""")
        for table in data:
            h=re.sub(r'\s+','',table['heading'])
            if ip not in re.findall(r'(?<![\d.])(?:\d+\.){3}\d+(?![\d.])',h): continue
            if name[2:] not in h or label[:-2] not in h: continue
            rows=read_rows(table['hops'])
            if not rows:continue
            d['hops']=table['hops']
            d['status']='部分路径，未见终点响应'
            for addr,_,avg,loss,n in rows:
                if addr==ip and n.isdigit() and int(n)>0 and re.search(r'\d',avg) and loss.rstrip('%') not in ('100','100.0','100.00'):
                    d['status']=f'平均 {avg} ms，丢包 {loss}，发包 {n}'
                    if int(n)>=5:return

def display(name,d):
    rows=read_rows(d.get('hops',[]))
    path=[]
    for addr,a,*_ in rows:
        x='AS'+str(a) if a else ('*' if addr=='???' else '?')
        if not path or x!=path[-1]:path.append(x)
    label=d.get('node',name)
    print(label,('（替代广州节点）' if name[:2] not in label else ''),classify(rows) if rows else '',d['status'],flush=True)
    if d.get('http'):print("    网站 HTTP",d['http'])
    if d.get('notice'):print("    网页提示",d['notice'])
    if path:print('    '+' → '.join(path),flush=True)

def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('ip',nargs='?')
    ap.add_argument('--strict',action='store_true',help='仅测指定城市，不使用省内替代')
    ap.add_argument('--timeout',type=int,default=45,help='每节点等候秒数')
    ap.add_argument('--manual',action='store_true',help='SSH 隧道内手动点选 ITDOG 验证码')
    ap.add_argument('--port',type=int,default=18765,help='人工验证的回环端口')
    ap.add_argument('--one',action='store_true',help='仅测试北京电信')
    ap.add_argument('--read',type=Path)
    args=ap.parse_args()
    if args.read:
        data=json.loads(args.read.read_text(encoding='utf8'))
        print("去程 →",data['target'])
        for k,d in data['reports'].items():display(k,d)
        return
    from playwright.sync_api import sync_playwright
    ip=public(args.ip) if args.ip else target()
    os.umask(0o077)
    out=Path(f'itdog-{ip}-{time.time_ns()}.json')
    data={'target':ip,'reports':{}}
    print('ITDOG 国内三网 →',ip,'\n原始记录',out.resolve(),flush=True)
    nodes=NODES[:1] if args.one else NODES
    if args.manual and not 1024<=args.port<=65535:ap.error('端口应为 1024 到 65535')
    with sync_playwright() as pw:
        browser=pw.chromium.launch()
        context=browser.new_context(viewport={'width':1600,'height':950},locale='zh-CN')
        args.manual=Manual(args.port) if args.manual else None
        if args.manual:print('仅在 VPS 回环地址监听，出现验证码时请使用 SSH 隧道。')
        errors=0
        for j,name in enumerate(nodes,1):
            print(f'[{j}/{len(nodes)}] {name}',flush=True)
            p=context.new_page()
            p.set_default_timeout(8000)
            d=data['reports'][name]={}
            stop=False
            try:
                measure(p,ip,name,args,d)
            except PermissionError:
                stop=True
            except Exception as e:
                d['status']='页面错误 '+str(e).splitlines()[0][:160]
            finally:
                p.close()
                d.setdefault('status','中断')
                display(name,d)
                out.write_text(json.dumps(data,ensure_ascii=False,indent=2),encoding='utf8')
            errors=errors+1 if not d.get('hops') and d['status']!='无可用节点' else 0
            if stop or errors>=2:
                print("已停止，未重复提交。" if stop else "连续两次未取得报告，停止测试。")
                break
        if args.manual:args.manual.close()
        browser.close()
    print("AS 路径只代表可见跳，GIA/GT 为推测。* 无响应，? 无 ASN。")
    return 0 if sum(d['status'].startswith('平均') for d in data['reports'].values())==len(nodes) else 2

if __name__=='__main__':
    try:sys.exit(main())
    except Exception as e:sys.exit(str(e)[:500])
ITDOG_PY
}
itdog_main "$@" </dev/null
