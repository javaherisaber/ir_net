import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:ir_net/data/kerio.dart';

import '../data/shared_preferences.dart';
import 'kerio_lan.dart';

typedef _KerioAccount = ({String ip, String username, String password});

typedef _KerioRequest<T> = Future<T> Function(http.Client, _KerioAccount);

class _LoginRejected implements Exception {
  @override
  String toString() => 'Kerio rejected the login';
}

class KerioUtils {
  /// Logs in to the Kerio web interface with the saved credentials.
  static Future<void> login({
    http.Client Function() client = http.Client.new,
    http.Client? Function(Uri) localClient = createKerioLanClient,
  }) async {
    await _withAccount('login', client, localClient, _login, localRequest: _loginSession);
  }

  /// The account's monthly balance, or null when Kerio isn't set up or the
  /// check fails.
  static Future<KerioBalance?> getAccountBalance({
    http.Client Function() client = http.Client.new,
    http.Client? Function(Uri) localClient = createKerioLanClient,
  }) {
    return _withAccount('balance check', client, localClient, _fetchBalance);
  }

  /// Runs [request] with the saved Kerio address and credentials. While any of
  /// them is missing (as on a fresh install) nothing is sent and null is
  /// returned; failures are logged and return null as well.
  static Future<T?> _withAccount<T>(
    String name,
    http.Client Function() client,
    http.Client? Function(Uri) localClient,
    _KerioRequest<T> request, {
    _KerioRequest<T>? localRequest,
  }) async {
    final ip = (await AppSharedPreferences.kerioIP)?.trim() ?? '';
    final username = await AppSharedPreferences.kerioUsername ?? '';
    final password = await AppSharedPreferences.kerioPassword ?? '';
    if (ip.isEmpty || username.isEmpty || password.isEmpty) {
      return null;
    }
    final account = (ip: ip, username: username, password: password);
    Future<T> run(http.Client c, _KerioRequest<T> operation) async {
      try {
        return await operation(c, account);
      } finally {
        c.close();
      }
    }

    try {
      if (!kIsWeb && await AppSharedPreferences.kerioPreferLan) {
        try {
          final local = localClient(Uri.parse('http://$ip'));
          if (local != null) return await run(local, localRequest ?? request);
        } on _LoginRejected {
          rethrow;
        } on Exception {
          // An unreachable LAN, a captive portal or a lost session can also
          // fail after login. The old route gets its own login and cookies.
        }
      }
      return await run(client(), request);
    } catch (e) {
      debugPrint('Kerio $name failed: $e');
      return null;
    }
  }

  static Future<http.Response> _login(http.Client client, _KerioAccount account) {
    return client.post(
      Uri.parse('http://${account.ip}/internal/dologin.php'),
      body: {
        'kerio_username': account.username,
        'kerio_password': account.password,
      },
    );
  }

  static Future<http.Response> _loginSession(http.Client client, _KerioAccount account) async {
    final response = await _login(client, account);
    final location = Uri.tryParse(response.headers['location'] ?? '');
    if (response.statusCode == 401 ||
        response.statusCode == 403 ||
        (response.statusCode >= 300 && response.statusCode < 400 && location?.queryParameters['reason'] == 'failure')) {
      throw _LoginRejected();
    }
    if (response.statusCode >= 400 || !(response.headers['set-cookie'] ?? '').contains('TOKEN_CONTROL_WEBIFACE=')) {
      throw const FormatException('Kerio did not return a login session');
    }
    return response;
  }

  static Future<KerioBalance> _fetchBalance(http.Client client, _KerioAccount account) async {
    final ip = account.ip;

    // Step 1: Login and extract cookie
    final loginResponse = await _loginSession(client, account);

    final cookieHeader = loginResponse.headers['set-cookie']!;

    final cookies = cookieHeader.split(',');
    final tokenCookie = cookies.map((c) => c.trim()).firstWhere(
          (c) => c.startsWith('TOKEN_CONTROL_WEBIFACE='),
          orElse: () => throw Exception('TOKEN_CONTROL_WEBIFACE not found in cookies'),
        );

    final token = tokenCookie.split('=')[1].split(';')[0];

    final rawCookies = cookieHeader.split(',');
    final cookieMap = <String, String>{};
    for (var cookie in rawCookies) {
      final parts = cookie.split(';')[0].trim(); // Take only key=value part
      final kv = parts.split('=');
      if (kv.length == 2) {
        cookieMap[kv[0]] = kv[1];
      }
    }
    final cookieHeaderValue = cookieMap.entries.map((e) => '${e.key}=${e.value}').join('; ');

    // Step 2: Prepare headers
    final balanceUrl = 'http://$ip/lib/api/jsonrpc/';
    final headers = {
      'Accept': '*/*',
      'Accept-Language': 'en-US,en;q=0.9,fa;q=0.8',
      'Connection': 'keep-alive',
      'Content-Type': 'application/json',
      'Origin': 'http://$ip',
      'Referer': 'http://$ip/',
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36',
      'X-Requested-With': 'XMLHttpRequest',
      'X-Token': token,
      'Cookie': cookieHeaderValue
    };

    // Step 3: Body
    final body = jsonEncode({
      "jsonrpc": "2.0",
      "id": 1,
      "method": "Batch.run",
      "params": {
        "commandList": [
          {"method": "MyAccount.get"},
          {"method": "MyAccount.getRasIntefaces"}
        ]
      }
    });

    // Step 4: Send request
    final balanceResponse = await client.post(
      Uri.parse(balanceUrl),
      headers: headers,
      body: body,
    );

    if (balanceResponse.statusCode != 200) {
      throw Exception('Failed to fetch balance data');
    }

    final data = jsonDecode(balanceResponse.body);
    if (data case {'result': [{'result': {'quota': {'month': final Map quota}}}, ...]}) {
      final total = int.parse('${quota['value']}');
      final down = int.parse('${quota['down']}');
      final up = int.parse('${quota['up']}');
      return KerioBalance(total, total - down - up);
    }
    throw const FormatException('Kerio did not return a monthly quota');
  }

  static String formatBytes(int bytes) {
    const kb = 1024;
    const mb = kb * 1024;
    const gb = mb * 1024;

    if (bytes >= gb) {
      return '${(bytes / gb).toStringAsFixed(2)} GB';
    } else if (bytes >= mb) {
      return '${(bytes / mb).toStringAsFixed(2)} MB';
    } else if (bytes >= kb) {
      return '${(bytes / kb).toStringAsFixed(2)} KB';
    } else {
      return '$bytes B';
    }
  }
}
