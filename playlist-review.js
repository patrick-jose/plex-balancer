// The daily reviews, of shows and of movies, on the download page (see playlist-review.ps1). Answers wait in this browser
// and in page-changes.json until the hourly run has stored them.
window.plexReview = (() => {
  // Of each 30 titles a day, 5 are popular ones and 5 are Brazilian, both from outside the user's lists.
  const DAILY = 30, POPULAR = 5, BRAZIL = 5;
  // The page's own list of movies to download, given by start().
  let films = { add() { }, cancel() { } };
const reviewOf = (prefix, ofMovies, changed) => {
  const section = document.getElementById(prefix);
  if (!section) return null;
  const noun = ofMovies ? 'movie' : 'show', key = 'plex-balancer-review' + (ofMovies ? '-movies' : '');
  const get = id => document.getElementById(prefix + '-' + id);
  const data = JSON.parse(get('data').textContent);
  const load = (key, other) => { try { return JSON.parse(localStorage.getItem(key)) || other; } catch { return other; } };
  const read = () => load(key, []);
  const write = list => localStorage.setItem(key, JSON.stringify(list));
  // Everything up to this moment is already part of the page.
  write(read().filter(e => e.at > data.applied));

  const shows = new Map(), base = new Map();
  const cards = [...section.querySelectorAll('[data-review]')];
  for (const card of cards) shows.set(card.dataset.review, { title: card.querySelector('.title').textContent, year: +card.dataset.year || 0 });
  for (const kind of ['kept', 'removed']) {
    for (const s of data[kind]) {
      shows.set(s.id, s);
      base.set(s.id, { choice: kind === 'kept' ? 'keep' : 'remove', next: s.next });
    }
  }
  const settled = c => !!c && (c.choice === 'keep' || c.choice === 'remove');
  const choices = () => {
    const now = new Map(base);
    for (const e of read()) if (e.choice === 'clear') now.delete(e.id); else now.set(e.id, e);
    return now;
  };
  const today = () => { const d = new Date(); return [d.getFullYear(), d.getMonth() + 1, d.getDate()].join('-'); };
  const day = () => { const d = load(key + '-day', {}); return d.day === today() ? { ...d, goal: Math.ceil(d.goal / DAILY) * DAILY } : { day: today(), done: 0, goal: DAILY }; };
  const kindOf = card => 'popular' in card.dataset ? 'popular' : 'brazil' in card.dataset ? 'brazil' : 'own';
  // Where the day's title number n comes from: random places, the same ones after a reload.
  const kindAt = (d, n) => {
    const from = n - n % DAILY, mix = i => {
      let h = 2166136261;
      for (const c of `${key} ${d.day} ${i}`) h = Math.imul(h ^ c.charCodeAt(0), 16777619);
      h = Math.imul(h ^ h >>> 16, 2246822507);
      h = Math.imul(h ^ h >>> 13, 3266489909);
      return (h ^ h >>> 16) >>> 0;
    };
    const place = Array.from({ length: DAILY }, (_, i) => from + i).sort((a, b) => mix(a) - mix(b)).indexOf(n);
    return place < POPULAR ? 'popular' : place < POPULAR + BRAZIL ? 'brazil' : 'own';
  };
  const setDay = d => localStorage.setItem(key + '-day', JSON.stringify(d));

  let saved = () => { }, touched = 0;
  const undo = [];
  const put = (id, choice, next = false) => {
    const list = read(), last = [data.applied, ...list.map(e => e.at)].sort().pop();
    // Later than every earlier answer, even if the clock was set back.
    const at = new Date(Math.max(Date.now(), last ? Date.parse(last) + 1 : 0)).toISOString();
    write([...list.filter(e => e.id !== id), { at, id, title: shows.get(id).title, choice, next }]);
    touched = Date.now();
    if (ofMovies) films[next ? 'add' : 'cancel']((shows.get(id).title + ' ' + (shows.get(id).year || '')).trim());
    draw();
    saved();
  };
  const focus = () => { const at = cards.find(c => !c.hidden) || get('done'); at.focus({ preventScroll: true }); };
  const answer = (choice, next) => {
    const card = cards.find(c => !c.hidden);
    if (!card || next && 'known' in card.dataset) return;
    const d = day();
    d.done++;
    setDay(d);
    undo.push(card.dataset.review);
    put(card.dataset.review, choice, next);
    focus();
  };
  const back = () => {
    const id = undo.pop();
    if (!id) return;
    const d = day();
    d.done = Math.max(0, d.done - 1);
    setDay(d);
    // The same card comes back at once.
    const card = cards.find(c => c.dataset.review === id);
    cards.splice(cards.indexOf(card), 1);
    cards.unshift(card);
    put(id, 'clear');
    focus();
  };

  const make = (tag, className, text) => Object.assign(document.createElement(tag), { className, textContent: text });
  const button = (label, name, action) => {
    const node = make('button', 'drop', label);
    node.type = 'button';
    if (name) node.setAttribute('aria-label', label + ': ' + name);
    node.onclick = action;
    return node;
  };
  const answers = [['Keep', 'keep'], [ofMovies ? 'Add to downloads' : 'Consider next', 'keep', true], ['Remove', 'remove'], ['Not sure', 'later']];
  for (const card of cards) {
    card.querySelector('.choose').append(...answers.map(([label, choice, next]) => {
      const node = button(label, shows.get(card.dataset.review).title, () => answer(choice, next));
      node.dataset.choice = next ? 'next' : choice;
      // Shown but off, so the other answers keep their places.
      node.disabled = !!next && 'known' in card.dataset;
      return node;
    }));
  }
  const rows = (box, list, tools) => {
    box.querySelector('summary .date').textContent = list.length;
    // Hundreds of rows are only built when they are looked at.
    if (!box.open) return;
    box.querySelector('ul').replaceChildren(...list.map(([id, c]) => {
      const s = shows.get(id), row = make('li', '', ''), what = make('div', 'what', ''), acts = make('div', 'acts', '');
      what.append(make('span', 'title', s.title + (s.year ? ` (${s.year})` : '')));
      if (c.next) what.append(make('span', 'facts', ofMovies ? 'Added to your download list' : 'In Shows to consider'));
      acts.append(...tools(id, c, s.title));
      row.append(what, acts);
      return row;
    }));
  };
  const lists = now => {
    const of = choice => [...now].filter(([id, c]) => c.choice === choice && shows.has(id)).sort((a, b) => shows.get(a[0]).title.localeCompare(shows.get(b[0]).title));
    rows(get('kept'), of('keep'), (id, c, name) => [
      // Once in the download list, a movie is removed there.
      ...ofMovies && c.next ? [] : [button(ofMovies ? 'Add to downloads' : c.next ? 'Stop considering' : 'Consider next', name, () => put(id, 'keep', !c.next))],
      button('Remove', name, () => put(id, 'remove')), button('Review again', name, () => put(id, 'clear'))]);
    rows(get('removed'), of('remove'), (id, c, name) => [button('Keep instead', name, () => put(id, 'keep')), button('Review again', name, () => put(id, 'clear'))]);
  };
  const draw = () => {
    const now = choices(), d = day();
    let left = data.left, kept = 0, removed = 0;
    for (const id of new Set([...base.keys(), ...now.keys()])) left += settled(base.get(id)) - settled(now.get(id));
    for (const c of now.values()) { kept += c.choice === 'keep'; removed += c.choice === 'remove'; }
    get('count').textContent = `${left} left to review \u00b7 ${kept} kept \u00b7 ${removed} to remove \u00b7 ${d.done} of ${d.goal} today`;
    get('day').max = d.goal;
    get('day').value = d.done;
    const open = cards.filter(c => !now.has(c.dataset.review)), finished = d.done >= d.goal;
    const kind = kindAt(d, d.done), next = open.find(c => kindOf(c) === kind) || open.find(c => kindOf(c) === 'own') || open[0];
    for (const card of cards) card.hidden = finished || card !== next;
    const end = get('done');
    end.hidden = !finished && open.length > 0;
    end.querySelector('strong').textContent = !left ? 'The whole list is reviewed' : finished ? 'Done for today' : `No more ${noun}s ready`;
    end.querySelector('p').textContent = !left ? 'Nothing is left to decide.' : finished ? `${left} ${noun}s are left. ` + (open.length ? `See you tomorrow, or go on with ${Math.min(DAILY, open.length)} more now.` : 'The next hourly run prepares more, if you want to go on today.') : 'The next hourly run prepares more.';
    end.querySelector('button').hidden = !finished || !open.length;
    get('undo').hidden = !undo.length;
    if (get('copy')) get('copy').disabled = !removed;
    lists(now);
    changed();
  };
  // Beside the card there is room for both lists.
  if (matchMedia('(min-width: 1200px)').matches) for (const kind of ['kept', 'removed']) get(kind).open = true;
  get('done').querySelector('button').onclick = () => { const d = day(); d.goal = d.done + DAILY; setDay(d); touched = Date.now(); draw(); focus(); };
  get('undo').onclick = back;
  for (const kind of ['kept', 'removed']) get(kind).ontoggle = () => lists(choices());
  if (get('copy')) get('copy').onclick = async () => {
    // A popular or Brazilian title was never on the JustWatch list.
    const listed = id => !cards.some(c => c.dataset.review === id && kindOf(c) !== 'own');
    const list = [...choices()].filter(([id, c]) => c.choice === 'remove' && listed(id)).map(([id]) => ({ id, title: shows.get(id).title }));
    const told = get('removed').querySelector('[role=status]');
    const text = data.script.replace('/*REMOVE*/[]', () => JSON.stringify(list));
    let copied = true;
    try { await navigator.clipboard.writeText(text); }
    catch {
      // Some browsers refuse that; copying a selection still works.
      const box = Object.assign(document.createElement('textarea'), { value: text });
      section.append(box);
      box.select();
      copied = document.execCommand('copy');
      box.remove();
    }
    told.textContent = copied ? `Copied, with ${list.length} show${list.length === 1 ? '' : 's'}.` : 'The browser did not allow copying. Click the page and try again.';
  };
  section.addEventListener('keydown', event => {
    if (event.ctrlKey || event.altKey || event.metaKey || event.repeat || event.target.closest('details')) return;
    const act = { k: () => answer('keep'), [ofMovies ? 'd' : 'c']: () => answer('keep', true), r: () => answer('remove'), n: () => answer('later'), u: back }[event.key.toLowerCase()];
    if (act) { event.preventDefault(); act(); }
  });
  return { section, name: ofMovies ? 'Movies' : 'Shows', read, day, cutoff: data.applied, write: list => { write(list); draw(); }, touched: () => touched, start(save) { saved = save; draw(); } };
};

  const tabs = document.getElementById('review-tabs');
  const label = () => {
    if (tabs) reviews.forEach((r, i) => { const d = r.day(); tabs.children[i].querySelector('span').textContent = `${d.done} of ${d.goal}`; });
  };
  const shows = reviewOf('review', false, () => label()), movies = reviewOf('movie-review', true, () => label());
  const reviews = [shows, movies].filter(Boolean);
  const pick = review => {
    for (const r of reviews) r.section.hidden = r !== review;
    if (tabs) reviews.forEach((r, i) => tabs.children[i].setAttribute('aria-pressed', r === review));
  };
  if (tabs) {
    tabs.append(...reviews.map(r => {
      const tab = Object.assign(document.createElement('button'), { type: 'button', textContent: r.name });
      tab.append(document.createElement('span'));
      tab.onclick = () => { sessionStorage.setItem('plex-balancer-review-tab', r.name); pick(r); };
      return tab;
    }));
  }
  return {
    // Absent when that review is not on the page.
    shows, movies,
    // The page must not reload in the middle of a review.
    busy: () => reviews.some(r => Date.now() - r.touched() < 600000),
    start(save, list) {
      films = list;
      for (const r of reviews) r.start(save);
      const open = r => { const d = r.day(); return d.done < d.goal; };
      // The tab used last, or the first one not finished today.
      if (reviews.length) pick(reviews.find(r => r.name === sessionStorage.getItem('plex-balancer-review-tab')) || reviews.find(open) || reviews[0]);
    }
  };
})();
