#!/bin/sh
# Suboce + oneclickvirt/backtrace v0.0.22, IPv4, Linux amd64/arm64
set -eu
main() {
 umask 077
 case "$(uname -s)/$(uname -m)" in
 Linux/x86_64|Linux/amd64)
  arch=amd64
  s=d78cf9b9a18f84bccf16d9bfbef7db340454fb201149560665bba57bbb883b2f
  b=3ba5c21d32d55874e405450b187096cfd94277c4c64269c37479a12486aa4a4c ;;
 Linux/arm64|Linux/aarch64)
  arch=arm64
  s=6b455c4c7c49f9ec4e23b9c5981ade5324e517d8ea5163f81578e63d15c53a11
  b=c53f2985b65419e547cee034a7ff85c495de5b457903203765ad7b577bc96b71 ;;
 *) echo '支持 Linux amd64 / arm64'; exit 1;;
 esac
 for t in curl gzip mktemp sha256sum awk tee timeout; do command -v "$t" >/dev/null || { echo "缺少 $t"; exit 1; }; done
 localbt=$(command -v backtrace || :)
 if [ -z "$localbt" ] && [ -f ./backtrace ]; then localbt="$PWD/backtrace"; fi
 d=$(mktemp -d "${TMPDIR:-/tmp}/twoway.XXXXXXXX") || exit 1
 d=$(cd "$d" && pwd -P) || exit 1
 trap 'rm -rf -- "$d"' EXIT
 trap 'exit 130' HUP INT TERM
 cd "$d"
 export HOME="$d" TMPDIR="$d" XDG_CACHE_HOME="$d" XDG_CONFIG_HOME="$d" NO_COLOR=1
 echo '回程 · Backtrace 0.0.22'
 if { copy_bt || download_bt; } && checked "$b" bt && chmod 700 bt; then
   timeout 150 ./bt </dev/null >back 2>&1 || echo '回程未正常结束，保留已有数据'
   cat back
 else echo '回程程序下载或校验失败'; : >back; fi
 echo '去程 · 速拨测'
 if { fetch "https://raw.githubusercontent.com/jzhaox/Rules/main/suboce/v1/linux-$arch.gz" client.gz ||
      { fetch "https://codeload.github.com/jzhaox/Rules/tar.gz/refs/heads/main" repo.tgz &&
        tar -xzOf repo.tgz "Rules-main/suboce/v1/linux-$arch.gz" >client.gz; }; } &&
    gzip -dc client.gz >client && checked "$s" client && chmod 700 client; then
   timeout 1200 ./client </dev/null 2>&1 | tee forward
 else echo '去程程序下载或校验失败'; : >forward; fi
 summary forward back
}
fetch(){ curl -fsSL --connect-timeout 15 --max-time 100 --retry 1 -o "$2" "$1"; }
checked(){ printf '%s  %s\n' "$1" "$2" | sha256sum -c - >/dev/null; }
copy_bt(){ [ -n "$localbt" ] && [ -f "$localbt" ] && cp "$localbt" bt && checked "$b" bt 2>/dev/null; }
download_bt(){ rm -f bt; fetch "https://github.com/oneclickvirt/backtrace/releases/download/v0.0.22/backtrace-linux-$arch" bt; }
summary(){
LC_ALL=C awk '
function kind(t){
 if(t~/CMI .*CMIN2.*待核/)return "移动待核"
 if(t~/CMIN2/)return "CMIN2"
 if(t~/CMI/)return "CMI"
 if(t~/9929/)return "9929"
 if(t~/4837/)return "4837"
 if(t~/10099/)return "10099"
 if(t~/CN2/)return "CN2"
 if(t~/163/)return "163"
 if(t~/4134/)return "4134"
 if(t~/CTGNET/)return "CTGNET"
 return ""
}
function verdict(a,b){
 if(a==""||b=="")return "数据不足"
 if(a=="移动待核"||a=="10099"||a=="4134"||b=="10099"||b=="4134")return "等级待核"
 if(a==b)return "双向见 " a
 return "线路不同"
}
BEGIN{split("北京 上海 广州",c);split("电信 联通 移动",p)}
{
 gsub(/\033\[[0-9;]*[mK]/,"");gsub(/\r/,"")
 for(i=1;i<=3;i++)for(j=1;j<=3;j++){
  k=c[i] p[j]
  if(FILENAME==ARGV[1] && $0~/^\[[0-9]+\]/ && index($2,k)==1){
    if(index($2,"（替补：")){
      city=$2;sub(/^.*替补：/,"",city);sub(/）.*/,"",city)
      subnote[k]=city
    }
    t=$0;sub(/^[^ ]+ +[^ ]+ +/,"",t)
    if(match(t,/ +[0-9.]+ ms +回应 +[1-9][0-9]*\/[0-9]+/)){
      delay[k]=substr(t,RSTART,RLENGTH);sub(/ *回应.*/,"",delay[k]);sub(/^ +/,"",delay[k])
      t=substr(t,1,RSTART-1);gsub(/ +/,"",t);gsub(/电信|联通国际|联通|移动/,"",t)
      if(t~/CMI.*CMIN2.*待核/)f[k]="移动待核";else f[k]=kind(t)
      gsub(/（等级待核）/,"",t);front[k]=t
    }
  }
  if(FILENAME==ARGV[2] && index($0,k "v4")){
   t=substr($0,index($0,k "v4")+length(k "v4"))
   sub(/^ *[0-9.]+ +/,"",t);gsub(/\[[^]]*\]/,"",t)
   gsub(/电信|联通|移动/,"",t);sub(/^ +/,"",t);sub(/ +$/,"",t)
   if(kind(t)!=""){split(t,parts,/ +/);r[k]=kind(parts[1]);gsub(/ +/,"/",t);back[k]=t}
  }
 }
}
END{
 print "\n=== 三网双向汇总 · IPv4 ==="
 for(j=1;j<=3;j++){
  print "\n【" p[j] "】"
  for(i=1;i<=3;i++){
   k=c[i] p[j];v=verdict(f[k],r[k])
   if(front[k]!=""&&back[k]!="")paired++
   printf "%s%s  去 %s  | 回 %s  | %s  %s\n",c[i],(subnote[k]?"*":""),(front[k]?front[k]:"未测通"),(back[k]?back[k]:"未识别"),v,delay[k]
   if(subnote[k])notes=notes "  " k "→" subnote[k]
  }
 }
 printf "\n双向有结果 %d/9。回程多标签按首项比较，CN2 不代表已确认 GIA。\n",paired
 if(notes)print "* 去程实际探针：" notes
 print "按城市分组对照，去回程端点可能不同。延迟为去程探针测得的 RTT。"
 if(paired!=9)exit 2
}' "$1" "$2"
}
main "$@"
