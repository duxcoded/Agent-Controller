import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

/// Asks for the camera before a QR scanner opens: first says why, then shows
/// the system prompt. When access was turned off for good, offers the app's
/// settings instead. Returns true only when the camera may be used.
Future<bool> ensureCameraPermission(BuildContext context, {required String purpose, PermissionCheck? check}) async {
  final p = check ?? const PermissionCheck();
  var status = await p.status();
  if (status.isGranted || status.isLimited) return true;
  if (!context.mounted) return false;
  if (status.isPermanentlyDenied || status.isRestricted) return _offerSettings(context, p);
  final go = await showDialog<bool>(context: context, builder: (d) => AlertDialog(
    icon: const Icon(Icons.qr_code_scanner_rounded),
    title: const Text('Allow the camera to scan the QR'),
    content: Text('$purpose\n\nPygg Sync only reads the QR code. Nothing is recorded or sent anywhere.'),
    actions: [
      TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Not now')),
      FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Continue')),
    ],
  ));
  if (go != true) return false;
  status = await p.request();
  if (status.isGranted || status.isLimited) return true;
  if (status.isPermanentlyDenied && context.mounted) return _offerSettings(context, p);
  return false;
}

Future<bool> _offerSettings(BuildContext context, PermissionCheck p) async {
  final open = await showDialog<bool>(context: context, builder: (d) => AlertDialog(
    icon: const Icon(Icons.no_photography_outlined),
    title: const Text('Camera access is off'),
    content: const Text('To scan the QR, allow the camera for Pygg Sync in your phone\'s settings, then come back.'),
    actions: [
      TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
      FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Open settings')),
    ],
  ));
  if (open == true) await p.openSettings();
  return false;
}

/// The permission calls, replaceable in tests.
class PermissionCheck {
  const PermissionCheck();
  Future<PermissionStatus> status() => Permission.camera.status;
  Future<PermissionStatus> request() => Permission.camera.request();
  Future<bool> openSettings() => openAppSettings();
}
