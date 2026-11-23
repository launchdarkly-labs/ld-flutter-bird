import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'ld_service.dart';

/// Base URL of the leaderboard server (see /server). Android emulator: http://10.0.2.2:8787.
const kLeaderboardUrl =
    String.fromEnvironment('LEADERBOARD_URL', defaultValue: 'http://localhost:8787');

class LeaderboardEntry {
  LeaderboardEntry(this.rank, this.name, this.score);
  final int rank, score;
  final String name;
}

/// Talks to the leaderboard server. Never throws into the game loop: every
/// failure just becomes a [status] message.
///
/// Kill switch: the `leaderboard-killswitch` LaunchDarkly flag is checked here
/// *and* on the server. [ignoreKillswitch] is a debug toggle that simulates a
/// buggy/outdated client that never looks at the flag, so you can watch the
/// server shut it out with a 503 anyway.
class LeaderboardService extends ChangeNotifier {
  LeaderboardService(this.ld) {
    ld.addListener(notifyListeners); // flag changes update the UI live
  }
  final LDService ld;

  String? _token; // "<playerId>.<secret>", from POST /v1/players
  String? name;
  String? _run; // signed single-use run token from POST /v1/runs
  List<LeaderboardEntry> top = [];
  int? myRank, myBest;
  String? status;
  bool ignoreKillswitch = false;
  bool serverDisabled = false;
  DateTime _backoffUntil = DateTime.fromMillisecondsSinceEpoch(0);

  bool get registered => _token != null;
  String? get _playerId => _token?.split('.').first;

  /// Scores only count for the player's own registered name, not the demo personas.
  bool get _playing => registered && ld.persona == Persona.custom;

  /// True when the *flag* says the leaderboard is off and this client honors it.
  bool get killed => ld.leaderboardKilled && !ignoreKillswitch;

  /// True if the UI should present the leaderboard as unavailable.
  bool get unavailable => killed || (serverDisabled && !ignoreKillswitch);

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      _token = p.getString('lb_token');
      name = p.getString('lb_name');
    } catch (_) {}
    if (registered) await ld.useCustom(name!, _playerId!);
    notifyListeners();
    if (registered) refresh();
  }

  void setIgnoreKillswitch(bool v) {
    ignoreKillswitch = v;
    status = v ? 'Simulating a client that ignores the kill switch' : null;
    notifyListeners();
  }

  /// Returns true if the call may go out. A well-behaved client stops here.
  bool _mayCall() {
    if (ignoreKillswitch) return true; // simulated bug: skip every local guard
    if (ld.leaderboardKilled) return false;
    return DateTime.now().isAfter(_backoffUntil);
  }

  Future<Map<String, dynamic>?> _send(String method, String path,
      {Map<String, dynamic>? body, bool auth = true}) async {
    if (!_mayCall()) return null;
    try {
      final req = http.Request(method, Uri.parse('$kLeaderboardUrl$path'));
      if (body != null) {
        req.headers['content-type'] = 'application/json';
        req.body = jsonEncode(body);
      }
      if (auth && _token != null) req.headers['authorization'] = 'Bearer $_token';
      final res = await http.Response.fromStream(
          await req.send().timeout(const Duration(seconds: 5)));
      final json = res.body.isEmpty ? <String, dynamic>{} : jsonDecode(res.body);
      if (res.statusCode == 503 && json is Map && json['error'] == 'leaderboard_disabled') {
        // Server-side kill switch. Honor Retry-After instead of hammering it.
        final secs = int.tryParse(res.headers['retry-after'] ?? '') ?? 30;
        _backoffUntil = DateTime.now().add(Duration(seconds: secs));
        serverDisabled = true;
        status = ignoreKillswitch
            ? 'Server rejected us (503 leaderboard_disabled) — kill switch enforced server-side'
            : 'Leaderboard is temporarily disabled';
        notifyListeners();
        return null;
      }
      serverDisabled = false;
      if (res.statusCode == 401 && auth && json is Map && json['error'] == 'unauthorized') {
        // Server no longer knows this player (e.g. its data was reset): drop the stale
        // credentials so the UI offers the name prompt again instead of failing forever.
        await _forget();
        await ld.clearCustom();
        status = 'Session expired — pick a name again';
        notifyListeners();
        return null;
      }
      if (res.statusCode >= 400) {
        status = switch (json is Map ? json['error'] : null) {
          'name_taken' => 'That name is taken',
          'invalid_name' => 'Use 3–16 letters, numbers, spaces, - or _',
          'rate_limited' => 'Slow down a little',
          'implausible_result' => 'Score rejected by the server',
          _ => 'Leaderboard error (${res.statusCode})',
        };
        notifyListeners();
        return null;
      }
      return json is Map<String, dynamic> ? json : null;
    } catch (_) {
      status = 'Leaderboard unreachable';
      notifyListeners();
      return null;
    }
  }

  Future<void> _forget() async {
    _token = null;
    name = null;
    _run = null;
    myRank = myBest = null;
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove('lb_token');
      await p.remove('lb_name');
    } catch (_) {}
  }

  Future<void> refresh() async {
    final r = await _send('GET', '/v1/leaderboard?limit=10');
    if (r == null) return;
    top = [
      for (final e in (r['top'] as List)) LeaderboardEntry(e['rank'], e['name'], e['score'])
    ];
    final me = r['me'];
    if (me is Map) {
      myRank = me['rank'];
      myBest = me['best'];
    }
    status = null;
    notifyListeners();
  }

  /// Sets the player's own name: claims it on first use, renames afterwards (score is kept).
  /// Also makes it the LaunchDarkly user. Returns true on success.
  Future<bool> setName(String wanted) async {
    final renaming = registered;
    final r = renaming
        ? await _send('PATCH', '/v1/players/me', body: {'name': wanted})
        : await _send('POST', '/v1/players', body: {'name': wanted}, auth: false);
    if (r == null) return false;
    if (!renaming) _token = r['token'];
    name = r['name'];
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('lb_token', _token!);
      await p.setString('lb_name', name!);
    } catch (_) {}
    status = null;
    await ld.useCustom(name!, _playerId!);
    notifyListeners();
    refresh();
    return true;
  }

  /// Called when a game starts: the server records the start time.
  Future<void> startRun() async {
    _run = null;
    if (!_playing) return;
    _run = (await _send('POST', '/v1/runs'))?['run'];
  }

  /// Called on game over with the final score.
  Future<void> finishRun(int score, int flaps) async {
    final run = _run;
    _run = null;
    if (!_playing) return;
    // No run token = the start call never succeeded (or this is a duplicate submit): nothing
    // to submit. Only the simulated kill-switch-ignoring client sends anyway.
    if (run == null && !ignoreKillswitch) return;
    final r = await _send('POST', '/v1/runs/finish',
        body: {'run': run ?? '', 'score': score, 'flaps': flaps});
    if (r == null) return;
    myBest = r['best'];
    myRank = r['rank'];
    refresh();
  }

  @override
  void dispose() {
    ld.removeListener(notifyListeners);
    super.dispose();
  }
}
