/* Supabase backend adapter for the Project Board (index.html, setup.html).
   The page was written against a Firestore-style API; this file gives it the same shape on Supabase:

     PB.ready / PB.error
     PB.db                       doc('col/id').get/set/update/delete, collection(c).where(f,'==',v).get/onSnapshot, batch()
                                 Snapshots: snap.exists, snap.data(), snap.docs[] with .id
     PB.files.upload(file, by)   -> {id, url:'', sizeBytes}  (Supabase Storage, private bucket "attachments", 5 MB)
     PB.isStoredFile(entry) / PB.openFile(id, name)
     PB.downloads.save({filename, data})
     PB.signIn(user, hash) -> true/false     PB.restore() -> username or null     PB.signOut()
     PB.createLogin(user, hash) -> {uid, email}   (creates a sign-in, or resets the password of an existing one)
     PB.updatePassword(hash)     PB.changePassword(currentHash, newHash)
     PB.isSetup()                PB.setupFirstAdmin(user, hash)

   Storage model: table public.pb_docs (col, id, data jsonb). Reads use row-level security; every write goes
   through the pb_write() database function, which applies a batch in one transaction and checks permissions.
   Live updates: one Realtime channel on pb_docs; a change to a collection re-reads every listener on it.
   Passwords arrive already SHA-256 hashed by the page. */
