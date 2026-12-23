// Saves the JustWatch "haven't started" shows as justwatch-list.json in the Downloads folder.
// Paste it in the browser console (F12) of the signed-in page justwatch.com/br/lists/tv-show-tracking.
// The next hourly run reads the file, or run justwatch-import.ps1.
//
// As it is, it only reads the list. Copied with "Copy JustWatch cleanup" on the download page it
// also carries the shows marked there, and first asks how many of those to remove from JustWatch.
//
// JustWatch has no public way to do this, so it repeats the page's own requests with the
// sign-in saved in this browser. That is sent only to JustWatch and is not put in the file.
(async () => {
  const remove = /*REMOVE*/[];
  const say = text => console.log('%c' + text, 'font-size: 14px; font-weight: bold');
  const wait = ms => new Promise(done => setTimeout(done, ms));
  if (!/(^|\.)justwatch\.com$/.test(location.hostname)) return say('Open your JustWatch list first, then run this there.');

  // Firebase, which JustWatch signs in with, keeps the session in this site's own storage.
  const session = async () => {
    const names = (await indexedDB.databases()).map(d => d.name);
    const saved = !names.includes('firebaseLocalStorageDb') ? [] : await new Promise((done, failed) => {
      const open = indexedDB.open('firebaseLocalStorageDb');
      open.onerror = () => failed(open.error);
      open.onsuccess = () => {
        const db = open.result;
        if (!db.objectStoreNames.contains('firebaseLocalStorage')) { db.close(); return done([]); }
        const all = db.transaction('firebaseLocalStorage').objectStore('firebaseLocalStorage').getAll();
        all.onsuccess = () => { db.close(); done(all.result); };
        all.onerror = () => { db.close(); failed(all.error); };
      };
    });
    const user = saved.find(s => String(s.fbase_key).startsWith('firebase:authUser:'));
    return user && user.value.stsTokenManager;
  };
  let key;
  try { key = await session(); }
  catch (error) { return say('Nothing was done: the sign-in could not be read. ' + error); }
  if (!key) return say('Nothing was done: you are not signed in to JustWatch in this browser.');
  if (key.expirationTime < Date.now() + 120000) return say('Nothing was done: the sign-in needs a refresh. Reload the page, wait 10 seconds and run this again.');

  const headers = { 'content-type': 'application/json', authorization: 'Bearer ' + key.accessToken };
  const ask = async (operationName, query, variables) => {
    const answer = await fetch('https://apis.justwatch.com/graphql', { method: 'POST', headers, body: JSON.stringify({ operationName, query, variables }) });
    if (!answer.ok) throw new Error('JustWatch answered ' + answer.status);
    const body = await answer.json();
    if (body.errors) throw new Error(body.errors[0].message);
    return body.data;
  };

  if (remove.length) {
    const names = remove.slice(0, 20).map(s => s.title).join('\n') + (remove.length > 20 ? `\n... and ${remove.length - 20} more` : '');
    const count = Math.min(remove.length, parseInt(prompt(`Marked for removal from JustWatch: ${remove.length}\n\n${names}\n\nHow many should be removed now, from the top? Try 1 first.`, '1'), 10));
    if (!(count > 0)) return say('Nothing was removed.');
    let done = 0;
    try {
      for (const { id, title } of remove.slice(0, count)) {
        const variables = { input: { id, state: false } };
        // A show is in this list when it is tracked or on the watchlist, so both must go.
        await ask('SetInWatchlist', 'mutation SetInWatchlist($input: SetInTitleListInput!) { setInWatchlistV2(input: $input) { title { id watchlistEntryV2 { createdAt } } } }', variables);
        await wait(400);
        const after = (await ask('setInTvShowTracking', 'mutation setInTvShowTracking($input: SetInTitleListInput!) { setInTvShowTracking(input: $input) { title { id ... on Show { tvShowTrackingEntry { createdAt } watchlistEntryV2 { createdAt } } } } }', variables)).setInTvShowTracking.title;
        if (after.id !== id || after.tvShowTrackingEntry || after.watchlistEntryV2) throw new Error(`"${title}" is still on JustWatch`);
        done++;
        say(`Removed ${done} of ${count}: ${title}`);
        await wait(400);
      }
    }
    catch (error) { say(`Stopped after ${done} removed: ${error.message}`); }
  }

  say('Reading your JustWatch list...');
  const query = `query GetTVShowTracking($country: Country!, $language: Language!, $viewType: TvShowTrackingType!, $sortBy: TvShowTrackingSorting! = LAST_ADDED, $cursor: String, $first: Int!, $filter: TitleFilter) {
    tvShowTracking(after: $cursor, country: $country, filter: $filter, sortBy: $sortBy, first: $first, viewType: $viewType) {
      totalCount
      pageInfo { endCursor hasNextPage }
      edges { node { __typename ... on Show {
        id
        watchlistEntryV2 { createdAt }
        tvShowTrackingEntry { createdAt }
        content(country: $country, language: $language) { title originalTitle originalReleaseYear fullPath externalIds { imdbId tmdbId } }
      } } }
    }
  }`;
  const shows = new Map();
  let cursor = '', total = 0;
  try {
    for (;;) {
      const page = (await ask('GetTVShowTracking', query, { country: 'BR', language: 'en', viewType: 'NOT_STARTED', first: 20, cursor, filter: { includeTitlesWithoutUrl: true } })).tvShowTracking;
      total = page.totalCount;
      for (const { node } of page.edges) {
        if (!node.id) continue;
        const c = node.content, ids = c.externalIds || {};
        shows.set(node.id, {
          id: node.id, title: c.title, original: c.originalTitle || '', year: c.originalReleaseYear || 0, path: c.fullPath || '',
          tmdbId: ids.tmdbId || '', imdbId: ids.imdbId || '', watchlist: !!node.watchlistEntryV2, tracked: !!node.tvShowTrackingEntry
        });
      }
      say(`${shows.size} of ${total} shows read`);
      if (!page.pageInfo.hasNextPage) break;
      if (!page.pageInfo.endCursor || page.pageInfo.endCursor === cursor) throw new Error('the list stopped halfway');
      cursor = page.pageInfo.endCursor;
      await wait(400);
    }
  }
  catch (error) { return say(`The list was not saved: ${error.message}. ${shows.size} of ${total} shows had been read.`); }

  const file = { app: 'plex-balancer-justwatch', at: new Date().toISOString(), total, shows: [...shows.values()] };
  const link = document.createElement('a');
  link.href = URL.createObjectURL(new Blob([JSON.stringify(file, null, 1)], { type: 'application/json' }));
  link.download = 'justwatch-list.json';
  link.click();
  say(`Done: ${shows.size} shows saved in Downloads as justwatch-list.json.`);
  if (shows.size !== total) say(`JustWatch says ${total}, so ${total - shows.size} could not be read.`);
})();
