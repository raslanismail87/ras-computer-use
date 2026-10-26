import AppKit
print(NSFontManager.shared.availableMembers(ofFontFamily: CommandLine.arguments[1])?.count ?? 0)
