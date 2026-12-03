import 'package:flutter/material.dart';

import 'home.dart';
import 'ui/theme.dart';
import 'utils/firebase.dart';

/// Screen views for Analytics (Android only; a no-op elsewhere).
final _screenObserver = ScreenObserver();

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'IRNet',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      navigatorObservers: [_screenObserver],
      home: const HomePage(),
    );
  }
}
