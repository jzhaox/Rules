// ==UserScript==
// @name         iGay69 / NetFuck 去弹窗 (iPhone 轻量版)
// @namespace    hunk.adclean
// @version      0.3.0
// @description  仅主页面，拦截外站弹窗和透明外链，隐藏已知 Refresh 广告块
// @match        https://*.netfuck.net/*
// @match        https://*.igay69.com/*
// @noframes
// @run-at       document-start
// @grant        none
// ==/UserScript==
(() => {
  'use strict';
  const sites = /(^|\.)(netfuck\.net|igay69\.com)$/i;
  if (window !== window.top || !sites.test(location.hostname)) return;
  const BLOCK_OPEN = true; // 若仍崩溃，改成 false 再测
  function external(value) {
    try {
      const u = new URL(value, location.href);
      return /^https?:$/.test(u.protocol) && !sites.test(u.hostname);
    } catch { return false; }
  }
  if (BLOCK_OPEN) {
    const original = window.open;
    try {
      window.open = function (...args) {
        if (external(args[0])) return null;
        return Reflect.apply(original, window, args);
      };
    } catch {}
  }
  window.addEventListener('click', e => {
    const a = e.target?.closest?.('a[href]');
    if (!a || !external(a.href)) return;
    if (!e.isTrusted || Number(getComputedStyle(a).opacity) < 0.1) {
      e.preventDefault();
      e.stopImmediatePropagation();
    }
  }, true);
  if (!/(^|\.)netfuck\.net$/i.test(location.hostname)) return;
  function clean() {
    for (const a of document.querySelectorAll('a[onclick*="window.location.href"]')) {
      if (!/^refresh$/i.test(a.textContent.trim()) ||
          !/window\.location\.href\s*=\s*window\.location\.href/.test(a.getAttribute('onclick'))) continue;
      for (let el = a; el && el !== document.body && el !== document.documentElement; el = el.parentElement) {
        if (![...el.classList].some(c => /^[a-z]{12,}_[a-z]{12,}$/.test(c))) continue;
        if (!el.querySelector('iframe,video,article,.videopost,.player-btn,[data-src],form')) {
          el.style.setProperty('display','none','important');
        }
        break;
      }
    }
  }
  function start() {
    clean();
    setTimeout(clean, 2000);
    setTimeout(clean, 6000);
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded',start,{once:true});
  else start();
})();
