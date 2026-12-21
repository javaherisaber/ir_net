import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The monitored sites are stored as one ";"-joined string.
void main() {
  void start(Map<String, Object> values) {
    SharedPreferences.setMockInitialValues(values);
    AppSharedPreferences.resetCache();
  }

  setUp(() => start({}));

  test('removing every site leaves no sites, not one blank one', () async {
    await AppSharedPreferences.addToLeakChecklist('https://a.example');
    await AppSharedPreferences.addToLeakChecklist('https://b.example');
    expect(await AppSharedPreferences.leakChecklist, ['https://a.example', 'https://b.example']);

    await AppSharedPreferences.removeFromLeakChecklist('https://a.example');
    await AppSharedPreferences.removeFromLeakChecklist('https://b.example');
    expect(await AppSharedPreferences.leakChecklist, isEmpty);

    // And it stays empty when written back.
    await AppSharedPreferences.removeFromLeakChecklist('');
    expect(await AppSharedPreferences.leakChecklist, isEmpty);
    await AppSharedPreferences.addToLeakChecklist('https://c.example');
    expect(await AppSharedPreferences.leakChecklist, ['https://c.example']);
  });

  test('a new install has no sites', () async {
    expect(await AppSharedPreferences.leakChecklist, isEmpty);
  });

  test('one entry stays one site', () async {
    await AppSharedPreferences.addToLeakChecklist('https://a.example;https://b.example');
    await AppSharedPreferences.addToLeakChecklist('  ');
    expect(await AppSharedPreferences.leakChecklist, isEmpty);

    await AppSharedPreferences.addToLeakChecklist(' https://a.example ');
    await AppSharedPreferences.addToLeakChecklist('https://a.example');
    expect(await AppSharedPreferences.leakChecklist, ['https://a.example']);
  });

  test('blank and repeated entries already stored are dropped', () async {
    start({'flutter.leakChecklist': ';https://a.example;;https://a.example;'});
    expect(await AppSharedPreferences.leakChecklist, ['https://a.example']);
    await AppSharedPreferences.removeFromLeakChecklist('https://a.example');
    expect(await AppSharedPreferences.leakChecklist, isEmpty);
  });
}
