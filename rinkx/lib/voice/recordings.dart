import 'package:flutter/services.dart';

String recordingFileId(String value) =>
    value.replaceAll('\\', '/').split('/').last;

List<String> recordingIdsForCall(Map<String, dynamic> call) => {
  for (final value
      in (call['recordingIds'] as List? ?? const []).whereType<String>())
    if (value.isNotEmpty) recordingFileId(value),
  if ('${call['recordingPath'] ?? ''}'.isNotEmpty)
    recordingFileId('${call['recordingPath']}'),
}.toList();

class CallRecording {
  CallRecording.fromMap(Map<String, dynamic> value)
    : id = '${value['id'] ?? ''}',
      createdAt = DateTime.fromMillisecondsSinceEpoch(
        (value['createdAt'] as num? ?? 0).toInt(),
      ),
      duration = Duration(
        milliseconds: ((value['duration'] as num? ?? 0) * 1000).round(),
      ),
      size = (value['size'] as num? ?? 0).toInt(),
      account = '${value['account'] ?? ''}',
      number = '${value['number'] ?? ''}',
      active = value['active'] == true,
      ready = value['ready'] == true;

  final String id;
  final DateTime createdAt;
  final Duration duration;
  final int size;
  final String account;
  final String number;
  final bool active;
  final bool ready;
}

class Recordings {
  static const _channel = MethodChannel('rinkx/voice');

  Future<List<CallRecording>> load() async {
    final values =
        await _channel.invokeListMethod<dynamic>('listRecordings') ?? const [];
    return values
        .whereType<Map>()
        .map((value) => CallRecording.fromMap(Map<String, dynamic>.from(value)))
        .where((recording) => recording.id.isNotEmpty)
        .toList();
  }

  Future<void> preview(String id) =>
      _channel.invokeMethod<void>('previewRecording', {'id': id});
  Future<void> share(String id) =>
      _channel.invokeMethod<void>('shareRecording', {'id': id});
}
