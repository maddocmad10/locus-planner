# R8 rules for Locus Planner.
#
# Keep the entry points Flutter looks up from native code and the generated
# plugin registrant it invokes when creating the background engine.

-keepattributes *Annotation*,Signature,InnerClasses,EnclosingMethod

-keep class io.flutter.plugins.GeneratedPluginRegistrant {
    public static void registerWith(io.flutter.embedding.engine.FlutterEngine);
}
-keep class io.flutter.embedding.engine.FlutterJNI { *; }
-keep class io.flutter.embedding.engine.FlutterOverlaySurface { *; }
-keep class io.flutter.embedding.engine.mutatorsstack.FlutterMutatorsStack { *; }
-keep class io.flutter.embedding.engine.renderer.SurfaceTextureWrapper { *; }
-keep class io.flutter.view.FlutterCallbackInformation { *; }
-keep class io.flutter.view.TextureRegistry$* { *; }
-keep class io.flutter.util.PathUtils { *; }
-keep class io.flutter.util.VsyncWaiter { *; }

# ML Kit discovers these registrars by name from the manifest and calls their
# public no-argument constructors. The Firebase consumer rule keeps only the
# classes, so R8 can otherwise remove the constructors needed by the scanner.
-keep class com.google.mlkit.** implements com.google.firebase.components.ComponentRegistrar {
    public <init>();
}
