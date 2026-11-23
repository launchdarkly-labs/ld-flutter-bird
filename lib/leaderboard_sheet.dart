import 'package:flutter/material.dart';

import 'ld_service.dart';
import 'leaderboard_service.dart';

class LeaderboardSheet extends StatefulWidget {
  const LeaderboardSheet({super.key, required this.lb});
  final LeaderboardService lb;
  @override
  State<LeaderboardSheet> createState() => _LeaderboardSheetState();
}

class _LeaderboardSheetState extends State<LeaderboardSheet> {
  LeaderboardService get lb => widget.lb;

  @override
  void initState() {
    super.initState();
    lb.addListener(_u);
    lb.refresh();
  }

  void _u() => mounted ? setState(() {}) : null;

  @override
  void dispose() {
    lb.removeListener(_u);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Leaderboard', style: t.titleLarge),
        const SizedBox(height: 8),
        if (lb.unavailable)
          const ListTile(
            leading: Icon(Icons.power_settings_new),
            title: Text('Leaderboard is temporarily disabled'),
            subtitle: Text('Turned off via the leaderboard-killswitch flag'),
          )
        else ...[
          if (lb.ld.persona != Persona.custom || !lb.registered)
            Text('Playing as ${lb.ld.persona == Persona.custom ? 'a guest' : lb.ld.persona.label}. '
                'Scores are only recorded for your own name: open Settings (the tune icon) and choose Custom.')
          else
            Text('Playing as ${lb.name}'
                '${lb.myRank != null ? ' · rank #${lb.myRank} · best ${lb.myBest}' : ''}'),
          const SizedBox(height: 8),
          if (lb.top.isEmpty) const Text('No scores yet — be the first!'),
          for (final e in lb.top)
            ListTile(
              dense: true,
              leading: Text('#${e.rank}', style: t.titleMedium),
              title: Text(e.name),
              trailing: Text('${e.score}', style: t.titleMedium),
            ),
        ],
        if (lb.status != null)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(lb.status!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
      ]),
    );
  }
}
