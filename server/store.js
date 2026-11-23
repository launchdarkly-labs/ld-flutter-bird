'use strict';
// Tiny JSON-file store with atomic writes (write temp file -> fsync -> rename).
// Plenty for a demo; swap for SQLite/Postgres if this ever needs to scale.
const fs = require('node:fs');
const path = require('node:path');

class Store {
  constructor(file) {
    this.file = file;
    this.data = { players: {}, spent: {} };
    this._timer = null;
    this._ranked = null; // cached leaderboard; every mutation goes through save(), which clears it
    if (file && fs.existsSync(file)) {
      const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
      this.data = { players: parsed.players || {}, spent: parsed.spent || {} };
    }
    // Case-insensitive name -> player id index.
    this.names = new Map();
    for (const [id, p] of Object.entries(this.data.players)) this.names.set(p.nameKey, id);
  }

  get playerCount() { return Object.keys(this.data.players).length; }
  getPlayer(id) { return Object.prototype.hasOwnProperty.call(this.data.players, id) ? this.data.players[id] : null; }
  idForName(key) { return this.names.get(key) || null; }

  addPlayer(id, player) {
    this.data.players[id] = player;
    this.names.set(player.nameKey, id);
    this.save();
  }

  rename(id, name, nameKey) {
    const p = this.data.players[id];
    this.names.delete(p.nameKey);
    p.name = name;
    p.nameKey = nameKey;
    this.names.set(nameKey, id);
    this.save();
  }

  /** Marks a session id as used. Returns false if it was already spent. */
  spend(sid, expiresAt) {
    if (this.data.spent[sid]) return false;
    this.data.spent[sid] = expiresAt;
    this.save();
    return true;
  }

  prune(now) {
    let changed = false;
    for (const [sid, exp] of Object.entries(this.data.spent)) {
      if (exp < now) { delete this.data.spent[sid]; changed = true; }
    }
    if (changed) this.save();
  }

  /** Players ranked by best score desc, earliest achievement first on ties. */
  ranked() {
    return (this._ranked ||= this._computeRanked());
  }

  _computeRanked() {
    return Object.entries(this.data.players)
      .filter(([, p]) => p.best > 0)
      .sort(([, a], [, b]) => b.best - a.best || a.bestAt - b.bestAt)
      .map(([id, p], i) => ({ id, rank: i + 1, name: p.name, score: p.best }));
  }

  save() {
    this._ranked = null;
    if (!this.file || this._timer) return;
    this._timer = setTimeout(() => { this._timer = null; this.flush(); }, 200);
    this._timer.unref();
  }

  flush() {
    if (!this.file) return;
    if (this._timer) { clearTimeout(this._timer); this._timer = null; }
    const tmp = `${this.file}.${process.pid}.tmp`;
    fs.mkdirSync(path.dirname(this.file), { recursive: true });
    const fd = fs.openSync(tmp, 'w', 0o600);
    try { fs.writeSync(fd, JSON.stringify(this.data)); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
    fs.renameSync(tmp, this.file);
  }
}

module.exports = { Store };
