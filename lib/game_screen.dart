import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:launchdarkly_flutter_client_sdk/launchdarkly_flutter_client_sdk.dart';

import 'package:flutter_svg/flutter_svg.dart';

import 'brand.dart';
import 'ld_service.dart';
import 'leaderboard_service.dart';
import 'leaderboard_sheet.dart';

enum Phase { ready, playing, dead }

class Pipe {
  Pipe(this.x, this.gapY, {this.orb = false});
  double x, gapY;
  bool scored = false, orb;
}

Color hex(String s, Color fallback) {
  final h = s.replaceAll('#', '');
  final v = int.tryParse(h.length == 6 ? 'FF$h' : h, radix: 16);
  return v == null ? fallback : Color(v);
}

class GameScreen extends StatefulWidget {
  const GameScreen({super.key, required this.ld, required this.lb});
  final LDService ld;
  final LeaderboardService lb;
  @override
  State<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends State<GameScreen>
    with SingleTickerProviderStateMixin {
  static const groundH = 70.0, pipeW = 66.0, birdR = 15.0, pipeSpacing = 250.0;
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  final _rng = Random();
  Size _size = Size.zero;

  Phase phase = Phase.ready;
  double y = 300, vy = 0, groundScroll = 0;
  int score = 0, best = 0, flaps = 0;
  bool shield = false;
  final pipes = <Pipe>[];

  LDService get ld => widget.ld;
  LeaderboardService get lb => widget.lb;

  @override
  void initState() {
    super.initState();
    ld.addListener(_onLd);
    _ticker = createTicker(_tick)..start();
  }

  void _onLd() => setState(() {});

  @override
  void dispose() {
    ld.removeListener(_onLd);
    _ticker.dispose();
    super.dispose();
  }

  void _reset() {
    y = _size.height * .4;
    vy = 0;
    score = 0;
    flaps = 0;
    shield = false;
    pipes.clear();
    var x = _size.width + 80;
    for (var i = 0; i < 4; i++, x += pipeSpacing) {
      pipes.add(_newPipe(x));
    }
  }

  Pipe _newPipe(double x) {
    final margin = 90 + ld.pipeGap / 2;
    final span = max(1.0, _size.height - groundH - 2 * margin);
    return Pipe(x, margin + _rng.nextDouble() * span,
        orb: ld.powerups && _rng.nextDouble() < .3);
  }

  void _flap() {
    if (_size == Size.zero) return;
    if (phase == Phase.dead) {
      phase = Phase.ready;
      _reset();
      return;
    }
    if (phase == Phase.ready) {
      _reset();
      phase = Phase.playing;
      // Custom event: gameplay started (shows up in Live events / metrics).
      ld.track('game-start', data: {'skin': ld.birdSkin, 'gap': ld.pipeGap});
      lb.startRun();
    }
    vy = -520;
    flaps++;
    ld.track('flap');
  }

  void _die() {
    if (shield) {
      shield = false;
      vy = -400;
      return;
    }
    phase = Phase.dead;
    best = max(best, score);
    // Numeric metric events power Experimentation (score = metric value).
    ld.track('score', metric: score, data: {'flaps': flaps});
    ld.track('game-over', data: {'score': score, 'persona': ld.persona.name});
    lb.finishRun(score, flaps);
  }

  void _tick(Duration now) {
    final dt = min(0.033, (now - _last).inMicroseconds / 1e6);
    _last = now;
    if (_size == Size.zero) return;
    groundScroll = (groundScroll + ld.gameSpeed * dt) % 24;
    if (phase == Phase.ready) {
      y = _size.height * .4 + sin(now.inMilliseconds / 250) * 8;
    } else if (phase == Phase.playing) {
      vy += ld.gravity * dt;
      y += vy * dt;
      final bx = _size.width * .28;
      for (final p in pipes) {
        p.x -= ld.gameSpeed * dt;
        if (!p.scored && p.x + pipeW < bx - birdR) {
          p.scored = true;
          score++;
        }
        // collision
        final inX = bx + birdR > p.x && bx - birdR < p.x + pipeW;
        if (p.orb && (bx - (p.x + pipeW / 2)).abs() < 24 && (y - p.gapY).abs() < 30) {
          p.orb = false;
          shield = true;
        }
        if (inX && (y - birdR < p.gapY - ld.pipeGap / 2 || y + birdR > p.gapY + ld.pipeGap / 2)) {
          _die();
          if (phase == Phase.playing) p.x -= 0; // shield absorbed
          if (phase == Phase.dead) break;
        }
      }
      if (pipes.isNotEmpty && pipes.first.x < -pipeW) {
        pipes.removeAt(0);
        pipes.add(_newPipe(pipes.last.x + pipeSpacing));
      }
      if (y + birdR > _size.height - groundH) {
        y = _size.height - groundH - birdR;
        // Skip if a pipe hit already ended this run in the same frame (no double submit).
        if (phase == Phase.playing) {
          phase = Phase.dead;
          if (shield) shield = false;
          best = max(best, score);
          ld.track('score', metric: score, data: {'flaps': flaps});
          ld.track('game-over', data: {'score': score, 'persona': ld.persona.name});
          lb.finishRun(score, flaps);
        }
      } else if (y < birdR) {
        y = birdR;
        vy = 0;
      }
    } else if (phase == Phase.dead && y + birdR < _size.height - groundH) {
      vy += ld.gravity * dt;
      y += vy * dt;
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final top = hex(ld.themeStr('skyTop', '#181A1F'), LD.gray950);
    final bottom = hex(ld.themeStr('skyBottom', '#121D61'), LD.blue900);
    final pipeC = hex(ld.themeStr('pipe', '#425EFF'), LD.blue500);
    return Scaffold(
      body: LayoutBuilder(builder: (ctx, c) {
        _size = Size(c.maxWidth, c.maxHeight);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => _flap(),
          child: Stack(children: [
            CustomPaint(
              size: _size,
              painter: _GamePainter(this, top, bottom, pipeC),
            ),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(
                    child: Row(children: [
                      SvgPicture.asset('assets/brand/mark.svg', height: 26),
                      const SizedBox(width: 8),
                      SvgPicture.asset('assets/brand/logotype.svg', height: 15),
                      const SizedBox(width: 10),
                      Flexible(child: Text('· ${ld.themeStr('title', 'Flappy LD')}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: LD.gray100, fontSize: 13))),
                    ]),
                  ),
                  IconButton.filledTonal(
                    icon: const Icon(Icons.emoji_events),
                    onPressed: () => showModalBottomSheet(
                        context: context,
                        isScrollControlled: true,
                        builder: (_) => LeaderboardSheet(lb: lb)),
                  ),
                  IconButton.filledTonal(
                    icon: const Icon(Icons.tune),
                    onPressed: () => showModalBottomSheet(
                        context: context,
                        isScrollControlled: true,
                        builder: (_) => SettingsSheet(ld: ld, lb: lb)),
                  ),
                ]),
              ),
            ),
            Positioned(
              top: 70, left: 0, right: 0,
              child: Column(children: [
                Text('$score', style: ldBold(64)),
                if (phase != Phase.playing)
                  Text(phase == Phase.ready ? 'Tap to flap' : 'Game over · best $best · tap to retry',
                      style: const TextStyle(color: LD.gray100, fontSize: 16, letterSpacing: .2)),
                if (!ld.ready) const Padding(padding: EdgeInsets.all(8), child: Text('connecting to LaunchDarkly…', style: TextStyle(color: LD.gray500))),
              ]),
            ),
            if (ld.debugHud) Positioned(left: 8, right: 8, bottom: 8, child: Align(alignment: Alignment.bottomLeft, child: DebugHud(ld: ld))),
          ]),
        );
      }),
    );
  }
}

