// ==UserScript==
// @name LowEndRack 2TB-F1
// @namespace https://github.com/jzhaox/Rules
// @version 1.0.0
// @description 2026-12-27 10:00 北京时间 2TB-F1 月付订购助手
// @match https://lowendrack.com/order/*
// @grant none
// @run-at document-idle
// @noframes
// ==/UserScript==
(()=>{
'use strict';
const key='lr2tb1227', start=Date.parse('2026-12-27T10:00:00+08:00');
const state=()=>sessionStorage.getItem(key), set=x=>sessionStorage.setItem(key,x);
const list=location.pathname==='/order/main/packages/order/'&&new URLSearchParams(location.search).get('group_id')==='5';
if(!list&&!state())return;
if(list&&sessionStorage.getItem(key)==='end'&&!localStorage.getItem(key))sessionStorage.removeItem(key);
const box=document.createElement('button');
box.style='position:fixed;top:5px;left:5px;z-index:2147483647;background:#073952;color:white;padding:12px;border:2px solid cyan';
document.body.append(box);
const show=t=>box.textContent='2TB-F1 | '+t;
function stop(t){set('end');show(t+'，请手动检查');box.onclick=null}
const target=/\b2TB-F1\s+VPS\b/i;
function price(t){
 const amounts=t.replace(/,/g,'').match(/(?:\$|USD\s*)\s*\d+(?:\.\d+)?/gi)||[];
 return target.test(t)&&amounts.length>0&&amounts.every(a=>Number(a.replace(/[^.\d]/g,''))===3.99)&&/\b(?:monthly|month|mo)\b/i.test(t)&&!/annual|year|quarter|EUR|CAD|AUD/i.test(t)
}
const visible=e=>e.getClientRects().length&&!e.disabled&&!e.closest('[aria-disabled=true],.disabled,[hidden]');
const label=e=>(e.innerText||e.value||'').trim();
const buttons=root=>[...root.querySelectorAll('a[href],button,input[type=submit],input[type=button]')].filter(visible);
function card(){
 for(const b of buttons(document)){
 if(!/^(order( now)?|select|configure|add to cart|choose( plan)?)$/i.test(label(b)))continue;
 for(let p=b.parentElement;p&&p!==document.body;p=p.parentElement){
 const t=p.innerText;
 if(!target.test(t))continue;
 if((t.match(/\b[\w-]+\s+VPS\b/gi)||[]).length!==1||/sold out|out of stock|unavailable/i.test(t))break;
 if(price(t)&&buttons(p).filter(x=>label(x)===label(b)).length===1)return b;
 }
 }
}
function click(b,next){
 const url=new URL(b.href||b.formAction||location.href,location.href);
 if(url.origin!==location.origin||!url.pathname.startsWith('/order/')||b.target==='_blank')return stop('入口未确认');
 set(next);show('已点击 '+label(b));b.click();
 setTimeout(()=>{if(state()===next)stop('页面未跳转')},5000)
}
function run(){
 if(state()==='end')return;
 if(Date.now()<start||Date.now()>start+120000)return stop('超出运行时间');
 const t=document.body.innerText;
 if(list&&state()==='watch'){
 const b=card();
 if(b)return click(b,'config');
 if(!target.test(t)||Date.now()>start+45000)return stop('未识别可订购套餐');
 show('等待库存 · 点击取消');
 setTimeout(()=>{if(state()==='watch')location.reload()},2000);return
 }
 if(/invoice\s*(#|number|ID)|order received|thank you for your order/i.test(t))return stop('请核对账单，禁止重复提交');
 if(!price(t))return stop('请核对套餐与月价');
 const one=re=>{const a=buttons(document).filter(b=>re.test(label(b)));return a.length===1?a[0]:null};
 if(state()==='config'){
 const host=[...document.querySelectorAll('input[name*="hostname" i]')].find(visible);
 if(host&&!host.value){host.value='lr27.example.com';host.dispatchEvent(new Event('change',{bubbles:true}))}
 const add=one(/^(add to cart|continue to cart)$/i);
 if(add)return click(add,'cart')
 }
 if(['cart','config'].includes(state())){
 const checkout=one(/^(proceed to checkout|checkout)$/i);
 if(checkout&&!/payment method|terms of service/i.test(t))return click(checkout,'review')
 }
 const order=one(/^(place order|submit order|complete order|create invoice)$/i);
 if(!order||!order.form||!/\b(?:grand total|total due today|order total|total)\s*:?\s*(?:USD\s*)?\$3\.99\b/i.test(t))return stop('核对总额并手动继续');
 const f=order.form;
 const terms=[...f.querySelectorAll('input[type=checkbox]')].filter(e=>visible(e)&&/terms of service|terms and conditions/i.test([...e.labels].map(label).join(' ')));
 if(terms.length===1&&!terms[0].checked)terms[0].click();
 if(!/\b(?:create (?:an? )?unpaid invoice|invoice only)\b/i.test(f.innerText)||/auto.?pay|credit balance|saved card|charge now|pay now|apply credit/i.test(t)||f.querySelector('input[type=radio]:checked,select')||!f.checkValidity()||localStorage.getItem(key))return stop('未确认仅生成未付款账单');
 localStorage.setItem(key,'submitted');click(order,'end')
}
if(state()==='end')return show('已停止，请检查订单和账单');
box.onclick=()=>stop('已取消');
if(!list||state()==='watch')return setTimeout(run,list?50:500);
function wait(){
 if(state()!=='armed')return;
 const ms=start-Date.now();
 if(ms<=0){set('watch');location.reload();return}
 show('北京时间 10:00 · 剩 '+Math.ceil(ms/1000)+' 秒 · 点击取消');
 setTimeout(wait,Math.min(ms,1000))
}
if(state()==='armed')return wait();
show('点击启动 · '+(card()?'入口已识别':'暂未识别可售入口'));
box.onclick=()=>{set('armed');box.onclick=()=>stop('已取消');wait()}
})();
