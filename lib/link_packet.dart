import 'dart:convert';

enum PacketType { data, ack, nak }

/// Two-way mode packet, carried as the payload of a normal Li-Fi message.
///
/// First byte = 0b11111 TT S:  TT = type (0 data, 1 ack, 2 nak), S = sequence bit.
/// Bytes 0xF8-0xFF never appear in UTF-8 text, so a link packet can never be mistaken for a
/// plain one-way text message (and the one-way receiver can tell them apart).
/// DATA packets carry the message text after the first byte; ACK and NAK are just that one byte.
class LinkPacket {
  const LinkPacket(this.type, this.seq, [this.text = '']);

  const LinkPacket.ack(int seq) : this(PacketType.ack, seq);
  const LinkPacket.nak() : this(PacketType.nak, 0);

  static const int magic = 0xF8;

  final PacketType type;
  final int seq; // 0 or 1
  final String text;

  List<int> toBytes() => [
        magic | (type.index << 1) | (seq & 1),
        if (type == PacketType.data) ...utf8.encode(text),
      ];

  /// Returns null if [payload] isn't a link packet (e.g. plain text from the one-way sender).
  static LinkPacket? parse(List<int> payload) {
    if (payload.isEmpty || (payload[0] & 0xF8) != magic) return null;
    final t = (payload[0] >> 1) & 3;
    if (t >= PacketType.values.length) return null;
    return LinkPacket(
      PacketType.values[t],
      payload[0] & 1,
      utf8.decode(payload.sublist(1), allowMalformed: true),
    );
  }
}
