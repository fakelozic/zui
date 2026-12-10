// The parts of the Android NDK Tempo calls, translated to Zig by build.zig.
#define EGL_EGLEXT_PROTOTYPES 1
#define GL_GLEXT_PROTOTYPES 1
// Bionic overloads ioctl, a clang extension translate-c lacks.
#define BIONIC_IOCTL_NO_SIGNEDNESS_OVERLOAD 1
#include <android/native_activity.h>
#include <android/log.h>
#include <android/looper.h>
#include <android/input.h>
#include <android/keycodes.h>
#include <android/native_window.h>
#include <android/window.h>
#include <android/choreographer.h>
#include <android/configuration.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>
#include <GLES2/gl2ext.h>
#include <jni.h>
#include <stdio.h>
#include <time.h>
#include <sys/system_properties.h>
