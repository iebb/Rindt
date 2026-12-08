import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';
import '../models/account.dart';
import '../voice/ios_backend.dart';
import '../voice/router_session.dart';
import 'app_version_label.dart';
import 'call_history_page.dart';
import 'call_page.dart';
import 'call_settings_page.dart';
import 'language_picker.dart';
import 'theme_picker.dart';
import 'jochen_settings_page.dart';
import 'motion.dart';
import 'server_reception.dart';
import 'outgoing_preparation.dart';
import '../voice/dial_number.dart';
import 'sms_actions.dart';

SavedAccount? _callAccount(AppState state) => state.voice.callAccountKey.isEmpty
    ? state.current
    : state.accountForEventKey(state.voice.callAccountKey);

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.state});
  final AppState state;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _tabs = CupertinoTabController();
  int? _presentedCallId;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_callChanged);
  }

  void _callChanged() {
    final voice = widget.state.voice;
    if (!voice.showInAppCall) {
      _presentedCallId = null;
    } else if (_presentedCallId != voice.callId) {
      _presentedCallId = voice.callId;
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_callChanged);
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final l10n = L10n.of(context);
    return Stack(
      children: [
        CupertinoTabScaffold(
          controller: _tabs,
          tabBar: CupertinoTabBar(
            border: null,
            backgroundColor: CupertinoColors.systemBackground.resolveFrom(
              context,
            ),
            items: [
              BottomNavigationBarItem(
                icon: const Icon(CupertinoIcons.chat_bubble_2),
                label: l10n.messages,
              ),
              BottomNavigationBarItem(
                icon: const Icon(CupertinoIcons.phone),
                label: l10n.voice,
              ),
              BottomNavigationBarItem(
                icon: const Icon(CupertinoIcons.person_2),
                label: l10n.accounts,
              ),
            ],
          ),
          tabBuilder: (context, i) {
            final tab = CupertinoTabView(
              builder: (_) => switch (i) {
                0 => _InboxTab(state: s),
                1 => _VoiceTab(state: s),
                _ => _AccountsTab(state: s),
              },
            );
            return supportsIosBackend
                ? IosTabTransition(controller: _tabs, index: i, child: tab)
                : tab;
          },
        ),
        ListenableBuilder(
          listenable: s,
          builder: (context, _) => s.toast == null || supportsIosBackend
              ? const SizedBox.shrink()
              : IncomingToast(state: s),
        ),
        if (!supportsIosBackend) ActiveCallOverlay(state: s),
      ],
    );
  }
}

class ActiveCallOverlay extends StatelessWidget {
  const ActiveCallOverlay({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final s = state;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final visible = s.voice.showInAppCall;
        if (!visible && !supportsIosBackend) return const SizedBox.shrink();
        final callId = s.voice.callId;
        if (visible) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!context.mounted ||
                !s.voice.showInAppCall ||
                s.voice.callId != callId) {
              return;
            }
            FocusManager.instance.primaryFocus?.unfocus();
            if (supportsIosBackend) {
              unawaited(s.voice.acknowledgeCallPresentation(callId!));
            }
          });
        }
        final page = visible
            ? CallPage(
                key: ValueKey(s.voice.callId),
                voice: s.voice,
                accountHeader: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _AccountAvatar(account: _callAccount(s), size: 28),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        _callAccount(s)?.display ?? 'Rindt',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                callerAvatar: supportsIosBackend
                    ? Image.asset(
                        'assets/images/default_call_avatar.png',
                        width: 80,
                        height: 80,
                        excludeFromSemantics: true,
                      )
                    : _PhoneAvatar(label: s.voice.callNumber, size: 80),
                keypad: LayoutBuilder(
                  builder: (context, constraints) {
                    final keySize = (constraints.maxHeight / 4 - 8).clamp(
                      48.0,
                      72.0,
                    );
                    return Column(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        for (final row in const [
                          [('1', ''), ('2', 'ABC'), ('3', 'DEF')],
                          [('4', 'GHI'), ('5', 'JKL'), ('6', 'MNO')],
                          [('7', 'PQRS'), ('8', 'TUV'), ('9', 'WXYZ')],
                          [('*', ''), ('0', '+'), ('#', '')],
                        ])
                          _DialRow(
                            keys: row,
                            onPressed: s.voice.sendDtmf,
                            keySize: keySize,
                          ),
                      ],
                    );
                  },
                ),
              )
            : const SizedBox.shrink();
        return Positioned.fill(
          child: supportsIosBackend
              ? IgnorePointer(
                  ignoring: !visible,
                  child: IosContentTransition(expand: true, child: page),
                )
              : page,
        );
      },
    );
  }
}

class IncomingToast extends StatelessWidget {
  const IncomingToast({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final toast = state.toast!;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted && identical(state.toast, toast)) {
        unawaited(state.iosBackend.acknowledgeMessage(toast));
      }
    });
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: GestureDetector(
            onTap: state.dismissToast,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              decoration: BoxDecoration(
                color: CupertinoColors.systemBackground.resolveFrom(context),
                borderRadius: BorderRadius.circular(16),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x33000000),
                    blurRadius: 18,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${toast['displayName'] ?? toast['userId'] ?? ''}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${toast['text'] ?? ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: CupertinoColors.secondaryLabel.resolveFrom(
                        context,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AccountSwitcher extends StatelessWidget {
  const _AccountSwitcher({required this.state, this.inbox = false});
  final AppState state;
  final bool inbox;

  @override
  Widget build(BuildContext context) {
    final current = state.current;
    return CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: state.accountActionsBlocked
          ? null
          : () => _showAccounts(context),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (inbox && state.allInboxes)
            const Icon(CupertinoIcons.tray_2, size: 28)
          else
            _AccountAvatar(account: current, size: 28),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              inbox && state.allInboxes
                  ? L10n.of(context).allInboxes
                  : current?.display ?? 'Rindt',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: CupertinoColors.label.resolveFrom(context),
              ),
            ),
          ),
          Icon(
            CupertinoIcons.chevron_down,
            size: 14,
            color: CupertinoColors.secondaryLabel.resolveFrom(context),
          ),
        ],
      ),
    );
  }

  void _showAccounts(BuildContext context) {
    if (state.accountActionsBlocked) return;
    final l10n = L10n.of(context);
    showCupertinoModalPopup<void>(
      context: context,
      builder: (ctx) => CupertinoActionSheet(
        title: Text(l10n.switchAccount),
        actions: [
          if (inbox && state.accounts.length > 1)
            CupertinoActionSheetAction(
              onPressed: () {
                Navigator.pop(ctx);
                state.selectAllInboxes();
              },
              child: Text(l10n.allInboxes),
            ),
          for (final account in state.accounts)
            CupertinoActionSheetAction(
              onPressed: () {
                Navigator.pop(ctx);
                if (inbox) {
                  state.selectInbox(account);
                } else {
                  state.switchAccount(account);
                }
              },
              child: Text(
                account.e164 == state.current?.e164 &&
                        !(inbox && state.allInboxes)
                    ? '${account.display}  ${l10n.active}'
                    : account.display,
              ),
            ),
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(ctx);
              state.beginAddAccount();
            },
            child: Text(l10n.addAccount),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(ctx),
          child: Text(l10n.cancel),
        ),
      ),
    );
  }
}

