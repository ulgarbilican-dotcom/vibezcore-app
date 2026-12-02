# VIBEZCORE Wear OS - R8-regels (2 dec 2026).
# Alleen verkleinen + optimaliseren, niet hernoemen: de horloge-app is klein en
# is op het horloge getest zoals hij is; hernoemen levert hier vrijwel niets op
# en kan Services/Receivers/XML-verwijzingen breken.
-dontobfuscate
-keepattributes SourceFile,LineNumberTable,*Annotation*,Signature,InnerClasses,EnclosingMethod

# Alles uit het eigen pakket blijft staan (Services, Activities, Receivers, views).
-keep class com.ubili.vibezcoreapp.wear.** { *; }

# Google Play Services Wearable (berichten telefoon <-> horloge): eigen consumer-regels,
# hier nog eens expliciet voor de listener-services.
-keep class * extends com.google.android.gms.wearable.WearableListenerService { *; }
