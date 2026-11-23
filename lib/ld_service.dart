import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:launchdarkly_flutter_client_sdk/launchdarkly_flutter_client_sdk.dart';
import 'package:launchdarkly_flutter_observability/launchdarkly_flutter_observability.dart';

/// Mobile key for your LaunchDarkly environment. Not baked into the repo: pass it with
/// --dart-define=LD_MOBILE_KEY=mob-... or --dart-define-from-file=env.local.json (see env.example.json).
const kMobileKey = String.fromEnvironment('LD_MOBILE_KEY',
    defaultValue: 'mob-00000000-0000-0000-0000-000000000000');

/// On web the SDK must use the environment's client-side ID (not the mobile key).
const kClientSideId = String.fromEnvironment('LD_CLIENT_ID',
    defaultValue: '000000000000000000000000');
String get kCredential => kIsWeb ? kClientSideId : kMobileKey;

/// Identities for demoing identify() and targeting rules. Guest/Alice/Bea are canned demo
/// users (not on the leaderboard); `custom` is the player's own registered name.
enum Persona {
  guest('Guest (anonymous)'),
  alice('Alice (regular)'),
  bea('Bea (beta tester)'),
  custom('Custom name');

  final String label;
  const Persona(this.label);
}

/// A [Hook] showing the SDK's evaluation-hook extension point: every flag
/// evaluation (before/after) flows through here. We keep a rolling log.
final class EvalLogHook extends Hook {
  EvalLogHook(this.onEval);
  final void Function(String) onEval;
  @override
  HookMetadata get metadata => const HookMetadata(name: 'EvalLogHook');

  @override
  UnmodifiableMapView<String, dynamic> afterEvaluation(
      EvaluationSeriesContext hookContext,
      UnmodifiableMapView<String, dynamic> data,
      LDEvaluationDetail<LDValue> detail) {
    onEval('${hookContext.flagKey} -> ${detail.value} '
        '(${detail.reason?.kind.name ?? '?'})');
    return data;
  }
}

/// Wraps the LaunchDarkly client and exposes everything the UI needs.
class LDService extends ChangeNotifier {
  static bool _observeStarted = false;
  LDClient? _client;
  StreamSubscription? _flagSub, _statusSub;

  Persona persona = Persona.guest;
  String? customName, customKey; // set once the player has registered a name
  bool customBeta = false;
  bool offline = false;
  bool polling = false;
  bool allAttributesPrivate = false;
  bool ready = false;
  DataSourceStatus? status;
  final List<String> evalLog = [];
  final List<String> changeLog = [];

  // ---- Flag values the game reads ----
  double gravity = 1500, pipeGap = 190, gameSpeed = 170;
  String birdSkin = 'yellow';
  bool powerups = false, debugHud = false;
  /// Kill switch for the leaderboard (the server evaluates the same flag).
  bool leaderboardKilled = false;
  LDValue theme = LDValue.ofNull();
  final Map<String, LDEvaluationDetail<Object?>> details = {};

  LDContext _buildContext() {
    final b = LDContextBuilder();
    switch (persona) {
      case Persona.guest:
        b.kind('user', 'anon-guest').anonymous(true);
      case Persona.alice:
        b
            .kind('user', 'alice-123')
            .name('Alice')
            .setBool('beta', false);
      case Persona.bea:
        b
            .kind('user', 'bea-456')
            .name('Bea')
            .setBool('beta', true);
      case Persona.custom:
        b
            .kind('user', customKey ?? 'anon-guest')
            .name(customName ?? '')
            .setBool('beta', customBeta);
    }
    // Multi-context: add a second "device" context for targeting by platform.
    b.kind('device', 'device-${defaultTargetPlatform.name}').setString(
        'platform', _platformName());
    return b.build();
  }

  String _platformName() =>
      kIsWeb ? 'web' : defaultTargetPlatform.name.toLowerCase();

