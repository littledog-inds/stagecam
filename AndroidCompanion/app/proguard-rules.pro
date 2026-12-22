# Keep kotlinx.serialization serializers for StageCam LAN protocol types
-keepattributes *Annotation*, InnerClasses
-dontnote kotlinx.serialization.AnnotationsKt
-keepclassmembers class kotlinx.serialization.json.** {
    *** Companion;
}
-keepclasseswithmembers class kotlinx.serialization.json.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.littledoginds.stagecam.android.protocol.**$$serializer { *; }
-keepclassmembers class com.littledoginds.stagecam.android.protocol.** {
    *** Companion;
}
-keepclasseswithmembers class com.littledoginds.stagecam.android.protocol.** {
    kotlinx.serialization.KSerializer serializer(...);
}
