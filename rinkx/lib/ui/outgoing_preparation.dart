import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../app_state.dart';
import '../l10n/app_localizations.dart';
import '../models/account.dart';
import 'server_reception.dart';

/// The native call owner controls expiry. This widget only displays time left.
class OutgoingReadyStatus extends StatefulWidget {
  const OutgoingReadyStatus({
    super.key,
    required this.state,
    required this.account,
    required this.deadline,
  });
  final AppState state;
  final SavedAccount account;
  final DateTime deadline;

  @override
  State<OutgoingReadyStatus> createState() => _OutgoingReadyStatusState();
}

class _OutgoingReadyStatusState extends State<OutgoingReadyStatus> {
  Timer? _timer;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _timer?.cancel();
    if (TickerMode.valuesOf(context).enabled) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final seconds =
        ((widget.deadline.difference(DateTime.now()).inMilliseconds + 999) ~/
                1000)
            .clamp(0, 120);
    final time =
        '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          seconds == 0
              ? l.restoringServerReception
              : l.outgoingReadyCountdown(time),
          style: TextStyle(
            fontSize: 13,
            color: CupertinoColors.secondaryLabel.resolveFrom(context),
          ),
        ),
        if (!widget.state.iosBackend.connected)
          Text(
            l.jochenDisconnected,
            style: TextStyle(
              fontSize: 12,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
          ),
        ServerReceptionButton(state: widget.state, account: widget.account),
      ],
    );
  }
}