  Future<void> init() async {
    await _client?.close();
    ready = false;
    notifyListeners();
    final config = LDConfig(
      kCredential,
      AutoEnvAttributes.enabled, // adds ld_application + ld_device contexts
      dataSourceConfig: DataSourceConfig(
        evaluationReasons: true, // needed for variationDetail reasons
        initialConnectionMode:
            polling ? ConnectionMode.polling : ConnectionMode.streaming,
      ),
      events: EventsConfig(flushInterval: const Duration(seconds: 5)),
      persistence: PersistenceConfig(maxCachedContexts: 5),
      allAttributesPrivate: allAttributesPrivate,
      globalPrivateAttributes: const [],
      logger: LDLogger(level: LDLogLevel.warn),
      hooks: [EvalLogHook(_logEval)],
      offline: offline,
    );
    final c = LDClient(config, _buildContext());
    _client = c;
    // Observability + session replay. Replay is mobile-only (iOS/Android);
    // on web only observability (spans, logs, errors) is active. The first
    // successful init wins, so re-creating the client later keeps this one.
    if (!_observeStarted) {
      _observeStarted = true;
      LDObserve.init(
        c,
        observability: const ObservabilityOptions(
          serviceName: 'flappy-ld',
          serviceVersion: '1.0.0',
        ),
        replay: SessionReplayOptions(
          isEnabled: !kIsWeb,
          sampleRate: 1.0,
          frameRate: 2.0,
        ),
      );
    }
    _flagSub?.cancel();
    _statusSub?.cancel();
    // Real-time flag updates.
    _flagSub = c.flagChanges.listen((e) {
      changeLog.insert(0, 'changed: ${e.keys.join(', ')}');
      if (changeLog.length > 8) changeLog.removeLast();
      refresh();
    });
    _statusSub = c.dataSourceStatusChanges.listen((s) {
      status = s;
      notifyListeners();
    });
    // Waits for the first flag payload (or times out) — cached flags are used immediately.
    await c.start().timeout(const Duration(seconds: 5), onTimeout: () => false);
    ready = true;
    refresh();
  }

  void _logEval(String s) {
    evalLog.insert(0, s);
    if (evalLog.length > 8) evalLog.removeLast();
  }

  /// Re-evaluate all flags the game uses (uses *Detail variants for reasons).
  void refresh() {
    final c = _client;
    if (c == null) return;
    final g = c.doubleVariationDetail('gravity', 1500);
    final p = c.doubleVariationDetail('pipe-gap', 190);
    final s = c.doubleVariationDetail('game-speed', 170);
    final b = c.stringVariationDetail('bird-skin', 'yellow');
    final pu = c.boolVariationDetail('enable-powerups', false);
    final d = c.boolVariationDetail('show-debug-hud', false);
    final k = c.boolVariationDetail('leaderboard-killswitch', false);
    final t = c.jsonVariationDetail('game-theme', LDValue.ofNull());
    gravity = g.value;
    pipeGap = p.value;
    gameSpeed = s.value;
    birdSkin = b.value;
    powerups = pu.value;
    debugHud = d.value;
    leaderboardKilled = k.value;
    theme = t.value;
    details
      ..['gravity'] = g
      ..['pipe-gap'] = p
      ..['game-speed'] = s
      ..['bird-skin'] = b
      ..['enable-powerups'] = pu
      ..['show-debug-hud'] = d
      ..['leaderboard-killswitch'] = k
      ..['game-theme'] = t;
    notifyListeners();
  }

  Map<String, LDValue> allFlags() => _client?.allFlags() ?? {};

  // ---- Theme helpers (JSON flag) ----
  String themeStr(String k, String fallback) {
    final v = theme.getFor(k);
    return v.type == LDValueType.string ? v.stringValue() : fallback;
  }

  // ---- Actions ----
  Future<void> setPersona(Persona p) async {
    persona = p;
    notifyListeners();
    // identify() swaps the evaluation context at runtime, no restart needed.
    await _client?.identify(_buildContext());
    refresh();
  }

  /// Switch to the player's own registered name (key = server player id).
  Future<void> useCustom(String name, String key) async {
    customName = name;
    customKey = key;
    await setPersona(Persona.custom);
  }

  /// The registered name was dropped (e.g. the server forgot us): fall back to guest.
  Future<void> clearCustom() async {
    customName = customKey = null;
    if (persona == Persona.custom) await setPersona(Persona.guest);
  }

  Future<void> setCustomBeta(bool v) async {
    customBeta = v;
    notifyListeners();
    if (persona == Persona.custom) {
      await _client?.identify(_buildContext());
      refresh();
    }
  }

  Future<void> setOffline(bool v) async {
    offline = v;
    _client?.offline = v; // runtime toggle, SDK keeps cached flags
    notifyListeners();
  }

  Future<void> setPolling(bool v) async {
    polling = v;
    await init();
  }

  Future<void> setAllPrivate(bool v) async {
    allAttributesPrivate = v;
    await init();
  }

  /// Custom events for Experimentation / metrics.
  void track(String name, {Map<String, dynamic>? data, num? metric}) {
    _client?.track(name,
        data: data == null ? null : LDValue.ofDynamic(data), metricValue: metric);
  }

  Future<void> flush() async => _client?.flush();

  @override
  void dispose() {
    _flagSub?.cancel();
    _statusSub?.cancel();
    _client?.close();
    super.dispose();
  }
}
