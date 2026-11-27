# Release builds are shrunk by R8 (full mode). Keep what is only reached by reflection.

# Firebase and ML Kit find their components through a class name in the manifest and call
# the no-argument constructor. Without these rules R8 removes the constructors, ML Kit's
# barcode scanner never registers ("Could not instantiate ...CommonComponentRegistrar") and
# the QR scanner fails with a NullPointerException in release builds only.
-keep class * implements com.google.firebase.components.ComponentRegistrar { <init>(); }
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_barcode.** { *; }
-keep class com.google.android.gms.internal.mlkit_vision_common.** { *; }

# mobile_scanner and flutter_secure_storage (camera results, keystore-backed storage).
-keep class dev.steenbakker.mobile_scanner.** { *; }
-keep class com.it_nomads.fluttersecurestorage.** { *; }
