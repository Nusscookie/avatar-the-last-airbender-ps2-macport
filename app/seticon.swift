// seticon ICON.icns APP : gives the app a Finder icon that keeps its round shape.
// (macOS 26 puts icons that come only from the bundle on a grey rounded square.)
import AppKit
let image = NSImage(contentsOfFile: CommandLine.arguments[1])!
exit(NSWorkspace.shared.setIcon(image, forFile: CommandLine.arguments[2]) ? 0 : 1)
