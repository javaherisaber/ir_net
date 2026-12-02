import 'dart:math' as math;
import 'dart:typed_data';

/// Public-domain Natural Earth boundaries in hundredths of a degree. See
/// tool/shield_countries.py. Skip entire polygons outside the fix's bounds.
String? countryAt(ByteData data, double lat, double lon, double accuracyKm) {
  final x = lon * 100, y = lat * 100;
  final kmX = math.cos(lat * math.pi / 180) * 1.1132;
  const kmY = 1.1132;
  // Include quantization and map generalization in the uncertainty budget.
  final radius = accuracyKm + 2;
  for (int record = 0; record < data.lengthInBytes;) {
    final p = record + 6;
    final next = p + data.getUint32(record + 2);
    final code = data.getUint16(record);
    record = next;
    if (x < data.getInt16(p) ||
        y < data.getInt16(p + 2) ||
        x > data.getInt16(p + 4) ||
        y > data.getInt16(p + 6)) {
      continue;
    }
    final rings = data.getUint16(p + 8);
    var pos = p + 10;
    bool inside = false, nearBorder = false;
    for (var r = 0; r < rings; r++) {
      final count = data.getUint16(pos);
      pos += 2;
      var ax = data.getInt16(pos + (count - 1) * 4);
      var ay = data.getInt16(pos + (count - 1) * 4 + 2);
      for (var i = 0; i < count; i++, pos += 4) {
        final bx = data.getInt16(pos), by = data.getInt16(pos + 2);
        if ((ay > y) != (by > y) && x < (bx - ax) * (y - ay) / (by - ay) + ax) {
          inside = !inside;
        }
        final dx = (bx - ax) * kmX, dy = (by - ay) * kmY;
        final px = (x - ax) * kmX, py = (y - ay) * kmY;
        final length2 = dx * dx + dy * dy;
        final t = length2 == 0 ? 0 : ((px * dx + py * dy) / length2).clamp(0, 1);
        final ex = px - t * dx, ey = py - t * dy;
        if (ex * ex + ey * ey <= radius * radius) nearBorder = true;
        ax = bx;
        ay = by;
      }
    }
    if (inside) return nearBorder ? null : String.fromCharCodes([code >> 8, code & 255]);
  }
  return null;
}