class _InboxTab extends StatefulWidget {
  const _InboxTab({required this.state});
  final AppState state;

  @override
  State<_InboxTab> createState() => _InboxTabState();
}

class _InboxTabState extends State<_InboxTab> {
  final _search = TextEditingController();
  String? _accountKey;
  bool _selecting = false;
  bool _deleting = false;
  final _selected = <String>{};

  @override
  void initState() {
    super.initState();
    _accountKey = _currentAccountKey();
    _search.addListener(_searchChanged);
    widget.state.addListener(_accountChanged);
  }

  String? _currentAccountKey() {
    if (widget.state.allInboxes) return 'all';
    final account = widget.state.current;
    return account == null ? null : widget.state.accountKey(account);
  }

  void _accountChanged() {
    final accountKey = _currentAccountKey();
    if (_accountKey == accountKey) {
      if (_selected.isNotEmpty) {
        _selected.retainAll(_ids(widget.state.inboxRecords));
      }
      return;
    }
    _accountKey = accountKey;
    _selecting = false;
    _selected.clear();
    _search.clear();
  }

  Set<String> _ids(Iterable<Map<String, dynamic>> rows) => {
    for (final row in rows)
      if ('${row['messageId'] ?? ''}'.isNotEmpty)
        '${row['accountKey']}\u0000${row['messageId']}',
  };

  void _searchChanged() => setState(_selected.clear);

  @override
  void dispose() {
    widget.state.removeListener(_accountChanged);
    _search.removeListener(_searchChanged);
    _search.dispose();
    super.dispose();
  }

