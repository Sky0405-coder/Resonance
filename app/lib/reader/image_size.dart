import 'dart:convert';
import 'dart:typed_data';

/// Width and height in pixels from the header of a PNG, JPEG, GIF or WebP; null for anything else.
({double width, double height})? imageSize(Uint8List b) {
  int be16(int i) => b[i] << 8 | b[i + 1];
  int le16(int i) => b[i] | b[i + 1] << 8;
  bool starts(String magic, [int at = 0]) =>
      b.length >= at + magic.length && latin1.decode(b.sublist(at, at + magic.length)) == magic;
  ({double width, double height})? size(int width, int height) =>
      width > 0 && height > 0 ? (width: width.toDouble(), height: height.toDouble()) : null;

  if (starts('\x89PNG') && b.length >= 24) return size(be16(16) << 16 | be16(18), be16(20) << 16 | be16(22));
  if (starts('GIF8') && b.length >= 10) return size(le16(6), le16(8));
  if (starts('RIFF') && starts('WEBP', 8) && b.length >= 30) {
    if (starts('VP8 ', 12)) return size(le16(26) & 0x3FFF, le16(28) & 0x3FFF);
    if (starts('VP8L', 12)) {
      final bits = le16(21) | le16(23) << 16;
      return size((bits & 0x3FFF) + 1, (bits >> 14 & 0x3FFF) + 1);
    }
    if (starts('VP8X', 12)) return size((le16(24) | b[26] << 16) + 1, (le16(27) | b[29] << 16) + 1);
  }
  if (b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8) {
    var i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = b[i + 1];
      if (marker == 0xFF) {
        i++;
        continue;
      }
      // Start of frame: C0–CF except the tables C4, C8 and CC.
      if (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC) {
        return size(be16(i + 7), be16(i + 5));
      }
      if (marker == 0x01 || marker >= 0xD0 && marker <= 0xD8) {
        i += 2;
      } else {
        i += 2 + be16(i + 2);
      }
    }
  }
  return null;
}
