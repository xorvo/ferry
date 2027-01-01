# Keep kotlinx.serialization generated serializers
-keepattributes *Annotation*, InnerClasses
-dontnote kotlinx.serialization.AnnotationsKt
-keepclassmembers class kotlinx.serialization.json.** {
    *** Companion;
}
-keepclasseswithmembers class kotlinx.serialization.json.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class com.xorvo.ferry.core.**$$serializer { *; }
-keepclassmembers class com.xorvo.ferry.core.** {
    *** Companion;
}
-keepclasseswithmembers class com.xorvo.ferry.core.** {
    kotlinx.serialization.KSerializer serializer(...);
}

# BouncyCastle crypto providers
-keep class org.bouncycastle.** { *; }
-dontwarn org.bouncycastle.**

# OkHttp
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn javax.annotation.**
-dontwarn org.conscrypt.**
-dontwarn org.openjsse.**
