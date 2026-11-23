import 'package:flutter/material.dart';
import 'package:launchdarkly_flutter_observability/launchdarkly_flutter_observability.dart';

import 'brand.dart';
import 'game_screen.dart';
import 'ld_service.dart';
import 'leaderboard_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final ld = LDService();
  final lb = LeaderboardService(ld)..load();
  runApp(SessionReplayCapture(child: MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'Flappy LD',
    theme: brandTheme(),
    home: GameScreen(ld: ld, lb: lb),
  )));
  ld.init();
}