  void _openThread(_Thread thread, {String? messageId}) {
    final state = widget.state;
    final account = state.accountForEventKey(thread.accountKey);
    if (account == null) return;
    FocusScope.of(context).unfocus();
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (_) => _ThreadPage(
          state: state,
          thread: thread,
          accountKey: state.accountKey(account),
          initialMessageId: messageId,
        ),
      ),
    );
  }

  void _toggleSelection(Set<String> ids) => setState(() {
    if (ids.every(_selected.contains)) {
      _selected.removeAll(ids);
    } else {
      _selected.addAll(ids);
    }
  });

  Future<void> _delete(Set<String> ids, {bool confirm = false}) async {
    final owner = _accountKey;
    if (owner == null || ids.isEmpty || _deleting) return;
    setState(() => _deleting = true);
    try {
      if ((confirm || ids.length > 1) &&
          !await confirmSmsDeletion(context, ids.length)) {
        return;
      }
      if (!mounted || _accountKey != owner) return;
      final byAccount = <String, Set<String>>{};
      for (final row in widget.state.inboxRecords) {
        final account = '${row['accountKey']}';
        final message = '${row['messageId'] ?? ''}';
        if (!ids.contains('$account\u0000$message')) continue;
        byAccount.putIfAbsent(account, () => {}).add(message);
      }
      for (final entry in byAccount.entries) {
        await widget.state.deleteMessages(entry.key, entry.value);
      }
      if (mounted && _accountKey == owner) {
        setState(() => _selected.removeAll(ids));
      }
    } catch (_) {
      if (mounted) widget.state.flash(L10n.of(context).smsDeleteFailed);
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _showMessageActions(
    Set<String> ids,
    Map<String, dynamic>? message,
  ) async {
    final l10n = L10n.of(context);
    final owner = _accountKey;
    final action = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        actions: [
          if (message != null)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, 'copy'),
              child: Text(l10n.smsCopy),
            ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, 'select'),
            child: Text(l10n.smsSelect),
          ),
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, 'delete'),
            child: Text(l10n.smsDelete),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
      ),
    );
    if (!mounted || owner != _accountKey) return;
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: '${message?['text'] ?? ''}'));
    } else if (action == 'select') {
      setState(() {
        _selecting = true;
        _selected.addAll(ids.intersection(_ids(widget.state.inboxRecords)));
      });
    } else if (action == 'delete') {
      await _delete(ids);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final l10n = L10n.of(context);
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final records = state.inboxRecords;
        final query = _search.text.trim();
        final threads = query.isEmpty ? _threads(records) : const <_Thread>[];
        final matches = query.isEmpty
            ? const <Map<String, dynamic>>[]
            : (records.where((row) => _matchesMessage(row, query)).toList()
                ..sort((a, b) => _messageTime(b).compareTo(_messageTime(a))));
        final itemCount = query.isEmpty ? threads.length : matches.length;
        final visibleIds = _selecting
            ? _ids(query.isEmpty ? records : matches)
            : const <String>{};
        return CupertinoPageScaffold(
          navigationBar: CupertinoNavigationBar(
            backgroundColor: CupertinoColors.systemBackground.resolveFrom(
              context,
            ),
            automaticBackgroundVisibility: false,
            transitionBetweenRoutes: false,
            leading: _selecting
                ? CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: () => setState(() {
                      _selecting = false;
                      _selected.clear();
                    }),
                    child: Text(l10n.cancel),
                  )
                : _AccountSwitcher(state: state, inbox: true),
            middle: Text(l10n.messages),
            trailing: supportsIosBackend
                ? _selecting
                      ? CupertinoButton(
                          padding: EdgeInsets.zero,
                          onPressed: visibleIds.isEmpty
                              ? null
                              : () => _toggleSelection(visibleIds),
                          child: Text(
                            visibleIds.isNotEmpty &&
                                    visibleIds.every(_selected.contains)
                                ? l10n.smsDeselectAll
                                : l10n.smsSelectAll,
                          ),
                        )
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _SyncBadge(state: state),
                            CupertinoButton(
                              padding: const EdgeInsets.only(left: 8),
                              onPressed: itemCount == 0
                                  ? null
                                  : () => setState(() => _selecting = true),
                              child: Text(l10n.smsSelect),
                            ),
                          ],
                        )
                : _SyncBadge(state: state),
          ),
          child: SafeArea(
            top: false,
            bottom: false,
            child: Column(
              children: [
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: itemCount == 0
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(32),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        query.isEmpty
                                            ? CupertinoIcons.chat_bubble_2
                                            : CupertinoIcons.search,
                                        size: 36,
                                        color: CupertinoColors.systemGrey
                                            .resolveFrom(context),
                                      ),
                                      const SizedBox(height: 12),
                                      Text(
                                        query.isEmpty
                                            ? l10n.noMessages
                                            : l10n.noSearchResults,
                                      ),
                                      if (query.isEmpty) ...[
                                        const SizedBox(height: 6),
                                        Text(
                                          l10n.noMessagesHint,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            color: CupertinoColors
                                                .secondaryLabel
                                                .resolveFrom(context),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              )
                            : ListView.separated(
                                padding: const EdgeInsets.only(
                                  top: 72,
                                  bottom: 8,
                                ),
                                keyboardDismissBehavior:
                                    ScrollViewKeyboardDismissBehavior.onDrag,
                                itemCount: itemCount,
                                separatorBuilder: (_, _) => Container(
                                  height: 0.5,
                                  color: CupertinoColors.separator.resolveFrom(
                                    context,
                                  ),
                                  margin: const EdgeInsets.only(left: 76),
                                ),
                                itemBuilder: (context, i) {
                                  final message = query.isEmpty
                                      ? null
                                      : matches[i];
                                  final thread = message == null
                                      ? threads[i]
                                      : _threadForMessage(message);
                                  final ids = _ids(
                                    message == null
                                        ? records.where(
                                            (row) =>
                                                '${row['userId']}' ==
                                                    thread.userId &&
                                                row['accountKey'] ==
                                                    thread.accountKey,
                                          )
                                        : [message],
                                  );
                                  final row = CupertinoButton(
                                    padding: EdgeInsets.zero,
                                    onPressed: _selecting
                                        ? () => _toggleSelection(ids)
                                        : () => _openThread(
                                            thread,
                                            messageId: message == null
                                                ? null
                                                : '${message['messageId'] ?? ''}',
                                          ),
                                    child: Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        16,
                                        12,
                                        16,
                                        12,
                                      ),
                                      child: Row(
                                        children: [
                                          if (_selecting)
                                            SmsSelectionMark(
                                              selected:
                                                  ids.isNotEmpty &&
                                                  ids.every(_selected.contains),
                                            ),
                                          _PhoneAvatar(label: thread.title),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    Expanded(
                                                      child: Text(
                                                        thread.title,
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: TextStyle(
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color: CupertinoColors
                                                              .label
                                                              .resolveFrom(
                                                                context,
                                                              ),
                                                        ),
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    Text(
                                                      _shortTime(
                                                        context,
                                                        thread.time,
                                                      ),
                                                      style: TextStyle(
                                                        fontSize: 13,
                                                        color: CupertinoColors
                                                            .secondaryLabel
                                                            .resolveFrom(
                                                              context,
                                                            ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                const SizedBox(height: 4),
                                                Text(
                                                  _messagePreview(
                                                    thread.preview,
                                                    query,
                                                  ),
                                                  maxLines: query.isEmpty
                                                      ? 1
                                                      : 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: CupertinoColors
                                                        .secondaryLabel
                                                        .resolveFrom(context),
                                                  ),
                                                ),
                                                if (state.allInboxes) ...[
                                                  const SizedBox(height: 3),
                                                  Text(
                                                    state
                                                            .accountForEventKey(
                                                              thread.accountKey,
                                                            )
                                                            ?.display ??
                                                        thread.accountKey,
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color: CupertinoColors
                                                          .secondaryLabel
                                                          .resolveFrom(context),
                                                    ),
                                                  ),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                  if (!supportsIosBackend) return row;
                                  return SmsSwipeDelete(
                                    identity:
                                        '$_accountKey:${message == null ? 'thread:${thread.userId}' : 'message:${message['messageId']}'}',
                                    enabled: !_selecting && !_deleting,
                                    onDelete: () => _delete(ids),
                                    child: GestureDetector(
                                      onLongPress: _selecting || _deleting
                                          ? null
                                          : () => _showMessageActions(
                                              ids,
                                              message,
                                            ),
                                      child: row,
                                    ),
                                  );
                                },
                              ),
                      ),
                      Positioned(
                        top: 12,
                        left: 16,
                        right: 16,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(24),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                            child: CupertinoSearchTextField(
                              controller: _search,
                              placeholder: l10n.searchMessages,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 13,
                              ),
                              prefixInsets: const EdgeInsets.only(left: 16),
                              suffixInsets: const EdgeInsets.only(right: 12),
                              decoration: BoxDecoration(
                                color: CupertinoColors.systemGrey6
                                    .resolveFrom(context)
                                    .withValues(alpha: 0.65),
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(
                                  color: CupertinoColors.separator
                                      .resolveFrom(context)
                                      .withValues(alpha: 0.12),
                                  width: 0.5,
                                ),
                              ),
                              onSubmitted: (_) =>
                                  FocusScope.of(context).unfocus(),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_selecting)
                  SmsDeleteBar(
                    count: _selected.length,
                    busy: _deleting,
                    onDelete: () => _delete(Set.of(_selected), confirm: true),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SyncBadge extends StatelessWidget {
  const _SyncBadge({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final accounts = state.allInboxes
        ? state.accounts
        : [if (state.current != null) state.current!];
    final live =
        accounts.isNotEmpty &&
        accounts.every((account) => state.routerStatusFor(account).online);
    final connecting = accounts.any(
      (account) => state.routerStatusFor(account).connecting,
    );
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: Text(
        live
            ? l10n.syncLive
            : connecting
            ? l10n.syncConnecting
            : l10n.syncOffline,
        style: TextStyle(
          fontSize: 13,
          color: live
              ? CupertinoColors.activeGreen.resolveFrom(context)
              : CupertinoColors.secondaryLabel.resolveFrom(context),
        ),
      ),
    );
  }
}

class _ThreadPage extends StatefulWidget {
  const _ThreadPage({
    required this.state,
    required this.thread,
    required this.accountKey,
    this.initialMessageId,
  });
  final AppState state;
  final _Thread thread;
  final String accountKey;
  final String? initialMessageId;

  @override
  State<_ThreadPage> createState() => _ThreadPageState();
}

class _ThreadPageState extends State<_ThreadPage> {
  bool _closing = false;
  bool _selecting = false;
  bool _deleting = false;
  final _selected = <String>{};
  final _messageAnchor = GlobalKey();

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_changed);
  }

  void _changed() {
    if (widget.state.accountForEventKey(widget.accountKey) == null) {
      if (_closing) return;
      _closing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
      });
    } else if (mounted) {
      setState(
        () => _selected.retainAll(
          smsIds(widget.state.messagesForAccount(widget.accountKey)),
        ),
      );
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_changed);
    super.dispose();
  }

  Future<void> _delete(Set<String> ids, {bool confirm = false}) async {
    if (ids.isEmpty || _deleting || _closing) return;
    setState(() => _deleting = true);
    try {
      if (confirm && !await confirmSmsDeletion(context, ids.length)) return;
      if (!mounted || _closing) return;
      await widget.state.deleteMessages(widget.accountKey, ids);
      if (mounted) setState(() => _selected.removeAll(ids));
    } catch (_) {
      if (mounted) widget.state.flash(L10n.of(context).smsDeleteFailed);
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  void _toggleMessage(String id) => setState(() {
    if (!_selected.remove(id)) _selected.add(id);
  });

  Future<void> _messageActions(Map<String, dynamic> row) async {
    final text = '${row['text'] ?? ''}';
    unawaited(HapticFeedback.selectionClick());
    if (!supportsIosBackend) {
      await Clipboard.setData(ClipboardData(text: text));
      return;
    }
    final l10n = L10n.of(context);
    final action = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        actions: [
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(context, 'copy'),
            child: Text(l10n.smsCopy),
          ),
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, 'delete'),
            child: Text(l10n.smsDelete),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
      ),
    );
    if (!mounted || _closing) return;
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: text));
    } else if (action == 'delete') {
      await _delete({'${row['messageId'] ?? ''}'});
    }
  }

  Widget _messageBubble(BuildContext context, Map<String, dynamic> row) {
    final id = '${row['messageId'] ?? ''}';
    final bubble = Align(
      key: ValueKey(id),
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        constraints: BoxConstraints(
          maxWidth:
              MediaQuery.of(context).size.width * (_selecting ? 0.7 : 0.78),
        ),
        decoration: BoxDecoration(
          color: CupertinoColors.systemGrey5.resolveFrom(context),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${row['text'] ?? ''}'),
            const SizedBox(height: 4),
            Text(
              _shortTime(context, _messageTime(row)),
              style: TextStyle(
                fontSize: 11,
                color: CupertinoColors.secondaryLabel.resolveFrom(context),
              ),
            ),
          ],
        ),
      ),
    );
    if (_selecting) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _toggleMessage(id),
        child: Row(
          children: [
            SmsSelectionMark(selected: _selected.contains(id)),
            Expanded(child: bubble),
          ],
        ),
      );
    }
    final interactiveBubble = GestureDetector(
      onLongPress: _deleting || _closing ? null : () => _messageActions(row),
      child: bubble,
    );
    if (!supportsIosBackend) return interactiveBubble;
    return SmsSwipeDelete(
      identity: '${widget.accountKey}:$id',
      enabled: !_deleting && !_closing,
      onDelete: () => _delete({id}),
      child: interactiveBubble,
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final thread = widget.thread;
    final records = state.messagesForAccount(widget.accountKey);
    final rows = records
        .where((row) => '${row['userId']}' == thread.userId)
        .toList()
        .reversed
        .toList();
    final targetIndex = widget.initialMessageId == null
        ? -1
        : rows.indexWhere(
            (row) => '${row['messageId']}' == widget.initialMessageId,
          );
    final anchorIndex = targetIndex < 0 ? 0 : targetIndex;
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        backgroundColor: CupertinoColors.systemBackground.resolveFrom(context),
        automaticBackgroundVisibility: false,
        transitionBetweenRoutes: false,
        leading: _selecting
            ? CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: () => setState(() {
                  _selecting = false;
                  _selected.clear();
                }),
                child: Text(L10n.of(context).cancel),
              )
            : null,
        middle: Text(thread.title),
        trailing: supportsIosBackend
            ? CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: rows.isEmpty
                    ? null
                    : () => setState(() {
                        if (!_selecting) {
                          _selecting = true;
                        } else {
                          final ids = smsIds(rows);
                          if (ids.every(_selected.contains)) {
                            _selected.clear();
                          } else {
                            _selected.addAll(ids);
                          }
                        }
                      }),
                child: Text(
                  !_selecting
                      ? L10n.of(context).smsSelect
                      : _selected.length == rows.length
                      ? L10n.of(context).smsDeselectAll
                      : L10n.of(context).smsSelectAll,
                ),
              )
            : null,
      ),
      child: Column(
        children: [
          Expanded(
            child: CustomScrollView(
              center: _messageAnchor,
              slivers: [
                if (anchorIndex > 0)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: SliverList.builder(
                      itemCount: anchorIndex,
                      itemBuilder: (context, i) =>
                          _messageBubble(context, rows[anchorIndex - i - 1]),
                    ),
                  ),
                SliverPadding(
                  key: _messageAnchor,
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
                  sliver: SliverList.builder(
                    itemCount: rows.length - anchorIndex,
                    itemBuilder: (context, i) =>
                        _messageBubble(context, rows[anchorIndex + i]),
                  ),
                ),
              ],
            ),
          ),
          if (_selecting)
            SmsDeleteBar(
              count: _selected.length,
              busy: _deleting,
              onDelete: () => _delete(Set.of(_selected), confirm: true),
            ),
        ],
      ),
    );
  }
}

