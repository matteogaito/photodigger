.PHONY: build

build:
	xcodebuild -project PhotoDigger.xcodeproj -scheme PhotoDigger -configuration Debug -derivedDataPath .build build
