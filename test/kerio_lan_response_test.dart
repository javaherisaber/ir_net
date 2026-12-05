import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:ir_net/utils/kerio_lan_native.dart';

void main() {
  final request = http.Request('POST', Uri.parse('http://kerio.local/internal/dologin.php'));
  http.StreamedResponse decode(String s) => decodeKerioLanResponse(Uint8List.fromList(latin1.encode(s)), request);

  test('keeps redirect cookies and decodes a chunked body', () async {
    final res = decode('HTTP/1.1 302 Found\r\nSet-Cookie: A=1\r\nSet-Cookie: B=2\r\n'
        'Transfer-Encoding: chunked\r\n\r\n3\r\nyes\r\n0\r\n\r\n');
    expect(res.statusCode, 302);
    expect(res.headers['set-cookie'], 'A=1, B=2');
    expect(await res.stream.bytesToString(), 'yes');
  });

  test('truncated headers and bodies cannot masquerade as an HTTP response', () {
    expect(() => decode('HTTP/1.0 200 OK\r\n'), throwsFormatException);
    expect(() => decode('HTTP/1.0 200 OK\r\nContent-Length: 9\r\n\r\nx'), throwsFormatException);
    expect(() => decode('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\na'), throwsFormatException);
  });
}