class _GamePainter extends CustomPainter {
  _GamePainter(this.s, this.top, this.bottom, this.pipeC);
  final _GameScreenState s;
  final Color top, bottom, pipeC;

  @override
  void paint(Canvas canvas, Size size) {
    final ld = s.ld;
    canvas.drawRect(Offset.zero & size,
        Paint()..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [top, bottom])
            .createShader(Offset.zero & size));
    // faint stars for depth
    final star = Paint()..color = Colors.white.withValues(alpha: .35);
    for (var i = 0; i < 40; i++) {
      final sx = (i * 197.0) % size.width, sy = (i * 83.0 + (i * i) * 7) % (size.height - 120);
      canvas.drawCircle(Offset(sx, sy), i % 5 == 0 ? 1.6 : 1, star);
    }
    final edge = Paint()..color = Color.lerp(pipeC, Colors.white, .25)!;
    Paint pipePaintFor(Rect r) => Paint()
      ..shader = LinearGradient(colors: [Color.lerp(pipeC, Colors.black, .35)!, pipeC, Color.lerp(pipeC, Colors.white, .15)!])
          .createShader(r);
    final groundTop = size.height - _GameScreenState.groundH;
    for (final p in s.pipes) {
      final topH = p.gapY - ld.pipeGap / 2, botY = p.gapY + ld.pipeGap / 2;
      canvas.drawRect(Rect.fromLTWH(p.x, 0, _GameScreenState.pipeW, topH), pipePaintFor(Rect.fromLTWH(p.x, 0, _GameScreenState.pipeW, 10)));
      canvas.drawRect(Rect.fromLTWH(p.x - 4, topH - 18, _GameScreenState.pipeW + 8, 18), edge);
      canvas.drawRect(Rect.fromLTWH(p.x, botY, _GameScreenState.pipeW, groundTop - botY), pipePaintFor(Rect.fromLTWH(p.x, botY, _GameScreenState.pipeW, 10)));
      canvas.drawRect(Rect.fromLTWH(p.x - 4, botY, _GameScreenState.pipeW + 8, 18), edge);
      if (p.orb) {
        canvas.drawCircle(Offset(p.x + _GameScreenState.pipeW / 2, p.gapY), 12,
            Paint()..color = LD.cyan);
        canvas.drawCircle(Offset(p.x + _GameScreenState.pipeW / 2, p.gapY), 12,
            Paint()..color = Colors.white..style = PaintingStyle.stroke..strokeWidth = 2);
      }
    }
    canvas.drawRect(Rect.fromLTWH(0, groundTop, size.width, _GameScreenState.groundH), Paint()..color = LD.gray900);
    canvas.drawRect(Rect.fromLTWH(0, groundTop, size.width, 3), Paint()..color = LD.blue500);
    final stripe = Paint()..color = LD.gray800;
    for (var x = -s.groundScroll; x < size.width; x += 24) {
      canvas.drawRect(Rect.fromLTWH(x, groundTop + 10, 12, 8), stripe);
    }
    // bird
    final skin = switch (ld.birdSkin) { 'red' => LD.pink, 'blue' => LD.cyan, _ => LD.yellow };
    final b = Offset(size.width * .28, s.y);
    canvas.save();
    canvas.translate(b.dx, b.dy);
    canvas.rotate((s.vy / 900).clamp(-.5, 1.0));
    canvas.drawCircle(Offset.zero, _GameScreenState.birdR, Paint()..color = skin);
    canvas.drawCircle(const Offset(6, -4), 5, Paint()..color = Colors.white);
    canvas.drawCircle(const Offset(8, -4), 2.2, Paint()..color = LD.black);
    canvas.drawOval(Rect.fromCenter(center: const Offset(14, 4), width: 14, height: 8), Paint()..color = LD.purple500);
    canvas.drawOval(Rect.fromCenter(center: const Offset(-5, 4), width: 14, height: 9), Paint()..color = Color.lerp(skin, Colors.black, .2)!);
    if (s.shield) {
      canvas.drawCircle(Offset.zero, 24, Paint()..color = LD.cyan.withValues(alpha: .25));
      canvas.drawCircle(Offset.zero, 24, Paint()..color = LD.cyan..style = PaintingStyle.stroke..strokeWidth = 2);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter old) => true;
}

