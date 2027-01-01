// mkicon OUT.png SIZE [STATIC.RAW] : one size of the app icon, from the game's own icon if the file is given.
import AppKit
let a = CommandLine.arguments
let image = a.count > 3 ? gameIcon([UInt8](try Data(contentsOf: URL(fileURLWithPath: a[3]))), size: Int(a[2])!) : neutralIcon(size: Int(a[2])!)
try writePNG(image, to: URL(fileURLWithPath: a[1]))