class _VoiceTab extends StatefulWidget {
  const _VoiceTab({required this.state});
  final AppState state;

  @override
  State<_VoiceTab> createState() => _VoiceTabState();
}

class _VoiceTabState extends State<_VoiceTab> {
  final number = TextEditingController();
  final _numberFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    number.addListener(_numberChanged);
  }

  void _numberChanged() => setState(() {});

  @override
  void dispose() {
    number.removeListener(_numberChanged);
    number.dispose();
    _numberFocus.dispose();
    super.dispose();
  }

  void _digit(String digit) {
    final voice = widget.state.voice;
    if (voice.inCall) {
      voice.sendDtmf(digit);
      return;
    }
    unawaited(voice.playDialTone(digit));
    final selection = number.selection;
    final start = selection.isValid ? selection.start : number.text.length;
    final end = selection.isValid ? selection.end : number.text.length;
    _editNumber(start, end, digit);
  }

  void _editNumber(int start, int end, String text) {
    _numberFocus.requestFocus();
    Actions.invoke(
      _numberFocus.context!,
      ReplaceTextIntent(
        number.value,
        text,
        TextRange(start: start, end: end),
        SelectionChangedCause.keyboard,
      ),
    );
  }

  void _backspace() {
    if (widget.state.voice.inCall || number.text.isEmpty) return;
    final selection = number.selection;
    final start = selection.isValid ? selection.start : number.text.length;
    final end = selection.isValid ? selection.end : number.text.length;
    if (start != end) {
      _editNumber(start, end, '');
      return;
    }
    if (start <= 0) return;
    _editNumber(start - 1, start, '');
  }

  void _useHistory(String value) {
    _editNumber(0, number.text.length, value);
  }

  void _showHistory() {
    FocusScope.of(context).unfocus();
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (_) =>
            CallHistoryPage(state: widget.state, onSelectNumber: _useHistory),
      ),
    );
  }

  String _callStatus(L10n l10n, String state) => switch (state) {
    'incoming' => l10n.callIncoming,
    'dialing' => l10n.callDialing,
    'ringing' => l10n.callRinging,
    'connecting' => l10n.callConnecting,
    'connected' => l10n.callConnected,
    'ended' => l10n.callEnded,
    _ => '',
  };

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final state = widget.state;
        final voice = state.voice;
        final account = state.outgoingAccount;
        final router = account == null
            ? const RouterAccountStatus('offline')
            : state.routerStatusFor(account);
        final canCall = state.canDial;
        final canDial = state.canDial && number.text.trim().isNotEmpty;
        return CupertinoPageScaffold(
          navigationBar: CupertinoNavigationBar(
            backgroundColor: CupertinoColors.systemBackground.resolveFrom(
              context,
            ),
            automaticBackgroundVisibility: false,
            transitionBetweenRoutes: false,
            leading: supportsIosBackend
                ? OutgoingAccountButton(state: state)
                : _AccountSwitcher(state: state),
            middle: Text(l10n.voice),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _DialConnectionStatus(
                  state: state,
                  status: router,
                  canCall: canCall,
                  compact: true,
                ),
                const SizedBox(width: 12),
                CupertinoButton(
                  padding: EdgeInsets.zero,
                  onPressed: _showHistory,
                  child: Icon(
                    CupertinoIcons.clock,
                    semanticLabel: l10n.callHistory,
                  ),
                ),
              ],
            ),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 18),
              child: Column(
                children: [
                  if (voice.inCall)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        voice.callNumber,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    )
                  else
                    Row(
                      children: [
                        const SizedBox(width: 44),
                        Expanded(
                          child: ShaderMask(
                            blendMode: BlendMode.dstIn,
                            shaderCallback: (bounds) => const LinearGradient(
                              colors: [
                                Color(0x00FFFFFF),
                                Color(0xFFFFFFFF),
                                Color(0xFFFFFFFF),
                                Color(0x00FFFFFF),
                              ],
                              stops: [0, 0.04, 0.96, 1],
                            ).createShader(bounds),
                            child: CupertinoTextField(
                              controller: number,
                              focusNode: _numberFocus,
                              placeholder: l10n.enterNumber,
                              readOnly: !supportsIosBackend,
                              keyboardType: TextInputType.none,
                              showCursor: true,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 30,
                                fontWeight: FontWeight.w500,
                              ),
                              decoration: null,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 44,
                          child: Semantics(
                            label: l10n.deleteDigit,
                            button: true,
                            child: CupertinoButton(
                              padding: EdgeInsets.zero,
                              onPressed: voice.inCall ? null : _backspace,
                              onLongPress: voice.inCall ? null : number.clear,
                              child: const Icon(CupertinoIcons.delete_left),
                            ),
                          ),
                        ),
                      ],
                    ),
                  if (supportsIosBackend &&
                      !voice.inCall &&
                      needsMainlandAreaCode(
                        number.text,
                        countryCode: account?.countryCode ?? '86',
                      ))
                    Text(
                      l10n.dialAreaCodeReminder,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: CupertinoColors.destructiveRed.resolveFrom(
                          context,
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                  if (voice.inCall)
                    SizedBox(
                      height: 22,
                      child: Text(
                        _callStatus(l10n, voice.callState),
                        style: TextStyle(
                          color: voice.connectedCall
                              ? CupertinoColors.activeGreen.resolveFrom(context)
                              : CupertinoColors.secondaryLabel.resolveFrom(
                                  context,
                                ),
                        ),
                      ),
                    )
                  else if (supportsIosBackend)
                    _DialConnectionStatus(
                      state: state,
                      status: router,
                      canCall: canCall,
                    ),
                  if (voice.lastError != null &&
                      !voice.inCall &&
                      !router.connecting)
                    Text(
                      voice.lastError!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: CupertinoColors.destructiveRed.resolveFrom(
                          context,
                        ),
                      ),
                    ),
                  if (!voice.inCall)
                    SizedBox(
                      height: 58,
                      child: Row(
                        children: [
                          Text(
                            l10n.recentCalls,
                            style: TextStyle(
                              fontSize: 13,
                              color: CupertinoColors.secondaryLabel.resolveFrom(
                                context,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: state.dialCallHistory.isEmpty
                                ? Align(
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      l10n.noRecentCalls,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: CupertinoColors.systemGrey
                                            .resolveFrom(context),
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    scrollDirection: Axis.horizontal,
                                    itemCount: state.dialCallHistory.length,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(width: 7),
                                    itemBuilder: (context, index) {
                                      final call = state.dialCallHistory[index];
                                      final value = '${call['number'] ?? ''}';
                                      final rawTime = call['time'];
                                      final time = rawTime is int
                                          ? rawTime
                                          : int.tryParse('$rawTime') ?? 0;
                                      return CupertinoButton(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 5,
                                        ),
                                        color: CupertinoColors.systemGrey6
                                            .resolveFrom(context),
                                        borderRadius: BorderRadius.circular(12),
                                        onPressed: () => _useHistory(value),
                                        child: Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              value,
                                              style: TextStyle(
                                                fontSize: 14,
                                                color: CupertinoColors.label
                                                    .resolveFrom(context),
                                              ),
                                            ),
                                            Text(
                                              _shortTime(context, time),
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: CupertinoColors
                                                    .secondaryLabel
                                                    .resolveFrom(context),
                                              ),
                                            ),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final keySize = (constraints.maxHeight / 4).clamp(
                          44.0,
                          72.0,
                        );
                        return Column(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            _DialRow(
                              keySize: keySize,
                              keys: const [
                                ('1', ''),
                                ('2', 'ABC'),
                                ('3', 'DEF'),
                              ],
                              onPressed: _digit,
                            ),
                            _DialRow(
                              keySize: keySize,
                              keys: const [
                                ('4', 'GHI'),
                                ('5', 'JKL'),
                                ('6', 'MNO'),
                              ],
                              onPressed: _digit,
                            ),
                            _DialRow(
                              keySize: keySize,
                              keys: const [
                                ('7', 'PQRS'),
                                ('8', 'TUV'),
                                ('9', 'WXYZ'),
                              ],
                              onPressed: _digit,
                            ),
                            _DialRow(
                              keySize: keySize,
                              keys: const [('*', ''), ('0', '+'), ('#', '')],
                              onPressed: _digit,
                              onLongPressZero: () => _digit('+'),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  if (voice.inCall)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 18),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          _CallControl(
                            icon: voice.muted
                                ? CupertinoIcons.mic_slash_fill
                                : CupertinoIcons.mic_fill,
                            label: l10n.mute,
                            selected: voice.muted,
                            onPressed: () => voice.setMuted(!voice.muted),
                          ),
                          _CallControl(
                            icon: voice.recording
                                ? CupertinoIcons.stop_circle_fill
                                : CupertinoIcons.recordingtape,
                            label: voice.recording
                                ? l10n.recording
                                : l10n.record,
                            selected: voice.recording,
                            onPressed: voice.connectedCall
                                ? () => voice.recording
                                      ? voice.stopRecording()
                                      : voice.startRecording()
                                : null,
                          ),
                          _CallControl(
                            icon: voice.speaker
                                ? CupertinoIcons.speaker_3_fill
                                : CupertinoIcons.speaker_2_fill,
                            label: l10n.speaker,
                            selected: voice.speaker,
                            onPressed: () => voice.setSpeaker(!voice.speaker),
                          ),
                        ],
                      ),
                    ),
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: voice.inCall
                        ? voice.hangup
                        : !canDial
                        ? null
                        : () async {
                            FocusScope.of(context).unfocus();
                            await state.dial(number.text);
                          },
                    child: AnimatedContainer(
                      duration: uiMotionDuration(context),
                      curve: Curves.easeOut,
                      width: 68,
                      height: 68,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: voice.inCall
                            ? CupertinoColors.destructiveRed.resolveFrom(
                                context,
                              )
                            : canDial
                            ? CupertinoColors.activeGreen.resolveFrom(context)
                            : CupertinoColors.systemGrey3.resolveFrom(context),
                      ),
                      child: Icon(
                        voice.inCall
                            ? CupertinoIcons.phone_down_fill
                            : CupertinoIcons.phone_fill,
                        color: CupertinoColors.white,
                        size: 31,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

String _routerStatusLabel(L10n l10n, RouterAccountStatus status) {
  if (status.owner == 'local' && status.online) return l10n.localReception;
  if (status.state == 'paused') return l10n.serverReceptionPaused;
  if (status.online) return l10n.routerOnline;
  if (status.state == 'reconnecting') return l10n.routerReconnecting;
  if (status.connecting) return l10n.routerConnecting;
  if (status.failed) return l10n.routerFailed;
  return l10n.routerOffline;
}

class _DialConnectionStatus extends StatelessWidget {
  const _DialConnectionStatus({
    required this.state,
    required this.status,
    required this.canCall,
    this.compact = false,
  });

  final AppState state;
  final RouterAccountStatus status;
  final bool canCall;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final expired =
        state.outgoingAccount != null &&
        state.accountNeedsRelogin(state.outgoingAccount!);
    final needsSync =
        state.outgoingAccount != null &&
        state.accountNeedsJochenSync(state.outgoingAccount!);
    final account = state.outgoingAccount;
    final needsRestore =
        account != null && state.accountNeedsServerRestore(account);
    if (compact) {
      final connected = state.usesIosBackend
          ? state.iosBackend.connected
          : status.online && state.voice.loggedIn;
      return CupertinoButton(
        padding: EdgeInsets.zero,
        minimumSize: const Size(0, 44),
        onPressed:
            state.usesIosBackend ||
                account == null ||
                (connected && !expired && !needsSync) ||
                state.accountActionsBlocked ||
                (status.connecting && !expired && !needsSync)
            ? null
            : expired
            ? () => state.beginRelogin(account)
            : needsSync
            ? () => Navigator.of(context).push(
                CupertinoPageRoute<void>(
                  builder: (_) => JochenSettingsPage(state: state),
                ),
              )
            : () => state.connectVoice(account),
        child: Text(
          connected ? l10n.connectionConnected : l10n.connectionDisconnected,
          style: TextStyle(
            fontSize: 13,
            color: connected
                ? CupertinoColors.activeGreen.resolveFrom(context)
                : CupertinoColors.secondaryLabel.resolveFrom(context),
          ),
        ),
      );
    }
    if (state.usesIosBackend && account != null && !expired && !needsSync) {
      if (state.preparingOutgoing(account)) {
        return Row(
          children: [
            const CupertinoActivityIndicator(radius: 7),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.preparingOutgoingCall,
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ],
        );
      }
      final deadline = state.iosBackend.outgoingReadyUntil(account.e164);
      if (deadline != null) {
        return OutgoingReadyStatus(
          state: state,
          account: account,
          deadline: deadline,
        );
      }
    }

    final checkServer =
        state.usesIosBackend &&
        !state.iosBackend.connected &&
        {
          'unauthorized',
          'invalid_configuration',
          'tls_error',
          'unsupported_server',
          'invalid_response',
        }.contains(state.iosBackend.errorCode);
    if (state.usesIosBackend &&
        account != null &&
        (needsRestore || (!expired && !needsSync))) {
      final connected = state.iosBackend.connected;
      final serverLabel = connected
          ? l10n.jochenConnected
          : checkServer
          ? l10n.jochenConnectionFailed
          : state.iosBackend.connectionState == 'connecting' ||
                state.iosBackend.connectionState == 'reconnecting'
          ? l10n.jochenConnecting
          : l10n.jochenDisconnected;
      final reception = serverReceptionLabel(state, account, l10n);
      final message = !connected
          ? '$serverLabel  ${needsRestore
                ? reception
                : checkServer
                ? ''
                : l10n.localDialOnDemand}'
          : !needsRestore && status.failed
          ? '$reception  ${l10n.connectionRetryingAutomatically}'
          : reception;
      final hint = serverReceptionHint(state, account, l10n);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            message,
            style: TextStyle(
              fontSize: 13,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
          ),
          if (hint.isNotEmpty)
            Text(
              hint,
              style: TextStyle(
                fontSize: 12,
                color: CupertinoColors.secondaryLabel.resolveFrom(context),
              ),
            ),
          if (needsRestore || !connected || state.canPrepareOutgoing)
            Wrap(
              spacing: 16,
              children: [
                if (!connected)
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: state.accountActionsBlocked
                        ? null
                        : checkServer
                        ? () => Navigator.of(context).push(
                            CupertinoPageRoute<void>(
                              builder: (_) => JochenSettingsPage(state: state),
                            ),
                          )
                        : state.iosBackend.refresh,
                    child: Text(
                      checkServer ? l10n.jochenServer : l10n.retryConnection,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                if (state.canPrepareOutgoing)
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: state.prepareOutgoing,
                    child: Text(
                      l10n.prepareOutgoingCall,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                if (needsRestore && connected)
                  ServerReceptionButton(state: state, account: account)
                else if (!needsRestore &&
                    !state.canPrepareOutgoing &&
                    state.canTakeOverAccountLocally(account))
                  CupertinoButton(
                    padding: EdgeInsets.zero,
                    onPressed: state.accountActionsBlocked
                        ? null
                        : () => state.takeOverLocally(account),
                    child: Text(
                      l10n.localTakeover,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
              ],
            ),
        ],
      );
    }
    final automaticRetry =
        state.usesIosBackend &&
        state.iosBackend.connected &&
        status.failed &&
        !expired &&
        !needsSync;
    final availability = expired
        ? l10n.loginExpired
        : needsSync
        ? l10n.jochenSyncPending
        : automaticRetry
        ? l10n.connectionRetryingAutomatically
        : canCall
        ? l10n.callAvailable
        : l10n.callUnavailable;
    final action = expired
        ? l10n.relogin
        : needsSync
        ? l10n.jochenUpload
        : checkServer
        ? l10n.jochenServer
        : l10n.retry;
    return Row(
      children: [
        Expanded(
          child: AnimatedDefaultTextStyle(
            duration: uiMotionDuration(context),
            curve: Curves.easeOut,
            style: DefaultTextStyle.of(context).style.copyWith(
              fontSize: 13,
              color: canCall
                  ? CupertinoColors.activeGreen.resolveFrom(context)
                  : CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
            child: Text(
              '${_routerStatusLabel(l10n, status)}  $availability',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        if (!canCall &&
            !automaticRetry &&
            (!status.connecting || expired || needsSync))
          CupertinoButton(
            padding: const EdgeInsets.only(left: 12),
            onPressed: state.accountActionsBlocked
                ? null
                : expired
                ? () => state.beginRelogin(account!)
                : needsSync || checkServer
                ? () => Navigator.of(context).push(
                    CupertinoPageRoute<void>(
                      builder: (_) => JochenSettingsPage(state: state),
                    ),
                  )
                : state.usesIosBackend
                ? state.iosBackend.refresh
                : () => state.connectVoice(account),
            child: Text(action, style: const TextStyle(fontSize: 13)),
          ),
      ],
    );
  }
}

class _DialRow extends StatelessWidget {
  const _DialRow({
    required this.keys,
    required this.onPressed,
    this.onLongPressZero,
    this.keySize = 72,
  });

  final List<(String, String)> keys;
  final ValueChanged<String> onPressed;
  final VoidCallback? onLongPressZero;
  final double keySize;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      for (final key in keys)
        Expanded(
          child: CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: () => onPressed(key.$1),
            onLongPress: key.$1 == '0' ? onLongPressZero : null,
            child: Center(
              child: Container(
                width: keySize,
                height: keySize,
                decoration: BoxDecoration(
                  color: CupertinoColors.systemGrey5.resolveFrom(context),
                  shape: BoxShape.circle,
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      key.$1,
                      style: TextStyle(
                        fontSize: 30,
                        height: 1,
                        color: CupertinoColors.label.resolveFrom(context),
                      ),
                    ),
                    if (key.$2.isNotEmpty)
                      Text(
                        key.$2,
                        style: TextStyle(
                          fontSize: 10,
                          letterSpacing: 1.5,
                          color: CupertinoColors.secondaryLabel.resolveFrom(
                            context,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

class _CallControl extends StatelessWidget {
  const _CallControl({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      CupertinoButton(
        padding: EdgeInsets.zero,
        onPressed: onPressed,
        child: AnimatedContainer(
          duration: uiMotionDuration(context),
          curve: Curves.easeOut,
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: selected
                ? CupertinoColors.activeBlue.resolveFrom(context)
                : CupertinoColors.systemGrey5.resolveFrom(context),
          ),
          child: Icon(
            icon,
            color: selected
                ? CupertinoColors.white
                : CupertinoColors.label.resolveFrom(context),
          ),
        ),
      ),
      const SizedBox(height: 3),
      Text(label, style: const TextStyle(fontSize: 12)),
    ],
  );
}

class _AccountsTab extends StatelessWidget {
  const _AccountsTab({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final s = state;
        final a = s.current;
        return Stack(
          children: [
            CupertinoPageScaffold(
              navigationBar: CupertinoNavigationBar(
                backgroundColor: CupertinoColors.systemBackground.resolveFrom(
                  context,
                ),
                automaticBackgroundVisibility: false,
                transitionBetweenRoutes: false,
                leading: _AccountSwitcher(state: s),
                middle: Text(l10n.accounts),
                trailing: CupertinoButton(
                  padding: EdgeInsets.zero,
                  onPressed: s.accountActionsBlocked ? null : s.refreshStatus,
                  child: const Icon(CupertinoIcons.refresh),
                ),
              ),
              child: ListView(
                children: [
                  CupertinoFormSection.insetGrouped(
                    header: Text(l10n.numberParking),
                    children: [
                      for (final account in s.accounts)
                        CupertinoListTile(
                          padding: const EdgeInsetsDirectional.fromSTEB(
                            20,
                            10,
                            14,
                            10,
                          ),
                          leading: _AccountAvatar(account: account, size: 36),
                          title: Text(
                            account.display,
                            style: s.accountNeedsRelogin(account)
                                ? TextStyle(
                                    color: CupertinoColors.destructiveRed
                                        .resolveFrom(context),
                                    fontWeight: FontWeight.w600,
                                  )
                                : null,
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                account.trusted
                                    ? '${account.e164}  ${l10n.deviceVerified}'
                                    : '${account.e164}  ${l10n.deviceUnverified}',
                              ),
                              const SizedBox(height: 3),
                              _AccountConnectionLabel(
                                status: s.routerStatusFor(account),
                                expired: s.accountNeedsRelogin(account),
                                needsSync: s.accountNeedsJochenSync(account),
                                receptionLabel:
                                    s.usesIosBackend &&
                                        account.jochenUrl == s.iosBackend.url
                                    ? serverReceptionLabel(s, account, l10n)
                                    : null,
                              ),
                              if (serverReceptionHint(
                                s,
                                account,
                                l10n,
                              ).isNotEmpty)
                                Text(
                                  serverReceptionHint(s, account, l10n),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: CupertinoColors.secondaryLabel
                                        .resolveFrom(context),
                                  ),
                                ),
                            ],
                          ),
                          trailing: s.accountNeedsServerRestore(account)
                              ? ServerReceptionButton(
                                  state: s,
                                  account: account,
                                )
                              : s.accountNeedsRelogin(account)
                              ? CupertinoButton(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  onPressed: s.accountActionsBlocked
                                      ? null
                                      : () => s.beginRelogin(account),
                                  child: Text(l10n.relogin),
                                )
                              : s.accountNeedsJochenSync(account)
                              ? CupertinoButton(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  onPressed: s.accountActionsBlocked
                                      ? null
                                      : () => Navigator.of(context).push(
                                          CupertinoPageRoute<void>(
                                            builder: (_) =>
                                                JochenSettingsPage(state: s),
                                          ),
                                        ),
                                  child: Text(l10n.jochenUpload),
                                )
                              : CupertinoSwitch(
                                  value: account.parkingOn,
                                  onChanged: s.accountActionsBlocked
                                      ? null
                                      : (on) => _setParking(
                                          context,
                                          s,
                                          account,
                                          on,
                                          l10n,
                                        ),
                                ),
                          onTap:
                              s.accountActionsBlocked || account.e164 == a?.e164
                              ? null
                              : () => s.switchAccount(account),
                        ),
                      CupertinoListTile(
                        leading: const Icon(CupertinoIcons.person_add),
                        title: Text(l10n.addAccount),
                        onTap: s.accountActionsBlocked
                            ? null
                            : s.beginAddAccount,
                      ),
                    ],
                  ),
                  if (supportsIosBackend)
                    CupertinoFormSection.insetGrouped(
                      children: [
                        CupertinoListTile(
                          leading: const Icon(CupertinoIcons.phone_circle),
                          title: Text(l10n.callSettings),
                          trailing: const CupertinoListTileChevron(),
                          onTap: () => Navigator.of(context).push(
                            CupertinoPageRoute<void>(
                              builder: (_) => CallSettingsPage(state: s),
                            ),
                          ),
                        ),
                        CupertinoListTile(
                          leading: const Icon(CupertinoIcons.cloud),
                          title: Text(l10n.jochenServer),
                          trailing: const CupertinoListTileChevron(),
                          onTap: s.accountActionsBlocked
                              ? null
                              : () => Navigator.of(context).push(
                                  CupertinoPageRoute<void>(
                                    builder: (_) =>
                                        JochenSettingsPage(state: s),
                                  ),
                                ),
                        ),
                      ],
                    ),
                  CupertinoFormSection.insetGrouped(
                    children: [
                      CupertinoListTile(
                        leading: const Icon(CupertinoIcons.globe),
                        title: Text(l10n.language),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              selectedLanguageName(context, s),
                              style: TextStyle(
                                color: CupertinoColors.secondaryLabel
                                    .resolveFrom(context),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Icon(
                              CupertinoIcons.chevron_forward,
                              size: 17,
                              color: CupertinoColors.tertiaryLabel.resolveFrom(
                                context,
                              ),
                            ),
                          ],
                        ),
                        onTap: () => showLanguagePicker(context, s),
                      ),
                      CupertinoListTile(
                        leading: const Icon(
                          CupertinoIcons.circle_lefthalf_fill,
                        ),
                        title: Text(l10n.appearance),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              themeModeLabel(l10n, s.themeMode),
                              style: TextStyle(
                                color: CupertinoColors.secondaryLabel
                                    .resolveFrom(context),
                              ),
                            ),
                            const SizedBox(width: 6),
                            const CupertinoListTileChevron(),
                          ],
                        ),
                        onTap: () => showThemePicker(context, s),
                      ),
                    ],
                  ),
                  CupertinoFormSection.insetGrouped(
                    children: [
                      CupertinoListTile(
                        title: Text(l10n.exportJson),
                        onTap: () async {
                          await Clipboard.setData(
                            ClipboardData(text: s.export()),
                          );
                          s.flash('Exported');
                        },
                      ),
                      CupertinoListTile(
                        title: Text(l10n.importJson),
                        onTap: s.accountActionsBlocked
                            ? null
                            : () async {
                                final data = await Clipboard.getData(
                                  'text/plain',
                                );
                                final raw = data?.text ?? '';
                                if (raw.isEmpty) return;
                                final n = await s.importRaw(raw);
                                if (n > 0) s.flash('Imported $n');
                              },
                      ),
                      CupertinoListTile(
                        title: Text(
                          l10n.removeCurrent,
                          style: TextStyle(
                            color: CupertinoColors.destructiveRed.resolveFrom(
                              context,
                            ),
                          ),
                        ),
                        onTap: s.accountActionsBlocked ? null : s.logout,
                      ),
                    ],
                  ),
                  if (s.notice != null)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        s.notice!,
                        style: TextStyle(
                          color: CupertinoColors.secondaryLabel.resolveFrom(
                            context,
                          ),
                        ),
                      ),
                    ),
                  const AppVersionLabel(),
                ],
              ),
            ),
            if (s.accountOperationPending)
              Positioned.fill(
                child: AbsorbPointer(
                  child: ColoredBox(
                    color: const Color(0x14000000),
                    child: Center(
                      child: Container(
                        width: 68,
                        height: 68,
                        decoration: BoxDecoration(
                          color: CupertinoColors.systemBackground.resolveFrom(
                            context,
                          ),
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x24000000),
                              blurRadius: 18,
                              offset: Offset(0, 6),
                            ),
                          ],
                        ),
                        child: const CupertinoActivityIndicator(radius: 16),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _AccountConnectionLabel extends StatelessWidget {
  const _AccountConnectionLabel({
    required this.status,
    required this.expired,
    required this.needsSync,
    this.receptionLabel,
  });

  final RouterAccountStatus status;
  final bool expired;
  final bool needsSync;
  final String? receptionLabel;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final label =
        receptionLabel ??
        (needsSync && !expired
            ? l10n.jochenSyncPending
            : _routerStatusLabel(l10n, status));
    final color = expired
        ? CupertinoColors.destructiveRed.resolveFrom(context)
        : needsSync
        ? CupertinoColors.secondaryLabel.resolveFrom(context)
        : status.online
        ? CupertinoColors.activeGreen.resolveFrom(context)
        : status.failed
        ? CupertinoColors.destructiveRed.resolveFrom(context)
        : CupertinoColors.secondaryLabel.resolveFrom(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            expired && label != l10n.loginExpired
                ? '$label  ${l10n.loginExpired}'
                : label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 13, color: color),
          ),
        ),
      ],
    );
  }
}

Future<void> _setParking(
  BuildContext context,
  AppState state,
  SavedAccount account,
  bool on,
  L10n l10n,
) async {
  final manualRoaming = on && state.requiresManualRoaming;
  if (on && !account.trusted) {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: Text(
          manualRoaming
              ? l10n.enableRoamingManuallyTitle
              : l10n.enableRoamingTitle,
        ),
        content: Text(
          manualRoaming
              ? l10n.enableRoamingManuallyBody
              : l10n.enableRoamingBody,
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.cancel),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              manualRoaming ? l10n.dataRoamingEnabled : l10n.continueAction,
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
  }

  final changed = await state.setForward(on, account: account);
  if (changed || !context.mounted) return;
  await showCupertinoDialog<void>(
    context: context,
    builder: (ctx) => CupertinoAlertDialog(
      title: Text(l10n.operationFailed),
      content: Text(state.notice ?? l10n.operationFailedBody),
      actions: [
        CupertinoDialogAction(
          isDefaultAction: true,
          onPressed: () => Navigator.pop(ctx),
          child: Text(l10n.ok),
        ),
      ],
    ),
  );
}

class _AccountAvatar extends StatelessWidget {
  const _AccountAvatar({required this.account, required this.size});
  final SavedAccount? account;
  final double size;

  @override
  Widget build(BuildContext context) {
    final mobile = account?.mobile ?? '';
    final initials = mobile.length >= 2
        ? mobile.substring(mobile.length - 2)
        : 'RX';
    final url = account?.avatarUrl ?? '';
    return ClipOval(
      child: SizedBox(
        width: size,
        height: size,
        child: url.isNotEmpty
            ? Image.network(url, fit: BoxFit.cover)
            : ColoredBox(
                color: CupertinoColors.systemGrey5.resolveFrom(context),
                child: Center(
                  child: Text(
                    initials,
                    style: TextStyle(
                      fontSize: size * 0.34,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class _PhoneAvatar extends StatelessWidget {
  const _PhoneAvatar({required this.label, this.size = 48});
  final String label;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (supportsIosBackend) {
      return ClipOval(
        child: Image.asset(
          'assets/images/default_call_avatar.png',
          width: size,
          height: size,
          fit: BoxFit.cover,
          excludeFromSemantics: true,
        ),
      );
    }
    final text = label.replaceAll(RegExp(r'\D'), '');
    final initials = text.length >= 2
        ? text.substring(text.length - 2)
        : label.characters.take(2).toString();
    return Container(
      width: size,
      height: size,
      decoration: const BoxDecoration(
        color: Color(0xFF34C759),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text(
        initials,
        style: TextStyle(
          fontSize: size / 3,
          color: CupertinoColors.white,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _Thread {
  const _Thread({
    required this.accountKey,
    required this.userId,
    required this.title,
    required this.preview,
    required this.time,
  });
  final String userId;
  final String accountKey;
  final String title;
  final String preview;
  final int time;
}

_Thread _threadForMessage(Map<String, dynamic> row) {
  final userId = '${row['userId'] ?? ''}';
  final displayName = '${row['displayName'] ?? ''}'.trim();
  return _Thread(
    accountKey: '${row['accountKey'] ?? ''}',
    userId: userId,
    title: displayName.isEmpty ? userId : displayName,
    preview: '${row['text'] ?? ''}',
    time: _messageTime(row),
  );
}

bool _matchesMessage(Map<String, dynamic> row, String query) {
  final userId = '${row['userId'] ?? ''}';
  if (userId.isEmpty) return false;
  final needle = query.toLowerCase();
  if ([
    userId,
    '${row['displayName'] ?? ''}',
    '${row['text'] ?? ''}',
  ].any((value) => value.toLowerCase().contains(needle))) {
    return true;
  }
  // Phone numbers may have been formatted with spaces, parentheses or dashes.
  if (!RegExp(r'^\+?[0-9\s()-]+$').hasMatch(query)) return false;
  final digits = query.replaceAll(RegExp(r'[^0-9]'), '');
  return digits.isNotEmpty &&
      userId.replaceAll(RegExp(r'[^0-9]'), '').contains(digits);
}

String _messagePreview(String text, String query) {
  if (query.isEmpty) return text;
  final match = text.toLowerCase().indexOf(query.toLowerCase());
  if (match <= 24) return text;
  return '…${text.substring(match - 16)}';
}

List<_Thread> _threads(List<Map<String, dynamic>> rows) {
  final map = <String, _Thread>{};
  for (final row in rows) {
    final thread = _threadForMessage(row);
    if (thread.userId.isEmpty) continue;
    final key = '${thread.accountKey}\u0000${thread.userId}';
    if (!map.containsKey(key) || map[key]!.time < thread.time) {
      map[key] = thread;
    }
  }
  return map.values.toList()..sort((a, b) => b.time.compareTo(a.time));
}

int _messageTime(Map<String, dynamic> row) {
  final value = row['sentTime'] ?? row['time'] ?? 0;
  return value is int ? value : int.tryParse('$value') ?? 0;
}

String _shortTime(BuildContext context, int millis) {
  if (millis <= 0) return '';
  final l10n = L10n.of(context);
  final date = DateTime.fromMillisecondsSinceEpoch(millis);
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(date.year, date.month, date.day);
  if (day == today) return DateFormat.Hm().format(date);
  if (day == today.subtract(const Duration(days: 1))) return l10n.yesterday;
  return DateFormat.MMMd().format(date);
}
