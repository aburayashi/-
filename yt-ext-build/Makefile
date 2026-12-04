TARGET := iphone:clang:latest:16.0
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouTubeExternalDisplay
YouTubeExternalDisplay_FILES = Tweak.x
YouTubeExternalDisplay_FRAMEWORKS = UIKit AVFoundation
YouTubeExternalDisplay_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
