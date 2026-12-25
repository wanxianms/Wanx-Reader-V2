-dontwarn java.beans.**
-keep class org.mozilla.javascript.** { *; }
-dontwarn jdk.dynalink.**
-dontwarn org.mozilla.javascript.tools.**
-dontwarn org.mozilla.javascript.optimizer.**

# Rhino JS bridges (RhinoJsChannel LibBridge/AjaxBridge/ToastBridge):
# book-source scripts reach evalLib/fetch/fetchFull/fetchAll/toast by
# name, so R8 must never rename or strip these classes or methods.
# The bridges are also registered as Kotlin lambdas (no reflection
# by name) and annotated @Keep; these rules are defence in depth for
# any reflective path and for when minifyEnabled is turned on.
-keep class com.wanx.reader.v2.RhinoJsChannel { *; }
-keep class com.wanx.reader.v2.RhinoJsChannel$* { *; }
-keepclassmembers class com.wanx.reader.v2.RhinoJsChannel$LibBridge {
    public *** evalLib(...);
}
-keepclassmembers class com.wanx.reader.v2.RhinoJsChannel$AjaxBridge {
    public *** fetch(...);
    public *** fetchFull(...);
    public *** fetchAll(...);
}
-keepclassmembers class com.wanx.reader.v2.RhinoJsChannel$ToastBridge {
    public *** toast(...);
}
# @Keep annotations and generic signatures must survive for R8's
# keep-annotation processing and Rhino's reflective member lookup.
-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod
