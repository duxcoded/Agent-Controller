import 'dart:async';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../core/pairing_qr.dart';
import '../../core/e2ee/pairing.dart';

/// Popped by the scanner's "Enter code manually instead".
const manualEntry='manual';

class PairingScannerPage extends StatefulWidget {
  const PairingScannerPage({super.key});
  @override
  State<PairingScannerPage> createState()=>_PairingScannerPageState();
}
class _PairingScannerPageState extends State<PairingScannerPage>{
  final controller=MobileScannerController(formats:[BarcodeFormat.qrCode]);
  bool accepted=false,invalid=false;
  void detected(BarcodeCapture capture){
    if(accepted||!mounted)return;
    for(final barcode in capture.barcodes){
      // A PC's face-to-face QR: hand it back so the caller can open that PC's flow.
      final offer=PairOffer.scan(barcode.rawValue);
      if(offer!=null){accepted=true;Navigator.of(context).pop(offer);return;}
      final value=PairingQr.parse(barcode.rawValue);
      if(value!=null){
        accepted=true;
        // Return data only. Caller must explicitly review and pair.
        Navigator.of(context).pop(value);return;
      }
    }
    if(!invalid)setState(()=>invalid=true);
  }
  @override
  void dispose(){controller.dispose();super.dispose();}
  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('Scan pairing QR')),
    body:SafeArea(child:Column(children:[
      const Padding(padding:EdgeInsets.all(16),child:Text('Scan the QR that Pygg Sync shows on your PC (Phone › Add a phone). A relay QR from whoever runs your relay works too.')),
      Expanded(child:QrCamera(controller:controller,onDetect:detected)),
      Padding(padding:const EdgeInsets.all(16),child:Text(invalid?'This is not a supported Pygg Sync pairing QR. Try another code.':'Keep the QR private. It lets this phone view your agents, answer forwarded approvals and, where a PC allows it, start Claude Code or Codex. It expires after five minutes.')),
      TextButton(onPressed:()=>Navigator.of(context).pop(manualEntry),child:const Text('Enter code manually instead')),
    ])),
  );
}

/// Shown instead of the camera preview when the camera cannot start, so a denied
/// permission never leaves a blank screen. Manual code entry stays available.
class ScannerErrorView extends StatelessWidget{
  const ScannerErrorView({super.key,required this.code,this.onRetry});
  final MobileScannerErrorCode code;
  final VoidCallback? onRetry;
  @override
  Widget build(BuildContext context){
    final (title,message)=switch(code){
      MobileScannerErrorCode.permissionDenied=>('Camera access is off','Allow camera access for Pygg Sync in your phone settings to scan the pairing QR, or enter the code manually.'),
      MobileScannerErrorCode.unsupported=>('No camera available','This device has no usable camera. Enter the pairing code manually.'),
      _=>('Camera could not start','Close other apps using the camera and try again, or enter the code manually.'),
    };
    return Center(child:Padding(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,children:[
      Icon(code==MobileScannerErrorCode.permissionDenied?Icons.no_photography_outlined:Icons.videocam_off_outlined,size:40),
      const SizedBox(height:12),
      Text(title,style:Theme.of(context).textTheme.titleMedium,textAlign:TextAlign.center),
      const SizedBox(height:8),
      Text(message,textAlign:TextAlign.center),
      if(onRetry!=null&&code!=MobileScannerErrorCode.unsupported)...[const SizedBox(height:12),OutlinedButton(onPressed:onRetry,child:const Text('Try again'))],
    ])));
  }
}

/// The camera view for every QR scanner in the app. A camera that fails says
/// so (with Try again) instead of leaving a blank area, and so does a camera
/// that has not started after a few seconds.
class QrCamera extends StatefulWidget {
  const QrCamera({super.key, required this.controller, required this.onDetect, this.startTimeout = const Duration(seconds: 8)});
  final MobileScannerController controller;
  final void Function(BarcodeCapture) onDetect;
  final Duration startTimeout;
  @override
  State<QrCamera> createState() => _QrCameraState();
}

class _QrCameraState extends State<QrCamera> {
  Timer? _watchdog;
  bool _slow = false;
  @override
  void initState() {
    super.initState();
    _arm();
  }

  void _arm() {
    _watchdog?.cancel();
    _watchdog = Timer(widget.startTimeout, () {
      final v = widget.controller.value;
      if (mounted && !v.isRunning && v.error == null) setState(() => _slow = true);
    });
  }

  Future<void> _retry() async {
    setState(() => _slow = false);
    _arm();
    try {
      await widget.controller.stop();
      await widget.controller.start();
    } catch (_) {
      if (mounted) setState(() => _slow = true);
    }
  }

  @override
  void dispose() {
    _watchdog?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        MobileScanner(
          controller: widget.controller,
          onDetect: widget.onDetect,
          placeholderBuilder: (context, _) => const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [CircularProgressIndicator(), SizedBox(height: 12), Text('Starting camera')])),
          errorBuilder: (context, error, _) => ColoredBox(color: Theme.of(context).colorScheme.surface,
              child: ScannerErrorView(code: error.errorCode, onRetry: _retry)),
        ),
        if (_slow) ColoredBox(color: Theme.of(context).colorScheme.surface,
            child: ScannerErrorView(code: MobileScannerErrorCode.genericError, onRetry: _retry)),
      ]);
}
