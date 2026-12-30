/* Pohled Radar: o čem píše víc redakcí najednou. Data: radar.json, nejvýš 7 dní. */
(function () {
  'use strict';
  var D = 86400, MAX_AGE = 24 * 3600, data = null, state = 'idle', days = 1, ctx = null, open = {}, wide = {}, FULL_MIN = { 1: 8, 3: 12, 7: 15 };
  // Data vznikají jednou za hodinu; na nová se ptáme, až když jsou stará, nejvýš po 5 minutách.
  var FRESH = 63 * 60, RETRY = 5 * 60, LIMIT = 50, tried = 0, FEW = 5;
  // Kauza z odkazu (story=<značka článku>): ukáže se první a celá, dokud čtenář nezmění období nebo oblast.
  var focus = null, scroll = false, topics = null;
  var T = {
    cs: { d1: '24 hodin', d3: '3 dny', d7: '7 dní', count: ['kauza', 'kauzy', 'kauz'], upd: 'aktualizováno', out: ['vydavatel', 'vydavatelé', 'vydavatelů'],
          posts: ['zpráva', 'zprávy', 'zpráv'], more: ['další událost', 'další události', 'dalších událostí'], less: 'Zobrazit méně', detail: 'Podrobnosti', hide: 'Skrýt podrobnosti',
          min: 'před {n} min', hour: 'před {n} h', day: ['včera', 'před {n} dny'], none: 'V tomhle období nepíše o jedné věci dost redakcí.',
          fail: 'Radar teď není k dispozici.', load: 'Načítám Radar…', who: 'Kdo o tom píše', main: 'Hlavní událost', source: 'Zdroj', rest: ['další zpráva', 'další zprávy', 'dalších zpráv'], latest: 'Nejnovější', of: 'z', activity: 'Počet zpráv v čase', family: 'V téhle oblasti teď Radar nic nemá.', gone: 'Kauza z odkazu už v Radaru není, ukazuje nejvýš posledních 7 dní.' },
    en: { d1: '24 hours', d3: '3 days', d7: '7 days', count: ['story', 'stories', 'stories'], upd: 'updated', out: ['publisher', 'publishers', 'publishers'],
          posts: ['article', 'articles', 'articles'], more: ['more event', 'more events', 'more events'], less: 'Show less', detail: 'Details', hide: 'Hide details',
          min: '{n} min ago', hour: '{n} h ago', day: ['yesterday', '{n} days ago'], none: 'Not enough newsrooms cover the same thing in this period.',
          fail: 'Radar is not available right now.', load: 'Loading Radar…', who: 'Who covers it', main: 'Main event', source: 'Source', rest: ['more article', 'more articles', 'more articles'], latest: 'Latest', of: 'of', activity: 'Articles over time', family: 'Radar has nothing in this topic right now.', gone: 'The linked story is no longer in Radar, which covers the last 7 days at most.' }
  };
  function t(k) { return T[ctx.lang()][k]; }
  function plural(n, f) { return n + ' ' + (n === 1 ? f[0] : (n > 1 && n < 5 ? f[1] : f[2])); }
  function el(tag, cls, text) { var e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; }
  function link(url, text, cls) {
    var a = el('a', cls, text);
    if (/^https?:\/\//.test(url)) { a.href = url; a.target = '_blank'; a.rel = 'noopener nofollow'; }
    return a;
  }
  function now() { return Date.now() / 1000; }
  function ago(ts) {
    var m = Math.max(0, Math.round((now() - ts) / 60));
    if (m < 60) return t('min').replace('{n}', Math.max(1, m));
    if (m < 1440) return t('hour').replace('{n}', Math.round(m / 60));
    var d = Math.round(m / 1440);
    return d < 2 ? t('day')[0] : t('day')[1].replace('{n}', d);
  }
  function clock(ts) {
    var d = new Date(ts * 1000), hm = d.getHours() + ':' + ('0' + d.getMinutes()).slice(-2);
    var today = new Date(), y = new Date(Date.now() - D * 1000);
    if (today.toDateString() === d.toDateString()) return hm;
    if (y.toDateString() === d.toDateString()) return t('day')[0] + ' ' + hm;
    return d.getDate() + '. ' + (d.getMonth() + 1) + '. ' + hm;
  }
  function uniq(a) { return a.filter(function (x, i) { return a.indexOf(x) === i; }); }

  // Účty, které mají jako jméno jen přezdívku (stejně Announcer::NICER)
  var NICER = { ceskenoviny_cz: 'ČeskéNoviny.cz', novinkycz: 'Novinky.cz', e15news: 'e15' };
  function name(u) { var a = ctx.accounts()[u], n = a ? a.display_name : u; return NICER[n] || n; }

  // Kauza oříznutá na zvolené období; redakce se počítají jen z něj, začátek události zůstává skutečný.
  function slice(s) {
    var from = data.generated_at - days * D;
    var ev = s.e.map(function (e) {
      var p = e.p.filter(function (x) { return x.t >= from; });
      return p.length ? { n: e.n, l: e.l, url: e.url, from: e.p[0].t, p: p, raw: e, v: uniq(p.map(function (x) { return x.v; })).length } : null;
    }).filter(Boolean);
    var all = [].concat.apply([], ev.map(function (e) { return e.p; }));
    return { id: s.id, f: s.f, r: s.r, ev: ev, all: all, v: uniq(all.map(function (x) { return x.v; })).length,
             last: Math.max.apply(null, all.map(function (x) { return x.t; }).concat(0)) };
  }
  // Pořadí. 24 hodin: hlas vydavatele slábne podle toho, kdy o kauze psal naposledy
  // (po 8 hodinách platí polovinu). 3 a 7 dní: prostý počet vydavatelů.
  var HALF_LIFE = 8 * 3600;
  function score(s) {
    if (days !== 1) return s.v;
    var last = {};
    s.all.forEach(function (x) { last[x.v] = Math.max(last[x.v] || 0, x.t); });
    return Object.keys(last).reduce(function (sum, v) { return sum + Math.pow(0.5, (data.generated_at - last[v]) / HALF_LIFE); }, 0);
  }
  function strip(s) {
    var n = days === 1 ? 24 : days * 8, from = data.generated_at - days * D, step = days * D / n, b = [], i;
    for (i = 0; i < n; i++) b.push(0);
    s.all.forEach(function (x) { b[Math.min(n - 1, Math.floor((x.t - from) / step))]++; });
    var max = Math.max.apply(null, b), box = el('div', 'radar-strip');
    box.setAttribute('role', 'img'); box.setAttribute('aria-label', t('activity')); box.title = t('activity');
    b.forEach(function (c) { var i = el('i', c ? '' : 'is-zero'); i.style.height = c ? Math.max(12, Math.round(100 * c / max)) + '%' : '2px'; box.appendChild(i); });
    return box;
  }
  function avatars(s) {
    var box = el('div', 'radar-avatars'), users = uniq(s.all.map(function (x) { return x.u; })), by = ctx.accounts();
    users.filter(function (u) { return by[u] && by[u].avatar; }).slice(0, 7).forEach(function (u) {
      var img = el('img'); img.src = by[u].avatar; img.alt = ''; img.title = by[u].display_name; img.loading = 'lazy';
      img.onerror = function () { img.remove(); }; box.appendChild(img);
    });
    return box;
  }
  // Perex události: od článku z odkazu nebo z titulku, jinak náhradní, nejdřív ve stejném jazyce.
  function excerpt(e) {
    var own = (focus && e.raw.p.filter(function (p) { return mark(p.url) === focus; })[0]) || e.raw.p.filter(function (p) { return p.url === e.url; })[0], spare = e.raw.s || {};
    if (own && own.x) return own;
    var i = [own && own.l, 'cs', 'sk'].map(function (l) { return spare[l]; }).filter(function (n) { return n !== undefined; })[0];
    return e.raw.p[i];
  }
  function addExcerpt(box, e) {
    var post = excerpt(e); if (!post || !post.x) return;
    var p = el('p', 'radar-excerpt'), q = el('span', '', post.x); q.lang = post.l; p.appendChild(q);
    p.appendChild(document.createTextNode(' '));
    p.appendChild(link(post.url, t('source') + ': ' + name(post.u), 'radar-source'));
    box.appendChild(p);
  }
  // expand: událost z odkazu, rozbalená a s článkem z odkazu na prvním místě.
  // told: perex už je na kartě pod titulkem; jinak se ukáže po rozbalení události.
  function eventRow(e, label, expand, told) {
    var li = el('li', 'radar-event');
    li.appendChild(el('time', '', clock(e.from)));
    var body = el('div', 'radar-event-body');
    if (!label) { var a = link(e.url, e.n); a.lang = e.l; body.appendChild(a); if (expand) addExcerpt(body, e); }
    var det = el('details'), sum = el('summary', '', (label ? label + ': ' : '') + plural(e.v, t('out')));
    det.appendChild(sum);
    if (!told && !expand) addExcerpt(det, e);
    var ul = el('ul'), posts = e.p;
    if (expand) {
      det.open = true; det.dataset.auto = '1';
      posts = posts.filter(function (p) { return mark(p.url) === focus; }).concat(posts.filter(function (p) { return mark(p.url) !== focus; }));
    }
    posts.forEach(function (p, n) {
      var i = el('li'); i.appendChild(el('strong', '', name(p.u))); i.appendChild(document.createTextNode(' '));
      var a = link(p.url, p.n); a.lang = p.l; i.appendChild(a); ul.appendChild(i);
      i.hidden = !!expand && n >= FEW;
    });
    det.appendChild(ul);
    if (expand && posts.length > FEW) {
      var b = el('button', 'radar-toggle', plural(posts.length - FEW, t('rest'))); b.type = 'button';
      b.addEventListener('click', function () {
        ul.querySelectorAll('[hidden]').forEach(function (i) { i.hidden = false; });
        delete det.dataset.auto; b.remove(); ul.children[FEW].querySelector('a').focus();
      });
      det.appendChild(b);
    }
    body.appendChild(det); li.appendChild(body);
    return li;
  }
  function topEvent(s) { return s.ev.slice().sort(function (a, b) { return b.v - a.v || b.p.length - a.p.length; })[0]; }
  // Titulek kauzy zůstává, vývoj ukáže řádek pod ním. Vybírá ho generátor (radar/latest.rb).
  // Když už totéž říká první z vypsaných událostí, řádek by se jen opakoval.
  function addLatest(box, s, listed) {
    var last = s.r && s.r[days];
    if (!last || (listed && listed.some(function (e) { return e.p.some(function (p) { return p.url === last.url; }); }))) return;
    var p = el('p', 'radar-latest'), a = link(last.url, last.n); a.lang = last.l;
    p.appendChild(el('span', '', t('latest') + ' · ' + clock(last.t))); p.appendChild(document.createTextNode(' ')); p.appendChild(a);
    box.appendChild(p);
  }
  function langs(s) { return uniq(s.all.map(function (x) { return x.l; })).sort().map(function (l) { return l === 'cs' ? 'CZ' : 'SK'; }); }
  // Ostatní kauzy mají úsporný řádek; „Podrobnosti“ z něj udělají plnou kartu a zpět.
  function toggle(s, on, from) {
    wide[s.id] = on;
    var next = on ? card(s, true) : row(s);
    from.replaceWith(next);
    next.querySelector('.radar-toggle').focus();
  }
  function toggleButton(s, on, box) {
    var b = el('button', 'radar-toggle', t(on ? 'detail' : 'hide')); b.type = 'button';
    b.setAttribute('aria-expanded', on ? 'false' : 'true');
    b.addEventListener('click', function () { toggle(s, on, box); });
    return b;
  }
  function row(s) {
    var r = el('article', 'radar-row'), top = topEvent(s), h = el('h3'), a = link(top.url, top.n);
    a.lang = top.l; h.appendChild(a); r.appendChild(h);
    addLatest(r, s);
    var m = el('div', 'radar-row-meta');
    m.appendChild(el('span', 'label label-family fam-' + s.f, ctx.family(s.f)));
    m.appendChild(el('strong', '', plural(s.v, t('out'))));
    m.appendChild(el('span', '', plural(s.all.length, t('posts'))));
    m.appendChild(el('span', '', langs(s).join(' + ')));
    m.appendChild(el('span', '', ago(s.last)));
    m.appendChild(toggleButton(s, true, r)); r.appendChild(m);
    return r;
  }
  // linked: událost z odkazu; má perex a je rozbalená. Když to není hlavní, stojí v seznamu první.
  function card(s, small, linked) {
    var c = el('article', 'radar-card'), top = topEvent(s);
    var head = el('div', 'radar-head');
    head.appendChild(el('span', 'label label-family fam-' + s.f, ctx.family(s.f)));
    langs(s).forEach(function (l) { head.appendChild(el('span', 'label label-type', l)); });
    head.appendChild(el('span', 'radar-ago', ago(s.last)));
    if (small) head.appendChild(toggleButton(s, false, c));
    c.appendChild(head);
    var h = el('h3'), a = link(top.url, top.n); a.lang = top.l; h.appendChild(a); c.appendChild(h);
    // Perex pod titulkem má každá karta; jen když odkaz vede na jinou událost, patří první místo jí.
    var told = !linked || linked === top;
    if (told) addExcerpt(c, top);
    // Ostatní události od nejnovější; hlavní, podle které se kauza jmenuje, je v seznamu první.
    var ev = s.ev.filter(function (e) { return e !== top && e !== linked; }).sort(function (a, b) { return b.from - a.from; });
    addLatest(c, s, [linked, ev[0]].filter(Boolean));
    var meta = el('div', 'radar-meta'), nums = el('div', 'radar-nums');
    nums.appendChild(el('strong', '', plural(s.v, t('out')))); nums.appendChild(el('span', '', plural(s.all.length, t('posts'))));
    meta.appendChild(nums); meta.appendChild(avatars(s)); meta.appendChild(strip(s)); c.appendChild(meta);
    var list = el('ol', 'radar-events');
    if (s.ev.length === 1) { list.appendChild(eventRow(s.ev[0], t('who'), !!linked, told)); c.appendChild(list); return c; }
    if (linked && linked !== top) list.appendChild(eventRow(linked, null, true));
    list.appendChild(eventRow(top, t('main'), linked === top, told));
    var shown = open[s.id] ? ev : ev.slice(0, 3);
    shown.forEach(function (e) { list.appendChild(eventRow(e)); }); c.appendChild(list);
    if (ev.length > 3) {
      var b = el('button', 'radar-more', open[s.id] ? t('less') : plural(ev.length - 3, t('more'))); b.type = 'button';
      b.addEventListener('click', function () { open[s.id] = !open[s.id]; var next = card(s, small, linked); if (c.id) next.id = c.id; c.replaceWith(next); });
      c.appendChild(b);
    }
    return c;
  }
  // Značka článku (FNV-1a z adresy). Stejně ji počítá radar/announcer.rb.
  function mark(url) {
    var h = 0x811c9dc5;
    new TextEncoder().encode(url).forEach(function (b) { h = Math.imul(h ^ b, 0x01000193); });
    return ('0000000' + (h >>> 0).toString(16)).slice(-8);
  }
  function hasFocus(e) { return e.p.some(function (p) { return mark(p.url) === focus; }); }
  // Najde kauzu z odkazu; když ji zvolené období nezachytí, prodlouží ho.
  function findFocus() {
    var raw = data.stories.filter(function (s) { return s.e.some(hasFocus); })[0], s;
    if (!raw) return null;
    var periods = [1, 3, 7].filter(function (n) { return n >= days; }), before = days;
    for (var i = 0; i < periods.length; i++) {
      days = periods[i]; s = slice(raw);
      if (s.v >= 4 && s.ev.some(hasFocus)) return s;
    }
    days = before;
    return null;
  }
  function focusCard(s) {
    var c = card(s, false, s.ev.filter(hasFocus)[0]); c.id = 'radar-focus';
    return c;
  }
  function render() {
    var first = focus && state === 'loaded' ? findFocus() : null;
    var tabs = document.getElementById('radar-tabs'), grid = document.getElementById('radar-list'), msg = document.getElementById('radar-msg');
    tabs.querySelectorAll('[data-days]').forEach(function (b) {
      b.textContent = t('d' + b.dataset.days); b.classList.toggle('is-active', +b.dataset.days === days);
      b.setAttribute('aria-pressed', +b.dataset.days === days);
    });
    grid.innerHTML = ''; msg.hidden = true;
    // Den stará data by se tvářila jako dnešní zprávy, to radši nic.
    if (state === 'loaded' && now() - data.generated_at > MAX_AGE) state = 'error';
    if (state !== 'loaded') {
      document.getElementById('radar-count').textContent = '';
      msg.hidden = false; msg.textContent = t(state === 'error' ? 'fail' : 'load');
      return;
    }
    var fam = ctx.families(), all = data.stories.map(slice).filter(function (s) { return s.v >= 4; });
    all.forEach(function (s) { s.score = score(s); });
    var list = all.filter(function (s) { return !fam.size || fam.has(s.f); })
      .sort(function (a, b) { return b.score - a.score || b.v - a.v || b.all.length - a.all.length; });
    var total = list.length; list = list.slice(0, LIMIT);
    if (first) list = list.filter(function (s) { return s.id !== first.id; });
    var shown = Math.min(total, LIMIT);
    document.getElementById('radar-count').textContent = (total > shown ? shown + ' ' + t('of') + ' ' : '') + plural(total, t('count')) + ' · ' + t('upd') + ' ' + clock(data.generated_at);
    if (first) grid.appendChild(focusCard(first));
    else if (focus) grid.appendChild(el('p', 'radar-gone', t('gone')));
    if (!list.length && !first) { msg.hidden = false; msg.textContent = t(all.length ? 'family' : 'none'); return; }
    // Velká karta podle počtu vydavatelů, ne podle pořadí; hranice roste s délkou období.
    list.forEach(function (s) { grid.appendChild(s.v >= FULL_MIN[days] ? card(s) : wide[s.id] ? card(s, true) : row(s)); });
    if (first && scroll) { scroll = false; document.getElementById('radar-focus').scrollIntoView(); }
  }
  function load() {
    tried = now();
    return fetch('radar.json', { cache: 'no-cache' }).then(function (r) { if (!r.ok) throw new Error(r.status); return r.json(); });
  }
  // Otevřená stránka si novější data dotáhne sama, po návratu na ni i každou hodinu.
  // Při čtení rozbalené události seznam pod rukama nepřekreslí a když se nahrání nepovede, zůstanou zobrazená předchozí data.
  function refresh(reading) {
    if (document.hidden || !ctx.active() || state === 'loading' || state === 'idle') return;
    if (now() - tried < RETRY || (state === 'loaded' && now() - data.generated_at < FRESH)) return;
    if (reading && document.querySelector('#radar-list details[open]:not([data-auto])')) return;
    load().then(function (d) {
      var changed = !data || d.generated_at !== data.generated_at;
      data = d; state = 'loaded';
      if (changed || now() - d.generated_at > MAX_AGE) render();
    }).catch(function () {});
  }
  window.RadarView = {
    // Období pro adresu stránky (days=7); bez parametru jen vrátí aktuální.
    days: function (n) { if (FULL_MIN[n]) days = +n; return days; },
    // Značka článku z odkazu; bez parametru jen vrátí aktuální, null ji zruší.
    story: function (m) {
      if (m !== undefined) { focus = /^[0-9a-f]{8}$/.test(m || '') ? m : null; scroll = !!focus; topics = null; }
      return focus;
    },
    init: function (c) {
      ctx = c;
      document.querySelectorAll('#radar-tabs [data-days]').forEach(function (b) {
        b.addEventListener('click', function () { days = +b.dataset.days; focus = null; render(); ctx.changed(); });
      });
      document.addEventListener('visibilitychange', function () { refresh(false); });
      setInterval(function () { refresh(true); }, 60 * 1000);
    },
    show: function () {
      var chosen = Array.from(ctx.families()).sort().join();
      if (topics !== null && topics !== chosen) focus = null;
      topics = chosen;
      if (state === 'idle' || state === 'error') {
        state = 'loading';
        load().then(function (d) { data = d; state = 'loaded'; render(); if (focus) ctx.changed(); }).catch(function () { state = 'error'; render(); });
      }
      render();
    }
  };
})();