/// Formats an evaluation reason. [brief] gives a short HUD form; otherwise
/// includes variation index, rule id, prerequisite key, experiment and error info.
String describeReason(LDEvaluationDetail d, {bool brief = false}) {
  final r = d.reason;
  if (r == null) return '-';
  final head = switch (r.kind) {
    LDKind.ruleMatch => 'RULE_MATCH #${r.ruleIndex}',
    LDKind.prerequisiteFailed => 'PREREQUISITE_FAILED (${r.prerequisiteKey})',
    LDKind.error => 'ERROR (${r.errorKind?.name})',
    _ => r.kind.name,
  };
  if (brief) return head + (r.inExperiment ? ' ⚗' : '');
  return [
    head,
    'variation ${d.variationIndex ?? '-'}',
    if (r.ruleId != null) 'ruleId ${r.ruleId}',
    if (r.inExperiment) 'in experiment',
  ].join(' · ');
}

/// Overlay controlled by the `show-debug-hud` flag.
class DebugHud extends StatelessWidget {
  const DebugHud({super.key, required this.ld});
  final LDService ld;
  @override
  Widget build(BuildContext context) {
    String reason(LDEvaluationDetail d) => describeReason(d, brief: true);

    final lines = [
      'SDK: ${ld.status?.state.name ?? 'init'} · ${ld.polling ? 'polling' : 'streaming'}${ld.offline ? ' · OFFLINE' : ''}',
      'user: ${ld.persona.name}',
      for (final e in ld.details.entries) '${e.key} = ${e.value.value is LDValue ? 'json' : e.value.value}  [${reason(e.value)}]',
      if (ld.changeLog.isNotEmpty) 'last: ${ld.changeLog.first.length > 44 ? '${ld.changeLog.first.substring(0, 44)}…' : ld.changeLog.first}',
    ];
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(color: LD.gray950.withValues(alpha: .88), borderRadius: BorderRadius.circular(10), border: Border.all(color: LD.gray800)),
      child: Text(lines.join('\n'),
          style: const TextStyle(color: LD.cyan, fontSize: 11, fontFamily: 'Courier', height: 1.3)),
    );
  }
}

