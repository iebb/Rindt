import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../app_state.dart';
import '../l10n/app_localizations.dart';
import '../voice/recordings.dart';

class RecordingsPage extends StatefulWidget {
  const RecordingsPage({super.key, required this.state, this.recordingIds});
  final AppState state;
  final Set<String>? recordingIds;

  @override
  State<RecordingsPage> createState() => _RecordingsPageState();
}

class _RecordingsPageState extends State<RecordingsPage>
    with WidgetsBindingObserver {
  final library = Recordings();
  List<CallRecording> files = [];
  bool loading = true;
  bool opening = false;
  String? error;
  int revision = 0;
  int refresh = 0;

  @override
  void initState() {
    super.initState();
    revision = widget.state.voice.recordingRevision;
    widget.state.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  void _changed() {
    if (revision != widget.state.voice.recordingRevision) {
      revision = widget.state.voice.recordingRevision;
      _load();
    }
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  Future<void> _load() async {
    final request = ++refresh;
    try {
      final values = await library.load();
      if (!mounted || request != refresh) return;
      setState(() {
        files = values
            .where(
              (file) =>
                  widget.recordingIds == null ||
                  widget.recordingIds!.contains(file.id),
            )
            .toList();
        loading = false;
        error = null;
      });
    } on PlatformException catch (failure) {
      if (!mounted || request != refresh) return;
      setState(() {
        loading = false;
        error = failure.code;
      });
    } on MissingPluginException {
      if (!mounted || request != refresh) return;
      setState(() {
        loading = false;
        error = 'unavailable';
      });
    }
  }

  String _errorText(L10n l) => switch (error) {
    'call_in_progress' => l.recordingWaitForCall,
    'recording_not_found' => l.recordingFileMissing,
    _ => l.recordingOpenFailed,
  };

  Future<void> _open(CallRecording file, {bool share = false}) async {
    if (opening ||
        file.active ||
        !file.ready ||
        widget.state.accountActionsBlocked) {
      return;
    }
    setState(() {
      opening = true;
      error = null;
    });
    try {
      if (share) {
        await library.share(file.id);
      } else {
        await library.preview(file.id);
      }
    } on PlatformException catch (failure) {
      if (mounted) setState(() => error = failure.code);
    } finally {
      if (mounted) setState(() => opening = false);
    }
  }

  String _duration(Duration duration) {
    final minutes = duration.inMinutes.toString().padLeft(2, '0');
    return '$minutes:${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  String _size(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB'
      : '${(bytes / 1024).ceil()} KB';

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: Text(l.recordings),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: loading ? null : _load,
          child: Icon(CupertinoIcons.refresh, semanticLabel: l.retry),
        ),
      ),
      child: SafeArea(
        top: false,
        child: loading
            ? const Center(child: CupertinoActivityIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
                children: [
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        _errorText(l),
                        style: TextStyle(
                          color: CupertinoColors.destructiveRed.resolveFrom(
                            context,
                          ),
                        ),
                      ),
                    ),
                  if (widget.state.voice.inCall ||
                      widget.state.iosBackend.preparingAccount.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(l.recordingWaitForCall),
                    ),
                  if (files.isEmpty && error == null)
                    Padding(
                      padding: const EdgeInsets.only(top: 36),
                      child: Center(
                        child: Text(
                          widget.recordingIds == null
                              ? l.noRecordings
                              : l.recordingFileMissing,
                        ),
                      ),
                    ),
                  for (final file in files)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: CupertinoColors
                              .secondarySystemGroupedBackground
                              .resolveFrom(context),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              file.number.isEmpty
                                  ? l.callRecording
                                  : file.number,
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              DateFormat(
                                'yyyy/MM/dd HH:mm:ss',
                              ).format(file.createdAt),
                            ),
                            if (file.account.isNotEmpty) Text(file.account),
                            const SizedBox(height: 4),
                            Text(
                              file.active
                                  ? l.recording
                                  : !file.ready
                                  ? l.recordingIncomplete
                                  : '${_duration(file.duration)}  ${_size(file.size)}',
                              style: TextStyle(
                                fontSize: 13,
                                color: CupertinoColors.secondaryLabel
                                    .resolveFrom(context),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                CupertinoButton(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  onPressed:
                                      opening ||
                                          file.active ||
                                          !file.ready ||
                                          widget.state.accountActionsBlocked
                                      ? null
                                      : () => _open(file),
                                  child: Text(l.playRecording),
                                ),
                                const SizedBox(width: 12),
                                CupertinoButton(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  onPressed:
                                      opening ||
                                          file.active ||
                                          !file.ready ||
                                          widget.state.accountActionsBlocked
                                      ? null
                                      : () => _open(file, share: true),
                                  child: Text(l.exportRecording),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  @override
  void dispose() {
    widget.state.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