(function(){
  var PB = window.PB = {ready: false, error: ''};
  var cfg = window.PB_SUPABASE;
  if (!window.supabase || typeof window.supabase.createClient !== 'function') {
    PB.error = 'The Supabase library did not load. Check the internet connection and reload.';
    return;
  }
  if (!cfg || !cfg.url || !cfg.anonKey) { PB.error = 'The board is not configured yet: fill in sb-config.js.'; return; }

  var BUCKET = cfg.bucket || 'attachments';
  var MAX_FILE = 5 * 1024 * 1024;
  var PAGE = 1000;
  var sb = window.supabase.createClient(cfg.url, cfg.anonKey, {
    auth: {persistSession: true, autoRefreshToken: true, storageKey: 'pb-auth'}
  });

  function pbError(e, fallback){
    if (e && e.code && /^[a-z-]+$/.test(e.code)) return e;
    var err = new Error((e && e.message) || fallback || 'Request failed');
    var c = e && e.code;
    err.code = c === '42501' ? 'permission-denied'
      : c === 'P0002' ? 'not-found'
      : c === '22023' ? 'invalid-argument'
      : (e && e.hint === 'already-setup') ? 'already-setup'
      : /fetch|network/i.test(err.message) ? 'unavailable'
      : (c || 'unknown');
    err.details = e;
    return err;
  }
  function plain(v){ return v === undefined ? undefined : JSON.parse(JSON.stringify(v)); }
  function rand(n){
    var s = '', abc = 'abcdefghijklmnopqrstuvwxyz0123456789', a = new Uint8Array(n);
    crypto.getRandomValues(a);
    for (var i = 0; i < n; i++) s += abc[a[i] % abc.length];
    return s;
  }
  function splitPath(path){
    var parts = String(path).split('/');
    if (parts.length < 2 || parts.length % 2 || parts.some(function(p){ return !p; })) throw pbError({code: '22023', message: 'Invalid document path: ' + path});
    return {col: parts.slice(0, -1).join('/'), id: parts[parts.length - 1]};
  }

  /* ---------- snapshots ---------- */
  function DocSnap(id, data){ this.id = id; this.exists = data != null; this._d = data; }
  DocSnap.prototype.data = function(){ return this._d == null ? undefined : plain(this._d); };
  function QuerySnap(rows){
    this.docs = rows.map(function(r){ return new DocSnap(r.id, r.data); });
    this.size = this.docs.length;
    this.empty = !this.size;
  }
  QuerySnap.prototype.forEach = function(fn){ this.docs.forEach(fn); };

  /* ---------- writes ---------- */
  var touched = {};
  function write(ops){
    return sb.rpc('pb_write', {ops: ops}).then(function(r){
      if (r.error) throw pbError(r.error, 'Could not save');
      /* Refresh open listeners right away; Realtime confirms shortly after. */
      ops.forEach(function(o){ touched[splitPath(o.path).col] = true; });
      refreshTouched();
    });
  }
  function DocRef(path){ this.path = path; var p = splitPath(path); this.col = p.col; this.id = p.id; }
  DocRef.prototype.get = function(){
    var self = this;
    return sb.from('pb_docs').select('data').eq('col', this.col).eq('id', this.id).maybeSingle().then(function(r){
      if (r.error) throw pbError(r.error, 'Could not read');
      return new DocSnap(self.id, r.data ? r.data.data : null);
    });
  };
  DocRef.prototype.set = function(data){ return write([{op: 'set', path: this.path, data: plain(data) || {}}]); };
  DocRef.prototype.update = function(data){ return write([{op: 'update', path: this.path, data: plain(data) || {}}]); };
  DocRef.prototype.delete = function(){ return write([{op: 'delete', path: this.path}]); };

  function Batch(){ this.ops = []; }
  Batch.prototype.set = function(ref, data){ this.ops.push({op: 'set', path: ref.path, data: plain(data) || {}}); return this; };
  Batch.prototype.update = function(ref, data){ this.ops.push({op: 'update', path: ref.path, data: plain(data) || {}}); return this; };
  Batch.prototype.delete = function(ref){ this.ops.push({op: 'delete', path: ref.path}); return this; };
  Batch.prototype.commit = function(){ return this.ops.length ? write(this.ops) : Promise.resolve(); };

  /* ---------- queries ---------- */
  function fetchRows(col, field, value){
    var out = [];
    function page(from){
      var q = sb.from('pb_docs').select('id,data').eq('col', col).order('id').range(from, from + PAGE - 1);
      if (field) q = q.eq('data->>' + field, String(value));
      return q.then(function(r){
        if (r.error) throw pbError(r.error, 'Could not read');
        out = out.concat(r.data || []);
        return r.data && r.data.length === PAGE ? page(from + PAGE) : out;
      });
    }
    return page(0);
  }
  function CollRef(col, field, value){ this.col = col; this.field = field || null; this.value = value; }
  CollRef.prototype.doc = function(id){ return new DocRef(this.col + '/' + id); };
  CollRef.prototype.where = function(field, op, value){
    if (op !== '==') throw pbError({code: '22023', message: 'Only == filters are supported'});
    if (this.field) throw pbError({code: '22023', message: 'Only one filter is supported'});
    return new CollRef(this.col, field, value);
  };
  CollRef.prototype.get = function(){
    return fetchRows(this.col, this.field, this.value).then(function(rows){ return new QuerySnap(rows); });
  };

  /* ---------- live listeners ---------- */
  var listeners = [];
  var channel = null;
  var refreshTimer = null;

  function runListener(l){
    if (l.dead) return;
    var seq = ++l.seq;
    fetchRows(l.col, l.field, l.value).then(function(rows){
      if (!l.dead && seq === l.seq) l.next(new QuerySnap(rows));
    }, function(err){
      if (!l.dead && seq === l.seq && l.error) l.error(err);
    });
  }
  function refreshTouched(){
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(function(){
      var cols = touched; touched = {};
      listeners.forEach(function(l){ if (cols[l.col]) runListener(l); });
    }, 120);
  }
  function ensureChannel(){
    if (channel) return;
    channel = sb.channel('pb-docs-' + rand(6))
      .on('postgres_changes', {event: '*', schema: 'public', table: 'pb_docs'}, function(payload){
        var row = (payload.new && payload.new.col) ? payload.new : payload.old;
        if (row && row.col) { touched[row.col] = true; refreshTouched(); }
      })
      .subscribe(function(status){
        /* After a (re)connect, re-read everything in case changes were missed while offline. */
        if (status === 'SUBSCRIBED') listeners.forEach(runListener);
      });
  }
  function stopChannel(){
    if (channel) { try { sb.removeChannel(channel); } catch (e) {} channel = null; }
  }
  CollRef.prototype.onSnapshot = function(next, error){
    var l = {col: this.col, field: this.field, value: this.value, next: next, error: error, seq: 0, dead: false};
    listeners.push(l);
    ensureChannel();
    runListener(l);
    return function(){
      l.dead = true;
      listeners = listeners.filter(function(x){ return x !== l; });
      if (!listeners.length) stopChannel();
    };
  };

  PB.db = {
    doc: function(path){ return new DocRef(path); },
    collection: function(col){ return new CollRef(col); },
    batch: function(){ return new Batch(); }
  };

  /* ---------- sign in ---------- */
  function isBadLogin(err){
    return !!err && (err.status === 400 || /invalid login credentials|invalid_credentials|email not confirmed/i.test((err.code || '') + ' ' + (err.message || '')));
  }
  function syncRealtimeAuth(session){
    try { if (session && sb.realtime && sb.realtime.setAuth) sb.realtime.setAuth(session.access_token); } catch (e) {}
  }
  sb.auth.onAuthStateChange(function(event, session){ if (session) syncRealtimeAuth(session); });

  PB.signIn = function(user, hash){
    return sb.rpc('pb_login_email', {p_user: user}).then(function(r){
      if (r.error) throw pbError(r.error, 'Could not reach the accounts');
      if (!r.data) return false;
      return sb.auth.signInWithPassword({email: r.data, password: hash}).then(function(res){
        if (res.error) { if (isBadLogin(res.error)) return false; throw pbError(res.error, 'Sign-in failed'); }
        syncRealtimeAuth(res.data && res.data.session);
        return true;
      });
    });
  };

  PB.restore = function(){
    return sb.auth.getSession().then(function(r){
      var s = r.data && r.data.session;
      if (!s) return null;
      syncRealtimeAuth(s);
      return new DocRef('uids/' + s.user.id).get().then(function(snap){
        return snap.exists ? (snap.data().user || null) : null;
      });
    });
  };

  PB.signOut = function(){
    listeners.forEach(function(l){ l.dead = true; });
    listeners = [];
    stopChannel();
    return sb.auth.signOut().then(function(){}, function(){});
  };

  PB.createLogin = function(user, hash){
    return sb.rpc('pb_create_login', {p_user: user, p_hash: hash}).then(function(r){
      if (r.error) throw pbError(r.error, 'Could not create the sign-in');
      return {uid: r.data.uid, email: r.data.email};
    });
  };

  PB.updatePassword = function(hash){
    return sb.auth.updateUser({password: hash}).then(function(r){
      if (r.error) throw pbError(r.error, 'Could not save the password');
    });
  };

  /* Checks the current password by signing in again with it, then sets the new one. */
  PB.changePassword = function(currentHash, newHash){
    return sb.auth.getUser().then(function(r){
      var email = r.data && r.data.user && r.data.user.email;
      if (!email) throw pbError({code: 'unauthenticated', message: 'Not signed in'});
      return sb.auth.signInWithPassword({email: email, password: currentHash});
    }).then(function(res){
      if (res.error) {
        if (isBadLogin(res.error)) { var e = new Error('Current password is wrong.'); e.code = 'wrong-password'; throw e; }
        throw pbError(res.error, 'Could not check the password');
      }
      return PB.updatePassword(newHash);
    });
  };

  PB.isSetup = function(){
    return sb.rpc('pb_is_setup').then(function(r){
      if (r.error) throw pbError(r.error, 'Could not reach the database');
      return !!r.data;
    });
  };
  PB.setupFirstAdmin = function(user, hash){
    return sb.rpc('pb_setup', {p_user: user, p_hash: hash}).then(function(r){
      if (r.error) throw pbError(r.error, 'Setup failed');
    });
  };

  /* Admin recovery: open only after someone with database access runs  select pb_private.arm_admin_recovery();  */
  PB.recoveryOpen = function(){
    return sb.rpc('pb_recovery_open').then(function(r){
      if (r.error) throw pbError(r.error, 'Could not reach the database');
      return !!r.data;
    });
  };
  PB.recoverAdmin = function(user, hash){
    return sb.rpc('pb_recover_admin', {p_user: user, p_hash: hash}).then(function(r){
      if (r.error) {
        var e = pbError(r.error, 'Recovery failed');
        if (r.error.hint === 'recovery-closed') e.code = 'recovery-closed';
        throw e;
      }
    });
  };

  /* ---------- files (Supabase Storage) ---------- */
  var FILE_PREFIX = 'sb_';
  PB.files = {
    upload: function(file){
      if (!file) return Promise.reject(new Error('No file.'));
      if (file.size > MAX_FILE) { var e = new Error('File is larger than 5 MB.'); e.code = 'too-large'; return Promise.reject(e); }
      var id = FILE_PREFIX + Date.now().toString(36) + rand(10);
      return sb.storage.from(BUCKET).upload(id, file, {contentType: file.type || 'application/octet-stream', upsert: false}).then(function(r){
        if (r.error) throw pbError(r.error, 'Upload failed');
        return {id: id, url: '', sizeBytes: file.size};
      });
    }
  };
  PB.isStoredFile = function(f){ return !!(f && typeof f.id === 'string' && f.id.indexOf(FILE_PREFIX) === 0); };

  function saveBlob(blob, filename){
    var url = URL.createObjectURL(blob);
    var a = document.createElement('a');
    a.href = url; a.download = filename || 'download';
    document.body.appendChild(a); a.click(); a.remove();
    setTimeout(function(){ URL.revokeObjectURL(url); }, 60000);
  }
  function viewable(type){ return /^(image|video|audio|text)\/|^application\/pdf$/.test(type || ''); }

  PB.openFile = function(id, name){
    /* Open the tab during the click so pop-up blockers allow it; fill it once the file is loaded. */
    var win = null;
    try { win = window.open('', '_blank'); } catch (e) {}
    if (win) { try { win.document.title = name || 'File'; win.document.body.textContent = 'Loading ' + (name || 'file') + '…'; } catch (e) {} }
    return sb.storage.from(BUCKET).download(id).then(function(r){
      if (r.error) throw pbError(r.error, 'Could not open the file');
      var blob = r.data;
      if (win && !win.closed && viewable(blob.type)) { win.location.href = URL.createObjectURL(blob); return; }
      if (win && !win.closed) win.close();
      saveBlob(blob, name);
    }, function(err){
      if (win && !win.closed) win.close();
      throw err;
    }).catch(function(err){
      if (win && !win.closed) win.close();
      throw err;
    });
  };

  /* ---------- downloads ---------- */
  PB.downloads = {
    save: function(opts){
      try {
        var data = opts && opts.data;
        var blob = data instanceof Blob ? data : new Blob([String(data == null ? '' : data)], {type: /\.csv$/i.test((opts && opts.filename) || '') ? 'text/csv;charset=utf-8' : 'application/octet-stream'});
        saveBlob(blob, opts && opts.filename);
        return Promise.resolve();
      } catch (e) { return Promise.reject(e); }
    }
  };

  PB.client = sb;
  PB.ready = true;
})();
