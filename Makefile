TARGET := iphone:clang:16.5:14.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PiPTok

PiPTok_FILES = Tweak.x fishhook/fishhook.c
PiPTok_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
PiPTok_FRAMEWORKS = AVFoundation AudioToolbox UIKit
# Nur ObjC-Runtime, kein CydiaSubstrate/ElleKit noetig (wichtig fuer Sideloading)
PiPTok_LOGOS_DEFAULT_GENERATOR = internal
# Install-Name @rpath/PiPTok.dylib (passt fuer Injektion in Frameworks/)
PiPTok_INSTALL_PATH = @rpath

include $(THEOS_MAKE_PATH)/tweak.mk
