// The Star Wars section of the download page (see playlist-starwars.ps1). Marks wait in this
// browser and in page-changes.json until the hourly run has stored them.
window.plexStarWars = (() => {
  const section = document.getElementById('starwars');
  if (!section) return { start() { } };
  const KEY = 'plex-balancer-starwars', applied = section.dataset.applied;
  const read = () => { try { return JSON.parse(localStorage.getItem(KEY)) || []; } catch { return []; } };
  const write = list => localStorage.setItem(KEY, JSON.stringify(list));
  // Everything up to this moment is already part of the page.
  write(read().filter(e => e.at > applied));

  const rows = [...section.querySelectorAll('[data-title]')], cards = new Map([...section.querySelectorAll('[data-saga]')].map(c => [c.dataset.saga, c]));
  const base = new Map(rows.map(r => [r, { ...r.dataset }]));
  let saved = () => { };
  const put = (id, watched) => {
    const list = read(), last = [applied, ...list.map(e => e.at)].sort().pop();
    // Later than every earlier mark, even if the clock was set back.
    const at = new Date(Math.max(Date.now(), last ? Date.parse(last) + 1 : 0)).toISOString();
    write([...list.filter(e => e.id !== id), { at, id, watched }]);
    draw();
    saved();
  };
  const button = (id, name, watched) => {
    const label = watched ? 'Mark watched' : 'Undo', node = Object.assign(document.createElement('button'), { type: 'button', className: 'drop', textContent: label });
    node.dataset.mark = '';
    node.setAttribute('aria-label', (watched ? 'Mark as watched: ' : 'Not watched: ') + name);
    node.onclick = () => put(id, watched);
    return node;
  };
  const draw = () => {
    const marks = new Map(read().map(e => [e.id, e.watched])), open = [];
    let done = 0, out = 0, minutes = 0;
    for (const old of section.querySelectorAll('[data-mark]')) old.remove();
    for (const row of rows) {
      const was = base.get(row), id = was.title, name = row.querySelector('.title').textContent, mark = marks.get(id);
      let state = was.state, act = was.button, say = was.say;
      if (mark === true && state === 'open') { state = 'done'; act = 'undo'; say = 'Watched'; }
      else if (mark === false && state === 'done' && act === 'undo') { state = 'open'; act = 'mark'; say = ''; }
      row.dataset.state = state;
      row.querySelector('.saga-state').textContent = say;
      if (act) row.append(button(id, name, act === 'mark'));
      if (state === 'future') continue;
      out++;
      if (state === 'done') done++; else { open.push(row); minutes += +was.minutes; }
    }
    for (const row of rows) row.toggleAttribute('aria-current', false);
    if (open.length) open[0].setAttribute('aria-current', 'step');
    for (const card of cards.values()) card.hidden = true;
    // A title reopened just now has no card until the next hourly run.
    open.map(r => cards.get(r.dataset.title)).filter(Boolean).slice(0, 2).forEach((card, i) => {
      card.hidden = false;
      card.querySelector('.saga-step').textContent = i ? 'Up next' : 'You are here';
      card.querySelector('.acts').append(button(card.dataset.saga, card.querySelector('.title').textContent, true));
    });
    document.getElementById('saga-done').hidden = open.length > 0;
    document.getElementById('saga-count').textContent = `${done} of ${out} watched` + (minutes ? `, about ${minutes < 60 ? minutes + ' min' : Math.round(minutes / 60) + ' h'} to go` : '');
    section.querySelector('.head progress').value = done;
  };
  return { read, cutoff: applied, write: list => { write(list); draw(); }, start(save) { saved = save; draw(); } };
})();