class SettingsSheet extends StatefulWidget {
  const SettingsSheet({super.key, required this.ld, required this.lb});
  final LDService ld;
  final LeaderboardService lb;
  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  LDService get ld => widget.ld;
  LeaderboardService get lb => widget.lb;
  late final _name = TextEditingController(text: lb.name);
  bool _pickingCustom = false; // 'Custom' chosen but no name registered yet
  @override
  void initState() {
    super.initState();
    ld.addListener(_u);
    lb.addListener(_u);
  }

  void _u() => mounted ? setState(() {}) : null;
  @override
  void dispose() {
    ld.removeListener(_u);
    lb.removeListener(_u);
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final flags = ld.allFlags();
    return DraggableScrollableSheet(
      expand: false, initialChildSize: .8, maxChildSize: .95,
      builder: (_, sc) => ListView(controller: sc, padding: const EdgeInsets.all(16), children: [
        Text('LaunchDarkly SDK controls', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        const Text('Player — identify(): switch evaluation context at runtime'),
        const SizedBox(height: 4),
        SegmentedButton<Persona>(
          showSelectedIcon: false,
          segments: [for (final p in Persona.values) ButtonSegment(value: p, label: Text(p.name))],
          selected: {_pickingCustom ? Persona.custom : ld.persona},
          onSelectionChanged: (s) {
            final p = s.first;
            if (p == Persona.custom && !lb.registered) {
              setState(() => _pickingCustom = true); // need a name first
            } else {
              setState(() => _pickingCustom = false);
              ld.setPersona(p);
            }
          },
        ),
        Text(ld.persona.label, style: Theme.of(context).textTheme.bodySmall),
        if (_pickingCustom || ld.persona == Persona.custom) ...[
          Row(children: [
            Expanded(
              child: TextField(
                controller: _name,
                maxLength: 16,
                decoration: InputDecoration(
                    labelText: lb.registered ? 'Change your name' : 'Choose your player name'),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: lb.unavailable
                  ? null
                  : () async {
                      if (await lb.setName(_name.text) && mounted) setState(() => _pickingCustom = false);
                    },
              child: Text(lb.registered ? 'Rename' : 'Join'),
            ),
          ]),
          if (lb.status != null)
            Text(lb.status!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (lb.unavailable) const Text('Leaderboard is temporarily disabled'),
          if (ld.persona == Persona.custom)
            SwitchListTile(
                title: const Text('Beta tester'),
                subtitle: const Text('user.beta = true → blue bird, hard gap'),
                value: ld.customBeta, onChanged: ld.setCustomBeta),
        ],
        SwitchListTile(title: const Text('Offline mode'), subtitle: const Text('client.offline = true (cached flags only)'),
            value: ld.offline, onChanged: ld.setOffline),
        SwitchListTile(title: const Text('Polling instead of streaming'), subtitle: const Text('re-inits client with ConnectionMode.polling'),
            value: ld.polling, onChanged: ld.setPolling),
        SwitchListTile(title: const Text('All attributes private'), subtitle: const Text('redacts every attribute from analytics events'),
            value: ld.allAttributesPrivate, onChanged: ld.setAllPrivate),
        SwitchListTile(
          title: const Text('Simulate client ignoring kill switch'),
          subtitle: const Text('Skips the leaderboard-killswitch check; the server should still answer 503'),
          value: widget.lb.ignoreKillswitch, onChanged: (v) { widget.lb.setIgnoreKillswitch(v); setState(() {}); }),
        ListTile(
          title: const Text('Flush events now'), subtitle: const Text('client.flush()'),
          trailing: const Icon(Icons.send),
          onTap: () { ld.flush(); ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Events flushed'))); },
        ),
        const Divider(),
        Text('allFlags()', style: Theme.of(context).textTheme.titleMedium),
        for (final e in flags.entries) Text('${e.key}: ${e.value}', style: const TextStyle(fontFamily: 'Courier', fontSize: 12)),
        const Divider(),
        Text('Evaluation reasons', style: Theme.of(context).textTheme.titleMedium),
        if (ld.details.isEmpty) const Text('No evaluations yet'),
        for (final e in ld.details.entries)
          Text('${e.key} = ${e.value.value}\n   ${describeReason(e.value)}',
              style: const TextStyle(fontFamily: 'Courier', fontSize: 12)),
        const Divider(),
        Text('Hook log (afterEvaluation)', style: Theme.of(context).textTheme.titleMedium),
        for (final l in ld.evalLog) Text(l, style: const TextStyle(fontFamily: 'Courier', fontSize: 12)),
        const Divider(),
        Text('flagChanges stream', style: Theme.of(context).textTheme.titleMedium),
        if (ld.changeLog.isEmpty) const Text('Toggle a flag in the LD dashboard…'),
        for (final l in ld.changeLog) Text(l, style: const TextStyle(fontFamily: 'Courier', fontSize: 12)),
      ]),
    );
  }
}
