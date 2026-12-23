// The daily review on the download page (see playlist-review.ps1). Answers wait in this browser
// and in page-changes.json until the hourly run has stored them.
window.plexReview = (() => {
  const section = document.getElementById('review');
  if (!section) return { read: () => [], busy: () => false, start() { } };
  const DAILY = 15;
  const get = id => document.getElementById('review-' + id);
  const data = JSON.parse(get('data').textContent);
  const load = (key, other) => { try { return JSON.parse(localStorage.getItem(key)) || other; } catch { return other; } };
  const read = () => load('plex-balancer-review', []);
  const write = list => localStorage.setItem('plex-balancer-review', JSON.stringify(list));
  // Everything up to this moment is already part of the page.
  write(read().filter(e => e.at > data.applied));

  const shows = new Map(), base = new Map();
  const cards = [...section.querySelectorAll('[data-review]')];
  for (const card of cards) shows.set(card.dataset.review, { title: card.querySelector('.title').textContent });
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
  const day = () => { const d = load('plex-balancer-review-day', {}); return d.day === today() ? d : { day: today(), done: 0, goal: DAILY }; };
  const setDay = d => localStorage.setItem('plex-balancer-review-day', JSON.stringify(d));

  let saved = () => { }, touched = 0;
  const undo = [];
  const put = (id, choice, next = false) => {
    const list = read(), last = [data.applied, ...list.map(e => e.at)].sort().pop();
    // Later than every earlier answer, even if the clock was set back.
    const at = new Date(Math.max(Date.now(), last ? Date.parse(last) + 1 : 0)).toISOString();
    write([...list.filter(e => e.id !== id), { at, id, title: shows.get(id).title, choice, next }]);
    touched = Date.now();
    draw();
    saved();
  };
  const focus = () => { const at = cards.find(c => !c.hidden) || get('done'); at.focus({ preventScroll: true }); };
  const answer = (choice, next) => {
    const card = cards.find(c => !c.hidden);
    if (!card) return;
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
  const answers = [['Keep', 'keep'], ['Consider next', 'keep', true], ['Remove', 'remove'], ['Not sure', 'later']];
  for (const card of cards) {
    card.querySelector('.choose').append(...answers.map(([label, choice, next]) => {
      const node = button(label, shows.get(card.dataset.review).title, () => answer(choice, next));
      node.dataset.choice = next ? 'next' : choice;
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
      if (c.next) what.append(make('span', 'facts', 'In Shows to consider'));
      acts.append(...tools(id, c, s.title));
      row.append(what, acts);
      return row;
    }));
  };
  const lists = now => {
    const of = choice => [...now].filter(([id, c]) => c.choice === choice && shows.has(id)).sort((a, b) => shows.get(a[0]).title.localeCompare(shows.get(b[0]).title));
    rows(get('kept'), of('keep'), (id, c, name) => [
      button(c.next ? 'Stop considering' : 'Consider next', name, () => put(id, 'keep', !c.next)),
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
    for (const card of cards) card.hidden = finished || card !== open[0];
    const end = get('done');
    end.hidden = !finished && open.length > 0;
    end.querySelector('strong').textContent = !left ? 'The whole list is reviewed' : finished ? 'Done for today' : 'No more shows ready';
    end.querySelector('p').textContent = !left ? 'Nothing is left to decide.' : finished ? `${left} shows are left. ` + (open.length ? `See you tomorrow, or go on with ${Math.min(DAILY, open.length)} more now.` : 'The next hourly run prepares more, if you want to go on today.') : 'The next hourly run prepares more.';
    end.querySelector('button').hidden = !finished || !open.length;
    get('undo').hidden = !undo.length;
    get('copy').disabled = !removed;
    lists(now);
  };
  // Beside the card there is room for both lists.
  if (matchMedia('(min-width: 1700px)').matches) for (const kind of ['kept', 'removed']) get(kind).open = true;
  get('done').querySelector('button').onclick = () => { const d = day(); d.goal = d.done + DAILY; setDay(d); touched = Date.now(); draw(); focus(); };
  get('undo').onclick = back;
  for (const kind of ['kept', 'removed']) get(kind).ontoggle = () => lists(choices());
  get('copy').onclick = async () => {
    const list = [...choices()].filter(([, c]) => c.choice === 'remove').map(([id]) => ({ id, title: shows.get(id).title }));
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
    const act = { k: () => answer('keep'), c: () => answer('keep', true), r: () => answer('remove'), n: () => answer('later'), u: back }[event.key.toLowerCase()];
    if (act) { event.preventDefault(); act(); }
  });
  return {
    read,
    // The page must not reload in the middle of a review.
    busy: () => Date.now() - touched < 600000,
    start(save) { saved = save; section.hidden = false; draw(); }
  };
})();
