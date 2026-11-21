CC ?= xcrun clang
SDK = $(shell xcrun --show-sdk-path)

all: qs-privacy-bridge

qs-privacy-bridge: privacy_bridge.mm
	xcrun clang++ -std=c++17 -O2 privacy_bridge.mm \
		-o qs-privacy-bridge -framework Foundation -framework AVFoundation -framework CoreAudio -framework AppKit

clean:
	rm -f qs-privacy-bridge
