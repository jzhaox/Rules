// ==UserScript==
// @name         iGay69 / NetFuck 去弹窗
// @namespace    hunk.adclean
// @version      0.4.0
// @description  仅在两站顶层页面过滤已识别的弹窗脚本和点击劫持，保留播放器与广告检测探针
// @match        https://netfuck.net/*
// @match        https://www.netfuck.net/*
// @match        https://igay69.com/*
// @match        https://www.igay69.com/*
// @run-at       document-start
// @noframes
// @grant        none
// ==/UserScript==

(() => {
  'use strict';
  const DEBUG = false; // 改成 true 后刷新，轻点左下角状态条可关闭
  if (window !== window.top || location.protocol !== 'https:') return;
  const site = location.hostname.replace(/^www\./, '');
  if (site !== 'netfuck.net' && site !== 'igay69.com') return;

  let badge, hits = 0, last = '启动';
  function report(label, blocked = false) {
    if (!DEBUG) return;
    if (blocked) hits++;
    last = label;
    if (badge) badge.textContent = '0.4 ' + site + ' · ' + hits + ' · ' + last;
    if (hits < 15) console.debug('[0.4]', label, hits);
  }
  if (DEBUG) {
    const show = () => {
      if (!document.body) return;
      badge = document.createElement('button');
      badge.type = 'button';
      badge.style.cssText = 'position:fixed;bottom:calc(8px + env(safe-area-inset-bottom));left:6px;z-index:2147483647;padding:6px;background:#17202a;color:white;font:12px system-ui';
      badge.onclick = () => { badge.remove(); badge = null; };
      document.body.appendChild(badge);
      report(last);
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', show, {once:true});
    else show();
  }

  // 仅临时覆盖单个对象上的方法。若页面后来替换过它，保留页面的改动。
  function temporary(obj, key, make, until, limit) {
    try {
      const before = Object.getOwnPropertyDescriptor(obj, key);
      const wrapper = make(obj[key]);
      const restore = () => {
        clearTimeout(timer);
        window.removeEventListener(until, restore);
        try {
          if (Object.getOwnPropertyDescriptor(obj, key)?.value !== wrapper) return;
          if (before) Object.defineProperty(obj, key, before);
          else Reflect.deleteProperty(obj, key);
        } catch { report('恢复失败'); }
      };
      const timer = setTimeout(restore, limit);
      window.addEventListener(until, restore, {once:true});
      Object.defineProperty(obj, key, {value:wrapper, writable:true, configurable:true});
    } catch { report('未安装 ' + key); }
  }

  function filterListeners(target, types, match, label, until, limit) {
    temporary(target, 'addEventListener', original => function(type, listener) {
      if (this === target && types.includes(type) && typeof listener === 'function') {
        try {
          if (match(Function.prototype.toString.call(listener))) {
            report(label, true);
            return;
          }
        } catch { /* 无法识别时正常注册 */ }
      }
      return Reflect.apply(original, this, arguments);
    }, until, limit);
  }

  function netfuck() {
    // PopMagic v21 在捕获阶段改写点击，部分事件早于 click。
    filterListeners(window, ['click','touchstart','touchend','mousedown'],
      code => /\bpopMagic\.(?:isFollowUp|touchStart)\b/.test(code),
      'PopMagic', 'pagehide', 30000);

    // PopAds 引导代码把外部脚本插入第一个 script 前。只匹配该引导代码同步发起的插入。
    const install = head => {
      // 同一个 onerror 函数也负责 5 秒后切换备用地址，最多四个地址。
      const loaders = new WeakSet();
      temporary(head, 'insertBefore', original => function(node, ref) {
        if (this === head && node?.localName === 'script' && node.src && ref?.localName === 'script') {
          if (loaders.has(node.onerror)) {
            report('PopAds 重试', true);
            return node;
          }
          const source = document.currentScript;
          if (source && !source.src) {
            const code = source.textContent || '';
            if (code.includes('popundersPerIP') && code.includes('topmostLayer') &&
                code.includes('atob(') && code.includes('insertBefore(')) {
              if (typeof node.onerror === 'function') loaders.add(node.onerror);
              report('PopAds', true);
              return node;
            }
          }
        }
        return Reflect.apply(original, this, arguments);
      }, 'pagehide', 25000);
    };
    if (document.head) return install(document.head);
    // 只看 document 和 html 的直接子节点，找到 head 立即断开。
    const observer = new MutationObserver(findHead);
    const timeout = setTimeout(() => observer.disconnect(), 4000);
    function findHead() {
      observer.disconnect();
      if (document.head) {
        clearTimeout(timeout);
        install(document.head);
      } else observer.observe(document.documentElement || document, {childList:true});
    }
    findHead();
  }

  function igay() {
    // 拦截列表页双跳监听器，保留站内链接的默认行为和详情页解锁逻辑。
    filterListeners(document, ['click'], code =>
      code.includes("window.open('about:blank'") && code.includes('child.location.replace') &&
      code.includes('window.location.assign(GO_URL)') && code.includes('single-post'),
      '双跳', 'DOMContentLoaded', 12000);
  }

  if (site === 'netfuck.net') netfuck();
  else igay();
})();
