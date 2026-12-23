# Zebrunner MCloud iOS Connector

- The only point of contact with the device: the Appium and STF containers of the device take usbmuxd, WebDriverAgent and its MJPEG stream from it.
- USB, wireless (netmuxd) and proxied devices, the iOS and tvOS simulators of a macOS host; mounts the Developer Disk Image (the personalized one of iOS 17+), starts WebDriverAgent when needed and watches its status.
- Built on Alpine with [go-ios](https://github.com/danielpaulus/go-ios), netmuxd and usbmuxd built from pinned sources.

The image is a part of [Zebrunner MCloud](https://github.com/zebrunner/mcloud), the device farm of [Zebrunner](https://zebrunner.com/): a container of every iOS device of a device host, started by [mcloud-agent](https://github.com/zebrunner/mcloud-agent).

The source code, the documentation and the issues: [zebrunner/mcloud-ios-connector](https://github.com/zebrunner/mcloud-ios-connector). The license: [Apache License 2.0](https://github.com/zebrunner/mcloud-ios-connector/blob/develop/LICENSE).
