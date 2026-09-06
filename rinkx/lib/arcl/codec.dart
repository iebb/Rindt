import 'dart:typed_data';
import 'dart:convert';

class ArclEncoder {
  final BytesBuilder _b = BytesBuilder();
  void u16(int v) => _b.add([(v >> 8) & 0xff, v & 0xff]);
  void u32(int v) =>
      _b.add([(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff]);
  void str(String s) {
    final b = utf8.encode(s);
    u32(b.length);
    _b.add(b);
  }

  void strMap(Map<String, String> m, List<String> order) {
    u32(order.length);
    for (final k in order) {
      str(k);
      str(m[k]!);
    }
  }

  Uint8List bytes() => _b.toBytes();
}

class ArclDecoder {
  final Uint8List _d;
  int _o = 0;
  ArclDecoder(this._d);
  int remaining() => _d.length - _o;
  int u16() {
    final v = (_d[_o] << 8) | _d[_o + 1];
    _o += 2;
    return v;
  }

  int u32() {
    final v =
        (_d[_o] << 24) | (_d[_o + 1] << 16) | (_d[_o + 2] << 8) | _d[_o + 3];
    _o += 4;
    return v;
  }

  String str() {
    final n = u32();
    final s = utf8.decode(_d.sublist(_o, _o + n));
    _o += n;
    return s;
  }

  Map<String, String> strMap() {
    final n = u32();
    final m = <String, String>{};
    for (var i = 0; i < n; i++) {
      final k = str();
      final v = str();
      m[k] = v;
    }
    return m;
  }
}

const helloType = 0x11;
const helloFlagClient = 0x02;

class Hello {
  final int id, type, router, flag;
  Hello({
    required this.id,
    this.type = helloType,
    this.router = 0xffff,
    this.flag = helloFlagClient,
  });
  Uint8List marshal() {
    final b = BytesBuilder();
    b.add([(id >> 24) & 0xff, (id >> 16) & 0xff, (id >> 8) & 0xff, id & 0xff]);
    b.add([
      (type >> 24) & 0xff,
      (type >> 16) & 0xff,
      (type >> 8) & 0xff,
      type & 0xff,
    ]);
    b.add(List.filled(12, 0));
    b.add([(router >> 8) & 0xff, router & 0xff, flag]);
    return b.toBytes();
  }
}
