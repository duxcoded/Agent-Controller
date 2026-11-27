// Release-mode probe for tool/check_update_keeps_storage.sh: the first run
// stores a value in flutter_secure_storage; a later run (after updating the
// app in place) must read the same value back. Never shipped.
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  const s = FlutterSecureStorage();
  String? value;
  try {
    value = await s.read(key: 'pygg_update_probe');
    if (value == null) {
      await s.write(key: 'pygg_update_probe', value: 'v${DateTime.now().millisecondsSinceEpoch}');
      print('PYGG_UPDATE_PROBE wrote ${await s.read(key: 'pygg_update_probe')}');
    } else {
      print('PYGG_UPDATE_PROBE read $value');
    }
  } catch (e) {
    print('PYGG_UPDATE_PROBE error $e');
  }
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('storage probe')))));
}
