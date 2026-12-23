// Copies this browser's JustWatch sign-in to the clipboard, where justwatch-sync.ps1 -Setup is
// waiting for it. Run it only in the console (F12) of your signed-in justwatch.com page. It sends nothing.
const plexCopy = copy;
(async () => {
  const say = text => console.log('%c' + text, 'font-size: 14px; font-weight: bold');
  if (!/(^|\.)justwatch\.com$/.test(location.hostname)) return say('Open justwatch.com first, then run this there.');
  const saved = await new Promise((done, failed) => {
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
  if (!user) return say('You are not signed in to JustWatch in this browser.');
  const text = JSON.stringify({ app: 'plex-balancer-justwatch-signin', key: user.fbase_key.split(':')[2], refresh: user.value.stsTokenManager.refreshToken });
  plexCopy(text);
  // In case the console may not copy by itself.
  document.addEventListener('click', () => navigator.clipboard.writeText(text), { once: true, capture: true });
  say('Copied. The setup finishes by itself in a few seconds. If it does not, click once anywhere on this page.');
})();
