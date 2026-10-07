import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../voice/router_session.dart';
import '../voice/ios_backend.dart';
import 'motion.dart';

class CallPage extends StatefulWidget {
  const CallPage({
    super.key,
    required this.voice,
    required this.accountHeader,
    required this.callerAvatar,
    required this.keypad,
  });

  final RouterSession voice;
  final Widget accountHeader;
  final Widget callerAvatar;
  final Widget keypad;

  @override
  State<CallPage> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  bool _showKeypad = false;

  String _status(L10n l10n) => switch (widget.voice.callState) {
    'incoming' => l10n.callIncoming,
    'dialing' => l10n.callDialing,
    'ringing' => l10n.callRinging,
    'connected' => l10n.callConnected,
    _ => l10n.callConnecting,
  };

  String _mediaStatus(L10n l10n) {
    if (widget.voice.incomingCall) return '';
    return switch (widget.voice.callMediaMode) {
      'local' || 'direct_mobile' => l10n.callMediaLocal,
      'direct_pending' => l10n.callMediaConnectingLocal,
      'relay' => l10n.callMediaRelay,
      'relay_pending' => l10n.callMediaConnectingRelay,
      _ => '',
    };
  }

  Widget _mediaLabel(String label) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Text(
      label,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 13,
        color: CupertinoColors.secondaryLabel.resolveFrom(context),
      ),
    ),
  );

  Widget _actionTransition(Widget child) =>
      supportsIosBackend ? IosContentTransition(child: child) : child;

  Widget _callStatus(L10n l10n, {bool compact = false}) {
    final voice = widget.voice;
    final status = voice.connectedCall
        ? _CallDuration(key: const ValueKey('connected'), voice: voice)
        : Text(
            _status(l10n),
            key: ValueKey(voice.callState),
            style: compact
                ? null
                : TextStyle(
                    fontSize: 17,
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                  ),
          );
    return supportsIosBackend ? IosContentTransition(child: status) : status;
  }

  @override
  Widget build(BuildContext context) {
    final voice = widget.voice;
    final l10n = L10n.of(context);
    final mediaStatus = _mediaStatus(l10n);
    return CupertinoPageScaffold(
      backgroundColor: CupertinoColors.systemGroupedBackground.resolveFrom(
        context,
      ),
      navigationBar: CupertinoNavigationBar(
        backgroundColor: CupertinoColors.systemBackground.resolveFrom(context),
        automaticBackgroundVisibility: false,
        automaticallyImplyLeading: false,
        transitionBetweenRoutes: false,
        leading: widget.accountHeader,
        middle: Text(l10n.voice),
      ),
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Column(
                children: [
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: supportsIosBackend
                          ? iosMotionDuration(context)
                          : uiMotionDuration(context),
                      switchInCurve: Curves.easeOut,
                      switchOutCurve: Curves.easeOut,
                      layoutBuilder: (current, previous) => Stack(
                        fit: StackFit.expand,
                        children: [
                          for (final child
                              in supportsIosBackend &&
                                      MediaQuery.disableAnimationsOf(context)
                                  ? const <Widget>[]
                                  : previous)
                            ExcludeFocus(
                              child: IgnorePointer(
                                child: ExcludeSemantics(child: child),
                              ),
                            ),
                          ?current,
                        ],
                      ),
                      child: _showKeypad && !voice.incomingCall
                          ? Padding(
                              padding: const EdgeInsets.only(
                                top: 20,
                                bottom: 8,
                              ),
                              child: Column(
                                children: [
                                  Text(
                                    voice.callNumber,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 26,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  _callStatus(l10n, compact: true),
                                  if (supportsIosBackend && voice.recording)
                                    _RecordingDuration(voice: voice),
                                  if (mediaStatus.isNotEmpty)
                                    _mediaLabel(mediaStatus),
                                  const SizedBox(height: 12),
                                  Expanded(child: widget.keypad),
                                ],
                              ),
                            )
                          : SingleChildScrollView(
                              key: supportsIosBackend
                                  ? ValueKey(voice.incomingCall)
                                  : null,
                              padding: const EdgeInsets.only(
                                top: 24,
                                bottom: 16,
                              ),
                              child: Column(
                                children: [
                                  _CallCard(
                                    child: Column(
                                      children: [
                                        widget.callerAvatar,
                                        const SizedBox(height: 24),
                                        Text(
                                          voice.callNumber,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(
                                            fontSize: 30,
                                            fontWeight: FontWeight.w600,
                                            letterSpacing: -0.6,
                                            height: 1.25,
                                          ),
                                        ),
                                        const SizedBox(height: 12),
                                        _callStatus(l10n),
                                        if (supportsIosBackend &&
                                            voice.recording)
                                          _RecordingDuration(voice: voice),
                                        if (mediaStatus.isNotEmpty)
                                          _mediaLabel(mediaStatus),
                                      ],
                                    ),
                                  ),
                                  if (!voice.incomingCall) ...[
                                    const SizedBox(height: 20),
                                    _CallCard(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          CupertinoSlidingSegmentedControl<
                                            bool
                                          >(
                                            groupValue: supportsIosBackend
                                                ? voice.speakerTarget ??
                                                      voice.speaker
                                                : voice.speaker,
                                            onValueChanged: (value) {
                                              if ((!supportsIosBackend ||
                                                      !voice.speakerChanging) &&
                                                  value != null &&
                                                  value != voice.speaker) {
                                                voice.setSpeaker(value);
                                              }
                                            },
                                            children: {
                                              false: _AudioRouteLabel(
                                                icon: CupertinoIcons.phone,
                                                label: l10n.earpiece,
                                              ),
                                              true: _AudioRouteLabel(
                                                icon: CupertinoIcons.speaker_3,
                                                label: l10n.speaker,
                                              ),
                                            },
                                          ),
                                          const SizedBox(height: 24),
                                          Row(
                                            children: [
                                              Expanded(
                                                child: _CallTool(
                                                  icon: voice.muted
                                                      ? CupertinoIcons
                                                            .mic_slash_fill
                                                      : CupertinoIcons.mic,
                                                  label: l10n.mute,
                                                  selected: voice.muted,
                                                  onPressed: voice.connectedCall
                                                      ? () => voice.setMuted(
                                                          !voice.muted,
                                                        )
                                                      : null,
                                                ),
                                              ),
                                              Expanded(
                                                child: _CallTool(
                                                  icon: CupertinoIcons
                                                      .square_grid_3x2,
                                                  label: l10n.keypad,
                                                  selected: false,
                                                  onPressed: voice.connectedCall
                                                      ? () => setState(
                                                          () => _showKeypad =
                                                              true,
                                                        )
                                                      : null,
                                                ),
                                              ),
                                              Expanded(
                                                child: _CallTool(
                                                  icon: voice.recording
                                                      ? CupertinoIcons
                                                            .stop_circle
                                                      : CupertinoIcons
                                                            .recordingtape,
                                                  label: voice.recording
                                                      ? l10n.recording
                                                      : l10n.record,
                                                  selected: voice.recording,
                                                  onPressed: voice.connectedCall
                                                      ? () => voice.recording
                                                            ? voice
                                                                  .stopRecording()
                                                            : voice
                                                                  .startRecording()
                                                      : null,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                  if (voice.lastError != null) ...[
                                    const SizedBox(height: 16),
                                    Text(
                                      voice.lastError!,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 14,
                                        color: CupertinoColors.destructiveRed
                                            .resolveFrom(context),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.only(
                      top: _showKeypad ? 8 : 16,
                      bottom: _showKeypad ? 16 : 24,
                    ),
                    child: _actionTransition(
                      Row(
                        key: ValueKey(voice.incomingCall),
                        mainAxisAlignment: voice.incomingCall
                            ? MainAxisAlignment.spaceEvenly
                            : MainAxisAlignment.center,
                        children: [
                          if (_showKeypad && !voice.incomingCall)
                            Expanded(
                              child: CupertinoButton(
                                padding: EdgeInsets.zero,
                                onPressed: () =>
                                    setState(() => _showKeypad = false),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(CupertinoIcons.chevron_left, size: 26),
                                    const SizedBox(height: 8),
                                    Text(
                                      l10n.backToCall,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          _CallAction(
                            icon: CupertinoIcons.phone_down_fill,
                            label: voice.incomingCall
                                ? l10n.declineCall
                                : l10n.hangUp,
                            color: CupertinoColors.destructiveRed.resolveFrom(
                              context,
                            ),
                            onPressed: voice.hangup,
                          ),
                          if (_showKeypad && !voice.incomingCall)
                            const Spacer(),
                          if (voice.incomingCall)
                            _CallAction(
                              icon: CupertinoIcons.phone_fill,
                              label: l10n.answerCall,
                              color: CupertinoColors.activeGreen.resolveFrom(
                                context,
                              ),
                              busy: voice.answering,
                              onPressed: voice.answering ? null : voice.answer,
                            ),
                        ],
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

class _CallCard extends StatelessWidget {
  const _CallCard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(24),
    decoration: BoxDecoration(
      color: CupertinoColors.secondarySystemGroupedBackground.resolveFrom(
        context,
      ),
      borderRadius: BorderRadius.circular(16),
    ),
    child: child,
  );
}

class _AudioRouteLabel extends StatelessWidget {
  const _AudioRouteLabel({required this.icon, required this.label});
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 20),
        const SizedBox(width: 8),
        Flexible(child: Text(label, textAlign: TextAlign.center)),
      ],
    ),
  );
}

class _CallAction extends StatelessWidget {
  const _CallAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onPressed,
    this.busy = false,
  });
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onPressed;
  final bool busy;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    child: CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      onPressed: onPressed,
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(shape: BoxShape.circle, color: color),
              child: busy
                  ? const CupertinoActivityIndicator(
                      color: CupertinoColors.white,
                    )
                  : Icon(icon, size: 32, color: CupertinoColors.white),
            ),
            const SizedBox(height: 12),
            Text(
              label,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w500,
                color: CupertinoColors.label.resolveFrom(context),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _CallTool extends StatelessWidget {
  const _CallTool({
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
  Widget build(BuildContext context) => Semantics(
    button: true,
    toggled: selected,
    label: label,
    child: CupertinoButton(
      padding: const EdgeInsets.symmetric(vertical: 4),
      onPressed: onPressed,
      child: ExcludeSemantics(
        child: Column(
          children: [
            AnimatedContainer(
              duration: uiMotionDuration(context),
              curve: Curves.easeOut,
              width: 54,
              height: 54,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selected
                    ? CupertinoColors.activeBlue.resolveFrom(context)
                    : CupertinoColors.systemGrey6.resolveFrom(context),
              ),
              child: Icon(
                icon,
                size: 24,
                color: onPressed == null
                    ? CupertinoColors.tertiaryLabel.resolveFrom(context)
                    : selected
                    ? CupertinoColors.white
                    : CupertinoColors.label.resolveFrom(context),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                color: onPressed == null
                    ? CupertinoColors.tertiaryLabel.resolveFrom(context)
                    : CupertinoColors.label.resolveFrom(context),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _CallDuration extends StatefulWidget {
  const _CallDuration({super.key, required this.voice});
  final RouterSession voice;

  @override
  State<_CallDuration> createState() => _CallDurationState();
}

class _CallDurationState extends State<_CallDuration> {
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = widget.voice.callDuration;
    final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    final time = duration.inHours > 0
        ? '${duration.inHours}:$minutes:$seconds'
        : '$minutes:$seconds';
    return Text(
      '${L10n.of(context).callConnected}  $time',
      style: TextStyle(
        fontSize: 17,
        color: CupertinoColors.activeGreen.resolveFrom(context),
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    );
  }
}

class _RecordingDuration extends StatefulWidget {
  const _RecordingDuration({required this.voice});
  final RouterSession voice;

  @override
  State<_RecordingDuration> createState() => _RecordingDurationState();
}

class _RecordingDurationState extends State<_RecordingDuration> {
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = widget.voice.recordingDuration;
    final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    final time = duration.inHours > 0
        ? '${duration.inHours}:$minutes:$seconds'
        : '$minutes:$seconds';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Text(
        '${L10n.of(context).recording}  $time',
        style: TextStyle(
          fontSize: 13,
          color: CupertinoColors.destructiveRed.resolveFrom(context),
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
