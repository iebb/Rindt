import 'package:flutter/cupertino.dart';
import 'package:intl/intl.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';
import '../voice/ios_backend.dart';
import '../voice/recordings.dart';
import 'recordings_page.dart';

class CallHistoryPage extends StatelessWidget {
  const CallHistoryPage({
    super.key,
    required this.state,
    required this.onSelectNumber,
  });

  final AppState state;
  final ValueChanged<String> onSelectNumber;

  String _duration(Map<String, dynamic> call, L10n l10n) {
    final seconds = call['duration'] as int?;
    if (seconds == null) return l10n.durationNotRecorded;
    final duration = Duration(seconds: seconds);
    final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
    final remainder = (seconds % 60).toString().padLeft(2, '0');
    return duration.inHours > 0
        ? '${duration.inHours}:$minutes:$remainder'
        : '$minutes:$remainder';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        backgroundColor: CupertinoColors.systemBackground.resolveFrom(context),
        automaticBackgroundVisibility: false,
        transitionBetweenRoutes: false,
        middle: Text(l10n.callHistory),
        trailing: supportsIosBackend
            ? CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: () => Navigator.of(context).push(
                  CupertinoPageRoute<void>(
                    builder: (_) => RecordingsPage(state: state),
                  ),
                ),
                child: Text(l10n.recordings),
              )
            : null,
      ),
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: state,
          builder: (context, _) {
            if (state.dialCallHistory.isEmpty) {
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      CupertinoIcons.clock,
                      size: 36,
                      color: CupertinoColors.systemGrey.resolveFrom(context),
                    ),
                    const SizedBox(height: 12),
                    Text(l10n.noRecentCalls),
                  ],
                ),
              );
            }
            return ListView.separated(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
              itemCount: state.dialCallHistory.length + 1,
              separatorBuilder: (_, _) => const SizedBox(height: 12),
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Text(
                    state.outgoingAccount?.display ?? '',
                    style: TextStyle(
                      fontSize: 13,
                      color: CupertinoColors.secondaryLabel.resolveFrom(
                        context,
                      ),
                    ),
                  );
                }
                final call = state.dialCallHistory[index - 1];
                final number = call['number'] as String;
                final incoming = call['direction'] == 'incoming';
                final time = DateTime.fromMillisecondsSinceEpoch(
                  call['time'] as int,
                );
                final duration = _duration(call, l10n);
                final missed =
                    call['status'] == 'missed' ||
                    (incoming && call['status'] == 'notConnected');
                final notConnected = missed || call['status'] == 'notConnected';
                final ids = recordingIdsForCall(call);
                final row = CupertinoButton(
                  padding: EdgeInsets.zero,
                  onPressed: () {
                    Navigator.of(context).pop();
                    onSelectNumber(number);
                  },
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: CupertinoColors.secondarySystemGroupedBackground
                          .resolveFrom(context),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: CupertinoColors.systemGrey6.resolveFrom(
                              context,
                            ),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            incoming
                                ? CupertinoIcons.arrow_down_left
                                : CupertinoIcons.arrow_up_right,
                            size: 21,
                            color: notConnected
                                ? CupertinoColors.destructiveRed.resolveFrom(
                                    context,
                                  )
                                : CupertinoColors.activeBlue.resolveFrom(
                                    context,
                                  ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                number,
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w600,
                                  color: missed
                                      ? CupertinoColors.destructiveRed
                                            .resolveFrom(context)
                                      : CupertinoColors.label.resolveFrom(
                                          context,
                                        ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '${missed
                                    ? l10n.missedCallType
                                    : incoming
                                    ? l10n.incomingCallType
                                    : l10n.outgoingCallType}'
                                '${notConnected && !missed ? '  ${l10n.callNotConnected}' : ''}'
                                '  ${l10n.callDuration} $duration',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: CupertinoColors.secondaryLabel
                                      .resolveFrom(context),
                                ),
                              ),
                              const SizedBox(height: 5),
                              Text(
                                DateFormat('yyyy/MM/dd HH:mm:ss').format(time),
                                style: TextStyle(
                                  fontSize: 13,
                                  color: CupertinoColors.secondaryLabel
                                      .resolveFrom(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: Icon(
                            CupertinoIcons.chevron_forward,
                            size: 14,
                            color: CupertinoColors.tertiaryLabel.resolveFrom(
                              context,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
                if (!supportsIosBackend || ids.isEmpty) return row;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    row,
                    Align(
                      alignment: Alignment.centerRight,
                      child: CupertinoButton(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        onPressed: () => Navigator.of(context).push(
                          CupertinoPageRoute<void>(
                            builder: (_) => RecordingsPage(
                              state: state,
                              recordingIds: ids.toSet(),
                            ),
                          ),
                        ),
                        child: Text(l10n.viewRecordings),
                      ),
                    ),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }
}
