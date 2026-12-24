#!/usr/bin/env bash
set -euo pipefail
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
python3 itdog.py [本机公网IPv4]  或 python3 itdog.py --read 已保存的报告.json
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

def measure(p,ip,name,args,d):
    p.goto(URL,wait_until='domcontentloaded',timeout=30000)
    p.wait_for_timeout(1100)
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
        if p.locator('#clicaptcha-container:visible, .clicaptcha:visible, iframe[src*="captcha"]:visible').count() or p.get_by_text(re.compile('请依次点击|请完成验证|操作过于频繁|请求过于频繁|请先登录后')).first.is_visible():
            d['status']='需要验证或触发限流'
            raise PermissionError(d['status'])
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
    if path:print('    '+' → '.join(path),flush=True)

def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('ip',nargs='?')
    ap.add_argument('--strict',action='store_true',help='仅测指定城市，不使用省内替代')
    ap.add_argument('--timeout',type=int,default=45,help='每节点等候秒数')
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
    with sync_playwright() as pw:
        browser=pw.chromium.launch()
        context=browser.new_context(viewport={'width':1600,'height':950},locale='zh-CN')
        errors=0
        for j,name in enumerate(NODES,1):
            print(f'[{j}/9] {name}',flush=True)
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
                print("因验证、限流或连续失败停止。请检查网站可用性。")
                break
        browser.close()
    print("AS 路径只代表可见跳，GIA/GT 为推测。* 无响应，? 无 ASN。")
    return 0 if sum(d['status'].startswith('平均') for d in data['reports'].values())==9 else 2

if __name__=='__main__':
    try:sys.exit(main())
    except Exception as e:sys.exit(str(e)[:500])
ITDOG_PY
}
itdog_main "$@" </dev/null
