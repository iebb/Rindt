import 'package:flutter/cupertino.dart';

import '../app_state.dart';
import '../l10n/app_localizations.dart';
import '../models/account.dart';

String serverReceptionLabel(AppState state, SavedAccount account, L10n l) {
  if (state.iosBackend.connected && state.accountRestoringServer(account)) {
    return l.restoringServerReception;
  }
  final returning = state.iosBackend.returningAccounts.contains(account.e164);
  final status = state.routerStatusFor(account);
  if (!returning && state.accountIsLocal(account) && status.online) {
    return l.localReception;
  }
  if (state.accountNeedsServerRestore(account)) {
    if (!state.iosBackend.connected) return l.waitingForServerReception;
    if (state.iosBackend.receptionRestoreErrors[account.e164]?.isNotEmpty ==
        true) {
      return l.serverReceptionRestoreFailed;
    }
    return l.serverReceptionPaused;
  }
  if (state.iosBackend.otherDeviceAccounts.contains(account.e164)) {
    return l.receptionOnOtherDevice;
  }
  if (state.accountNeedsRelogin(account)) return l.loginExpired;
  if (state.accountNeedsJochenSync(account)) return l.jochenSyncPending;
  if (status.online) {
    final route = state.iosBackend.incomingRoutes[account.e164];
    if (route == 'telegram') return l.incomingViaTelegram;
    if (route == 'none') return l.incomingNotForwarded;
    if (!state.incomingEnabled(account)) return l.incomingDisabled;
    return l.serverReceptionReady;
  }
  if (status.connecting) return l.routerConnecting;
  if (status.failed) return l.routerFailed;
  if (status.state == 'paused') return l.serverReceptionPaused;
  return l.routerOffline;
}

String serverReceptionHint(AppState state, SavedAccount account, L10n l) {
  if (!state.accountNeedsServerRestore(account) ||
      (state.iosBackend.connected && state.accountRestoringServer(account))) {
    return '';
  }
  return state.iosBackend.connected
      ? l.restoreServerReceptionHint
      : l.restoreServerReceptionWhenConnected;
}

class ServerReceptionButton extends StatelessWidget {
  const ServerReceptionButton({
    super.key,
    required this.state,
    required this.account,
    this.busy = false,
  });

  final AppState state;
  final SavedAccount account;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final restoring =
        state.iosBackend.connected && state.accountRestoringServer(account);
    final failed =
        state.iosBackend.receptionRestoreErrors[account.e164]?.isNotEmpty ==
        true;
    return CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed:
          busy ||
              state.accountActionsBlocked ||
              restoring ||
              !state.iosBackend.connected
          ? null
          : () => state.releaseLocalAccount(account),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 140),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (restoring) ...[
              const CupertinoActivityIndicator(radius: 7),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Text(
                failed && !restoring
                    ? l.retryServerReception
                    : l.restoreServerReception,
                style: const TextStyle(fontSize: 13),
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
