import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

/// Home-screen widget layouts are inflated by the launcher through
/// RemoteViews, which only accepts a fixed set of classes. Anything else shows
/// "Problem loading widget" on the phone, with no build error.
void main(){
  const allowed={'FrameLayout','LinearLayout','RelativeLayout','GridLayout','AnalogClock','Button','Chronometer','ImageButton',
    'ImageView','ProgressBar','TextView','ViewFlipper','ListView','GridView','StackView','AdapterViewFlipper','TextClock'};
  test('widget layouts use only RemoteViews classes',(){
    final dir=Directory('android/app/src/main/res/layout');
    final files=dir.listSync().whereType<File>().where((f)=>f.path.contains('widget_')).toList();
    expect(files,isNotEmpty);
    for(final f in files){
      for(final m in RegExp(r'<([A-Za-z.]+)[\s>/]').allMatches(f.readAsStringSync())){
        final tag=m[1]!;
        if(tag=='?xml')continue;
        expect(allowed,contains(tag),reason:'${f.path} uses <$tag>');
      }
    }
  });
}
